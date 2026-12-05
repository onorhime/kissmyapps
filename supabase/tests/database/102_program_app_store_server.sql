-- Provider-free test of App Store purchases sent by the merchant's own server. SpeakSix has no
-- RevenueCat or Adapty: its server checks each App Store purchase and posts Apple's signed
-- transaction to KissMyApps, whose program-store-webhook function checks Apple's signature and
-- passes the plain event to record_program_store_event (played here by the service role). The
-- merchant connects "App Store, sent by your server" in the console with the app's bundle ID and
-- Apple's commission. A purchase is matched to the person the app identified with the same user
-- ID and their creator click; Apple's cut is taken at the connection's rate; a price in another
-- currency is converted at the reference rate of its day; a first payment after a free trial
-- counts the window back from the trial's start; a refund takes the commission back. RevenueCat
-- connections answer as before.
begin;
set local time zone 'UTC';
create temporary table commission_assertions(label text);
create temporary table qa(key text primary key, value text);
create temporary table answers(event text primary key, v jsonb);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'App Store server assertion failed: %', label; end if;
  insert into commission_assertions values (label);
end $$;
create function pg_temp.q(k text) returns uuid language sql as $$ select value::uuid from qa where key = k $$;
create function pg_temp.t(k text) returns text language sql as $$ select value from qa where key = k $$;
-- Signs in. KissMyApps staff (kma_...) get a session that used their sign-in credentials.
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
-- The same with nobody signed in, as one of the API roles.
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
-- Runs one statement the way an edge function does: as the service role, nobody signed in.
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
-- Prints one function result as the front ends receive it (kept by KMA_DB_TEST_OUTPUT).
create function pg_temp.capture(name text, result jsonb) returns text language sql as $$
  select 'capture ' || name || ' ' || result::text
$$;
-- What the end of the writing transaction does: the deferred commission triggers run.
create function pg_temp.flush() returns void language plpgsql as $$
begin
  set constraints all immediate;
  set constraints all deferred;
end $$;
create function pg_temp.ago(p interval) returns timestamptz language sql as $$
  select date_trunc('second', now()) - p
$$;
create function pg_temp.epoch(p_at timestamptz) returns bigint language sql as $$
  select extract(epoch from p_at)::bigint
$$;
-- Counts rows as they are now, also inside a statement that changed them earlier.
create function pg_temp.n(rows_of text) returns bigint language plpgsql as $$
declare result bigint;
begin
  execute 'select count(*) from ' || rows_of into result;
  return result;
end $$;

-- Programs -------------------------------------------------------------------------------------
create function pg_temp.program(workspace text) returns public.affiliate_programs language sql as $$
  select p from public.affiliate_programs p where workspace_id = pg_temp.q(workspace)
$$;
create function pg_temp.connect(workspace text, account text, business text) returns void language plpgsql as $$
declare v_business uuid;
begin
  insert into public.merchant_businesses(business_name, email, created_by, workspace_id)
  select business, 'billing@' || workspace || '.example', w.created_by, w.id
  from public.analytics_workspaces w where w.id = pg_temp.q(workspace) returning id into v_business;
  insert into public.merchant_connections(merchant_id, platform_account_id, livemode, account_id, status, business_name,
    country, charges_enabled, details_submitted, confirmed_at, verified_at)
  values (v_business, 'acct_KMAPlatform', true, account, 'active', business, 'GB', true, true, now(), now());
end $$;
create function pg_temp.save(who text, workspace text, input jsonb) returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_save(%L, %L)', pg_temp.q(workspace),
    input || case when (pg_temp.program(workspace)).id is null then '{}'::jsonb
      else jsonb_build_object('revision', (pg_temp.program(workspace)).revision) end))
$$;
create function pg_temp.read_agreement(who text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_mark_agreement_read(%L, %L)', pg_temp.q(workspace),
    pg_temp.call(who, format('select public.workspace_program_agreement(%L)', pg_temp.q(workspace)))->>'sha256'))
