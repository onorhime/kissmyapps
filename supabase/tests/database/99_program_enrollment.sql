-- Enrollment status through the real functions: a merchant tells its creators whether
-- people can register for the next start, join a waitlist, or neither, and when the next
-- group starts. Only the workspace's admins and owner can change it; any member can read it;
-- creators see it for the programs they are in and for live programs of the marketplace,
-- never for a draft; a passed start date is never shown as the next one.
begin;
set local time zone 'UTC';
create temporary table enrollment_assertions(label text);
create temporary table qa(key text primary key, value text);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Program enrollment assertion failed: %', label; end if;
  insert into enrollment_assertions values (label);
end $$;
create function pg_temp.q(k text) returns uuid language sql as $$ select value::uuid from qa where key = k $$;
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
create function pg_temp.notice(who text default 'owner') returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_enrollment(%L)', pg_temp.q('workspace')))
$$;
create function pg_temp.set_notice(input jsonb, who text default 'owner') returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_set_enrollment(%L, %L)', pg_temp.q('workspace'), input))
$$;
create function pg_temp.try_notice(input jsonb, who text default 'owner') returns text language sql as $$
  select pg_temp.try(who, format('select public.workspace_program_set_enrollment(%L, %L)', pg_temp.q('workspace'), input))
$$;
create function pg_temp.seen(who text) returns jsonb language sql as $$
  select pg_temp.call(who, 'select public.partner_program_enrollments()')->'programs'
$$;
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
grant all on qa, enrollment_assertions to anon, authenticated, service_role;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data) values
  ('eb980000-0000-4000-8000-000000000001', 'owner@cohort.example.test', now(), '{"company":"Cohort"}'),
  ('eb980000-0000-4000-8000-000000000002', 'analyst@cohort.example.test', now(), '{}'),
  ('eb980000-0000-4000-8000-000000000011', 'operations@kma.example.test', now(), '{}'),
  ('eb980000-0000-4000-8000-000000000021', 'ines@creators.example.test', now(), '{}'),
  ('eb980000-0000-4000-8000-000000000022', 'joel@creators.example.test', now(), '{}');
insert into qa values ('owner', 'eb980000-0000-4000-8000-000000000001'),
  ('analyst', 'eb980000-0000-4000-8000-000000000002'),
  ('kma_operations', 'eb980000-0000-4000-8000-000000000011'),
  ('member', 'eb980000-0000-4000-8000-000000000021'), ('browser', 'eb980000-0000-4000-8000-000000000022');
insert into public.admin_users(user_id, role) values (pg_temp.q('kma_operations'), 'operations');
insert into public.affiliates(id, public_name, slug, status) values
  ('ec980000-0000-4000-8000-000000000001', 'Ines Creator', 'enrol-ines', 'active'),
  ('ec980000-0000-4000-8000-000000000002', 'Joel Creator', 'enrol-joel', 'active');
insert into public.affiliate_users(affiliate_id, user_id, role, active, activation_pending, activated_at) values
  ('ec980000-0000-4000-8000-000000000001', pg_temp.q('member'), 'owner', true, false, now()),
  ('ec980000-0000-4000-8000-000000000002', pg_temp.q('browser'), 'owner', true, false, now());
insert into public.platform_settings(singleton, tracking_base_url, tracking_enabled) values (true, 'https://go.kissmyapps.dev', true)
  on conflict (singleton) do update set tracking_base_url = excluded.tracking_base_url, tracking_enabled = true;
select pg_temp.sign_in('owner');
insert into qa select 'workspace', public.analytics_bootstrap()->'workspaces'->0->>'id';
select set_config('request.jwt.claims', '', true);
insert into public.analytics_workspace_members(workspace_id, user_id, role) values (pg_temp.q('workspace'), pg_temp.q('analyst'), 'analyst');
with business as (
  insert into public.merchant_businesses(business_name, email, created_by, workspace_id)
  values ('Cohort Ltd', 'billing@cohort.example.test', pg_temp.q('owner'), pg_temp.q('workspace')) returning id)
insert into public.merchant_connections(merchant_id, platform_account_id, livemode, account_id, status, business_name,
  country, charges_enabled, details_submitted, confirmed_at, verified_at)
select id, 'acct_KMAPlatform', true, 'acct_CohortEnrol', 'active', 'Cohort Ltd', 'GB', true, true, now(), now() from business;

-- No program yet --------------------------------------------------------------------------------
select pg_temp.check(pg_temp.notice() = '{"program":false,"can_manage":true,"enrollment":null}'::jsonb,
  'before there is a program the Program page reads no program and no notice');
select pg_temp.check(pg_temp.try_notice('{"status":"open"}') = '22023 program_required',
  'there is nothing to tell creators about before there is a program');

