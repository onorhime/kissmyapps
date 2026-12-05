-- Provider-free test of Google Play purchases reported by Google itself. SpeakSix connects
-- "Google Play" in the console with the app's package name and its service account's JSON key;
-- Google's notifications reach program-store-webhook through Pub/Sub, which reads each purchase
-- and its order from Google's API and passes the plain event to record_program_store_event
-- (played here by the service role). Google's order gives the tax and the merchant's revenue, so
-- its cut is what lies between. A purchase two tools report (Google and RevenueCat) is one sale,
-- a refund finds it whichever tool sent it, and every store connection's payments count as the
-- app's revenue (attribution ROI).
begin;
set local time zone 'UTC';
create temporary table commission_assertions(label text);
create temporary table qa(key text primary key, value text);
create temporary table answers(event text primary key, v jsonb);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Google Play assertion failed: %', label; end if;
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
-- The webhook's call for one Google Play event: the order as program-store-webhook reads it from
-- Google, and the connection's hash. Returns the answer, or the SQLSTATE and DETAIL.
create function pg_temp.google(header text, fields jsonb) returns jsonb language plpgsql as $$
declare
  v jsonb;
  reason text;
begin
  v := pg_temp.service(format('select public.record_program_store_event(%L)', pg_temp.google_body(header, fields)));
  perform pg_temp.flush();
  if v->>'sale_id' is not null and fields ? 'transaction_id' then
    insert into qa values ('sale_' || (fields->>'transaction_id'), v->>'sale_id') on conflict (key) do nothing;
  end if;
  return v;
exception when others then
  get stacked diagnostics reason = pg_exception_detail;
  return jsonb_build_object('error', btrim(sqlstate || ' ' || coalesce(reason, '')));
end $$;
create function pg_temp.google_body(header text, fields jsonb) returns jsonb language sql as $$
  select jsonb_build_object(
    'header_sha256', encode(extensions.digest(header, 'sha256'), 'hex'), 'provider', 'google_play',
    'type', 'initial_purchase', 'environment', 'production', 'store', 'play_store', 'aliases', '[]'::jsonb,
    'package_name', 'com.speaksix.app', 'currency', 'USD', 'amount_minor', 999, 'tax_minor', 83,
    'store_fee_minor', 137, 'usd', null, 'refunded_minor', null, 'product_id', 'com.speaksix.monthly',
    'purchased_at', pg_temp.epoch(pg_temp.ago('1 day'))) || fields
$$;
-- The same body for the project's revenue (attribution ROI), as the webhook sends it next.
create function pg_temp.revenue(header text, provider text, fields jsonb) returns jsonb language sql as $$
  select pg_temp.service(format('select public.attribution_store_revenue(%L)',
    pg_temp.google_body(header, fields) || jsonb_build_object('provider', provider)))
$$;
-- A RevenueCat call for the same app, as the webhook normalizes it.
create function pg_temp.rc(header text, fields jsonb) returns jsonb language plpgsql as $$
declare
  v jsonb;
  reason text;
begin
  v := pg_temp.service(format('select public.record_program_store_event(%L)', (pg_temp.google_body(header, fields)
    - 'package_name') || jsonb_build_object('provider', 'revenuecat')));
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
-- A service account key as Google Cloud downloads it. The private key is made here, plain and
-- of the right shape; nothing signs with it in this test.
create function pg_temp.key_file(email text) returns jsonb language sql as $$
  select jsonb_build_object('type', 'service_account', 'project_id', 'speaksix-play', 'client_email', email,
    'private_key_id', repeat('a', 40), 'client_id', '100000000000000000001',
    'private_key', repeat('-', 5) || 'BEGIN PRIVATE KEY' || repeat('-', 5) || E'\n'
      || repeat(repeat('A', 64) || E'\n', 6) || repeat('-', 5) || 'END PRIVATE KEY' || repeat('-', 5) || E'\n')