$$;
create function pg_temp.submit_sql(workspace text) returns text language sql as $$
  select format('select public.workspace_program_submit(%L, %s)', pg_temp.q(workspace), (pg_temp.program(workspace)).revision)
$$;
create function pg_temp.approve_sql(workspace text) returns text language sql as $$
  select format('select public.review_admin_program(%L)',
    jsonb_build_object('program_id', (pg_temp.program(workspace)).id, 'decision', 'approve'))
$$;
-- The merchant saves the form, reads the agreement and publishes; KissMyApps approves a
-- first listing. On a live program this publishes the next version of the terms.
create function pg_temp.publish(who text, workspace text, input jsonb) returns void language plpgsql as $$
begin
  perform pg_temp.save(who, workspace, input);
  perform pg_temp.read_agreement(who, workspace);
  perform pg_temp.call(who, pg_temp.submit_sql(workspace));
  if (pg_temp.program(workspace)).status = 'in_review' then
    perform pg_temp.call('kma_owner', pg_temp.approve_sql(workspace));
  end if;
end $$;
create function pg_temp.state(workspace text) returns text language sql as $$
  select p.status || coalesce(':' || p.pause_reason, '') from pg_temp.program(workspace) p
$$;

-- Creators ---------------------------------------------------------------------------------------
create function pg_temp.join(creator text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(creator, format('select public.partner_program_join(%L)', jsonb_build_object(
    'slug', p.slug, 'terms_version', t.version, 'agreement_sha256', t.agreement_sha256)))
  from pg_temp.program(workspace) p
  join public.affiliate_program_terms t on t.program_id = p.id and t.version = p.live_terms_version
$$;
create function pg_temp.member(creator text, workspace text) returns public.affiliate_program_members language sql as $$
  select m from public.affiliate_program_members m
  where m.program_id = (pg_temp.program(workspace)).id and m.affiliate_id = pg_temp.q('creator_' || creator)
$$;
-- A visitor opens the creator's link: the click id the redirect function gets back.
create function pg_temp.click(creator text, workspace text) returns text language plpgsql as $$
declare
  v_slug text;
  v_code text;
  result text;
begin
  select a.slug, l.public_code into v_slug, v_code
  from public.affiliate_links l join public.affiliates a on a.id = l.affiliate_id
  where l.id = (pg_temp.member(creator, workspace)).main_link_id;
  perform set_config('request.jwt.claims', '', true);
  set local role service_role;
  select r.click_id into result from public.register_tracking_click(v_slug, v_code, '{}'::jsonb) r;
  reset role;
  return result;
exception when others then
  reset role;
  raise;
end $$;

-- Balances (fixtures: the balance functions belong to another migration) ----------------------
create function pg_temp.account(workspace text) returns public.program_balance_accounts language sql as $$
  select a from public.program_balance_accounts a where a.program_id = (pg_temp.program(workspace)).id
$$;
create function pg_temp.available(workspace text) returns bigint language sql as $$
  select a.available_minor from public.program_balance_accounts a where a.program_id = (pg_temp.program(workspace)).id
$$;
create function pg_temp.open_account(workspace text) returns void language sql as $$
  insert into public.program_balance_accounts(program_id, workspace_id, currency)
  select p.id, p.workspace_id, 'USD' from pg_temp.program(workspace) p
$$;
-- A deposit that Stripe confirmed.
create function pg_temp.fund(workspace text, amount bigint) returns void language plpgsql as $$
declare v_topup uuid;
begin
  insert into public.program_topups(account_id, kind, amount_minor, currency, status, settled_at)
  values ((pg_temp.account(workspace)).id, 'deposit', amount, 'USD', 'succeeded', now()) returning id into v_topup;
  perform kma_internal.program_balance_post((pg_temp.account(workspace)).id, 'deposit', amount, v_topup);
  -- What settle_program_topup does next: owed commissions are paid first.
  perform kma_internal.program_commission_fund((pg_temp.account(workspace)).id);
end $$;
create function pg_temp.money(enabled boolean) returns void language sql as $$
  update public.platform_settings set program_money_enabled = enabled where singleton
$$;

-- Sales ------------------------------------------------------------------------------------------
create function pg_temp.com(k text) returns public.program_commissions language sql as $$
  select c from public.program_commissions c where c.sale_id = pg_temp.q(k)
$$;
-- A sale's commission in one word: none, not_earned:<reason>, or <status> <commission>+<fee>.
create function pg_temp.c(k text) returns text language sql as $$
  select coalesce((select case when c.status = 'not_earned' then 'not_earned:' || c.reason
      else c.status || ' ' || c.amount_minor || '+' || c.fee_minor end
    from public.program_commissions c where c.sale_id = pg_temp.q(k)), 'none')
$$;
-- The books: every balance is the sum of its entries and each entry carries the running
-- total; no commission or fee ever took a balance below zero; every commission agrees with
-- its entries on both ledgers; what a merchant paid in is what is available plus what
-- commissions hold or have passed on. Since 20261122104000_program_refund_recovery.sql a
-- commission also holds what a refund after a payout still owes back (recovery_due_minor),
-- and per creator and program that is exactly how far the creator's sum is below zero.
create function pg_temp.books() returns boolean language sql as $$
  select (select coalesce(bool_and(a.available_minor = coalesce((select sum(e.amount_minor)
        from public.program_balance_entries e where e.account_id = a.id), 0)), true)
      from public.program_balance_accounts a)
    and not exists (select 1 from public.program_balance_entries e
      where e.kind in ('commission_reserved', 'fee_reserved') and e.available_after_minor < 0)
    and (select coalesce(bool_and((case when c.status = 'owed' then 0 else -(c.amount_minor + c.fee_minor + c.recovery_due_minor) end)
          = coalesce((select sum(e.amount_minor) from public.program_balance_entries e where e.commission_id = c.id), 0)
        and (case when c.status = 'approved' then c.amount_minor else 0 end) = coalesce((select sum(e.amount_minor)
          from public.program_creator_entries e where e.commission_id = c.id), 0)
        and (c.status in ('owed', 'held', 'approved') or c.amount_minor + c.fee_minor = 0)), true)
      from public.program_commissions c)
    and (select coalesce(bool_and(a.available_minor = coalesce((select sum(e.amount_minor)
          from public.program_balance_entries e where e.account_id = a.id and e.topup_id is not null), 0)
        - coalesce((select sum(c.amount_minor + c.fee_minor + c.recovery_due_minor) from public.program_commissions c
          where c.program_id = a.program_id and c.status <> 'owed'), 0)), true)
      from public.program_balance_accounts a)
    and not exists (select 1 from public.program_creator_entries e group by e.affiliate_id, e.program_id
      having greatest(-sum(e.amount_minor), 0) <> (select coalesce(sum(c.recovery_due_minor), 0) from public.program_commissions c
        where c.affiliate_id = e.affiliate_id and c.program_id = e.program_id))
$$;

-- The worker's calls, for the sales that go through the real functions ------------------------
-- The reference a worker holds for a receipt; leases it first, the way a claim does.
create function pg_temp.ref(p_event text) returns jsonb language plpgsql as $$
declare v_lease uuid;
begin
  update public.merchant_payment_events
    set lease_until = clock_timestamp() + interval '2 minutes', lease_token = gen_random_uuid(),
      process_attempts = process_attempts + 1
    where event_id = p_event and processed_at is null and lease_token is null;
  select lease_token into v_lease from public.merchant_payment_events where event_id = p_event;
  return jsonb_build_object('platform_account_id', 'acct_KMAPlatform', 'event_id', p_event, 'lease_token', v_lease);
end $$;
-- A disposable test cluster made without UTF-8 cannot run normalize(), which the readable
-- link address uses. On such a cluster (and only inside this rolled-back transaction) the
-- same rule runs without it.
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
-- The webhook's call for one forwarded transaction: Apple's fields as program-store-webhook
-- reads them, and the connection's header hash. Returns the answer, or the SQLSTATE and DETAIL.
create function pg_temp.apple(header text, fields jsonb) returns jsonb language plpgsql as $$
declare
  v jsonb;
  reason text;
begin
  v := pg_temp.service(format('select public.record_program_store_event(%L)', jsonb_build_object(
    'header_sha256', encode(extensions.digest(header, 'sha256'), 'hex'), 'provider', 'app_store_server',
    'type', 'initial_purchase', 'environment', 'production', 'store', 'app_store', 'aliases', '[]'::jsonb,
    'bundle_id', 'com.speaksix.app', 'currency', 'USD', 'amount_minor', 999, 'tax_minor', null,
    'store_fee_minor', null, 'usd', null, 'refunded_minor', null, 'product_id', 'com.speaksix.monthly',
    'purchased_at', pg_temp.epoch(pg_temp.ago('1 day'))) || fields));
  perform pg_temp.flush();
  if v->>'sale_id' is not null and fields ? 'transaction_id' then
    insert into qa values ('sale_' || (fields->>'transaction_id'), v->>'sale_id') on conflict (key) do nothing;
  end if;
  return v;
exception when others then
  get stacked diagnostics reason = pg_exception_detail;
  return jsonb_build_object('error', btrim(sqlstate || ' ' || coalesce(reason, '')));
end $$;
-- A sale's commission by its store transaction.
create function pg_temp.tx(transaction_id text) returns text language sql as $$
  select pg_temp.c('sale_' || transaction_id)
$$;
create function pg_temp.sale_of(transaction_id text) returns public.program_sales language sql as $$
  select s from public.program_sales s where s.id = pg_temp.q('sale_' || transaction_id)
$$;
-- A person the app identified with a user ID, whose session carries a creator click made then.
-- (Clicks are append-only, so the click is the row the redirect leaves, written at that moment.)
create function pg_temp.person(user_id text, creator text, clicked timestamptz) returns void language plpgsql as $$
declare
  v_person uuid;
  v_click text := encode(extensions.digest(user_id, 'sha256'), 'hex');
begin
  insert into public.clicks(public_click_id, affiliate_link_id, affiliate_id, product_id, funnel_id,
      destination_url_snapshot, occurred_at, created_at, is_bot)
    select left(v_click, 48), l.id, l.affiliate_id, l.product_id, l.funnel_id, 'https://speaksix.com/start', clicked, clicked, false
    from public.affiliate_links l where l.id = (pg_temp.member(creator, 'acme')).main_link_id;
  insert into public.analytics_people(project_id, distinct_id, environment, first_seen, last_seen)
    values (pg_temp.q('acme_project'), user_id, 'production', clicked, clicked) returning id into v_person;
  insert into public.analytics_sessions(project_id, person_id, session_key, environment, started_at, ended_at,
      platform, creator_click)
    values (pg_temp.q('acme_project'), v_person, 'sess-' || user_id, 'production', clicked, clicked, 'ios', left(v_click, 48));
end $$;
create function pg_temp.connections(who text, workspace text) returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_store_connections(%L)', pg_temp.q(workspace)))
$$;
create function pg_temp.create_sql(workspace text, provider text, bundle text, fee integer) returns text language sql as $$
  select format('select public.workspace_store_connection_create(p_workspace_id => %L, p_project_id => %L, p_provider => %L%s)',
    pg_temp.q(workspace), pg_temp.q(workspace || '_project'), provider,
    case when bundle is null and fee is null then ''
      else format(', p_bundle_id => %L, p_store_fee_bps => %s', bundle, coalesce(fee::text, 'null')) end)
$$;
grant all on qa, commission_assertions, answers to anon, authenticated, service_role;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- People ---------------------------------------------------------------------------------------
insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data) values
  ('f9900000-0000-4000-8000-000000000001', 'owner@speaksix.com', now(), '{"company":"SpeakSix"}'),
  ('f9900000-0000-4000-8000-000000000002', 'owner@rival.co', now(), '{"company":"Rival"}'),
  ('f9900000-0000-4000-8000-000000000003', 'owner@fresh.co', now(), '{"company":"Fresh"}'),
  ('f9900000-0000-4000-8000-000000000011', 'owner@kissmyapps.dev', now(), '{}'),
  ('f9900000-0000-4000-8000-000000000021', 'ada@creators.example', now(), '{}'),
  ('f9900000-0000-4000-8000-000000000022', 'ben@creators.example', now(), '{}');