-- A draft program ---------------------------------------------------------------------------------
select pg_temp.call('owner', format('select public.workspace_program_save(%L, %L)', pg_temp.q('workspace'),
  '{"name":"Cohort","category":"education","tagline":"Speak with confidence in twelve weeks.",
    "landing_url":"https://cohort-app.io/start","commission_type":"percent","commission_rate_bps":3000,
    "commission_duration":"first_payment"}'::jsonb));
select pg_temp.check(
  (select n->'enrollment'->>'status' = 'waitlist' and n->'enrollment'->>'next_start_on' is null and n->>'program' = 'true'
    from pg_temp.set_notice('{"status":"waitlist"}') n),
  'the owner can set a notice while the program is still a draft');
select pg_temp.check(pg_temp.seen('browser') = '[]'::jsonb and pg_temp.seen('member') = '[]'::jsonb,
  'creators never see the notice of a draft');

-- Published, one creator joins ------------------------------------------------------------------
select pg_temp.call('owner', format('select public.workspace_program_mark_agreement_read(%L, %L)', pg_temp.q('workspace'),
  pg_temp.call('owner', format('select public.workspace_program_agreement(%L)', pg_temp.q('workspace')))->>'sha256'));
select pg_temp.call('owner', format('select public.workspace_program_submit(%L, %s)', pg_temp.q('workspace'), (pg_temp.program()).revision));
select pg_temp.call('kma_operations', format('select public.review_admin_program(%L)',
  jsonb_build_object('program_id', (pg_temp.program()).id, 'decision', 'approve', 'note', null)));
select pg_temp.check((pg_temp.program()).status = 'live', 'the program is live after approval');
select pg_temp.call('member', format('select public.partner_program_join(%L)',
  jsonb_build_object('slug', d->'program'->>'slug', 'terms_version', d->'program'->'terms_version',
    'agreement_sha256', d->'program'->>'agreement_sha256')))
from (select pg_temp.call('member', format('select public.partner_program_detail(%L)', (pg_temp.program()).slug)) d) x;

insert into qa values ('start', (current_date + 38)::text);
select pg_temp.check(
  (select n->'enrollment' @> jsonb_build_object('status', 'open', 'next_start_on', (select value from qa where key = 'start'))
    from pg_temp.set_notice(jsonb_build_object('status', 'open', 'next_start_on', (select value from qa where key = 'start'))) n),
  'the owner opens enrollment for the next start');
select 'capture partner_program_enrollments ' || pg_temp.call('member', 'select public.partner_program_enrollments()')::text;
select 'capture workspace_program_enrollment ' || pg_temp.notice()::text;
select pg_temp.check(
  pg_temp.seen('member') = jsonb_build_array(jsonb_build_object('program_id', (pg_temp.program()).id,
    'slug', (pg_temp.program()).slug, 'status', 'open', 'next_start_on', (select value from qa where key = 'start')))
  and pg_temp.seen('browser') = pg_temp.seen('member'),
  'the member and a creator browsing the marketplace both read open enrollment and the start date');
select pg_temp.check(
  (select n->>'can_manage' = 'false' and n->'enrollment'->>'status' = 'open' from pg_temp.notice('analyst') n)
  and pg_temp.try_notice('{"status":"closed"}', 'analyst') = '42501',
  'an analyst reads the notice but cannot change it');
select pg_temp.check(
  pg_temp.try('member', format('select public.workspace_program_set_enrollment(%L, %L)', pg_temp.q('workspace'), '{"status":"closed"}'::jsonb)) <> 'ok'
  and pg_temp.try('member', format('select public.workspace_program_enrollment(%L)', pg_temp.q('workspace'))) <> 'ok',
  'a creator can neither read nor change the merchant''s notice there');

-- What is refused ---------------------------------------------------------------------------------
select pg_temp.check(
  pg_temp.try_notice('{"status":"full"}') = '22023 invalid_input'
  and pg_temp.try_notice('{}') = '22023 invalid_input'
  and pg_temp.try_notice('{"status":"open","seats":30}') = '22023 invalid_input'
  and pg_temp.try_notice(jsonb_build_object('status', 'open', 'next_start_on', (current_date - 3)::text)) = '22023 invalid_input'
  and pg_temp.try_notice(jsonb_build_object('status', 'open', 'next_start_on', (current_date + 800)::text)) = '22023 invalid_input'
  and pg_temp.try_notice('{"status":"open","next_start_on":"2027-02-30"}') = '22023 invalid_input'
  and pg_temp.try_notice('{"status":"open","next_start_on":"soon"}') = '22023 invalid_input'
  and pg_temp.try_notice(jsonb_build_object('status', null, 'next_start_on', (current_date + 5)::text)) = '22023 invalid_input',
  'an unknown status, a missing one, other fields, a past, far or impossible date, and a date with nothing to show are refused');
select pg_temp.check(pg_temp.notice()->'enrollment'->>'status' = 'open', 'and refusals change nothing');

-- Closed, unlisted, a start that has passed, and taking it away ----------------------------------
select pg_temp.check(
  (select n->'enrollment'->>'status' = 'closed' and n->'enrollment'->'next_start_on' = 'null'::jsonb
    from pg_temp.set_notice('{"status":"closed","next_start_on":null}') n)
  and pg_temp.seen('member')->0->>'status' = 'closed',
  'the owner closes enrollment with no date and creators read it');
update public.affiliate_programs set marketplace_listed = false where id = (pg_temp.program()).id;
select pg_temp.check(pg_temp.seen('browser') = '[]'::jsonb and jsonb_array_length(pg_temp.seen('member')) = 1,
  'a program taken off the marketplace keeps its notice for its creators only');
update public.program_enrollment set next_start_on = current_date - 2, status = 'waitlist'
where program_id = (pg_temp.program()).id;
select pg_temp.check(
  (select s->'next_start_on' = 'null'::jsonb and s->>'status' = 'waitlist' from jsonb_array_elements(pg_temp.seen('member')) s),
  'a start date that has passed is never shown as the next one');
select pg_temp.check(
  (select n->'enrollment' = 'null'::jsonb from pg_temp.set_notice('{"status":null}') n)
  and pg_temp.seen('member') = '[]'::jsonb,
  'taking the notice away shows creators nothing again');

select 'ok ' || count(*) || ' program enrollment assertions' from enrollment_assertions;
rollback;