$$;
create function pg_temp.create_sql(workspace text, package text, key_file jsonb) returns text language sql as $$
  select format('select public.workspace_store_connection_create_google_play(%L, %L, %L, %L)',
    pg_temp.q(workspace), pg_temp.q(workspace || '_project'), package, key_file)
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

select pg_temp.sign_in('owner');
select public.attribution_enable(pg_temp.q('acme_project'), 'speaksix-revenue');
select set_config('request.jwt.claims', '', true);

-- The console -------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.try('owner', pg_temp.create_sql('acme', s.package, s.key_file)) = s.code, s.label)
from (values
  (null, pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com'), '22023 invalid_package_name',
    'Google Play needs the app''s package name'),
  ('speaksix', pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com'), '22023 invalid_package_name',
    'a package name has at least two parts'),
  ('com.speak six', pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com'), '22023 invalid_package_name',
    'a package name has no spaces'),
  ('com.speaksix.app', null, '22023 invalid_service_account', 'the service account key is needed'),
  ('com.speaksix.app', '{"type":"authorized_user","client_email":"kma-play@speaksix-play.iam.gserviceaccount.com"}'::jsonb,
    '22023 invalid_service_account', 'a key of another kind is refused'),
  ('com.speaksix.app', pg_temp.key_file('someone@gmail.com'), '22023 invalid_service_account',
    'the email must be a Google service account''s'),
  ('com.speaksix.app', pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com') || '{"private_key":"not a key"}',
    '22023 invalid_service_account', 'the private key must be one')) s(package, key_file, code, label);