insert into qa values
  ('owner', 'f9900000-0000-4000-8000-000000000001'), ('rival_owner', 'f9900000-0000-4000-8000-000000000002'),
  ('fresh_owner', 'f9900000-0000-4000-8000-000000000003'), ('kma_owner', 'f9900000-0000-4000-8000-000000000011'),
  ('ada', 'f9900000-0000-4000-8000-000000000021'), ('ben', 'f9900000-0000-4000-8000-000000000022'),
  ('creator_ada', 'fa900000-0000-4000-8000-000000000001'), ('creator_ben', 'fa900000-0000-4000-8000-000000000002');
insert into public.admin_users(user_id, role) values (pg_temp.q('kma_owner'), 'owner');
insert into public.affiliates(id, public_name, slug, status) values
  (pg_temp.q('creator_ada'), 'Ada Okafor', 'ada-okafor', 'active'),
  (pg_temp.q('creator_ben'), 'Ben Creator', 'ben-creator', 'active');
insert into public.affiliate_users(affiliate_id, user_id, role, active, activation_pending, activated_at) values
  (pg_temp.q('creator_ada'), pg_temp.q('ada'), 'owner', true, false, now()),
  (pg_temp.q('creator_ben'), pg_temp.q('ben'), 'owner', true, false, now());
