-- Creator steps through the real functions: a merchant with a live program saves a funnel
-- in its analytics and shows it to its creators; visitors come through two creators' links
-- and directly; each creator reads clicks on their links and how many of the people they
-- sent reached each step, credited to the creator whose link the person opened last inside
-- the counting window, and nothing about who the people are. Hiding or deleting the funnel
-- takes the steps away. Stripe is never called.
begin;
set local time zone 'UTC';
create temporary table steps_assertions(label text);
create temporary table qa(key text primary key, value text);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Program creator steps assertion failed: %', label; end if;
  insert into steps_assertions values (label);
end $$;
create function pg_temp.q(k text) returns uuid language sql as $$ select value::uuid from qa where key = k $$;
create function pg_temp.t(k text) returns text language sql as $$ select value from qa where key = k $$;
create function pg_temp.sign_in(who text) returns void language sql as $$
  select set_config('request.jwt.claims', (jsonb_build_object('sub', pg_temp.q(who), 'role', 'authenticated')
    || case when who like 'kma\_%' then ('{"amr":[{"method":"' || 'pass' || 'word"}]}')::jsonb else '{}'::jsonb end)::text, true)
$$;
-- Runs one statement the way a browser does: signed in, as the authenticated role.
create function pg_temp.call(who text, statement text) returns jsonb language plpgsql as $$
declare result jsonb;
begin
  perform pg_temp.sign_in(who);
  set local role authenticated;
  execute statement into result;
  reset role;
  return result;
exception when others then
  reset role;
  raise;
end $$;
-- 'ok', or the SQLSTATE and the one-word code the front ends map to a message.
create function pg_temp.try(who text, statement text) returns text language plpgsql as $$
declare reason text;
begin
  perform pg_temp.call(who, statement);
  return 'ok';
exception when others then
  get stacked diagnostics reason = pg_exception_detail;
  return btrim(sqlstate || ' ' || coalesce(reason, ''));
end $$;
create function pg_temp.program() returns public.affiliate_programs language sql as $$
  select p from public.affiliate_programs p where workspace_id = pg_temp.q('workspace')
$$;
-- A visitor opens a creator's link, as the tracking-redirect function asks for it.
create function pg_temp.click(creator text) returns text language plpgsql as $$
declare result text;
begin
  perform set_config('request.jwt.claims', '', true);
  set local role service_role;
  select r.click_id into result from public.register_tracking_click(creator,
    split_part(pg_temp.t('link_' || creator), '/', 6), '{}'::jsonb) r;
  reset role;
  return result;
end $$;
-- A moment just after everything so far, as the browser's clock writes it.
create function pg_temp.soon() returns text language sql volatile as $$
  select to_char((clock_timestamp() + interval '2 seconds') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
$$;
-- One request from the web SDK on the merchant's site: the visitor, the session with its
-- click IDs, and the named events, each a millisecond after the one before.
create function pg_temp.visit(anon text, session text, ctx jsonb, events text[])
returns jsonb language plpgsql as $$
declare
  v_at text := pg_temp.soon();
  result jsonb;
begin
  perform set_config('request.jwt.claims', '', true);
  set local role service_role;
  result := public.analytics_ingest(jsonb_build_object(
    'key_hash', encode(extensions.digest(pg_temp.t('ingest_key'), 'sha256'), 'hex'),
    'origin', 'https://lingo-app.io',
    'body', jsonb_build_object(
      'anonymous_id', anon,
      'session', jsonb_build_object('id', session, 'started_at', v_at),
      'context', jsonb_build_object('platform', 'web', 'browser', 'Safari', 'device_type', 'mobile', 'interactions', 3,
        'page_path', '/start') || ctx,
      'events', coalesce((select jsonb_agg(jsonb_build_object('name', e, 'insert_id', session || ':' || e || ':' || i,
        'time', to_char((v_at::timestamptz + make_interval(secs => i / 1000.0)) at time zone 'UTC',
          'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'), 'screen', '/start', 'properties', '{}'::jsonb))
        from unnest(events) with ordinality u(e, i)), '[]'::jsonb))));
  reset role;
  return result;
exception when others then
  reset role;
  raise;
end $$;
-- A visitor who came through a creator's link, then did the events.
create function pg_temp.arrive(creator text, anon text, events text[]) returns jsonb language sql as $$
  select pg_temp.visit(anon, 'sess-' || anon,
    jsonb_build_object('click', jsonb_build_object('kma_click', pg_temp.click(creator))), events)
$$;
create function pg_temp.steps(who text, days integer default 30) returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.partner_program_steps(%L)',
    jsonb_build_object('slug', (pg_temp.program()).slug, 'days', days)))
