-- Provider-free test of manual creator payouts: a program whose creators the merchant pays
-- directly (payout_method merchant_direct). Its switch and fee, what the program form allows
-- (events and app installs, no sales, no deposit, no Stripe connection, a card for the monthly fee),
-- the agreement it gives, rewards earned without a balance, what is owed and when it is due, the
-- pause when a payment is late and the way back, payments recorded by the merchant and confirmed
-- or reported by the creator, KissMyApps' review of a report, the creator's payment details, and
-- the monthly fee statement charged to the card. Every reader that pays creators from KissMyApps'
-- books is checked to leave these rewards out.
--
-- Programs and members are made with the merchant and creator functions. Visits are click rows
-- and sessions written directly; events are rows of analytics_events, which is what the intake
-- writes. A time that has to be in the past (an approval two months ago, a statement written
-- eight days ago) is moved there directly, as a fixture. Stripe is never called: what the balance
-- worker would pass back is written here.
begin;
set local time zone 'UTC';
create temporary table direct_assertions(label text);
create temporary table qa(key text primary key, value text);
create temporary table answers(name text primary key, answer jsonb);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Program direct payout assertion failed: %', label; end if;
  insert into direct_assertions values (label);
end $$;
create function pg_temp.q(k text) returns uuid language sql as $$ select value::uuid from qa where key = k $$;
-- Signs in. KissMyApps staff (kma_...) get a session they opened by signing in themselves.
create function pg_temp.sign_in(who text) returns void language sql as $$
  select set_config('request.jwt.claims', (jsonb_build_object('sub', pg_temp.q(who), 'role', 'authenticated')
    || case when who like 'kma\_%' then jsonb_build_object('amr', jsonb_build_array(jsonb_build_object('method', 'pass' || 'word')))
      else '{}'::jsonb end)::text, true)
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
create function pg_temp.try_signed_out(api_role text, statement text) returns text language plpgsql as $$
declare reason text;
begin
  perform set_config('request.jwt.claims', '', true);
  execute format('set local role %I', api_role);
  execute statement;
  reset role;
  return 'ok';
exception when others then
  reset role;
  get stacked diagnostics reason = pg_exception_detail;
  return btrim(sqlstate || ' ' || coalesce(reason, ''));
end $$;
-- Runs one statement the way pg_cron or an edge function does: as the service role.
create function pg_temp.service(statement text) returns jsonb language plpgsql as $$
declare result jsonb;
begin
  perform set_config('request.jwt.claims', '', true);
  set local role service_role;
  execute statement into result;
  reset role;
  return result;
exception when others then
  reset role;
  raise;
end $$;
create function pg_temp.svc(fn text, input jsonb) returns jsonb language sql as $$
  select pg_temp.service(format('select public.%I(%L)', fn, input))
$$;
create function pg_temp.svc_try(fn text, input jsonb) returns text language plpgsql as $$
declare reason text;
begin
  perform pg_temp.svc(fn, input);
  return 'ok';
exception when others then
  get stacked diagnostics reason = pg_exception_detail;
  return btrim(sqlstate || ' ' || coalesce(reason, ''));
end $$;
-- Prints one function result as the front ends receive it (kept by KMA_DB_TEST_OUTPUT).
create function pg_temp.capture(name text, result jsonb) returns text language sql as $$
  select 'capture ' || name || ' ' || result::text
$$;
create function pg_temp.keep(k text, result jsonb) returns jsonb language sql as $$
  insert into answers values (k, result) on conflict (name) do update set answer = excluded.answer returning answer
$$;
create function pg_temp.kept(k text) returns jsonb language sql as $$ select answer from answers where name = k $$;
create function pg_temp.keys(j jsonb) returns text language sql as $$
  select string_agg(k, ' ' order by k) from jsonb_object_keys(j) k
$$;
create function pg_temp.n(rows_of text) returns bigint language plpgsql as $$
declare result bigint;
begin
  execute 'select count(*) from ' || rows_of into result;
  return result;
end $$;
create function pg_temp.fails(statement text) returns text language plpgsql as $$
declare reason text;
begin
  execute statement;
  return 'ok';
exception when others then
  get stacked diagnostics reason = pg_exception_detail;
  return btrim(sqlstate || ' ' || coalesce(reason, ''));
end $$;
-- The start of a month in UTC, counted from this one (0), as timestamptz.
create function pg_temp.month(k integer) returns timestamptz language sql as $$
  select date_trunc('month', now() at time zone 'UTC') at time zone 'UTC' + make_interval(months => k)
$$;
create function pg_temp.audits(action_name text) returns bigint language sql as $$
  select count(*) from public.audit_logs where action = action_name
$$;

-- Programs -------------------------------------------------------------------------------------
create function pg_temp.program(workspace text) returns public.affiliate_programs language sql as $$
  select p from public.affiliate_programs p where workspace_id = pg_temp.q(workspace)
$$;
-- Save with the revision the caller last saw (none for the first save).
create function pg_temp.save_sql(workspace text, input jsonb) returns text language sql as $$
  select format('select public.workspace_program_save(%L, %L)', pg_temp.q(workspace), input
    || case when (pg_temp.program(workspace)).id is null then '{}'::jsonb
      else jsonb_build_object('revision', (pg_temp.program(workspace)).revision) end)
$$;
create function pg_temp.save(who text, workspace text, input jsonb) returns jsonb language sql as $$
  select pg_temp.call(who, pg_temp.save_sql(workspace, input))
$$;
create function pg_temp.save_fails(who text, workspace text, input jsonb) returns text language sql as $$
  select pg_temp.try(who, pg_temp.save_sql(workspace, input))
$$;
create function pg_temp.state(who text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_get(%L)', pg_temp.q(workspace)))
$$;
create function pg_temp.submit_sql(workspace text) returns text language sql as $$
  select format('select public.workspace_program_submit(%L, %s)', pg_temp.q(workspace), (pg_temp.program(workspace)).revision)
$$;
create function pg_temp.read_agreement(who text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_mark_agreement_read(%L, %L)', pg_temp.q(workspace),
    pg_temp.call(who, format('select public.workspace_program_agreement(%L)', pg_temp.q(workspace)))->>'sha256'))
$$;
create function pg_temp.approve(workspace text) returns jsonb language sql as $$
  select pg_temp.call('kma_owner', format('select public.review_admin_program(%L)',
    jsonb_build_object('program_id', (pg_temp.program(workspace)).id, 'decision', 'approve')))
$$;
create function pg_temp.set_status_sql(workspace text, new_status text) returns text language sql as $$
  select format('select public.workspace_program_set_status(%L, %L, %s)', pg_temp.q(workspace), new_status,
    (pg_temp.program(workspace)).revision)
$$;
create function pg_temp.connect(workspace text, account text, business text) returns void language plpgsql as $$
declare v_business uuid;
begin
  insert into public.merchant_businesses(business_name, email, created_by, workspace_id)
  select business, 'billing@' || workspace || '.example.test', w.created_by, w.id
  from public.analytics_workspaces w where w.id = pg_temp.q(workspace) returning id into v_business;
  insert into public.merchant_connections(merchant_id, platform_account_id, livemode, account_id, status, business_name,
    country, charges_enabled, details_submitted, confirmed_at, verified_at)
  values (v_business, 'acct_KMAPlatform', true, account, 'active', business, 'GB', true, true, now(), now());
end $$;
create function pg_temp.card(program_slug text) returns jsonb language sql as $$
  select c from jsonb_array_elements(pg_temp.service('select public.marketplace_programs()')->'programs') c
  where c->>'slug' = program_slug
$$;
create function pg_temp.section(document jsonb, heading text) returns text language sql as $$
  select string_agg(p, ' ' order by n) from jsonb_array_elements(document->'sections') s,
    jsonb_array_elements_text(s->'paragraphs') with ordinality x(p, n)
  where regexp_replace(s->>'heading', '^\d+\. ', '') = heading
$$;
create function pg_temp.headings(document jsonb) returns text language sql as $$
  select string_agg(regexp_replace(s->>'heading', '^\d+\. ', ''), ' | ' order by n)
  from jsonb_array_elements(document->'sections') with ordinality x(s, n)
$$;

-- The card for the monthly fee ------------------------------------------------------------------
create function pg_temp.account(workspace text) returns public.program_balance_accounts language sql as $$
  select a from public.program_balance_accounts a where a.program_id = (pg_temp.program(workspace)).id