insert into public.platform_settings(singleton, tracking_base_url, tracking_enabled) values (true, 'https://go.kissmyapps.dev', true)
  on conflict (singleton) do update set tracking_base_url = excluded.tracking_base_url, tracking_enabled = true,
    program_money_enabled = false, program_fee_bps = 1000, program_min_deposit_minor = 5000;

select pg_temp.sign_in('owner');
insert into qa select 'acme', public.analytics_bootstrap()->'workspaces'->0->>'id';
select pg_temp.sign_in('rival_owner');
insert into qa select 'rival', public.analytics_bootstrap()->'workspaces'->0->>'id';
select pg_temp.sign_in('fresh_owner');
insert into qa select 'fresh', public.analytics_bootstrap()->'workspaces'->0->>'id';
select set_config('request.jwt.claims', '', true);
select pg_temp.sign_in('owner');
insert into qa select 'acme_project', public.analytics_create_project(pg_temp.q('acme'), 'SpeakSix', array['ios'], 'UTC')->'project'->>'id';
select set_config('request.jwt.claims', '', true);
select pg_temp.connect('acme', 'acct_SpeakSix', 'SpeakSix Ltd');

-- SpeakSix pays 20% of the first Premium payment; anything else in the app earns nothing --------
select pg_temp.publish('owner', 'acme', '{"name":"SpeakSix","category":"education","tagline":"Speak English in six weeks.",
  "landing_url":"https://speaksix.com/start","commission_type":"percent","commission_rate_bps":2000,
  "commission_duration":"first_payment","products":[
    {"name":"SpeakSix Premium","codes":["com.speaksix.weekly","com.speaksix.monthly","com.speaksix.annual"],
      "commission_type":"percent","commission_rate_bps":2000,"commission_duration":"first_payment"},
    {"name":"English Speaking Marathon","codes":["marathon"],"commission_type":"percent","commission_rate_bps":3000,
      "commission_duration":"first_payment"}]}');