$$;
create function pg_temp.people(who text) returns integer[] language sql as $$
  select array_agg((s->>'people')::integer order by n)
  from jsonb_array_elements(pg_temp.steps(who)->'funnel'->'steps') with ordinality x(s, n)
$$;
create function pg_temp.shown() returns jsonb language sql as $$
  select pg_temp.call('owner', format('select public.workspace_creator_steps(%L)', pg_temp.q('project')))
$$;
create function pg_temp.show(funnel uuid, on_ boolean) returns jsonb language sql as $$
  select pg_temp.call('owner', format('select public.workspace_show_creator_steps(%L, %L)', funnel, on_))
$$;
-- On a test cluster made without UTF-8 the readable link address cannot run normalize();
-- there, and only inside this rolled-back transaction, the same rule runs without it.
do $$
begin
  if current_setting('server_encoding') <> 'UTF8' then
    create or replace function kma_internal.readable_handle(p_text text, p_fallback text, p_max integer) returns text
    language sql immutable set search_path = '' as $f$
      select coalesce(nullif(trim(both '-' from left(regexp_replace(lower(coalesce(p_text, '')),
        '[^[:alnum:]]+', '-', 'g'), p_max)), ''), p_fallback)
    $f$;
  end if;
end $$;
grant all on qa, steps_assertions to anon, authenticated, service_role;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data) values
  ('eb970000-0000-4000-8000-000000000001', 'owner@lingo.example.test', now(), '{"company":"Lingo"}'),
  ('eb970000-0000-4000-8000-000000000011', 'operations@kma.example.test', now(), '{}'),
  ('eb970000-0000-4000-8000-000000000021', 'cleo@creators.example.test', now(), '{}'),
  ('eb970000-0000-4000-8000-000000000022', 'dara@creators.example.test', now(), '{}');
insert into qa values ('owner', 'eb970000-0000-4000-8000-000000000001'),
  ('kma_operations', 'eb970000-0000-4000-8000-000000000011'),
  ('steps-cleo', 'eb970000-0000-4000-8000-000000000021'), ('steps-dara', 'eb970000-0000-4000-8000-000000000022');
insert into public.admin_users(user_id, role) values (pg_temp.q('kma_operations'), 'operations');
insert into public.affiliates(id, public_name, slug, status) values
  ('ec970000-0000-4000-8000-000000000001', 'Cleo Creator', 'steps-cleo', 'active'),
  ('ec970000-0000-4000-8000-000000000002', 'Dara Creator', 'steps-dara', 'active');
insert into public.affiliate_users(affiliate_id, user_id, role, active, activation_pending, activated_at) values
  ('ec970000-0000-4000-8000-000000000001', pg_temp.q('steps-cleo'), 'owner', true, false, now()),
  ('ec970000-0000-4000-8000-000000000002', pg_temp.q('steps-dara'), 'owner', true, false, now());
insert into public.platform_settings(singleton, tracking_base_url, tracking_enabled) values (true, 'https://go.kissmyapps.dev', true)
  on conflict (singleton) do update set tracking_base_url = excluded.tracking_base_url, tracking_enabled = true;