$$;
create function pg_temp.open_account(workspace text, who text, make boolean default true) returns jsonb language sql as $$
  select pg_temp.svc('open_program_balance', jsonb_build_object('workspace_id', pg_temp.q(workspace),
    'user_id', pg_temp.q(who), 'platform_account_id', 'acct_KMAPlatform', 'create', make))
$$;
-- What the balance edge function and its webhook do when the merchant saves a card: a Stripe
-- customer for the account, then the card from the setup Checkout Session.
create function pg_temp.save_card(workspace text, customer text, card text, last4 text) returns jsonb language plpgsql as $$
begin
  perform pg_temp.svc('attach_program_balance_customer', jsonb_build_object('account_id', (pg_temp.account(workspace)).id,
    'stripe_customer_id', customer, 'platform_account_id', 'acct_KMAPlatform'));
  return pg_temp.svc('save_program_balance_card', jsonb_build_object('account_id', (pg_temp.account(workspace)).id,
    'customer_id', customer, 'card', jsonb_build_object('payment_method_id', card, 'brand', 'visa', 'last4', last4,
      'exp_month', 4, 'exp_year', 2031)));
end $$;
create function pg_temp.claim() returns jsonb language sql as $$
  select pg_temp.svc('claim_program_auto_topups', '{"platform_account_id":"acct_KMAPlatform","limit":10,"lease_seconds":300}')
$$;
create function pg_temp.topup(id uuid) returns public.program_topups language sql as $$
  select t from public.program_topups t where t.id = $1
$$;
create function pg_temp.statement(workspace text) returns public.program_fee_statements language sql as $$
  select f from public.program_fee_statements f where f.program_id = (pg_temp.program(workspace)).id
  order by f.period_end desc limit 1