select pg_temp.check(pg_temp.join('ada', 'acme')->'membership'->>'status' = 'active', 'Ada joins SpeakSix');
update public.affiliate_program_members set activated_at = pg_temp.ago('500 days');
update public.affiliate_programs set first_published_at = pg_temp.ago('400 days') where id = (pg_temp.program('acme')).id;
select from pg_temp.money(true);
select from pg_temp.open_account('acme');
select from pg_temp.fund('acme', 100000);

-- The console -------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.try('owner', pg_temp.create_sql('acme', s.provider, s.bundle, s.fee)) = s.code, s.label)
from (values
  ('app_store_server', null, 1500, '22023 invalid_bundle_id', 'the App Store connection needs the app''s bundle ID'),
  ('app_store_server', 'com speaksix', 1500, '22023 invalid_bundle_id', 'a bundle ID with a space is refused'),
  ('app_store_server', 'com.speaksix.app', null, '22023 invalid_store_fee', 'Apple''s commission must be chosen'),
  ('app_store_server', 'com.speaksix.app', 2000, '22023 invalid_store_fee', 'Apple''s commission is 15% or 30%'),
  ('revenuecat', 'com.speaksix.app', 1500, '22023 invalid_input', 'RevenueCat takes no bundle ID or fee'),
  ('play', null, null, '22023 invalid_provider', 'an unknown tool is refused')) s(provider, bundle, fee, code, label);