select pg_temp.check(pg_temp.try('rival_owner', pg_temp.create_sql('acme', 'com.speaksix.app',
    pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com'))) like 'P0002%'
  and pg_temp.try_signed_out('anon', pg_temp.create_sql('acme', 'com.speaksix.app',
    pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com'))) = '42501',
  'only the workspace''s owners and admins connect Google Play');
insert into qa select 'play_made', pg_temp.call('owner', pg_temp.create_sql('acme', 'com.speaksix.app',
  pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com')))::text;
insert into qa select 'play_header', (pg_temp.t('play_made')::jsonb)->>'header_value';
insert into qa select 'play_connection', (pg_temp.t('play_made')::jsonb)->>'id';
select pg_temp.check((select array_agg(k order by k) = array['client_email', 'created_at', 'events_30d', 'header_value', 'id',
      'ignored_30d', 'last_event_at', 'package_name', 'problem', 'problem_at', 'project_id', 'project_name', 'provider',
      'sales_30d', 'status', 'webhook_url']
    from jsonb_object_keys(pg_temp.t('play_made')::jsonb) k)
  and (select m @> '{"provider":"google_play","package_name":"com.speaksix.app","problem":null,"problem_at":null,
      "client_email":"kma-play@speaksix-play.iam.gserviceaccount.com"}'
    and m->>'webhook_url' = 'https://mmyruzjemjecqyivhrgr.supabase.co/functions/v1/program-store-webhook/google_play'
    and m->>'header_value' ~ '^Bearer [A-Za-z0-9_-]{43}$'
    from (select pg_temp.t('play_made')::jsonb m) x),
  'connecting gives the address, the value for its token once, the package name and the service account, never the key');
select pg_temp.check((select c.header_sha256 = encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex')
      and c.package_name = 'com.speaksix.app' and c.google_problem is null
      and not to_jsonb(c)::text like '%PRIVATE KEY%'
    from public.program_store_connections c where c.id = pg_temp.q('play_connection'))
  and (select s.decrypted_secret::jsonb = jsonb_build_object('client_email', 'kma-play@speaksix-play.iam.gserviceaccount.com',
      'private_key', pg_temp.key_file('x')->>'private_key')
    from kma_internal.program_store_google_keys k join vault.decrypted_secrets s on s.id = k.secret_id
    where k.connection_id = pg_temp.q('play_connection'))
  and (select count(*) = 1 and bool_and(a.after_data->>'package_name' = 'com.speaksix.app'
      and not a.after_data::text like '%PRIVATE KEY%' and not a.after_data::text like '%' || substr(pg_temp.t('play_header'), 8) || '%')
    from public.audit_logs a where a.target_id = pg_temp.q('play_connection') and a.action = 'program_store_connection_created'),
  'only the hash of the value is kept; the email and private key go to Vault, and the audit log names neither key nor value');
-- The captured answers carry a placeholder in place of the random header value.
select pg_temp.capture('workspace_store_connection_create.google_play',
  pg_temp.t('play_made')::jsonb || jsonb_build_object('header_value', 'Bearer ' || repeat('K', 43)));
select pg_temp.check(pg_temp.try('owner', pg_temp.create_sql('acme', 'com.speaksix.app',
    pg_temp.key_file('kma-play@speaksix-play.iam.gserviceaccount.com'))) = '22023 already_connected'
  and pg_temp.try('owner', format('select public.workspace_store_connection_create(%L, %L, %L)',
    pg_temp.q('acme'), pg_temp.q('acme_project'), 'google_play')) = '22023 invalid_provider',
  'one Google Play connection per app, made only through its own function');
-- SpeakSix also had RevenueCat on the app: both are allowed while it moves from one to the other.
insert into qa select 'rc_header', pg_temp.call('owner', format('select public.workspace_store_connection_create(%L, %L, %L)',
  pg_temp.q('acme'), pg_temp.q('acme_project'), 'revenuecat'))->>'header_value';
select pg_temp.check((select jsonb_agg(c->>'provider' order by c->>'provider') = '["google_play","revenuecat"]'
    and bool_and((c->>'provider' = 'google_play') = (c ? 'package_name' and c ? 'client_email' and c ? 'problem'))
    and bool_and(not (c ? 'header_value') and not c::text like '%PRIVATE KEY%')
    from jsonb_array_elements(pg_temp.connections('owner', 'acme')->'connections') c),
  'the list shows Google Play''s package name, service account and problem, and never a key or value');

-- The webhook's sign-in to Google -------------------------------------------------------------------
select pg_temp.check((select a = jsonb_build_object('package_name', 'com.speaksix.app',
      'client_email', 'kma-play@speaksix-play.iam.gserviceaccount.com', 'private_key', pg_temp.key_file('x')->>'private_key')
    from pg_temp.service(format('select public.program_store_google_access(%L)',
      encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex'))) a)
  and pg_temp.try_signed_out('service_role', format('select public.program_store_google_access(%L)',
      encode(extensions.digest(pg_temp.t('rc_header'), 'sha256'), 'hex'))) = '28000'
  and pg_temp.try_signed_out('service_role', format('select public.program_store_google_access(%L)', repeat('0', 64))) = '28000'
  and pg_temp.try('owner', format('select public.program_store_google_access(%L)',
      encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex'))) = '42501'
  and pg_temp.try_signed_out('anon', format('select public.program_store_google_access(%L)',
      encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex'))) = '42501',
  'the webhook gets the package name and key of the connection its token names; nobody else gets a key');
select pg_temp.service(format('select to_jsonb(public.program_store_google_problem(%L, %L))',
  encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex'), 'access_denied'));
select pg_temp.check((select c->>'problem' = 'access_denied' and c->>'problem_at' is not null
    from jsonb_array_elements(pg_temp.connections('owner', 'acme')->'connections') c where c->>'provider' = 'google_play')
  and pg_temp.try_signed_out('service_role', format('select public.program_store_google_problem(%L, %L)',
      encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex'), 'down')) = '22023 invalid_input'
  and pg_temp.try('owner', format('select public.program_store_google_problem(%L, %L)',
      encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex'), 'access_denied')) = '42501',
  'when Google refuses the key, the console says so');
select pg_temp.capture('workspace_store_connections.google_play', pg_temp.connections('owner', 'acme'));

-- Purchases ---------------------------------------------------------------------------------------
-- Lena clicked Ada's link 10 days ago and subscribed to Premium on her Android phone yesterday.
select pg_temp.person('speaksix-user-lena', 'ada', pg_temp.ago('10 days'));
select pg_temp.check(pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00001",
    "event_id":"GPA.3300-0000-0000-00001","app_user_id":"speaksix-user-lena","package_name":"com.other.app"}')->>'error'
    = '22023 wrong_app'
  and pg_temp.n('public.program_store_events') = 0,
  'an order of another app is refused and nothing is stored');
select pg_temp.check(pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00001",
    "event_id":"GPA.3300-0000-0000-00001","original_transaction_id":"GPA.3300-0000-0000-00001",
    "app_user_id":"speaksix-user-lena"}')->>'outcome' = 'sale',
  'Lena''s first Premium payment on Google Play is a sale');
select pg_temp.check((select s.source = 'google_play' and s.store = 'play_store' and s.amount_minor = 999 and s.currency = 'USD'
      and s.tax_minor = 83 and s.store_fee_minor = 137 and s.match_source = 'app_user' and s.affiliate_id = pg_temp.q('creator_ada')
    from pg_temp.sale_of('GPA.3300-0000-0000-00001') s)
  and pg_temp.tx('GPA.3300-0000-0000-00001') = 'held 155+15',
  'Google''s tax and cut come off as its order says: Ada earns 20% of $7.79, rounded down');
select pg_temp.check((select c->>'problem' is null and c->>'problem_at' is null
    from jsonb_array_elements(pg_temp.connections('owner', 'acme')->'connections') c where c->>'provider' = 'google_play'),
  'a payment Google answered for clears the access problem');
select pg_temp.check(pg_temp.google(pg_temp.t('play_header'), jsonb_build_object('transaction_id', 'GPA.3300-0000-0000-00001..0',
    'event_id', 'GPA.3300-0000-0000-00001..0', 'original_transaction_id', 'GPA.3300-0000-0000-00001', 'type', 'renewal',
    'app_user_id', 'speaksix-user-lena', 'purchased_at', pg_temp.epoch(pg_temp.ago('1 hour'))))->>'outcome' = 'sale'
  and (pg_temp.sale_of('GPA.3300-0000-0000-00001..0')).match_source = 'subscription'
  and pg_temp.tx('GPA.3300-0000-0000-00001..0') = 'not_earned:outside_duration',
  'her renewal follows the first sale and earns nothing more at a first-payment rate');
select pg_temp.check(pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00009",
    "event_id":"GPA.3300-0000-0000-00009","app_user_id":"speaksix-user-lena","environment":"sandbox"}')->>'outcome' = 'ignored_sandbox'
  and pg_temp.google(pg_temp.t('play_header'), '{"event_id":"test:1001","type":"other","environment":"sandbox",
    "transaction_id":null,"store":null,"amount_minor":null,"currency":null,"product_id":null}')->>'outcome' = 'ignored_sandbox',
  'a test purchase and Play Console''s test notification are noted and ignored');

-- A free trial ------------------------------------------------------------------------------------
-- Omar clicked 35 days ago, started a 7-day trial 8 days ago (Google's order of nothing) and paid yesterday.
select pg_temp.person('speaksix-user-omar', 'ada', pg_temp.ago('35 days'));
select pg_temp.check(pg_temp.google(pg_temp.t('play_header'), jsonb_build_object('transaction_id', 'GPA.3300-0000-0000-00010',
    'event_id', 'GPA.3300-0000-0000-00010', 'original_transaction_id', 'GPA.3300-0000-0000-00010',
    'app_user_id', 'speaksix-user-omar', 'amount_minor', 0, 'tax_minor', 0, 'store_fee_minor', 0,
    'started_at', pg_temp.epoch(pg_temp.ago('8 days')), 'purchased_at', pg_temp.epoch(pg_temp.ago('8 days'))))->>'outcome'
    = 'ignored_free'
  and pg_temp.google(pg_temp.t('play_header'), jsonb_build_object('transaction_id', 'GPA.3300-0000-0000-00010..0',
    'event_id', 'GPA.3300-0000-0000-00010..0', 'original_transaction_id', 'GPA.3300-0000-0000-00010', 'type', 'renewal',
    'app_user_id', 'speaksix-user-omar', 'started_at', pg_temp.epoch(pg_temp.ago('8 days'))))->>'outcome' = 'sale'
  and (pg_temp.sale_of('GPA.3300-0000-0000-00010..0')).subscription_sequence = 1
  and pg_temp.tx('GPA.3300-0000-0000-00010..0') = 'held 155+15',
  'the free order is ignored; the first paid one counts the 30-day window back from the trial''s start');

-- Another currency ----------------------------------------------------------------------------------
-- 1 EUR = 1.10 USD = 6.05 BRL on the day.
insert into public.attribution_fx_rates(currency, day, per_eur) values
  ('USD', (pg_temp.ago('1 day') at time zone 'UTC')::date, 1.10), ('BRL', (pg_temp.ago('1 day') at time zone 'UTC')::date, 6.05);
select pg_temp.person('speaksix-user-rui', 'ada', pg_temp.ago('5 days'));
select pg_temp.check(pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00041",
    "event_id":"GPA.3300-0000-0000-00041","app_user_id":"speaksix-user-rui","currency":"BRL","amount_minor":5490,
    "tax_minor":0,"store_fee_minor":824}')->>'outcome' = 'sale'
  and (select s.currency = 'USD' and s.amount_minor = 998 and s.tax_minor = 0 and s.store_fee_minor = 150
    from pg_temp.sale_of('GPA.3300-0000-0000-00041') s)
  and pg_temp.tx('GPA.3300-0000-0000-00041') = 'held 169+16',
  'R$54.90 with Google''s R$8.24 cut is $9.98 and $1.50 at the day''s reference rate; the commission follows in dollars');

-- A refund ----------------------------------------------------------------------------------------
select pg_temp.check(pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00001",
    "event_id":"GPA.3300-0000-0000-00001:refund","type":"refund","amount_minor":null,"tax_minor":null,"store_fee_minor":null,
    "refunded_minor":999}')->>'outcome' = 'refund'
  and (pg_temp.sale_of('GPA.3300-0000-0000-00001')).refunded_minor = 999
  and pg_temp.tx('GPA.3300-0000-0000-00001') like 'reversed %',
  'Google''s refund of Lena''s payment takes the commission back');

-- Two tools, one purchase ------------------------------------------------------------------------------
-- RevenueCat still reports the app's Google Play purchases too.
select pg_temp.check(pg_temp.rc(pg_temp.t('rc_header'), '{"transaction_id":"GPA.3300-0000-0000-00041",
    "event_id":"rc-evt-41","app_user_id":"speaksix-user-rui","currency":"BRL","amount_minor":5490,"tax_minor":0,
    "store_fee_minor":824}')->>'outcome' = 'ignored_other_sender'
  and (select count(*) = 1 from public.program_sales s where s.store_transaction_id = 'GPA.3300-0000-0000-00041'),
  'RevenueCat''s report of an order Google already reported is the same purchase: no second sale');
select pg_temp.person('speaksix-user-tia', 'ada', pg_temp.ago('3 days'));
select pg_temp.check(pg_temp.rc(pg_temp.t('rc_header'), '{"transaction_id":"GPA.3300-0000-0000-00051",
    "event_id":"rc-evt-51","original_transaction_id":"GPA.3300-0000-0000-00051","app_user_id":"speaksix-user-tia"}')->>'outcome' = 'sale'
  and pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00051",
    "event_id":"GPA.3300-0000-0000-00051","original_transaction_id":"GPA.3300-0000-0000-00051",
    "app_user_id":"speaksix-user-tia"}')->>'outcome' = 'ignored_other_sender'
  and (pg_temp.sale_of('GPA.3300-0000-0000-00051')).source = 'revenuecat'
  and pg_temp.tx('GPA.3300-0000-0000-00051') = 'held 155+15',
  'whichever tool reports a purchase first makes the sale; the other''s report of it is noted and ignored');
insert into answers select 'refund_51_google', pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00051",
  "event_id":"GPA.3300-0000-0000-00051:refund","type":"refund","amount_minor":null,"tax_minor":null,"store_fee_minor":null,
  "refunded_minor":999}');
insert into answers select 'refund_51_rc', pg_temp.rc(pg_temp.t('rc_header'), '{"transaction_id":"GPA.3300-0000-0000-00051",
  "event_id":"rc-evt-51-refund","type":"refund","amount_minor":null,"tax_minor":null,"store_fee_minor":null,"refunded_minor":999}');
select pg_temp.check((select bool_and(v->>'outcome' = 'refund') from answers where event in ('refund_51_google', 'refund_51_rc'))
  and (pg_temp.sale_of('GPA.3300-0000-0000-00051')).refunded_minor = 999
  and pg_temp.n(format('public.program_sale_events e where e.sale_id = %L and e.kind = %L',
    pg_temp.q('sale_GPA.3300-0000-0000-00051'), 'refund')) = 1
  and pg_temp.tx('GPA.3300-0000-0000-00051') like 'reversed %',
  'Google''s refund finds the sale RevenueCat made; RevenueCat''s report of the same refund takes nothing more');

-- Revenue (ROI) -------------------------------------------------------------------------------------
insert into answers select 'rev_google', pg_temp.revenue(pg_temp.t('play_header'), 'google_play',
  '{"transaction_id":"GPA.3300-0000-0000-00041","app_user_id":"speaksix-user-rui","currency":"BRL","amount_minor":5490}');
insert into answers select 'rev_rc', pg_temp.revenue(pg_temp.t('rc_header'), 'revenuecat',
  '{"transaction_id":"GPA.3300-0000-0000-00041","app_user_id":"speaksix-user-rui","currency":"BRL","amount_minor":5490}');
insert into answers select 'rev_refund', pg_temp.revenue(pg_temp.t('play_header'), 'google_play',
  '{"transaction_id":"GPA.3300-0000-0000-00041","type":"refund","currency":"BRL","amount_minor":null,"refunded_minor":5490}');
select pg_temp.check((select jsonb_object_agg(event, v->>'outcome') = '{"rev_google":"recorded","rev_rc":"duplicate","rev_refund":"recorded"}'
    from answers where event like 'rev\_%')
  and (select array_agg(r.amount || ' ' || r.currency || ' ' || r.store order by r.amount desc) = array['54.900000 BRL google_play',
      '-54.900000 BRL google_play']
    from public.attribution_revenue r where r.project_id = pg_temp.q('acme_project') and r.transaction_id = 'GPA.3300-0000-0000-00041'),
  'Google Play payments and refunds count as the app''s revenue, once whichever tool sends them');
-- The App Store sent by the merchant's own server counts too.
insert into qa select 'apple_header', pg_temp.call('owner', format('select public.workspace_store_connection_create(p_workspace_id => %L,
  p_project_id => %L, p_provider => %L, p_bundle_id => %L, p_store_fee_bps => 1500)', pg_temp.q('acme'), pg_temp.q('acme_project'),
  'app_store_server', 'com.speaksix.app'))->>'header_value';
insert into answers select 'rev_apple', pg_temp.revenue(pg_temp.t('apple_header'), 'app_store_server',
  '{"transaction_id":"2000000000000099","app_user_id":"speaksix-user-rui","store":"app_store","currency":"USD","amount_minor":999}');
select pg_temp.check((select v->>'outcome' = 'recorded' from answers where event = 'rev_apple')
  and (select r.amount = 9.99 and r.store = 'app_store_server' and r.person_id is not null from public.attribution_revenue r
    where r.project_id = pg_temp.q('acme_project') and r.transaction_id = '2000000000000099'),
  'an App Store payment the merchant''s server sent counts as revenue');
select pg_temp.check((select s @> '[{"provider":"revenuecat","connected":true},{"provider":"adapty","connected":false},
      {"provider":"app_store_server","connected":true},{"provider":"google_play","connected":true}]'
      and jsonb_array_length(s) = 4
    from (select pg_temp.call('owner', format('select public.attribution_revenue_setup(%L)', pg_temp.q('acme_project')))->'stores' s) x),
  'Settings > Revenue lists the App Store from your server and Google Play with the tools');

-- Removing the connection ---------------------------------------------------------------------------------
select pg_temp.call('owner', format('select public.workspace_store_connection_remove(%L)', pg_temp.q('play_connection')));
select pg_temp.check((select s.decrypted_secret = 'disconnected'
    from kma_internal.program_store_google_keys k join vault.decrypted_secrets s on s.id = k.secret_id
    where k.connection_id = pg_temp.q('play_connection'))
  and pg_temp.try_signed_out('service_role', format('select public.program_store_google_access(%L)',
      encode(extensions.digest(pg_temp.t('play_header'), 'sha256'), 'hex'))) = '28000'
  and (pg_temp.google(pg_temp.t('play_header'), '{"transaction_id":"GPA.3300-0000-0000-00061",
    "event_id":"GPA.3300-0000-0000-00061","app_user_id":"speaksix-user-tia"}'))->>'error' = '28000'
  and (pg_temp.sale_of('GPA.3300-0000-0000-00041')).id is not null,
  'removing Google Play overwrites its key, refuses its calls and keeps its sales');

-- The books and the doors -----------------------------------------------------------------------------
select pg_temp.check(pg_temp.books(), 'every commission agrees with the balance');
select pg_temp.check(
  (select bool_and(not has_table_privilege(r, 'kma_internal.program_store_google_keys', x))
    from unnest(array['anon', 'authenticated', 'service_role']) r, unnest(array['select', 'insert', 'update', 'delete']) x)
  and (select bool_and(not has_function_privilege(r, f, 'execute'))
    from unnest(array['anon', 'authenticated', 'service_role']) r,
      unnest(array['kma_internal.program_google_account(jsonb)', 'kma_internal.program_store_google_forget()']) f)
  and has_function_privilege('authenticated', 'public.workspace_store_connection_create_google_play(uuid,uuid,text,jsonb)', 'execute')
  and not has_function_privilege('anon', 'public.workspace_store_connection_create_google_play(uuid,uuid,text,jsonb)', 'execute')
  and not has_function_privilege('service_role', 'public.workspace_store_connection_create_google_play(uuid,uuid,text,jsonb)', 'execute')
  and (select bool_and(has_function_privilege('service_role', f, 'execute') and not has_function_privilege('authenticated', f, 'execute')
      and not has_function_privilege('anon', f, 'execute'))
    from unnest(array['public.program_store_google_access(text)', 'public.program_store_google_problem(text,text)']) f)
  and (select bool_and(p.prosecdef and p.proconfig @> array['search_path=""']) from pg_proc p
    where p.oid in ('public.workspace_store_connection_create_google_play(uuid,uuid,text,jsonb)'::regprocedure,
      'public.program_store_google_access(text)'::regprocedure, 'public.program_store_google_problem(text,text)'::regprocedure)),
  'connecting is for signed-in members, the key and problem calls for the webhook, and no API role reads keys');

select 'ok ' || count(*) || ' google play assertions' from commission_assertions;
rollback;