$$;
create function pg_temp.balance_page(who text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_balance(%L)', pg_temp.q(workspace)))
$$;

-- Creators ---------------------------------------------------------------------------------------
create function pg_temp.join(creator text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(creator, format('select public.partner_program_join(%L)', jsonb_build_object(
    'slug', p.slug, 'terms_version', t.version, 'agreement_sha256', t.agreement_sha256)))
  from pg_temp.program(workspace) p
  join public.affiliate_program_terms t on t.program_id = p.id and t.version = p.live_terms_version
$$;
create function pg_temp.leave(creator text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(creator, format('select public.partner_program_leave(%L)',
    jsonb_build_object('program_id', (pg_temp.program(workspace)).id)))
$$;
create function pg_temp.link_row(creator text, workspace text) returns public.affiliate_links language sql as $$
  select l from public.affiliate_links l
  where l.affiliate_id = pg_temp.q('creator_' || creator) and l.product_id = (pg_temp.program(workspace)).product_id
    and l.is_main
  order by (l.status = 'archived'), l.created_at desc limit 1
$$;
-- A person opens a creator's main link: the click row and the visit on the merchant's site.
create function pg_temp.visit(k text, creator text, at timestamptz, workspace text default 'acme') returns uuid
language plpgsql as $$
declare
  l public.affiliate_links := pg_temp.link_row(creator, workspace);
  v_click uuid := gen_random_uuid();
  v_person uuid := gen_random_uuid();
begin
  insert into public.analytics_people(id, project_id, distinct_id, user_id, anonymous_ids, traits, environment, first_seen, last_seen)
  values (v_person, pg_temp.q('project_' || workspace), 'anon-' || k, null, array['anon-' || k], '{}', 'production',
    now() - interval '400 days', now());
  insert into qa values ('person_' || k, v_person);
  insert into public.clicks(id, public_click_id, affiliate_link_id, affiliate_id, product_id, source_id, campaign_id,
    funnel_id, sub1, sub2, sub3, destination_url_snapshot, is_bot, commercial_eligible, occurred_at, created_at)
  select v_click, encode(extensions.gen_random_bytes(24), 'hex'), l.id, l.affiliate_id, l.product_id, l.source_id, l.campaign_id,
    l.funnel_id, l.sub1, l.sub2, l.sub3, f.destination_url, false, l.commercial_eligible, at, at
  from public.funnels f where f.id = l.funnel_id;
  insert into public.analytics_sessions(project_id, person_id, session_key, environment, started_at, ended_at, platform, creator_click)
  select pe.project_id, pe.id, 'visit-' || v_click, 'production', at, at, 'web', c.public_click_id
  from public.analytics_people pe, public.clicks c where pe.id = v_person and c.id = v_click;
  return v_click;
end $$;
-- The person does something on the merchant's site: one row of analytics_events. Kept as event_<k>.
create function pg_temp.event(k text, who text, event_name text, at timestamptz) returns bigint language plpgsql as $$
declare v_id bigint;
begin
  insert into public.analytics_events(project_id, person_id, session_id, environment, name, occurred_at, insert_id)
  select pe.project_id, pe.id, (select s.id from public.analytics_sessions s where s.person_id = pe.id
      order by s.started_at desc, s.id limit 1), 'production', event_name, at, 'event-' || k
  from public.analytics_people pe where pe.id = pg_temp.q('person_' || who)
  returning id into v_id;
  insert into qa values ('event_' || k, v_id);
  return v_id;
end $$;
create function pg_temp.tick() returns jsonb language sql as $$
  select pg_temp.svc('program_rewards_tick', '{}')
$$;
create function pg_temp.com(k text) returns public.program_commissions language sql as $$
  select c from public.program_commissions c
  join public.program_reward_awards a on a.id = c.award_id
  where a.event_id = (select value::bigint from qa where key = 'event_' || k)
$$;
-- Time passes: the hold of these events' rewards is over.
create function pg_temp.hold_passes(variadic k text[]) returns void language sql as $$
  update public.program_commissions set hold_until = now() - interval '1 minute'
  where status = 'held' and id in (select (pg_temp.com(e)).id from unnest(k) e);
$$;
-- An approval that happened at another time (a fixture: the tick approves at the time it runs).
create function pg_temp.approved_at(k text, at timestamptz) returns void language sql as $$
  update public.program_commissions set approved_at = at, updated_at = at where id = (pg_temp.com(k)).id
$$;

-- Paying -------------------------------------------------------------------------------------------
create function pg_temp.direct(who text, workspace text, input jsonb default '{}') returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_direct(%L, %L)', pg_temp.q(workspace), input))
$$;
create function pg_temp.pay_sql(workspace text, input jsonb) returns text language sql as $$
  select format('select public.workspace_program_direct_pay(%L, %L)', pg_temp.q(workspace), input)
$$;
create function pg_temp.pay_input(creator text, amount bigint, extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('affiliate_id', pg_temp.q('creator_' || creator), 'amount_minor', amount,
    'paid_on', to_char(now() at time zone 'UTC', 'YYYY-MM-DD'), 'method', 'bank_transfer', 'reference', 'GTB 0012') || extra
$$;
create function pg_temp.pay(who text, workspace text, creator text, amount bigint, extra jsonb default '{}') returns jsonb
language sql as $$
  select pg_temp.call(who, pg_temp.pay_sql(workspace, pg_temp.pay_input(creator, amount, extra)))
$$;
create function pg_temp.last_payment(creator text) returns public.program_direct_payments language sql as $$
  select d from public.program_direct_payments d where d.affiliate_id = pg_temp.q('creator_' || creator)
  order by d.created_at desc, d.id desc limit 1
$$;
create function pg_temp.withdraw_sql(workspace text, payment uuid) returns text language sql as $$
  select format('select public.workspace_program_direct_withdraw(%L, %L)', pg_temp.q(workspace),
    jsonb_build_object('payment_id', payment))
$$;
create function pg_temp.respond_sql(payment uuid, response text, note text default null) returns text language sql as $$
  select format('select public.partner_program_direct_respond(%L)',
    jsonb_build_object('payment_id', payment, 'response', response, 'note', note))
$$;
create function pg_temp.review_sql(payment uuid, decision text, note text default null) returns text language sql as $$
  select format('select public.review_admin_program_direct_payment(%L)',
    jsonb_build_object('payment_id', payment, 'decision', decision, 'note', note))
$$;
create function pg_temp.creator_row(answer jsonb, creator text) returns jsonb language sql as $$
  select c from jsonb_array_elements(answer->'creators') c where c->>'affiliate_id' = pg_temp.q('creator_' || creator)::text
$$;
create function pg_temp.dues(creator text, at timestamptz, workspace text default 'acme') returns jsonb language sql as $$
  select to_jsonb(d) from kma_internal.program_direct_dues((pg_temp.program(workspace)).id, pg_temp.q('creator_' || creator), at) d
$$;
create function pg_temp.notices(creator text, label_like text) returns bigint language sql as $$
  select count(*) from kma_internal.program_notices n
  where n.affiliate_id = pg_temp.q('creator_' || creator) and n.label like label_like
$$;
create function pg_temp.merchant_notices(workspace text, label_like text) returns bigint language sql as $$
  select count(*) from kma_internal.program_notices n where n.workspace_id = pg_temp.q(workspace) and n.label like label_like
$$;
-- The books of programs paid directly: nothing was ever posted to a balance or owed by KissMyApps
-- for them, and the engine's checks and health report no mismatch.
create function pg_temp.books() returns boolean language plpgsql as $$
declare r record;
begin
  for r in select c.id from public.program_commissions c where c.award_id is not null loop
    perform kma_internal.program_reward_commission_check(r.id);
  end loop;
  return not exists (select 1 from public.program_balance_entries e join public.program_commissions c on c.id = e.commission_id
      where c.settlement = 'direct')
    and not exists (select 1 from public.program_creator_entries e join public.program_commissions c on c.id = e.commission_id
      where c.settlement = 'direct')
    and pg_temp.service('select public.program_reward_health()')->>'ledger_mismatches' = '0'
    and pg_temp.service('select public.program_balance_health()')->>'ledger_mismatches' = '0'
    and pg_temp.service('select public.program_payout_health()')->>'ledger_mismatches' = '0';
end $$;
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
grant all on qa, direct_assertions, answers to anon, authenticated, service_role;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- People ---------------------------------------------------------------------------------------
insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data) values
  ('d4000000-0000-4000-8000-000000000001', 'owner@lagos.example.test', now(), '{"company":"Lagos Lingo"}'),
  ('d4000000-0000-4000-8000-000000000002', 'admin@lagos.example.test', now(), '{}'),
  ('d4000000-0000-4000-8000-000000000003', 'analyst@lagos.example.test', now(), '{}'),
  ('d4000000-0000-4000-8000-000000000004', 'owner@rival.example.test', now(), '{"company":"Rival"}'),
  ('d4000000-0000-4000-8000-000000000011', 'owner@kma.example.test', now(), '{}'),
  ('d4000000-0000-4000-8000-000000000012', 'analyst@kma.example.test', now(), '{}'),
  ('d4000000-0000-4000-8000-000000000021', 'ada@creators.example.test', now(), '{}'),
  ('d4000000-0000-4000-8000-000000000022', 'ben@creators.example.test', now(), '{}'),
  ('d4000000-0000-4000-8000-000000000023', 'cy@creators.example.test', now(), '{}');
insert into qa values
  ('owner', 'd4000000-0000-4000-8000-000000000001'), ('admin', 'd4000000-0000-4000-8000-000000000002'),
  ('analyst', 'd4000000-0000-4000-8000-000000000003'), ('rival_owner', 'd4000000-0000-4000-8000-000000000004'),
  ('kma_owner', 'd4000000-0000-4000-8000-000000000011'), ('kma_analyst', 'd4000000-0000-4000-8000-000000000012'),
  ('ada', 'd4000000-0000-4000-8000-000000000021'), ('ben', 'd4000000-0000-4000-8000-000000000022'),
  ('cy', 'd4000000-0000-4000-8000-000000000023'),
  ('creator_ada', 'd5000000-0000-4000-8000-000000000001'), ('creator_ben', 'd5000000-0000-4000-8000-000000000002'),
  ('creator_cy', 'd5000000-0000-4000-8000-000000000003'),
  ('project_acme', 'd6000000-0000-4000-8000-000000000001'), ('project_rival', 'd6000000-0000-4000-8000-000000000002');
insert into public.admin_users(user_id, role) values (pg_temp.q('kma_owner'), 'owner'), (pg_temp.q('kma_analyst'), 'analyst');
insert into public.affiliates(id, public_name, legal_name, slug, status, country_code, channels) values
  (pg_temp.q('creator_ada'), 'Ada Okafor', 'Ada N. Okafor', 'ada-okafor', 'active', 'NG', array['tiktok']),
  (pg_temp.q('creator_ben'), 'Ben Eze', null, 'ben-eze', 'active', 'NG', array['youtube']),
  (pg_temp.q('creator_cy'), 'Cy Park', null, 'cy-park', 'active', 'GB', '{}');
insert into public.affiliate_users(affiliate_id, user_id, role, active, activation_pending, activated_at)
  select pg_temp.q('creator_' || c), pg_temp.q(c), 'owner', true, false, now()
  from unnest(array['ada', 'ben', 'cy']) c;
-- Program money is on, creators are paid from 5.00, and paying directly is still off.
insert into public.platform_settings(singleton, tracking_base_url, tracking_enabled) values (true, 'https://go.kissmyapps.dev', true)
  on conflict (singleton) do update set tracking_base_url = excluded.tracking_base_url, tracking_enabled = true;
update public.platform_settings set program_money_enabled = true, program_fee_bps = 1000, program_min_deposit_minor = 5000,
  program_payouts_enabled = false, program_min_payout_minor = 500, program_reward_daily_share_bps = 1000,
  program_direct_enabled = false, program_direct_fee_bps = 1000
where singleton;

select pg_temp.sign_in('owner');
insert into qa select 'acme', public.analytics_bootstrap()->'workspaces'->0->>'id';
select public.analytics_invite_member(pg_temp.q('acme'), 'admin@lagos.example.test', 'admin');
select public.analytics_invite_member(pg_temp.q('acme'), 'analyst@lagos.example.test', 'analyst');
select pg_temp.sign_in('admin');
select public.analytics_bootstrap();
select pg_temp.sign_in('analyst');
select public.analytics_bootstrap();
select pg_temp.sign_in('rival_owner');
insert into qa select 'rival', public.analytics_bootstrap()->'workspaces'->0->>'id';
select set_config('request.jwt.claims', '', true);
insert into public.analytics_projects(id, workspace_id, name) values
  (pg_temp.q('project_acme'), pg_temp.q('acme'), 'Lagos Lingo web'),
  (pg_temp.q('project_rival'), pg_temp.q('rival'), 'Rival web');
-- Rival is a program on a balance, connected to Stripe as before.
select pg_temp.connect('rival', 'acct_Rival', 'Rival Media');

-- Closed by default ----------------------------------------------------------------------------
select pg_temp.check((select count(*) = 9 and bool_and(has_function_privilege('authenticated', p.oid, 'execute')
    and not has_function_privilege('anon', p.oid, 'execute') and not has_function_privilege('service_role', p.oid, 'execute')
    and not exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)
    and p.prosecdef and 'search_path=""' = any(p.proconfig))
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname in ('workspace_program_direct', 'workspace_program_direct_pay',
    'workspace_program_direct_withdraw', 'partner_program_direct', 'partner_program_direct_respond',
    'partner_save_payment_details', 'get_admin_program_direct', 'configure_admin_program_direct',
    'review_admin_program_direct_payment')),
  'signed-in users may call the nine new functions; each is security definer with an empty search path');
select pg_temp.check((select count(*) >= 20 and bool_and(not has_function_privilege('service_role', p.oid, 'execute')
    and not has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')
    and not exists (select 1 from aclexplode(p.proacl) a where a.grantee = 0)
    and 'search_path=""' = any(p.proconfig))
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'kma_internal' and (p.proname like 'program\_direct%' or p.proname like 'program\_fee\_%'
    or p.proname in ('program_method_rules', 'program_payment_details_json', 'program_payment_method_ok'))),
  'the internal functions of direct payouts are closed to every API role');
select pg_temp.check(not has_table_privilege(r, t, 'select') and not has_table_privilege(r, t, 'insert')
    and not has_table_privilege(r, t, 'update'),
  format('%s cannot touch %s', r, t))
from unnest(array['anon', 'authenticated', 'service_role']) r,
  unnest(array['public.program_fee_statements', 'public.program_direct_payments', 'public.program_creator_payment_details']) t;
select pg_temp.check(pg_temp.try_signed_out(r, s) in ('42501', '28000'), format('signed out, %s cannot run %s', r, left(s, 60)))
from unnest(array['anon', 'authenticated']) r, unnest(array[
  format('select public.workspace_program_direct(%L, ''{}'')', pg_temp.q('acme')),
  format('select public.workspace_program_direct_pay(%L, ''{}'')', pg_temp.q('acme')),
  'select public.partner_program_direct()', 'select public.partner_save_payment_details(''{}'')',
  'select public.get_admin_program_direct()', 'select public.configure_admin_program_direct(''{}'')']) s;
select pg_temp.check((select coalesce(bool_and(p.payout_method = 'kma_balance'), true) from public.affiliate_programs p)
  and (select column_default from information_schema.columns
    where table_schema = 'public' and table_name = 'affiliate_programs' and column_name = 'payout_method') = '''kma_balance''::text',
  'every program is paid from a balance until its merchant chooses otherwise');

-- The switch ---------------------------------------------------------------------------------------
-- Rival publishes on a balance, as before.
select pg_temp.save('rival_owner', 'rival', '{"name":"Rival Reader","category":"entertainment","tagline":"Stories worth an evening.",
  "landing_url":"https://rivalreader.co/","commission_type":"percent","commission_rate_bps":2000,
  "commission_duration":"lifetime","hold_days":14}');
select pg_temp.check(pg_temp.save_fails('owner', 'acme', '{"name":"Lagos Lingo","payout_method":"merchant_direct"}')
    = '22023 direct_unavailable'
  and pg_temp.n('public.affiliate_programs where workspace_id = ''' || pg_temp.q('acme') || '''') = 0
  and pg_temp.save_fails('owner', 'acme', '{"name":"Lagos Lingo","payout_method":"paypal"}') = '22023 invalid_payout_method'
  and not pg_temp.state('rival_owner', 'rival') ? 'direct_available'
  and not pg_temp.state('rival_owner', 'rival')->'program' ? 'payout_method',
  'while the switch is off a merchant cannot choose to pay creators directly, and the form reads as it did');
select pg_temp.keep('admin_off', pg_temp.call('kma_owner', 'select public.get_admin_program_direct()'));
select pg_temp.check(pg_temp.kept('admin_off') @> '{"enabled":false,"money_enabled":true,"fee_bps":1000,"programs":0,
    "paused_overdue":0,"paused_fee":0,"fees_due_minor_by_currency":{},"reports":[]}'
  and pg_temp.call('kma_analyst', 'select public.get_admin_program_direct()') = pg_temp.kept('admin_off')
  and pg_temp.try('kma_analyst', format('select public.configure_admin_program_direct(%L)', jsonb_build_object('enabled', true,
    'expected_updated_at', pg_temp.kept('admin_off')->'updated_at'))) like '42501%'
  and pg_temp.try('owner', 'select public.get_admin_program_direct()') = '42501',
  'KissMyApps staff read the switch; only the owner may change it, and merchants cannot read it');
select pg_temp.check(
  pg_temp.try('kma_owner', 'select public.configure_admin_program_direct(''{"enabled":true}'')') = '22023 invalid_input'
  and pg_temp.try('kma_owner', format('select public.configure_admin_program_direct(%L)', jsonb_build_object('enabled', 'yes',
    'expected_updated_at', pg_temp.kept('admin_off')->'updated_at'))) = '22023 invalid_enabled'
  and pg_temp.try('kma_owner', format('select public.configure_admin_program_direct(%L)', jsonb_build_object('fee_bps', 5001,
    'expected_updated_at', pg_temp.kept('admin_off')->'updated_at'))) = '22023 invalid_fee_bps'
  and pg_temp.try('kma_owner', format('select public.configure_admin_program_direct(%L)', jsonb_build_object('enabled', true,
    'expected_updated_at', '2001-01-01T00:00:00Z'))) = '40001 settings_changed'
  and pg_temp.try('kma_owner', format('select public.configure_admin_program_direct(%L)', jsonb_build_object('enabled', true,
    'other', 1, 'expected_updated_at', pg_temp.kept('admin_off')->'updated_at'))) = '22023 invalid_input',
  'the switch is changed only with what was read, and with values it can hold');
select pg_temp.keep('admin_on', pg_temp.call('kma_owner', format('select public.configure_admin_program_direct(%L)',
  jsonb_build_object('enabled', true, 'expected_updated_at', pg_temp.kept('admin_off')->'updated_at'))));
select pg_temp.check(pg_temp.kept('admin_on') @> '{"enabled":true,"fee_bps":1000}'
  and (select s.program_direct_enabled and s.program_direct_fee_bps = 1000 from public.platform_settings s where s.singleton)
  and pg_temp.audits('program_direct_configured') = 1
  and (select l.before_data = '{"enabled":false,"fee_bps":1000}' and l.after_data = '{"enabled":true,"fee_bps":1000}'
    and l.actor_user_id = pg_temp.q('kma_owner') from public.audit_logs l where l.action = 'program_direct_configured'),
  'the owner switches paying directly on, and the change is audited');
select pg_temp.check(pg_temp.state('rival_owner', 'rival') @> '{"direct_available":true,"direct_fee_bps":1000}'
  and not pg_temp.state('rival_owner', 'rival')->'program' ? 'payout_method',
  'with the switch on the form offers the choice; a program on a balance still reads as it did');

-- The program form -----------------------------------------------------------------------------
select pg_temp.keep('draft', pg_temp.save('owner', 'acme', '{"name":"Lagos Lingo","payout_method":"merchant_direct"}'));
select pg_temp.check(pg_temp.kept('draft')->'program' @> '{"payout_method":"merchant_direct","earn_from":"events","status":"draft",
    "direct":{"fee_bps":1000,"card_needed":true,"card_saved":false}}'
  and (pg_temp.program('acme')).payout_method = 'merchant_direct' and (pg_temp.program('acme')).earn_from = 'events',
  'choosing to pay creators directly makes the program pay for events without being told');
select pg_temp.check(
  pg_temp.save_fails('owner', 'acme', '{"earn_from":"sales"}') = '22023 invalid_earn_from'
  and pg_temp.save_fails('owner', 'acme', '{"earn_from":"both"}') = '22023 invalid_earn_from'
  and pg_temp.save_fails('analyst', 'acme', '{"name":"Not mine"}') = '42501'
  and (pg_temp.program('acme')).earn_from = 'events' and (pg_temp.program('acme')).rewards = '[]',
  'a program paid directly cannot pay for sales');
-- App installs are events like any other here: the brand pays for each one it is told about.
select pg_temp.check(pg_temp.save('owner', 'acme', '{"rewards":[{"key":"app_installed","label":"App installed",
    "amount_minor":100}],"reward_budget_minor":10000}')->'program'->'rewards' @> '[{"key":"app_installed","amount_minor":100}]'
  and (pg_temp.program('acme')).rewards @> '[{"key":"app_installed"}]',
  'a program paid directly can pay for app installs');
-- A merchant who changes their mind before publishing can go back to a balance, and forward again.
select pg_temp.check(pg_temp.save('owner', 'acme', '{"payout_method":"kma_balance"}')->'program'->>'payout_method' is null
  and (pg_temp.program('acme')).payout_method = 'kma_balance'
  and pg_temp.save('owner', 'acme', '{"payout_method":"merchant_direct"}')->'program'->>'payout_method' = 'merchant_direct',
  'before the first publish the choice can be changed both ways');
select pg_temp.keep('form', pg_temp.save('owner', 'acme', '{"category":"education","tagline":"Speak Yoruba in six weeks.",
  "landing_url":"https://lagoslingo.ng/start","hold_days":7,
  "rewards":[{"key":"signup_completed","label":"Account created","amount_minor":200},
    {"key":"trial_started","label":"Trial started","amount_minor":500}],
  "reward_budget_minor":20000}'));
select pg_temp.check(pg_temp.kept('form')->'checklist' @> '{"stripe_connected":true,"card_saved":false}'
  and not (pg_temp.kept('form')->>'can_submit')::boolean
  and pg_temp.kept('form')->'program' @> '{"payout_method":"merchant_direct","reward_budget_minor":20000}',
  'no Stripe connection is needed; the card for the monthly fee is, before publishing');
select pg_temp.read_agreement('owner', 'acme');
select pg_temp.check(pg_temp.try('owner', pg_temp.submit_sql('acme')) = '22023 card_required'
  and (pg_temp.program('acme')).status = 'draft',
  'a program paid directly cannot be published before the card is saved');
-- No deposit: neither the deposit nor the top-up settings are for this program.
select pg_temp.check(pg_temp.open_account('acme', 'owner', false)->>'account_id' is not null
  and (pg_temp.account('acme')).auto_topup = false and (pg_temp.account('acme')).min_balance_minor = 0
  and (pg_temp.account('acme')).available_minor = 0
  and pg_temp.svc_try('begin_program_deposit', jsonb_build_object('workspace_id', pg_temp.q('acme'), 'user_id', pg_temp.q('owner'),
    'platform_account_id', 'acct_KMAPlatform', 'amount_minor', 5000)) = '22023 direct_program'
  and pg_temp.try('owner', format('select public.workspace_program_balance_settings(%L, %L)', pg_temp.q('acme'),
    '{"auto_topup":true}'::jsonb)) = '22023 direct_program',
  'the card change opens an account for the card even without a deposit; deposits and top-ups are refused');
select pg_temp.check(pg_temp.save_card('acme', 'cus_Lagos', 'pm_LagosVisa', '4242')->>'changed' = 'true'
  and (pg_temp.state('owner', 'acme')->'checklist'->>'card_saved')::boolean
  and (pg_temp.state('owner', 'acme')->>'can_submit')::boolean,
  'once the card is saved the program can be published');
select pg_temp.check(pg_temp.try('owner', pg_temp.submit_sql('acme')) = 'ok' and (pg_temp.program('acme')).status = 'in_review'
  and pg_temp.approve('acme') is not null and (pg_temp.program('acme')).status = 'live'
  and (pg_temp.program('acme')).first_published_at is not null,
  'KissMyApps approves it without a Stripe connection, and it goes live');
select pg_temp.check(pg_temp.save_fails('owner', 'acme', '{"payout_method":"kma_balance"}') = '22023 payout_method_locked'
  and pg_temp.save('owner', 'acme', '{"payout_method":"merchant_direct","tagline":"Speak Yoruba in six weeks."}') is not null,
  'once published, who pays creators cannot change');

-- What creators are told -----------------------------------------------------------------------
select pg_temp.keep('terms', (select t.terms from public.affiliate_program_terms t
  where t.program_id = (pg_temp.program('acme')).id and t.version = (pg_temp.program('acme')).live_terms_version));
select pg_temp.keep('agreement', (select t.agreement from public.affiliate_program_terms t
  where t.program_id = (pg_temp.program('acme')).id and t.version = (pg_temp.program('acme')).live_terms_version));
select pg_temp.check(pg_temp.kept('terms') @> '{"payout_method":"merchant_direct","earn_from":"events","minimum_payout_minor":500}'
  and not kma_internal.program_terms(pg_temp.program('rival')) ? 'payout_method',
  'the terms say the merchant pays; terms of a program on a balance do not carry the key');
select pg_temp.check(pg_temp.headings(pg_temp.kept('agreement')) like '%How you are paid%'
  and pg_temp.headings(pg_temp.kept('agreement')) not like '%Payouts%'
  and pg_temp.section(pg_temp.kept('agreement'), 'How you are paid') like '%pays you directly%'
  and pg_temp.section(pg_temp.kept('agreement'), 'How you are paid') like '%by the 15th of the next month%'
  and pg_temp.section(pg_temp.kept('agreement'), 'How you are paid') like '%not by KissMyApps%'
  and pg_temp.kept('agreement')::text like '%does not hold or pay this money%',
  'the agreement says the brand pays directly, by when, and that KissMyApps does not hold or owe the money');
select pg_temp.check(pg_temp.card((pg_temp.program('acme')).slug) @> '{"payout_method":"merchant_direct","earn_from":"events"}',
  'the marketplace card says the brand pays directly');

-- Rewards earned without a balance --------------------------------------------------------------
select pg_temp.check(pg_temp.join('ada', 'acme')->'membership'->>'status' = 'active'
  and pg_temp.join('ben', 'acme')->'membership'->>'status' = 'active', 'Ada and Ben join');
-- They joined a few hours ago (a fixture: the visits below are from before this transaction).
update public.affiliate_program_members set activated_at = now() - interval '3 hours'
where program_id = (pg_temp.program('acme')).id;
select pg_temp.visit('p1', 'ada', now() - interval '2 hours');
select pg_temp.visit('p2', 'ada', now() - interval '2 hours');
select pg_temp.visit('p3', 'ben', now() - interval '2 hours');
select pg_temp.visit('p4', 'ada', now() - interval '2 hours');
select pg_temp.event('e1', 'p1', 'signup_completed', now() - interval '90 minutes');
select pg_temp.event('e2', 'p1', 'trial_started', now() - interval '80 minutes');
select pg_temp.event('e3', 'p2', 'signup_completed', now() - interval '70 minutes');
select pg_temp.event('e4', 'p3', 'signup_completed', now() - interval '60 minutes');
select pg_temp.event('e5', 'p4', 'trial_started', now() - interval '50 minutes');
select pg_temp.keep('tick1', pg_temp.tick());
select pg_temp.check((select count(*) = 5 and bool_and(c.settlement = 'direct' and c.status = 'held' and c.fee_minor = c.amount_minor / 10
    and c.recovery_due_minor = 0 and c.fee_statement_id is null)
  from public.program_commissions c where c.program_id = (pg_temp.program('acme')).id)
  and (pg_temp.com('e2')).amount_minor = 500 and (pg_temp.com('e2')).fee_minor = 50
  and (pg_temp.account('acme')).available_minor = 0 and pg_temp.books(),
  'each reward earns a held commission and its 10% fee without anything set aside from a balance');
-- The merchant rejects one during the hold.
select pg_temp.check(pg_temp.call('owner', format('select public.workspace_program_reward_reject(%L, %L)', pg_temp.q('acme'),
    jsonb_build_object('award_ids', jsonb_build_array((select a.id from public.program_reward_awards a
      where a.event_id = (select value::bigint from qa where key = 'event_e5'))), 'reason', 'own_action'))) is not null
  and (pg_temp.com('e5')).status = 'reversed' and pg_temp.books(),
  'a reward rejected during the hold is reversed, with nothing to give back');
select pg_temp.hold_passes('e1', 'e2', 'e3', 'e4');
select pg_temp.keep('tick2', pg_temp.tick());
select pg_temp.check((select bool_and(c.status = 'approved' and c.approved_at is not null)
    from public.program_commissions c where c.id in ((pg_temp.com('e1')).id, (pg_temp.com('e2')).id,
      (pg_temp.com('e3')).id, (pg_temp.com('e4')).id))
  and pg_temp.books(),
  'after the hold the rewards are approved, and KissMyApps owes nothing for them');
select pg_temp.check(pg_temp.call('ada', 'select public.partner_program_earnings()')::text
    not like '%' || (pg_temp.program('acme')).id::text || '%'
  and coalesce((pg_temp.call('ada', 'select public.partner_program_earnings()')->>'approved_minor')::bigint, 0) = 0,
  'the earnings KissMyApps pays out leave rewards paid by the brand out');

-- What is owed, and when -------------------------------------------------------------------------
-- Ada is owed 2.00 + 5.00 + 2.00 = 9.00; Ben 2.00, under the 5.00 minimum.
select pg_temp.check(pg_temp.dues('ada', now()) @> '{"approved_minor":900,"pending_minor":0,"paid_minor":0,"owed_minor":900,
    "overdue_minor":0,"overdue_since":null}'
  and pg_temp.dues('ben', now()) @> '{"owed_minor":200,"due_minor":0,"overdue_minor":0,"due_by":null}',
  'what each creator is owed now; under the minimum nothing is due');
-- Approved in a month: due by the 15th of the next month (the deadline is the 16th, 00:00 UTC).
select pg_temp.approved_at(k, pg_temp.month(-3) + interval '9 days') from unnest(array['e1', 'e2', 'e3', 'e4']) k;
select pg_temp.check(
  pg_temp.dues('ada', pg_temp.month(-3) + interval '12 days') @> '{"owed_minor":900,"due_minor":0,"overdue_minor":0,"due_by":null}'
  and pg_temp.dues('ada', pg_temp.month(-3) + interval '20 days') @> jsonb_build_object('due_minor', 900, 'overdue_minor', 0,
    'due_by', pg_temp.month(-2) + interval '15 days')
  and pg_temp.dues('ada', pg_temp.month(-2) + interval '3 days') @> jsonb_build_object('due_minor', 900, 'overdue_minor', 0,
    'due_by', pg_temp.month(-2) + interval '15 days')
  and pg_temp.dues('ada', pg_temp.month(-2) + interval '15 days' - interval '1 second') @> '{"due_minor":900,"overdue_minor":0}'
  and pg_temp.dues('ada', pg_temp.month(-2) + interval '15 days') @> jsonb_build_object('due_minor', 900, 'overdue_minor', 900,
    'due_by', pg_temp.month(-2) + interval '15 days', 'overdue_since', pg_temp.month(-2) + interval '15 days')
  and pg_temp.dues('ada', now()) @> jsonb_build_object('overdue_minor', 900, 'overdue_since', pg_temp.month(-2) + interval '15 days')
  and pg_temp.dues('ben', now()) @> '{"owed_minor":200,"overdue_minor":0}',
  'a reward approved in a month is not due on that month''s 15th but by the 15th of the next month, and overdue from the 16th; '
    || 'Ben''s 2.00 carries over');
select pg_temp.check(kma_internal.program_direct_last_cutoff(pg_temp.month(0) + interval '14 days') = pg_temp.month(-1)
  and kma_internal.program_direct_last_cutoff(pg_temp.month(0) + interval '15 days') = pg_temp.month(0)
  and kma_internal.program_direct_next_cutoff(pg_temp.month(0) + interval '14 days') = pg_temp.month(0)
  and kma_internal.program_direct_next_cutoff(pg_temp.month(0) + interval '15 days') = pg_temp.month(1)
  and kma_internal.program_direct_deadline(pg_temp.month(0)) = pg_temp.month(0) + interval '15 days',
  'the deadline of a month is its 16th at 00:00 UTC');

-- Late: the program pauses ---------------------------------------------------------------------------
select pg_temp.keep('tick3', pg_temp.tick());
select pg_temp.check((pg_temp.program('acme')).status = 'paused' and (pg_temp.program('acme')).pause_reason = 'payment_overdue'
  and (pg_temp.kept('tick3')->'direct'->>'paused')::integer = 1
  and pg_temp.audits('affiliate_program_direct_paused') = 1,
  'the tick pauses a program with a payment overdue');
select pg_temp.check(pg_temp.try('owner', pg_temp.set_status_sql('acme', 'live')) = '22023 payment_overdue'
  and (pg_temp.program('acme')).status = 'paused',
  'the merchant cannot put it back live while the payment is overdue');
select pg_temp.check(pg_temp.call('ada', 'select public.partner_program_links()')::text like '%payment_overdue%',
  'creators see that the program paused because a payment is late');
select pg_temp.keep('direct_late', pg_temp.direct('owner', 'acme'));
select pg_temp.check(pg_temp.kept('direct_late') @> '{"enabled":true,"can_manage":true,
    "program":{"status":"paused","pause_reason":"payment_overdue","payout_method":"merchant_direct"},
    "rules":{"deadline_day":15,"minimum_payout_minor":500,"fee_bps":1000,"hold_days":7},
    "totals":{"owed_minor":1100,"overdue_minor":900,"pending_minor":0,"paid_minor":0},"payments":[]}'
  and jsonb_array_length(pg_temp.kept('direct_late')->'creators') = 2
  and pg_temp.creator_row(pg_temp.kept('direct_late'), 'ada') @> '{"name":"Ada Okafor","country_code":"NG","member_status":"active",
    "owed_minor":900,"overdue_minor":900,"reported":0,"payment_details":null}'
  and pg_temp.creator_row(pg_temp.kept('direct_late'), 'ben') @> '{"owed_minor":200,"overdue_minor":0,"due_minor":0}',
  'the merchant reads who is owed what, what is late, and the rules');

-- Payment details ----------------------------------------------------------------------------------
select pg_temp.check(
  pg_temp.try('ada', 'select public.partner_save_payment_details(''{"method":"cash","details":"x"}'')') = '22023 invalid_method'
  and pg_temp.try('ada', 'select public.partner_save_payment_details(''{"method":"bank_transfer","details":"  "}'')')
    = '22023 invalid_details'
  and pg_temp.try('ada', format('select public.partner_save_payment_details(%L)', jsonb_build_object('method', 'bank_transfer',
    'details', repeat('x', 1001)))) = '22023 invalid_details'
  and pg_temp.try('ada', 'select public.partner_save_payment_details(''{"method":"bank_transfer","details":"x","iban":"y"}'')')
    = '22023 invalid_input',
  'payment details need a known method and up to 1,000 characters');
select pg_temp.keep('details', pg_temp.call('ada', 'select public.partner_save_payment_details(''{"method":"bank_transfer",
  "details":" GTBank, Ada N. Okafor, account 0123456789 "}'')'));
select pg_temp.check(pg_temp.kept('details')->'details' @> '{"method":"bank_transfer","details":"GTBank, Ada N. Okafor, account 0123456789"}'
  and pg_temp.creator_row(pg_temp.direct('owner', 'acme'), 'ada')->'payment_details' @> '{"method":"bank_transfer"}'
  and pg_temp.creator_row(pg_temp.direct('admin', 'acme'), 'ada')->'payment_details' @> '{"method":"bank_transfer"}'
  and pg_temp.creator_row(pg_temp.direct('analyst', 'acme'), 'ada')->'payment_details' = 'null'
  and (pg_temp.direct('analyst', 'acme')->>'can_manage')::boolean = false
  and pg_temp.try('rival_owner', format('select public.workspace_program_direct(%L, ''{}'')', pg_temp.q('acme'))) = 'P0002',
  'the creator saves where to be paid; the merchant''s owners and admins read it, an analyst does not');

-- Recording a payment ---------------------------------------------------------------------------------
select pg_temp.check(
  pg_temp.try('analyst', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 900))) = '42501'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 901))) = '22023 more_than_owed'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 0))) = '22023 invalid_amount_minor'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 900, '{"method":"cash"}'))) = '22023 invalid_method'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 900,
    jsonb_build_object('paid_on', to_char(now() + interval '3 days', 'YYYY-MM-DD'))))) = '22023 invalid_paid_on'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 900, '{"paid_on":"2026-02-30"}'))) = '22023 invalid_paid_on'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 900,
    jsonb_build_object('reference', repeat('r', 121))))) = '22023 invalid_reference'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('cy', 100))) = '22023 not_owed'
  and pg_temp.try('owner', pg_temp.pay_sql('acme', pg_temp.pay_input('ada', 900, '{"extra":1}'))) = '22023 invalid_input'
  and pg_temp.try('rival_owner', pg_temp.pay_sql('rival', pg_temp.pay_input('ada', 900))) = '22023 not_direct'
  and pg_temp.n('public.program_direct_payments') = 0,
  'a payment is recorded by an owner or admin, for at most what is owed, with a known method and a real day');
-- Part of it first: still late.
select pg_temp.keep('paid_part', pg_temp.pay('admin', 'acme', 'ada', 400, '{"note":"First part"}'));
select pg_temp.check((pg_temp.program('acme')).status = 'paused'
  and pg_temp.dues('ada', now()) @> '{"paid_minor":400,"owed_minor":500,"overdue_minor":500}'
  and (pg_temp.last_payment('ada')).status = 'sent' and (pg_temp.last_payment('ada')).created_by = pg_temp.q('admin')
  and pg_temp.kept('paid_part')->'payments'->0 @> '{"amount_minor":400,"status":"sent","method":"bank_transfer",
    "reference":"GTB 0012","note":"First part","creator_name":"Ada Okafor"}'
  and pg_temp.notices('ada', 'Lagos Lingo · Payment of % recorded%') = 1
  and pg_temp.audits('program_direct_payment_recorded') = 1,
  'a payment that covers part of what is late leaves the program paused; the creator hears of it');
select pg_temp.keep('paid_rest', pg_temp.pay('owner', 'acme', 'ada', 500));
select pg_temp.check((pg_temp.program('acme')).status = 'live' and (pg_temp.program('acme')).pause_reason is null
  and pg_temp.dues('ada', now()) @> '{"paid_minor":900,"owed_minor":0,"overdue_minor":0,"due_minor":0}'
  and pg_temp.audits('affiliate_program_direct_resumed') = 1,
  'once what was late is paid, the program goes live again by itself');

-- The creator answers -------------------------------------------------------------------------------
select pg_temp.keep('partner', pg_temp.call('ada', 'select public.partner_program_direct()'));
select pg_temp.check(jsonb_array_length(pg_temp.kept('partner')->'programs') = 1
  and pg_temp.kept('partner')->'programs'->0 @> '{"name":"Lagos Lingo","status":"live","approved_minor":900,"paid_minor":900,
    "owed_minor":0,"minimum_payout_minor":500,"rewards":3}'
  and jsonb_array_length(pg_temp.kept('partner')->'payments') = 2
  and pg_temp.kept('partner')->'payments'->0 @> '{"amount_minor":500,"status":"sent","can_confirm":true,"can_report":true}'
  and jsonb_array_length(pg_temp.kept('partner')->'recent') = 4
  and pg_temp.kept('partner')->'recent'->0 @> '{"status":"reversed","amount_minor":0,"earned_minor":500,"reward_label":"Trial started"}'
  and pg_temp.kept('partner')->'details' @> '{"method":"bank_transfer"}'
  and jsonb_array_length(pg_temp.call('cy', 'select public.partner_program_direct()')->'programs') = 0
  and jsonb_array_length(pg_temp.call('cy', 'select public.partner_program_direct()')->'payments') = 0,
  'the creator reads what the brand owes, the payments it recorded, and their own payment details');
select pg_temp.keep('pay_400', to_jsonb(pg_temp.last_payment('ada')));
select pg_temp.check(
  pg_temp.try('ben', pg_temp.respond_sql((pg_temp.last_payment('ada')).id, 'confirm')) = 'P0002 payment_not_found'
  and pg_temp.try('ada', pg_temp.respond_sql((pg_temp.last_payment('ada')).id, 'report')) = '22023 invalid_note'
  and pg_temp.try('ada', pg_temp.respond_sql((pg_temp.last_payment('ada')).id, 'ignore')) = '22023 invalid_input',
  'only the creator paid can answer, and a report says what happened');
select pg_temp.call('ada', pg_temp.respond_sql((pg_temp.last_payment('ada')).id, 'report', 'Nothing arrived at GTBank.'));
select pg_temp.check((pg_temp.last_payment('ada')).status = 'reported'
  and (pg_temp.last_payment('ada')).report_note = 'Nothing arrived at GTBank.'
  and pg_temp.dues('ada', now()) @> '{"paid_minor":900}'
  and (pg_temp.program('acme')).status = 'live'
  and pg_temp.merchant_notices('acme', 'Ada Okafor says a payment of % did not arrive') = 1
  and pg_temp.try('ada', pg_temp.respond_sql((pg_temp.last_payment('ada')).id, 'report', 'Again')) = '22023 not_answerable'
  and pg_temp.creator_row(pg_temp.direct('owner', 'acme'), 'ada')->>'reported' = '1',
  'a reported payment still counts as paid until KissMyApps looks at it; the merchant hears of it');
select pg_temp.keep('admin_report', pg_temp.call('kma_owner', 'select public.get_admin_program_direct()'));
select pg_temp.check(jsonb_array_length(pg_temp.kept('admin_report')->'reports') = 1
  and pg_temp.kept('admin_report')->'reports'->0 @> '{"amount_minor":500,"status":"reported","creator_name":"Ada Okafor",
    "program_name":"Lagos Lingo","report_note":"Nothing arrived at GTBank."}'
  and pg_temp.kept('admin_report') @> '{"programs":1}'
  and pg_temp.try('kma_analyst', pg_temp.review_sql((pg_temp.last_payment('ada')).id, 'void')) like '42501%'
  and pg_temp.try('kma_owner', pg_temp.review_sql((pg_temp.last_payment('ada')).id, 'drop')) = '22023 invalid_decision'
  and pg_temp.try('kma_owner', pg_temp.review_sql((select id from public.program_direct_payments where amount_minor = 400), 'void'))
    = '22023 not_reported',
  'KissMyApps reads the reports; only the owner or operations reviews one, and only a reported payment');
-- The void finds the payment did not arrive: it no longer counts, and the program is late again.
select pg_temp.call('kma_owner', pg_temp.review_sql((pg_temp.last_payment('ada')).id, 'void', 'Bank statement shows no transfer'));
select pg_temp.check((pg_temp.last_payment('ada')).status = 'voided'
  and (pg_temp.last_payment('ada')).review_note = 'Bank statement shows no transfer'
  and pg_temp.dues('ada', now()) @> '{"paid_minor":400,"owed_minor":500,"overdue_minor":500}'
  and (pg_temp.program('acme')).status = 'paused' and (pg_temp.program('acme')).pause_reason = 'payment_overdue'
  and pg_temp.notices('ada', 'Lagos Lingo · KissMyApps agreed the payment of % did not arrive%') = 1
  and pg_temp.merchant_notices('acme', 'KissMyApps found a payment of % was not received%') = 1
  and pg_temp.try('ada', pg_temp.respond_sql((pg_temp.last_payment('ada')).id, 'confirm')) = '22023 not_answerable'
  and pg_temp.try('owner', pg_temp.withdraw_sql('acme', (pg_temp.last_payment('ada')).id)) = '22023 not_withdrawable',
  'a voided payment is owed again, the program pauses, and both sides hear of it');
select pg_temp.pay('owner', 'acme', 'ada', 500, '{"method":"mobile_money","reference":"OPay 7781"}');
select pg_temp.check((pg_temp.program('acme')).status = 'live'
  and pg_temp.call('ada', pg_temp.respond_sql((pg_temp.last_payment('ada')).id, 'confirm'))->'payments'->0
    @> '{"status":"confirmed","can_confirm":false,"can_report":false}'
  and (pg_temp.last_payment('ada')).confirmed_by = pg_temp.q('ada')
  and pg_temp.try('owner', pg_temp.withdraw_sql('acme', (pg_temp.last_payment('ada')).id)) = '22023 not_withdrawable',
  'paid again and confirmed: a confirmed payment cannot be taken back');
-- A payment recorded by mistake is taken back.
select pg_temp.keep('withdrawn', pg_temp.call('owner', pg_temp.withdraw_sql('acme', (select id from public.program_direct_payments
  where amount_minor = 400))));
select pg_temp.check((select status from public.program_direct_payments where amount_minor = 400) = 'withdrawn'
  and (select withdrawn_by = pg_temp.q('owner') from public.program_direct_payments where amount_minor = 400)
  and pg_temp.dues('ada', now()) @> '{"paid_minor":500,"owed_minor":400,"overdue_minor":0,"due_minor":0}'
  and (pg_temp.program('acme')).status = 'live'
  and pg_temp.notices('ada', 'Lagos Lingo · A payment of % was taken back by the brand') = 1
  and jsonb_array_length(pg_temp.call('ada', 'select public.partner_program_direct()')->'payments') = 2,
  'a payment taken back is owed again (here 4.00, under the minimum, so it carries over); the creator no longer sees it');
select pg_temp.pay('owner', 'acme', 'ada', 400);
select pg_temp.check((pg_temp.program('acme')).status = 'live' and pg_temp.dues('ada', now()) @> '{"owed_minor":0}',
  'and paid once more, nothing is owed');
-- Ben, still in the program, carries his 2.00 over. Once he leaves it is due.
select pg_temp.leave('ben', 'acme');
select pg_temp.check(pg_temp.dues('ben', now()) @> '{"owed_minor":200,"due_minor":200,"overdue_minor":200}'
  and pg_temp.tick() is not null and (pg_temp.program('acme')).status = 'paused',
  'what is under the minimum is due once the creator leaves');
select pg_temp.pay('owner', 'acme', 'ben', 200);
select pg_temp.check((pg_temp.program('acme')).status = 'live', 'paid, and live again');

-- The monthly fee ---------------------------------------------------------------------------------
-- The fees of the four rewards approved three months ago: 20 + 50 + 20 + 20 = 1.10. The tick that
-- paused the program above already wrote the statement, for every fee approved before this month
-- began; it is named after last month.
select pg_temp.check(pg_temp.n('public.program_fee_statements') = 1
  and (pg_temp.statement('acme')).amount_minor = 110 and (pg_temp.statement('acme')).rewards_minor = 1100
  and (pg_temp.statement('acme')).commissions = 4 and (pg_temp.statement('acme')).status = 'due'
  and (pg_temp.statement('acme')).period_end = pg_temp.month(0)
  and (select bool_and(c.fee_statement_id = (pg_temp.statement('acme')).id) from public.program_commissions c
    where c.program_id = (pg_temp.program('acme')).id and c.status = 'approved')
  and pg_temp.merchant_notices('acme', 'KissMyApps fee for % · %') = 1,
  'on the first tick of a month the fees of rewards approved before it go on one statement');
select pg_temp.check(kma_internal.program_fee_statement_write((pg_temp.program('acme')).id, pg_temp.month(0)) is null
  and pg_temp.tick() is not null and pg_temp.n('public.program_fee_statements') = 1,
  'a month has one statement, and a later tick writes no other');
select pg_temp.keep('billing', pg_temp.balance_page('owner', 'acme'));
select pg_temp.check(pg_temp.kept('billing') @> '{"payout_method":"merchant_direct","account":null,
    "direct":{"fee_bps":1000,"card_needed":true,"card":{"brand":"visa","last4":"4242"},"unbilled_fee_minor":0,"pending_fee_minor":0}}'
  and jsonb_array_length(pg_temp.kept('billing')->'direct'->'statements') = 1
  and pg_temp.kept('billing')->'direct'->'statements'->0 @> jsonb_build_object('amount_minor', 110, 'status', 'due',
    'month', to_char(pg_temp.month(-1), 'YYYY-MM'), 'charging', false),
  'the Balance page of a program paid directly shows the card and the fee statements');
select pg_temp.keep('claim1', pg_temp.claim());
select pg_temp.check(jsonb_array_length(pg_temp.kept('claim1')->'topups') = 1
  and pg_temp.kept('claim1')->'topups'->0 @> jsonb_build_object('kind', 'fee', 'amount_minor', 110, 'currency', 'USD',
    'fee_statement_id', (pg_temp.statement('acme')).id, 'fee_month', to_char(pg_temp.month(-1), 'YYYY-MM'))
  and pg_temp.kept('claim1')->'topups'->0->>'lease_token' is not null
  and jsonb_array_length(pg_temp.claim()->'topups') = 0
  and (pg_temp.balance_page('owner', 'acme')->'direct'->'statements'->0->>'charging')::boolean,
  'the balance worker claims the statement as a fee charge to the saved card, once');
select pg_temp.keep('fee_failed', pg_temp.svc('settle_program_topup', jsonb_build_object('topup_id',
  pg_temp.kept('claim1')->'topups'->0->>'topup_id', 'outcome', 'failed', 'failure_code', 'card_declined')));
select pg_temp.check((pg_temp.statement('acme')).status = 'due' and (pg_temp.statement('acme')).attempts = 1
  and (pg_temp.statement('acme')).failure_code = 'card_declined'
  and (pg_temp.statement('acme')).retry_at between now() + interval '23 hours' and now() + interval '25 hours'
  and (pg_temp.account('acme')).topup_failures = 0 and (pg_temp.account('acme')).available_minor = 0
  and pg_temp.merchant_notices('acme', 'The monthly KissMyApps fee could not be charged to your card') = 1
  and jsonb_array_length(pg_temp.claim()->'topups') = 0,
  'a declined charge is tried again after a day, and the merchant hears of it');
-- Seven days after the statement was written it is still due: the program pauses.
update public.program_fee_statements set created_at = now() - interval '8 days' where id = (pg_temp.statement('acme')).id;
select pg_temp.tick();
select pg_temp.check((pg_temp.program('acme')).status = 'paused' and (pg_temp.program('acme')).pause_reason = 'fee_unpaid'
  and pg_temp.try('owner', pg_temp.set_status_sql('acme', 'live')) = '22023 fee_unpaid'
  and pg_temp.call('kma_owner', 'select public.get_admin_program_direct()') @> '{"paused_fee":1,"fees_due_minor_by_currency":{"USD":110}}',
  'a fee still unpaid after seven days pauses the program');
-- A new card is tried at once.
select pg_temp.save_card('acme', 'cus_Lagos', 'pm_LagosMaster', '4444');
select pg_temp.check((pg_temp.statement('acme')).attempts = 0 and (pg_temp.statement('acme')).retry_at is null,
  'a new card clears the wait');
select pg_temp.keep('claim2', pg_temp.claim());
select pg_temp.keep('fee_paid', pg_temp.svc('settle_program_topup', jsonb_build_object('topup_id',
  pg_temp.kept('claim2')->'topups'->0->>'topup_id', 'outcome', 'succeeded', 'payment_intent_id', 'pi_LagosFee',
  'livemode', true, 'amount_minor', 110, 'currency', 'usd', 'customer_id', 'cus_Lagos')));
select pg_temp.check((pg_temp.statement('acme')).status = 'paid' and (pg_temp.statement('acme')).paid_at is not null
  and (pg_temp.statement('acme')).topup_id = (pg_temp.kept('claim2')->'topups'->0->>'topup_id')::uuid
  and (pg_temp.kept('fee_paid')->>'program_resumed')::boolean
  and (pg_temp.program('acme')).status = 'live'
  and (pg_temp.account('acme')).available_minor = 0
  and not exists (select 1 from public.program_balance_entries e where e.account_id = (pg_temp.account('acme')).id)
  and pg_temp.service('select public.program_balance_health()')->>'ledger_mismatches' = '0',
  'the fee is paid with the new card, nothing reaches the merchant''s balance, and the program is live again');
select pg_temp.check(pg_temp.svc('settle_program_topup', jsonb_build_object('topup_id',
    pg_temp.kept('claim2')->'topups'->0->>'topup_id', 'outcome', 'succeeded', 'payment_intent_id', 'pi_LagosFee',
    'livemode', true, 'amount_minor', 110, 'currency', 'usd', 'customer_id', 'cus_Lagos'))->>'changed' = 'false'
  and jsonb_array_length(pg_temp.claim()->'topups') = 0,
  'the same charge settled twice changes nothing, and nothing is left to charge');
-- Fees under 0.50 wait for a later month.
select pg_temp.visit('p5', 'ada', now() - interval '2 hours');
select pg_temp.event('e6', 'p5', 'signup_completed', now() - interval '30 minutes');
select pg_temp.tick();
select pg_temp.hold_passes('e6');
select pg_temp.tick();
select pg_temp.approved_at('e6', pg_temp.month(-1) + interval '2 days');
select pg_temp.check(kma_internal.program_fee_statement_write((pg_temp.program('acme')).id, pg_temp.month(1)) is null
  and (pg_temp.com('e6')).fee_statement_id is null
  and (pg_temp.balance_page('owner', 'acme')->'direct'->>'unbilled_fee_minor')::bigint = 20,
  'a fee under 0.50 is carried to a later statement');

-- What the front ends read ------------------------------------------------------------------------
select pg_temp.capture('workspace_program_direct.owner', pg_temp.direct('owner', 'acme'));
select pg_temp.capture('workspace_program_direct.analyst', pg_temp.direct('analyst', 'acme'));
select pg_temp.capture('workspace_program_direct.balance_program', pg_temp.direct('rival_owner', 'rival'));
select pg_temp.capture('workspace_program_direct.late', pg_temp.kept('direct_late'));
select pg_temp.capture('workspace_program_balance.direct', pg_temp.balance_page('owner', 'acme'));
select pg_temp.capture('workspace_program_get.direct', pg_temp.state('owner', 'acme'));
select pg_temp.capture('workspace_program_get.direct_draft', pg_temp.kept('form'));
select pg_temp.capture('partner_program_direct.ada', pg_temp.call('ada', 'select public.partner_program_direct()'));
select pg_temp.capture('partner_program_direct.empty', pg_temp.call('cy', 'select public.partner_program_direct()'));
select pg_temp.capture('partner_save_payment_details.saved', pg_temp.kept('details'));
select pg_temp.capture('get_admin_program_direct.reports', pg_temp.kept('admin_report'));
select pg_temp.capture('get_admin_program_direct.now', pg_temp.call('kma_owner', 'select public.get_admin_program_direct()'));
select pg_temp.capture('marketplace_programs.direct_card', pg_temp.card((pg_temp.program('acme')).slug));
select pg_temp.check(pg_temp.books(), 'at the end, no direct reward reached a balance or KissMyApps'' payouts');
select set_config('request.jwt.claims', '', true);

select 'ok ' || count(*) || ' program direct payout assertions' from direct_assertions;
rollback;