insert into qa select 'apple_made', pg_temp.call('owner', pg_temp.create_sql('acme', 'app_store_server', 'com.speaksix.app', 1500))::text;
insert into qa select 'apple_header', (pg_temp.t('apple_made')::jsonb)->>'header_value';
insert into qa select 'rc_made', pg_temp.call('owner', pg_temp.create_sql('acme', 'revenuecat', null, null))::text;
select pg_temp.check((select m->>'provider' = 'app_store_server' and m->>'bundle_id' = 'com.speaksix.app'
    and (m->>'store_fee_bps')::int = 1500 and m->>'webhook_url' like '%/functions/v1/program-store-webhook/app_store_server'
    and m->>'header_value' ~ '^Bearer [A-Za-z0-9_-]{16,128}={0,2}$'
    from (select pg_temp.t('apple_made')::jsonb m) x)
  and (select c.header_sha256 = encode(extensions.digest(pg_temp.t('apple_header'), 'sha256'), 'hex')
    from public.program_store_connections c where c.provider = 'app_store_server'),
  'connecting shows the address and the header value once, with the bundle ID and Apple''s commission; only the hash is kept');
select pg_temp.check((select jsonb_agg(c->>'provider' order by c->>'provider') = '["app_store_server","revenuecat"]'
    and bool_and((c->>'provider' = 'app_store_server') = (c ? 'bundle_id' and c ? 'store_fee_bps'))
    and bool_and(not (c ? 'header_value'))
    from jsonb_array_elements(pg_temp.connections('owner', 'acme')->'connections') c)
  and (select array_agg(k order by k) from jsonb_object_keys(pg_temp.t('rc_made')::jsonb) k) = array['created_at', 'events_30d',
    'header_value', 'id', 'ignored_30d', 'last_event_at', 'project_id', 'project_name', 'provider', 'sales_30d', 'status', 'webhook_url'],
  'the list names the bundle ID and the fee for the App Store only; a RevenueCat answer has exactly the keys it always had');
-- The captured answers carry a placeholder in place of the random header value.
select pg_temp.capture('workspace_store_connection_create.app_store_server',
  pg_temp.t('apple_made')::jsonb || jsonb_build_object('header_value', 'Bearer ' || repeat('K', 43)));
select pg_temp.capture('workspace_store_connections.app_store', pg_temp.connections('owner', 'acme'));
select pg_temp.check(pg_temp.try('owner', pg_temp.create_sql('acme', 'app_store_server', 'com.speaksix.app', 3000))
    = '22023 already_connected',
  'one App Store connection per app');

-- Purchases ---------------------------------------------------------------------------------------
-- Lena clicked Ada's link 10 days ago and subscribed to Premium yesterday.
select pg_temp.person('speaksix-user-lena', 'ada', pg_temp.ago('10 days'));
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000001","event_id":"2000000000000001",
    "app_user_id":"speaksix-user-lena","bundle_id":"com.other.app"}')->>'error' = '22023 wrong_app'
  and pg_temp.n('public.program_store_events') = 0,
  'a transaction of another app is refused and nothing is stored');