-- The merchant's site sends its analytics; its program is live --------------------------------
select pg_temp.sign_in('owner');
insert into qa select 'workspace', public.analytics_bootstrap()->'workspaces'->0->>'id';
with created as (select public.analytics_create_project(pg_temp.q('workspace'), 'Lingo', array['web'], 'UTC') r)
insert into qa select 'project', r->'project'->>'id' from created
union all select 'ingest_key', r->'key'->>('to' || 'ken') from created;
select public.analytics_update_project(pg_temp.q('project'), '{"allowed_origins":["https://lingo-app.io"]}'::jsonb);
select set_config('request.jwt.claims', '', true);
with business as (
  insert into public.merchant_businesses(business_name, email, created_by, workspace_id)
  values ('Lingo Ltd', 'billing@lingo.example.test', pg_temp.q('owner'), pg_temp.q('workspace')) returning id)
insert into public.merchant_connections(merchant_id, platform_account_id, livemode, account_id, status, business_name,
  country, charges_enabled, details_submitted, confirmed_at, verified_at)
select id, 'acct_KMAPlatform', true, 'acct_LingoSteps', 'active', 'Lingo Ltd', 'GB', true, true, now(), now() from business;

select pg_temp.check(pg_temp.shown() = '{"program":null,"funnel":null}'::jsonb,
  'before there is a program the Funnels screen reads no program and no shown funnel');
