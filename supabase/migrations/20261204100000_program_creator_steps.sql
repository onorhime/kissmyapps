-- Creator steps: a merchant shows one of its saved analytics funnels to the creators of its
-- program, and each creator sees how many of the people their own links sent went through
-- each step, such as "Account created", then "Trial started", then "Subscribed".
--
-- It is a report, not a term: nothing here changes what anyone earns, and nothing is
-- reviewed. The merchant turns it on or off on the funnel in the merchant console; the funnel
-- stays theirs, and deleting it takes it away from creators too.
--
-- A person counts for a creator when the last creator link of the program's product that
-- the person opened before step 1 is that creator's, inside the program's counting window:
-- the rule the reward engine uses for events. Steps are counted in order, within the
-- funnel's own window from step 1, the way the merchant's funnel report counts them. A
-- creator reads counts only: no person, session, event, property value or address beyond
-- the step names.
begin;

create table public.program_creator_steps (
  program_id uuid primary key references public.affiliate_programs(id) on delete cascade,
  funnel_id uuid not null references public.analytics_funnels(id) on delete cascade,
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now()
);
create index program_creator_steps_funnel on public.program_creator_steps(funnel_id);
alter table public.program_creator_steps enable row level security;
revoke all on public.program_creator_steps from public, anon, authenticated;
grant all on public.program_creator_steps to service_role;

-- Finding the visits a creator's clicks opened, from the click.
create index analytics_sessions_creator_click_code
  on public.analytics_sessions(creator_click) where creator_click is not null;

-- What a creator reads for a step: the name the merchant gave it, or else its event in
-- plain words (trial_started and trialStarted read "Trial started"), or the page.
create function kma_internal.program_step_label(p_step jsonb) returns text
language sql immutable set search_path = '' as $$
  select coalesce(nullif(btrim(p_step->>'label'), ''),
    case when p_step->>'kind' = 'event' then (
      select upper(left(h, 1)) || substr(h, 2)
      from (select btrim(lower(regexp_replace(regexp_replace(p_step->>'event',
        '([a-z0-9])([A-Z])', '\1 \2', 'g'), '[_.:-]+', ' ', 'g'))) as h) n)
    else 'Visited ' || (p_step->>'value') end)
$$;

-- kma_internal.analytics_funnel_walk for only the people given: for each of them whose first
-- step 1 falls in [p_from, p_to), how far they went, in order, within the window from it.
create function kma_internal.analytics_funnel_walk_of(
  p_project uuid, p_steps jsonb, p_window interval, p_from timestamptz, p_to timestamptz, p_people uuid[]
) returns table (person_id uuid, reached integer, times timestamptz[], sessions uuid[])
language sql stable set search_path = '' as $$
  with recursive entry as (
    select distinct on (e.person_id) e.person_id, e.occurred_at, e.id, e.session_id
    from public.analytics_events e
    left join public.analytics_sessions s on s.id = e.session_id
    where e.project_id = p_project and e.environment = 'production'
      and e.person_id = any(p_people)
      and e.name = any(kma_internal.analytics_step_names(p_steps->0))
      and e.occurred_at >= p_from and e.occurred_at < p_to
      and kma_internal.analytics_step_matches(p_steps->0, e.name, e.screen, e.properties)
      and (s.id is null or not kma_internal.analytics_session_excluded(s))
      and not exists (
        select 1 from public.analytics_bot_overrides o
        where o.project_id = p_project and o.verdict = 'bot' and o.person_id = e.person_id
      )
    order by e.person_id, e.occurred_at, e.id
  ), walk as (
    select f.person_id, 1 as step, f.occurred_at as at, f.id as event_id, f.occurred_at as started_at,
      array[f.occurred_at] as times, array[f.session_id] as sessions
    from entry f
    union all
    select w.person_id, w.step + 1, n.occurred_at, n.id, w.started_at, w.times || n.occurred_at, w.sessions || n.session_id
    from walk w
    cross join lateral (
      select e.occurred_at, e.id, e.session_id
      from public.analytics_events e
      left join public.analytics_sessions s on s.id = e.session_id
      where e.person_id = w.person_id and e.project_id = p_project and e.environment = 'production'
        and e.name = any(kma_internal.analytics_step_names(p_steps->w.step))
        and (e.occurred_at, e.id) > (w.at, w.event_id) and e.occurred_at <= w.started_at + p_window
        and kma_internal.analytics_step_matches(p_steps->w.step, e.name, e.screen, e.properties)
        and (s.id is null or not kma_internal.analytics_session_excluded(s))
      order by e.occurred_at, e.id
      limit 1
    ) n
    where w.step < jsonb_array_length(p_steps)
  )
  select distinct on (walk.person_id) walk.person_id, walk.step, walk.times, walk.sessions
  from walk order by walk.person_id, walk.step desc