select pg_temp.check(pg_temp.apple('Bearer ' || repeat('Z', 43), '{"transaction_id":"2000000000000001","event_id":"2000000000000001"}')->>'error'
    = '28000',
  'an unknown header is refused');
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000001","event_id":"2000000000000001",
    "original_transaction_id":"2000000000000001","app_user_id":"speaksix-user-lena"}')->>'outcome' = 'sale',
  'Lena''s first Premium payment is a sale');
select pg_temp.check((select s.source = 'app_store_server' and s.store = 'app_store' and s.amount_minor = 999 and s.currency = 'USD'
      and s.tax_minor is null and s.store_fee_minor = 150 and s.match_source = 'app_user' and s.affiliate_id = pg_temp.q('creator_ada')
      and s.store_product_id = 'com.speaksix.monthly'
    from pg_temp.sale_of('2000000000000001') s)
  and pg_temp.tx('2000000000000001') = 'held 169+16'
  and (pg_temp.com('sale_2000000000000001')).product_name = 'SpeakSix Premium',
  'Apple''s 15% comes off and no tax: Ada earns 20% of $8.49 at the Premium rate, rounded down');
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000001","event_id":"2000000000000001",
    "original_transaction_id":"2000000000000001","app_user_id":"speaksix-user-lena"}')->>'duplicate' = 'true',
  'the same transaction sent twice is one sale');
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), jsonb_build_object('transaction_id', '2000000000000002',
    'event_id', '2000000000000002', 'original_transaction_id', '2000000000000001', 'type', 'renewal',
    'app_user_id', 'speaksix-user-lena', 'purchased_at', pg_temp.epoch(pg_temp.ago('1 hour'))))->>'outcome' = 'sale'
  and (pg_temp.sale_of('2000000000000002')).match_source = 'subscription'
  and pg_temp.tx('2000000000000002') = 'not_earned:outside_duration',
  'her renewal follows the first sale and earns nothing more at a first-payment rate');
-- A lesson pack she bought is not on the list.
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000003","event_id":"2000000000000003",
    "app_user_id":"speaksix-user-lena","product_id":"com.speaksix.lessons10","amount_minor":499}')->>'outcome' = 'sale'
  and pg_temp.tx('2000000000000003') = 'not_earned:product_not_in_program',
  'a lesson pack is recorded and earns nothing, since the program does not list it');
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000004","event_id":"2000000000000004",
    "app_user_id":"speaksix-user-lena","environment":"sandbox"}')->>'outcome' = 'ignored_sandbox',
  'a sandbox purchase is ignored');

-- A free trial ------------------------------------------------------------------------------------
-- Omar clicked 35 days ago, started a 7-day trial 8 days ago, and paid yesterday.
select pg_temp.person('speaksix-user-omar', 'ada', pg_temp.ago('35 days'));
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), jsonb_build_object('transaction_id', '2000000000000011',
    'event_id', '2000000000000011', 'original_transaction_id', '2000000000000010', 'type', 'renewal',
    'app_user_id', 'speaksix-user-omar', 'started_at', pg_temp.epoch(pg_temp.ago('8 days'))))->>'outcome' = 'sale'
  and pg_temp.tx('2000000000000011') = 'held 169+16',
  'a first payment after a trial counts the 30-day window back from the trial''s start');
-- Pia clicked 35 days ago too, but her purchase says nothing of a trial.
select pg_temp.person('speaksix-user-pia', 'ada', pg_temp.ago('35 days'));
insert into answers select 'pia', pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000021",
  "event_id":"2000000000000021","app_user_id":"speaksix-user-pia"}');
select pg_temp.check((select v->>'outcome' = 'unmatched_creator' from answers where event = 'pia')
  and (select e.retry_input->>'bundle_id' = 'com.speaksix.app' and e.retry_input ? 'started_at'
    from public.program_store_events e where e.event_id = '2000000000000021'),
  'without a trial the window ends at the payment: a 35-day-old click earns nothing, and the retry keeps the bundle ID');