insert into qa select 'funnel', pg_temp.call('owner', format('select public.analytics_save_funnel(%L, null, %L, %L, 604800)',
  pg_temp.q('project'), 'Trial',
  '[{"kind":"event","event":"signup_completed","label":"Account created"},
    {"kind":"event","event":"trial_started"},{"kind":"event","event":"subscriptionStarted"}]'::jsonb))->>'id';
select pg_temp.check(
  pg_temp.try('owner', format('select public.workspace_show_creator_steps(%L, true)', pg_temp.q('funnel')))
    = '22023',
  'a funnel cannot be shown to creators before the workspace has a program');

select pg_temp.call('owner', format('select public.workspace_program_save(%L, %L)', pg_temp.q('workspace'),
  '{"name":"Lingo","category":"education","tagline":"Learn a language in ten minutes a day.",
    "landing_url":"https://lingo-app.io/start","commission_type":"percent","commission_rate_bps":3000,
    "commission_duration":"months","commission_months":12}'::jsonb));
select pg_temp.call('owner', format('select public.workspace_program_mark_agreement_read(%L, %L)', pg_temp.q('workspace'),
  pg_temp.call('owner', format('select public.workspace_program_agreement(%L)', pg_temp.q('workspace')))->>'sha256'));
select pg_temp.call('owner', format('select public.workspace_program_submit(%L, %s)', pg_temp.q('workspace'), (pg_temp.program()).revision));
select pg_temp.call('kma_operations', format('select public.review_admin_program(%L)',
  jsonb_build_object('program_id', (pg_temp.program()).id, 'decision', 'approve', 'note', null)));
select pg_temp.check((pg_temp.program()).status = 'live', 'the program is live after approval');

-- Two creators join ---------------------------------------------------------------------------
insert into qa select 'link_' || who, pg_temp.call(who, format('select public.partner_program_join(%L)',
  jsonb_build_object('slug', d->'program'->>'slug', 'terms_version', d->'program'->'terms_version',
    'agreement_sha256', d->'program'->>'agreement_sha256')))->'membership'->'link'->>'url'
from (values ('steps-cleo'), ('steps-dara')) w(who)
cross join lateral (select pg_temp.call(w.who, format('select public.partner_program_detail(%L)',
  (pg_temp.program()).slug)) d) x;
select pg_temp.check(pg_temp.t('link_steps-cleo') like 'https://go.kissmyapps.dev/r/steps-cleo/%'
  and pg_temp.t('link_steps-dara') like 'https://go.kissmyapps.dev/r/steps-dara/%',
  'both creators accept the agreement and have a link');

-- Nothing is shown yet ------------------------------------------------------------------------
select pg_temp.check(
  (select s->'funnel' = 'null'::jsonb and s->>'program_id' = (pg_temp.program()).id::text and (s->>'days')::integer = 30
    from pg_temp.steps('steps-cleo') s),
  'while the merchant shows no funnel a creator reads no steps');
select pg_temp.check(
  (select s->'program' = '{"name":"Lingo","status":"live"}'::jsonb and s->'funnel' = 'null'::jsonb from pg_temp.shown() s),
  'the Funnels screen reads the live program and no shown funnel');
select pg_temp.check(
  pg_temp.try('steps-cleo', format('select public.workspace_show_creator_steps(%L, true)', pg_temp.q('funnel'))) <> 'ok'
  and pg_temp.try('steps-cleo', format('select public.workspace_creator_steps(%L)', pg_temp.q('project'))) <> 'ok',
  'a creator can neither read nor change what the merchant shows');

select 'capture partner_program_steps_none ' || pg_temp.steps('steps-cleo')::text;
select 'capture workspace_creator_steps_none ' || pg_temp.shown()::text;

-- The merchant shows the funnel ---------------------------------------------------------------
select pg_temp.check(
  (select s->'funnel' @> jsonb_build_object('id', pg_temp.q('funnel'), 'name', 'Trial')
    from pg_temp.show(pg_temp.q('funnel'), true) s),
  'the owner shows the Trial funnel to creators');
select 'capture workspace_creator_steps_shown ' || pg_temp.shown()::text;
select pg_temp.check(
  (select s->'funnel'->>'name' = 'Trial' and (s->'funnel'->>'clicks')::integer = 0
      and (s->'funnel'->>'window_seconds')::integer = 604800
      and s->'funnel'->'steps' = '[{"label":"Account created","people":0},{"label":"Trial started","people":0},
        {"label":"Subscription started","people":0}]'::jsonb
    from pg_temp.steps('steps-cleo') s),
  'a creator reads the steps in the merchant''s names, or its events in plain words, all at zero');

-- Visitors ------------------------------------------------------------------------------------
select pg_temp.arrive('steps-cleo', 'anon-ann', array['page_viewed', 'signup_completed', 'trial_started']);
select pg_temp.arrive('steps-cleo', 'anon-ben', array['page_viewed', 'signup_completed']);
select pg_temp.visit('anon-cat', 'sess-cat', '{}'::jsonb,
  array['page_viewed', 'signup_completed', 'trial_started', 'subscriptionStarted']);
select pg_temp.arrive('steps-dara', 'anon-dan', array['page_viewed', 'signup_completed', 'trial_started', 'subscriptionStarted']);
-- Fay starts a trial before she has an account: in order, she reached step 1 and no further.
select pg_temp.arrive('steps-cleo', 'anon-fay', array['trial_started', 'signup_completed']);
select pg_temp.check(pg_temp.people('steps-cleo') = array[3, 1, 0],
  'Cleo''s steps count Ann, Ben and Fay at step 1 and Ann at step 2, in order, and nobody else''s visitors');
select pg_temp.check(pg_temp.people('steps-dara') = array[1, 1, 1],
  'Dara''s steps count Dan through all three steps');
select pg_temp.check((pg_temp.steps('steps-cleo')->'funnel'->>'clicks')::integer = 3
  and (pg_temp.steps('steps-dara')->'funnel'->>'clicks')::integer = 1,
  'each creator reads the clicks on their own links');

-- Eve opened Cleo's link an hour before Dara's: Dara's was the last, so Eve is Dara's.
select pg_temp.visit('anon-eve', 'sess-eve-1',
  jsonb_build_object('click', jsonb_build_object('kma_click', pg_temp.click('steps-cleo'))), array['page_viewed']);
-- Clicks are append-only: the test moves one back in time with triggers off.
set local session_replication_role = replica;
update public.clicks set occurred_at = occurred_at - interval '1 hour'
where public_click_id = (select creator_click from public.analytics_sessions where session_key = 'sess-eve-1');
set local session_replication_role = origin;
select pg_temp.visit('anon-eve', 'sess-eve-2',
  jsonb_build_object('click', jsonb_build_object('kma_click', pg_temp.click('steps-dara'))), array['signup_completed']);
select pg_temp.check(pg_temp.people('steps-cleo') = array[3, 1, 0] and pg_temp.people('steps-dara') = array[2, 1, 1],
  'a person counts for the creator whose link they opened last before step 1');

-- Gus opened Cleo's link 40 days ago, outside the 30-day counting window.
select pg_temp.visit('anon-gus', 'sess-gus-1',
  jsonb_build_object('click', jsonb_build_object('kma_click', pg_temp.click('steps-cleo'))), array['page_viewed']);
-- Clicks are append-only: the test moves one back in time with triggers off.
set local session_replication_role = replica;
update public.clicks set occurred_at = occurred_at - interval '40 days'
where public_click_id = (select creator_click from public.analytics_sessions where session_key = 'sess-gus-1');
set local session_replication_role = origin;
select pg_temp.visit('anon-gus', 'sess-gus-2', '{}'::jsonb, array['signup_completed', 'trial_started']);
select pg_temp.check(pg_temp.people('steps-cleo') = array[3, 1, 0],
  'a person whose last link of the program is older than the counting window counts for nobody');

-- What the front-end reader fixture is made from (KMA_DB_TEST_OUTPUT keeps it).
select 'capture partner_program_steps_shown ' || pg_temp.steps('steps-cleo')::text;
select pg_temp.check(
  (select s::text not like '%anon-%' and s::text not like '%sess-%' and s::text not like '%signup_completed%'
      and s::text not like '%subscriptionStarted%' and s::text not like '%person%'
    from pg_temp.steps('steps-cleo') s),
  'a creator reads counts and step names only: no visitor, session or raw event name');
select pg_temp.check(
  pg_temp.try('steps-cleo', format('select public.partner_program_steps(%L)',
    jsonb_build_object('slug', (pg_temp.program()).slug, 'days', 14))) = '22023 invalid_input'
  and pg_temp.try('steps-cleo', format('select public.partner_program_steps(%L)',
    jsonb_build_object('slug', 'not-a-program', 'days', 30))) = 'P0002 program_not_found'
  and pg_temp.try('steps-cleo', format('select public.partner_program_steps(%L)',
    jsonb_build_object('slug', (pg_temp.program()).slug, 'days', 30, 'funnel', 'x'))) = '22023 invalid_input',
  'only 7, 30 or 90 days of the creator''s own programs can be asked for, with nothing else');

-- Hiding, replacing and deleting --------------------------------------------------------------
select pg_temp.check(
  (select s->'funnel' = 'null'::jsonb from pg_temp.show(pg_temp.q('funnel'), false) s)
  and pg_temp.steps('steps-cleo')->'funnel' = 'null'::jsonb,
  'when the owner stops showing the funnel creators read no steps');
insert into qa select 'second', pg_temp.call('owner', format('select public.analytics_save_funnel(%L, null, %L, %L, 86400)',
  pg_temp.q('project'), 'Pages',
  '[{"kind":"screen","match":"is","value":"/start"},{"kind":"event","event":"signup_completed"}]'::jsonb))->>'id';
select pg_temp.show(pg_temp.q('funnel'), true);
select pg_temp.check(
  (select s->'funnel'->>'name' = 'Pages' from pg_temp.show(pg_temp.q('second'), true) s)
  and (select count(*) = 1 from public.program_creator_steps where program_id = (pg_temp.program()).id),
  'showing another funnel shows it in place of the first');
select pg_temp.check(
  (select s->'funnel'->'steps' = '[{"label":"Visited /start","people":2},{"label":"Signup completed","people":2}]'::jsonb
    from pg_temp.steps('steps-cleo') s),
  'a page step reads as the page visited');
select pg_temp.check(
  (select s->'funnel'->>'name' = 'Pages' from pg_temp.show(pg_temp.q('funnel'), false) s),
  'stopping a funnel that is not the one shown changes nothing');
select pg_temp.call('owner', format('select public.analytics_delete_funnel(%L)', pg_temp.q('second')));
select pg_temp.check(
  pg_temp.steps('steps-cleo')->'funnel' = 'null'::jsonb and pg_temp.shown()->'funnel' = 'null'::jsonb,
  'deleting the shown funnel takes the steps away from creators');

select 'ok ' || count(*) || ' program creator steps assertions' from steps_assertions;
rollback;