$$;

-- The merchant ----------------------------------------------------------------------------------

-- What the Funnels screen shows beside a saved funnel of this project: whether the workspace
-- has a program, and which of its funnels, if any, creators see.
create function public.workspace_creator_steps(p_project uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  pr public.analytics_projects := kma_internal.analytics_require_project(p_project);
  p public.affiliate_programs := kma_internal.program_of(pr.workspace_id);
  f public.analytics_funnels;
begin
  if p.id is null then
    return jsonb_build_object('program', null, 'funnel', null);
  end if;
  select g.* into f from public.program_creator_steps s
  join public.analytics_funnels g on g.id = s.funnel_id
  where s.program_id = p.id;
  return jsonb_build_object(
    'program', jsonb_build_object('name', p.name, 'status', p.status),
    'funnel', case when f.id is null then null
      else jsonb_build_object('id', f.id, 'name', f.name, 'project_id', f.project_id) end);
end $$;

-- Shows a saved funnel to the creators of the workspace's program, in place of any other, or
-- stops showing it. For the workspace's admins and owner.
create function public.workspace_show_creator_steps(p_funnel uuid, p_show boolean) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  f public.analytics_funnels;
  pr public.analytics_projects;
  p public.affiliate_programs;
begin
  if p_show is null then
    raise exception 'Choose whether creators see these steps' using errcode = '22023';
  end if;
  select * into f from public.analytics_funnels where id = p_funnel;
  if f.id is null then
    raise exception 'Funnel not found' using errcode = 'P0002';
  end if;
  pr := kma_internal.analytics_require_project(f.project_id, 'admin');
  p := kma_internal.program_of(pr.workspace_id);
  if p.id is null then
    raise exception 'Create a creator program first, then show its creators these steps' using errcode = '22023';
  end if;
  if p_show then
    insert into public.program_creator_steps(program_id, funnel_id, updated_by)
    values (p.id, f.id, auth.uid())
    on conflict (program_id) do update
      set funnel_id = excluded.funnel_id, updated_by = excluded.updated_by, updated_at = now();
  else
    delete from public.program_creator_steps where program_id = p.id and funnel_id = f.id;
  end if;
  return public.workspace_creator_steps(f.project_id);
end $$;

-- The creator ----------------------------------------------------------------------------------

-- The steps of one program the creator is or was in, over the last 7, 30 or 90 days of their
-- calendar (the days of the Performance page): clicks on their links, then how many of the
-- people they sent reached each step. `funnel` is null while the merchant shows no steps.
create function public.partner_program_steps(p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_affiliate uuid := kma_internal.program_creator(false);
  v_days integer;
  v_zone text;
  v_today date;
  v_start date;
  v_from timestamptz;
  v_to timestamptz;
  p public.affiliate_programs;
  f public.analytics_funnels;
  v_terms jsonb;
  v_credit interval;
  v_count integer;
  v_people uuid[];
  v_reached integer[];
begin
  perform kma_internal.program_member_input(p_input, array['slug', 'days']);
  if jsonb_typeof(p_input->'days') is distinct from 'number' or p_input->>'days' not in ('7', '30', '90') then
    perform kma_internal.program_fail('invalid_input', 'days must be 7, 30 or 90');
  end if;
  if jsonb_typeof(p_input->'slug') is distinct from 'string' then
    perform kma_internal.program_fail('invalid_input', 'slug must be text');
  end if;
  v_days := (p_input->>'days')::integer;
  v_zone := kma_internal.program_link_timezone(v_affiliate);
  v_today := (now() at time zone v_zone)::date;
  v_start := v_today - (v_days - 1);
  v_from := v_start::timestamp at time zone v_zone;
  v_to := (v_today + 1)::timestamp at time zone v_zone;

  -- The programs of the Performance page: ones the creator is or was in, or has earned in.
  select q.* into p from public.affiliate_programs q
  where q.slug = p_input->>'slug' and (
    exists (select 1 from public.affiliate_program_members m
      where m.program_id = q.id and m.affiliate_id = v_affiliate and m.activated_at is not null)
    or exists (select 1 from public.program_commissions x
      where x.program_id = q.id and x.affiliate_id = v_affiliate and x.status in ('held', 'approved', 'reversed'))
    or exists (select 1 from public.program_creator_entries e
      where e.program_id = q.id and e.affiliate_id = v_affiliate));
  if p.id is null then
    perform kma_internal.program_fail('program_not_found', 'Program not found', 'P0002');
  end if;

  select g.* into f from public.program_creator_steps s
  join public.analytics_funnels g on g.id = s.funnel_id
  join public.analytics_projects pr on pr.id = g.project_id and pr.workspace_id = p.workspace_id
  where s.program_id = p.id;
  if f.id is null or p.product_id is null then
    return jsonb_build_object('program_id', p.id, 'days', v_days, 'starts_on', v_start, 'ends_on', v_today,
      'funnel', null);
  end if;

  -- The counting window of the terms in force, as the reward engine reads it.
  select t.terms into v_terms from public.affiliate_program_terms t
  where t.program_id = p.id and t.version = p.live_terms_version;
  v_credit := make_interval(days => case when (v_terms->>'attribution_window_days') ~ '^[0-9]{1,3}$'
    then (v_terms->>'attribution_window_days')::integer else p.attribution_window_days end);
  v_count := jsonb_array_length(f.steps);

  -- Everyone in the funnel's project whose visit one of this creator's live clicks of the
  -- program opened, early enough to still count for the days asked about.
  select coalesce(array_agg(distinct s.person_id), '{}') into v_people
  from public.clicks c
  join public.affiliate_links l on l.id = c.affiliate_link_id and coalesce(l.tracking_environment, 'live') = 'live'
  join public.analytics_sessions s on s.creator_click = c.public_click_id and s.project_id = f.project_id
  where c.affiliate_id = v_affiliate and c.product_id = p.product_id and not c.is_bot
    and c.occurred_at >= v_from - v_credit and c.occurred_at < v_to and s.person_id is not null;

  -- Of those, the ones whose step 1 the creator gets: theirs is the last program link they
  -- opened before it, inside the window. Then how many reached each step.
  with credited as materialized (
    select w.reached from kma_internal.analytics_funnel_walk_of(f.project_id, f.steps,
      make_interval(secs => f.window_seconds), v_from, v_to, v_people) w
    cross join lateral (
      select c.affiliate_id, c.occurred_at
      from public.analytics_sessions s
      cross join lateral kma_internal.program_sale_click(p.product_id, s.creator_click) k
      join public.clicks c on c.id = k.click_record_id
      where s.person_id = w.person_id and s.creator_click is not null and c.occurred_at <= w.times[1]
      order by c.occurred_at desc, c.id desc limit 1) last
    where last.affiliate_id = v_affiliate and last.occurred_at >= w.times[1] - v_credit
  )
  select array_agg((select count(*) from credited c where c.reached >= k)::integer order by k) into v_reached
  from generate_series(1, v_count) k;

  return jsonb_build_object('program_id', p.id, 'days', v_days, 'starts_on', v_start, 'ends_on', v_today,
    'funnel', jsonb_build_object(
      'name', f.name,
      'window_seconds', f.window_seconds,
      'clicks', (kma_internal.program_link_totals(p.id, v_affiliate, v_from, v_to)->>'clicks')::bigint,
      'steps', (select jsonb_agg(jsonb_build_object('label', kma_internal.program_step_label(f.steps->(k - 1)),
          'people', v_reached[k]) order by k)
        from generate_series(1, v_count) k)));
end $$;

revoke all on function kma_internal.program_step_label(jsonb),
  kma_internal.analytics_funnel_walk_of(uuid, jsonb, interval, timestamptz, timestamptz, uuid[]),
  public.workspace_creator_steps(uuid), public.workspace_show_creator_steps(uuid, boolean),
  public.partner_program_steps(jsonb)
  from public, anon, authenticated, service_role;
grant execute on function public.workspace_creator_steps(uuid), public.workspace_show_creator_steps(uuid, boolean),
  public.partner_program_steps(jsonb)
  to authenticated;

commit;