-- Quinn's subscription started 60 days ago: too long ago to be this payment's trial.
select pg_temp.person('speaksix-user-quinn', 'ada', pg_temp.ago('35 days'));
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), jsonb_build_object('transaction_id', '2000000000000031',
    'event_id', '2000000000000031', 'original_transaction_id', '2000000000000030', 'type', 'renewal',
    'app_user_id', 'speaksix-user-quinn', 'started_at', pg_temp.epoch(pg_temp.ago('60 days'))))->>'outcome' = 'unmatched_creator',
  'a start more than 31 days before the payment is not taken for a trial');

-- Another currency ----------------------------------------------------------------------------------
-- 1 EUR = 1.10 USD = 6.05 BRL on the day; no rate for TRY.
insert into public.attribution_fx_rates(currency, day, per_eur) values
  ('USD', (pg_temp.ago('1 day') at time zone 'UTC')::date, 1.10), ('BRL', (pg_temp.ago('1 day') at time zone 'UTC')::date, 6.05);
select pg_temp.person('speaksix-user-rui', 'ada', pg_temp.ago('5 days'));
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000041","event_id":"2000000000000041",
    "app_user_id":"speaksix-user-rui","currency":"BRL","amount_minor":5490}')->>'outcome' = 'sale'
  and (select s.currency = 'USD' and s.amount_minor = 998 and s.store_fee_minor = 150 from pg_temp.sale_of('2000000000000041') s)
  and pg_temp.tx('2000000000000041') = 'held 169+16',
  'R$54.90 is $9.98 at the day''s reference rate; Apple''s cut and the commission follow in dollars');
select pg_temp.person('speaksix-user-sel', 'ada', pg_temp.ago('5 days'));
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000051","event_id":"2000000000000051",
    "app_user_id":"speaksix-user-sel","currency":"TRY","amount_minor":34999}')->>'outcome' = 'sale'
  and (select s.currency = 'TRY' and s.amount_minor = 34999 from pg_temp.sale_of('2000000000000051') s)
  and pg_temp.tx('2000000000000051') = 'not_earned:currency_mismatch',
  'with no rate for the day the price stays as it was and earns nothing, as before');

-- A refund ----------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000001","event_id":"2000000000000001:refund",
    "type":"refund","app_user_id":"speaksix-user-lena","amount_minor":null,"refunded_minor":999}')->>'outcome' = 'refund'
  and (pg_temp.sale_of('2000000000000001')).refunded_minor = 999
  and pg_temp.tx('2000000000000001') like 'reversed %',
  'Apple''s refund of Lena''s payment takes the commission back');
select pg_temp.check(pg_temp.apple(pg_temp.t('apple_header'), '{"transaction_id":"2000000000000041","event_id":"2000000000000041:refund",
    "type":"refund","currency":"BRL","amount_minor":null,"refunded_minor":5490}')->>'outcome' = 'refund'
  and (pg_temp.sale_of('2000000000000041')).refunded_minor = 998,
  'a refund in reais of a sale kept in dollars refunds the whole sale');

-- The books and the doors -----------------------------------------------------------------------------
select pg_temp.check(pg_temp.books(), 'every commission agrees with the balance');
select pg_temp.check((select c.events_count = 11 and c.sales_count = 6 from public.program_store_connections c
    where c.provider = 'app_store_server'),
  'the connection counts what it received and the sales it made');
select pg_temp.check(not has_function_privilege('authenticated', 'kma_internal.program_store_click_since(uuid,uuid,timestamptz,timestamptz)', 'execute')
  and not has_function_privilege('service_role', 'kma_internal.program_store_click_since(uuid,uuid,timestamptz,timestamptz)', 'execute')
  and has_function_privilege('authenticated', 'public.workspace_store_connection_create(uuid,uuid,text,text,integer)', 'execute')
  and not has_function_privilege('anon', 'public.workspace_store_connection_create(uuid,uuid,text,text,integer)', 'execute')
  and not exists (select 1 from pg_proc p where p.proname = 'workspace_store_connection_create' and p.pronargs = 3),
  'the new helper is closed to the API roles; connecting is for signed-in members, through one function');

select 'ok ' || count(*) || ' app store server assertions' from commission_assertions;
rollback;
