-- Heartbeats (requests with a session and no events) used to extend a session forever. The
-- console counts someone as online while their session was heard from in the last 5 minutes,
-- so an app that kept pinging without sending anything else, for example a Flutter app that
-- iOS launched in the background, showed as online for days. A ping now only extends a
-- session for 30 minutes after the session's last event. Only the heartbeat branch changes.

create or replace function public.analytics_ingest(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_key public.analytics_api_keys;
  v_project public.analytics_projects;
  v_body jsonb := p->'body';
  v_context jsonb := coalesce(p->'body'->'context', '{}'::jsonb);
  v_geo jsonb := coalesce(p->'geo', '{}'::jsonb);
  v_ip_hash text;
  v_user_agent text := left(p->>'user_agent', 400);
  v_body_user text := kma_internal.analytics_text(p->'body'->'user_id');
  v_now timestamptz := clock_timestamp();
  v_skew interval := make_interval(secs => coalesce((p->>'clock_skew_ms')::numeric, 0) / 1000);
  v_event jsonb;
  v_index integer := -1;
  v_at timestamptz;
  v_name text;
  v_screen text;
  v_user_id text;
  v_anon_id text;
  v_person uuid;
  v_session uuid;
  v_session_key text := kma_internal.analytics_text(p->'body'->'session'->'id', 100);
  v_session_started timestamptz;
  v_status text;
  v_event_id bigint;
  v_stored integer := 0;
  v_duplicates integer := 0;
  v_rejected jsonb := '[]'::jsonb;
  v_touched uuid[] := '{}';
  v_people uuid[] := '{}';
  v_last_identity text;
  v_oldest interval;
  v_chunk jsonb;
  v_bytes integer;
  v_first timestamptz;
  v_last timestamptz;
begin
  select * into v_key from public.analytics_api_keys
  where token_hash = decode(p->>'key_hash', 'hex') and revoked_at is null;
  if v_key.id is null then
    raise exception 'invalid_key' using errcode = '28000';
  end if;
  select * into v_project from public.analytics_projects where id = v_key.project_id;
  -- The website list guards live client keys; development keys run on local and staging sites.
  if v_key.kind = 'client' and v_key.environment = 'production' and cardinality(v_project.allowed_origins) > 0 and p->>'origin' is not null
     and not (p->>'origin' = any(v_project.allowed_origins)) then
    raise exception 'origin_not_allowed' using errcode = '42501';
  end if;
  update public.analytics_api_keys set last_used_at = v_now
  where id = v_key.id and (last_used_at is null or last_used_at < v_now - interval '1 minute');

  -- Server keys call from the merchant's own servers, so the request's network,
  -- place and browser say nothing about the person. They may pass them instead.
  if v_key.kind = 'server' then
    v_geo := jsonb_strip_nulls(jsonb_build_object(
      'country', case when upper(v_context->>'country') ~ '^[A-Z]{2}$' then upper(v_context->>'country') end,
      'region', kma_internal.analytics_text(v_context->'region', 80),
      'city', kma_internal.analytics_text(v_context->'city', 80),
      'source', case when upper(v_context->>'country') ~ '^[A-Z]{2}$' then 'api' end));
    v_user_agent := kma_internal.analytics_text(v_context->'user_agent', 400);
    p := p - 'ip_sha';
  end if;

  if p->>'ip_sha' is not null then
    v_ip_hash := encode(extensions.digest(v_project.id::text || ':' || (p->>'ip_sha'), 'sha256'), 'hex');
    if exists (select 1 from public.analytics_bot_overrides where project_id = v_project.id and verdict = 'bot' and ip_hash = v_ip_hash) then
      return jsonb_build_object('stored', 0, 'duplicates', 0, 'blocked', true, 'rejected', '[]'::jsonb);
    end if;
  end if;
  -- Server keys may import history; apps may only send recent events.
  v_oldest := case when v_key.kind = 'server' then interval '400 days' else interval '7 days' end;
  if coalesce(v_body->'session'->>'started_at', '') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?(Z|[+-]\d{2}:\d{2})$' then
    v_session_started := (v_body->'session'->>'started_at')::timestamptz + v_skew;
  end if;

  if p->>'kind' = 'replay' then
    if not v_project.replay_enabled then
      raise exception 'replay_disabled' using errcode = '55000';
    end if;
    if v_session_key is null then
      raise exception 'A replay needs a session' using errcode = '22023';
    end if;
    v_chunk := v_body->'replay';
    if jsonb_typeof(v_chunk->'events') is distinct from 'array' or jsonb_typeof(v_chunk->'first_ts') is distinct from 'number'
       or jsonb_typeof(v_chunk->'last_ts') is distinct from 'number' or jsonb_typeof(v_chunk->'seq') is distinct from 'number'
       or (v_chunk->>'seq')::numeric not between 0 and 2000000000 then
      raise exception 'Replay chunk is malformed' using errcode = '22023';
    end if;
    v_bytes := length((v_chunk->'events')::text);
    v_first := to_timestamp(((v_chunk->>'first_ts')::numeric) / 1000) + v_skew;
    v_last := to_timestamp(((v_chunk->>'last_ts')::numeric) / 1000) + v_skew;
    if v_first is null or v_last < v_first or v_last > v_now + interval '5 minutes' or v_first < v_now - interval '1 day' then
      raise exception 'Replay times are out of range' using errcode = '22023';
    end if;
    v_person := kma_internal.analytics_resolve_person(v_project.id, v_key.environment,
      kma_internal.analytics_text(v_body->'user_id'), kma_internal.analytics_text(v_body->'anonymous_id'), v_last, v_context, v_geo, null);
    if exists (select 1 from public.analytics_bot_overrides where project_id = v_project.id and verdict = 'bot' and person_id = v_person) then
      return jsonb_build_object('stored', 0, 'blocked', true);
    end if;
    v_session := kma_internal.analytics_touch_session(v_project.id, v_key.environment, v_person, v_session_key,
      v_session_started, v_last, v_context, v_geo, v_ip_hash, v_user_agent);
    if (select replay_bytes from public.analytics_sessions where id = v_session) + v_bytes > 20 * 1024 * 1024 then
      raise exception 'replay_too_large' using errcode = '54000';
    end if;
    insert into public.analytics_replay_chunks(session_id, seq, first_ts, last_ts, events, bytes)
    values (v_session, (v_chunk->>'seq')::integer, v_first, v_last, v_chunk->'events', v_bytes)
    on conflict do nothing;
    if found then
      update public.analytics_sessions set replay_chunks = replay_chunks + 1, replay_bytes = replay_bytes + v_bytes
      where id = v_session;
      return jsonb_build_object('stored', 1, 'duplicates', 0);
    end if;
    return jsonb_build_object('stored', 0, 'duplicates', 1);
  end if;

  for v_event in select value from jsonb_array_elements(coalesce(v_body->'events', '[]'::jsonb)) loop
    v_index := v_index + 1;
    v_name := v_event->>'name';
    if jsonb_typeof(v_event) <> 'object' or coalesce(v_name, '') !~ '^[A-Za-z][A-Za-z0-9_.:-]{0,79}$'
       or length(coalesce(v_event->>'insert_id', '')) not between 1 and 100
       or coalesce(v_event->>'time', '') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?(Z|[+-]\d{2}:\d{2})$'
       or coalesce(jsonb_typeof(v_event->'properties'), 'object') <> 'object' then
      v_rejected := v_rejected || jsonb_build_object('index', v_index, 'reason', 'invalid_event');
      continue;
    end if;
    v_at := (v_event->>'time')::timestamptz + v_skew;
    if v_at > v_now + interval '5 minutes' or v_at < v_now - v_oldest then
      v_rejected := v_rejected || jsonb_build_object('index', v_index, 'reason', 'time_out_of_range');
      continue;
    end if;
    select status into v_status from public.analytics_event_definitions where project_id = v_project.id and name = v_name;
    if v_status = 'blocked' then
      v_rejected := v_rejected || jsonb_build_object('index', v_index, 'reason', 'event_blocked');
      continue;
    end if;
    -- An event may name its own user (the SDK does when identify happens mid-batch,
    -- servers do when importing many users); otherwise the batch's identity applies.
    v_user_id := case when v_event ? 'user_id' then kma_internal.analytics_text(v_event->'user_id') else v_body_user end;
    v_anon_id := coalesce(kma_internal.analytics_text(v_event->'anonymous_id'), kma_internal.analytics_text(v_body->'anonymous_id'));
    if coalesce(v_user_id, v_anon_id) is null then
      v_rejected := v_rejected || jsonb_build_object('index', v_index, 'reason', 'identity_required');
      continue;
    end if;
    if v_last_identity is distinct from (coalesce(v_user_id, '') || '|' || coalesce(v_anon_id, '')) then
      v_person := kma_internal.analytics_resolve_person(v_project.id, v_key.environment, v_user_id, v_anon_id, v_at,
        coalesce(v_event->'context', v_context), v_geo,
        case when v_user_id is not distinct from v_body_user then v_body->'traits' end);
      v_last_identity := coalesce(v_user_id, '') || '|' || coalesce(v_anon_id, '');
      if exists (select 1 from public.analytics_bot_overrides where project_id = v_project.id and verdict = 'bot' and person_id = v_person) then
        v_rejected := v_rejected || jsonb_build_object('index', v_index, 'reason', 'blocked');
        v_person := null;
        continue;
      end if;
      v_session := null;
      if v_session_key is not null then
        v_session := kma_internal.analytics_touch_session(v_project.id, v_key.environment, v_person, v_session_key,
          v_session_started, v_at, v_context, v_geo, v_ip_hash, v_user_agent);
      end if;
    elsif v_person is null then
      v_rejected := v_rejected || jsonb_build_object('index', v_index, 'reason', 'blocked');
      continue;
    end if;
    if v_session is not null then
      update public.analytics_sessions set ended_at = greatest(ended_at, v_at), started_at = least(started_at, v_at) where id = v_session;
    end if;

    insert into public.analytics_event_definitions(project_id, name, first_seen, last_seen)
    values (v_project.id, v_name, v_at, v_at)
    on conflict (project_id, name) do update set
      last_seen = greatest(public.analytics_event_definitions.last_seen, excluded.last_seen),
      first_seen = least(public.analytics_event_definitions.first_seen, excluded.first_seen);

    v_screen := kma_internal.analytics_text(v_event->'screen', 300);
    insert into public.analytics_events(project_id, person_id, session_id, environment, name, occurred_at, insert_id, screen, properties)
    values (v_project.id, v_person, v_session, v_key.environment, v_name, v_at, v_event->>'insert_id', v_screen,
      coalesce(v_event->'properties', '{}'::jsonb))
    on conflict (project_id, insert_id) do nothing
    returning id into v_event_id;
    if v_event_id is null then
      v_duplicates := v_duplicates + 1;
      continue;
    end if;
    v_event_id := null;
    v_stored := v_stored + 1;
    update public.analytics_people set events_count = events_count + 1, last_seen = greatest(last_seen, v_at) where id = v_person;
    if not v_person = any(v_people) then v_people := v_people || v_person; end if;
    if v_session is not null then
      update public.analytics_sessions s set
        events_count = s.events_count + 1,
        screens_count = s.screens_count + case when v_name in ('page_viewed', 'screen_viewed') then 1 else 0 end,
        errors_count = s.errors_count + case when v_name = 'error_thrown' then 1 else 0 end,
        entry_screen = case when v_name in ('page_viewed', 'screen_viewed') and (s.entry_screen is null or v_at <= s.started_at) then v_screen else s.entry_screen end,
        exit_screen = case when v_name in ('page_viewed', 'screen_viewed') and v_at >= s.ended_at then v_screen else s.exit_screen end
      where s.id = v_session;
      if not v_session = any(v_touched) then v_touched := v_touched || v_session; end if;
    end if;
  end loop;

  -- A heartbeat with no events still keeps the session (and the person) current.
  if v_index = -1 and v_session_key is not null then
    v_anon_id := kma_internal.analytics_text(v_body->'anonymous_id');
    v_user_id := kma_internal.analytics_text(v_body->'user_id');
    if coalesce(v_user_id, v_anon_id) is not null then
      v_at := v_now;
      if coalesce(v_body->>'sent_at', '') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?(Z|[+-]\d{2}:\d{2})$' then
        v_at := least(greatest((v_body->>'sent_at')::timestamptz + v_skew, v_now - interval '1 day'), v_now);
      end if;
      -- Pings alone keep a session open for 30 minutes after its last event (or its start),
      -- the same idle limit the SDKs use. An app that wrongly believes it is on screen, such
      -- as one iOS started in the background, would otherwise look online for days.
      if not exists (
        select 1 from public.analytics_sessions s
        where s.project_id = v_project.id and s.session_key = v_session_key
          and coalesce((select max(e.occurred_at) from public.analytics_events e where e.session_id = s.id), s.started_at)
            < v_at - interval '30 minutes'
      ) then
        v_person := kma_internal.analytics_resolve_person(v_project.id, v_key.environment, v_user_id, v_anon_id, v_at, v_context, v_geo, v_body->'traits');
        if not exists (select 1 from public.analytics_bot_overrides where project_id = v_project.id and verdict = 'bot' and person_id = v_person) then
          v_session := kma_internal.analytics_touch_session(v_project.id, v_key.environment, v_person, v_session_key,
            v_session_started, v_at, v_context, v_geo, v_ip_hash, v_user_agent);
          v_touched := v_touched || v_session;
        end if;
      end if;
    end if;
  end if;

  update public.analytics_sessions s set bot_reasons = kma_internal.analytics_bot_reasons(s) where s.id = any(v_touched);

  return jsonb_build_object('stored', v_stored, 'duplicates', v_duplicates, 'rejected', v_rejected);
end $$;

revoke all on function public.analytics_ingest(jsonb) from public, anon, authenticated;
grant execute on function public.analytics_ingest(jsonb) to service_role;
