-- Provider-free test of rates per product: one program pays each product of its list at its own
-- rate. The merchant's list is checked when saved and becomes part of the terms; the agreement
-- and the summary name each product's rate; creators see the rates without the codes. A sale is
-- paid at the rate of the product it names (the merchant's kma_offer first, then the store's
-- product id, then the payment's Stripe prices and products, then its first sale's), names none
-- and earns nothing (product_not_in_program), or is judged again when Stripe says later what was
-- bought. Merchants and creators see which product each sale was. A program without a list works
-- as before. Programs, members and clicks are made with the real functions; balances are fixture
-- rows funded through kma_internal.program_balance_post; sales go through record_program_sale or,
-- for subscriptions and store purchases, are inserted directly.
--
-- The commission of a sale is worked out when the transaction that changed the sale commits.
-- This suite is one transaction, so pg_temp.flush() stands for that commit. A check reads what a
-- sale call did in a later statement than the call: a statement does not see its own changes.
begin;
set local time zone 'UTC';
create temporary table commission_assertions(label text);
create temporary table qa(key text primary key, value text);
create temporary table answers(event text primary key, v jsonb);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Program product rates assertion failed: %', label; end if;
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
-- Sales through the worker's call, and sales inserted the way record_program_sale and the store
-- path leave them.
create function pg_temp.receipt(p_event text, p_type text, p_object text, p_intent text, p_account text)
returns jsonb language sql as $$
  select public.record_merchant_payment_event(jsonb_build_object(
    'platform_account_id', 'acct_KMAPlatform', 'livemode', true, 'account_id', p_account,
    'event_id', p_event, 'event_type', p_type, 'event_created', pg_temp.epoch(now()),
    'object_id', p_object, 'payment_intent_id', p_intent, 'amount_minor', 4900, 'currency', 'usd',
    'payload_sha256', repeat('a', 64)))
$$;
-- A payment receipt and the sale the worker records from it, as the service role, then the end
-- of the transaction. p_type is payment_intent.succeeded or checkout.session.completed; extra
-- is what the worker read (kma_offer, product_refs, ...). Returns the answer of the call.
create function pg_temp.pay(k text, p_account text, p_creator text, extra jsonb default '{}',
  p_type text default 'payment_intent.succeeded', p_event text default null) returns jsonb language plpgsql as $$
declare
  v jsonb;
  v_event text := coalesce(p_event, 'evt_' || k);
  v_session boolean := p_type like 'checkout.session.%';
begin
  perform pg_temp.receipt(v_event, p_type, case when v_session then 'cs_' || k else 'pi_' || k end, 'pi_' || k, p_account);
  v := pg_temp.service(format('select public.record_program_sale(%L)', pg_temp.ref(v_event) || jsonb_build_object(
    'livemode', true, 'payment_intent_id', 'pi_' || k, 'charge_id', 'ch_' || k, 'amount_minor', 4900, 'currency', 'usd',
    'refunded_minor', 0, 'paid_at', pg_temp.epoch(pg_temp.ago('3 days')),
    'kma_click', pg_temp.t('tag_' || p_creator), 'tag_source', 'metadata')
    || case when v_session then jsonb_build_object('checkout_session_id', 'cs_' || k) else '{}'::jsonb end
    || extra));
  perform public.finish_program_sale_receipt(pg_temp.ref(v_event) || '{"action":"done","code":"recorded"}');
  insert into qa values (k, v->>'sale_id') on conflict (key) do nothing;
  perform pg_temp.flush();
  insert into answers values (v_event, v);
  return v;
exception when others then
  insert into answers values (v_event, jsonb_build_object('error', sqlstate));
  return jsonb_build_object('error', sqlstate);
end $$;
-- The answer record_program_sale gave for a receipt.
create function pg_temp.answer(p_event text) returns jsonb language sql as $$
  select a.v from answers a where a.event = p_event
$$;
-- extra: sequence, first, subscription, offer, refs (a list), store_product (a store purchase),
-- store_fee, months (paid that many months after the first sale's date).
create function pg_temp.sale(k text, workspace text, creator text, amount bigint, paid timestamptz, extra jsonb default '{}')
returns void language plpgsql as $$
declare
  p public.affiliate_programs := pg_temp.program(workspace);
  v_click public.clicks;
  v_id uuid := gen_random_uuid();
  v_store boolean := extra ? 'store_product';
begin
  select * into v_click from public.clicks where id = pg_temp.q('click_' || creator);
  insert into public.program_sales(id, program_id, connection_id, account_id, payment_intent_id, amount_minor, currency,
      store_fee_minor, paid_at, click_id, click_record_id, affiliate_id, match_source,
      subscription_id, subscription_sequence, first_sale_id, offer_key, product_refs,
      source, store, store_transaction_id, store_original_transaction_id, store_product_id)
    select v_id, p.id, case when not v_store then c.id end, case when not v_store then c.account_id end,
      case when not v_store then 'pi_' || k end, amount, 'USD', (extra->>'store_fee')::bigint, paid,
      v_click.public_click_id, v_click.id, v_click.affiliate_id, 'metadata',
      case when not v_store then extra->>'subscription' end, (extra->>'sequence')::integer, pg_temp.q(extra->>'first'),
      extra->>'offer', (select array_agg(r) from jsonb_array_elements_text(extra->'refs') r),
      case when v_store then 'revenuecat' else 'stripe' end, case when v_store then 'app_store' end,
      case when v_store then 'tx_' || k end, case when v_store then 'tx_' || coalesce(extra->>'first', k) end,
      extra->>'store_product'
    from public.merchant_connections c join public.merchant_businesses b on b.id = c.merchant_id
    where b.workspace_id = p.workspace_id;
  insert into qa values (k, v_id);
  perform pg_temp.flush();
end $$;
-- Saving the form: 'ok' or the code it was refused with.
create function pg_temp.save_fails(who text, workspace text, input jsonb) returns text language sql as $$
  select pg_temp.try(who, format('select public.workspace_program_save(%L, %L)', pg_temp.q(workspace),
    input || jsonb_build_object('revision', (pg_temp.program(workspace)).revision)))
$$;
-- One product of a list, with the given changes.
create function pg_temp.product(changes jsonb default '{}') returns jsonb language sql as $$
  select '{"name":"Lessons","codes":["lessons"],"commission_type":"percent","commission_rate_bps":1000,
    "commission_duration":"lifetime"}'::jsonb || changes
$$;
create function pg_temp.agreement(workspace text) returns jsonb language sql as $$
  select (pg_temp.call(o.who, format('select public.workspace_program_agreement(%L)', pg_temp.q(workspace))))->'agreement'
  from (select case workspace when 'acme' then 'owner' else workspace || '_owner' end as who) o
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
select pg_temp.connect('acme', 'acct_SpeakSix', 'SpeakSix Ltd');
select pg_temp.connect('rival', 'acct_Rival', 'Rival Media');
select pg_temp.connect('fresh', 'acct_Fresh', 'Fresh Start');

-- The form checks the list ------------------------------------------------------------------------
select from pg_temp.save('fresh_owner', 'fresh', '{"name":"Fresh Start","category":"productivity","tagline":"A cleaner morning.",
  "landing_url":"https://freshstart.io/","commission_type":"percent","commission_rate_bps":2500,"commission_duration":"lifetime"}');
select pg_temp.check(pg_temp.save_fails('fresh_owner', 'fresh', i.input) = '22023 invalid_products', i.label)
from (values
  ('{"products":"marathon"}'::jsonb, 'a product list that is not a list is refused'),
  (jsonb_build_object('products', (select jsonb_agg(pg_temp.product(jsonb_build_object('name', 'P' || g,
    'codes', jsonb_build_array('p' || g)))) from generate_series(1, 11) g)), 'more than 10 products are refused'),
  (jsonb_build_object('products', jsonb_build_array('"Lessons"'::jsonb)), 'a product that is not an object is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"price":"9.99"}'))), 'a product with an unknown field is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"name":"   "}'))), 'a product without a name is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product(jsonb_build_object('name', repeat('x', 61))))),
    'a product name over 60 characters is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"name":"Two\nlines"}'))), 'a product name on two lines is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product(), pg_temp.product('{"name":"LESSONS","codes":["other"]}'))),
    'two products with the same name, letter case aside, are refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"codes":[]}'))), 'a product without codes is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"codes":"lessons"}'))), 'codes that are not a list are refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product(jsonb_build_object('codes',
    (select jsonb_agg('c' || g) from generate_series(1, 11) g))))), 'more than 10 codes for a product are refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"codes":["has space"]}'))), 'a code with a space is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"codes":["-lessons"]}'))), 'a code starting with a dash is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"codes":[42]}'))), 'a code that is not text is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product(jsonb_build_object('codes', jsonb_build_array(repeat('c', 201)))))),
    'a code over 200 characters is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product(), pg_temp.product('{"name":"Other","codes":["Lessons"]}'))),
    'the same code on two products, letter case aside, is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"codes":["a","A"]}'))), 'the same code twice on one product is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_type":"share"}'))), 'an unknown commission type is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_rate_bps":null}'))), 'a percentage without a rate is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_rate_bps":0}'))), 'a rate of 0 is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_rate_bps":10001}'))), 'a rate over 100% is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_rate_bps":12.5}'))), 'a rate that is not whole is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_type":"fixed"}'))), 'a fixed amount without an amount is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_type":"fixed","commission_fixed_minor":100000001}'))),
    'a fixed amount over the limit is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_duration":"forever"}'))), 'an unknown duration is refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_duration":"months"}'))), 'months without a count are refused'),
  (jsonb_build_object('products', jsonb_build_array(pg_temp.product('{"commission_duration":"months","commission_months":37}'))),
    'more than 36 months are refused')) i(input, label);
select pg_temp.check(pg_temp.save_fails('fresh_owner', 'fresh', jsonb_build_object('payment_mode', 'kma_checkout',
    'checkout', '{"name":"Fresh Pro","amount_minor":999,"interval":"month"}'::jsonb,
    'products', jsonb_build_array(pg_temp.product()))) = '22023 invalid_products'
  and jsonb_array_length((pg_temp.program('fresh')).products) = 0 and (pg_temp.program('fresh')).payment_mode = 'own_checkout',
  'a checkout-link program keeps one commission: a product list is refused with it, and nothing was saved');

-- SpeakSix lists its products; Rival keeps one commission ------------------------------------------
select from pg_temp.save('owner', 'acme', '{"name":"SpeakSix","category":"education","tagline":"Speak English in six weeks.",
  "landing_url":"https://speaksix.com/start","commission_type":"percent","commission_rate_bps":1500,
  "commission_duration":"lifetime","products":[
    {"name":" English Speaking Marathon ","codes":["marathon"," price_Marathon2027 "],"commission_type":"percent",
      "commission_rate_bps":3000,"commission_fixed_minor":999,"commission_duration":"first_payment","commission_months":4},
    {"name":"SpeakSix Premium","codes":["premium","price_PremiumMonthly","com.speaksix.weekly","com.speaksix.monthly",
      "com.speaksix.annual"],"commission_type":"percent","commission_rate_bps":2000,"commission_duration":"first_payment"},
    {"name":"Coaching","codes":["coaching","prod_Coaching"],"commission_type":"fixed","commission_fixed_minor":500,
      "commission_duration":"months","commission_months":3}]}');
select pg_temp.check((pg_temp.program('acme')).products = '[
    {"name":"English Speaking Marathon","codes":["marathon","price_Marathon2027"],"commission_type":"percent",
      "commission_rate_bps":3000,"commission_fixed_minor":null,"commission_duration":"first_payment","commission_months":null},
    {"name":"SpeakSix Premium","codes":["premium","price_PremiumMonthly","com.speaksix.weekly","com.speaksix.monthly",
      "com.speaksix.annual"],"commission_type":"percent","commission_rate_bps":2000,"commission_fixed_minor":null,
      "commission_duration":"first_payment","commission_months":null},
    {"name":"Coaching","codes":["coaching","prod_Coaching"],"commission_type":"fixed","commission_rate_bps":null,
      "commission_fixed_minor":500,"commission_duration":"months","commission_months":3}]'::jsonb,
  'the list is kept trimmed, in order, with only the amount of each type and months only for a number of months');
select pg_temp.check((select p.commission_type = 'percent' and p.commission_rate_bps = 3000 and p.commission_fixed_minor is null
    and p.commission_duration = 'first_payment' and p.commission_months is null from pg_temp.program('acme') p),
  'with a list, the program-wide commission is the first product''s, whatever the form sent for it');
select pg_temp.check((select s->'program'->'products' = (pg_temp.program('acme')).products
    from pg_temp.call('owner', format('select public.workspace_program_get(%L)', pg_temp.q('acme'))) s),
  'the merchant reads the list back with the program');
select pg_temp.capture('product_rates_program', pg_temp.call('owner', format('select public.workspace_program_get(%L)', pg_temp.q('acme'))));
select pg_temp.check(pg_temp.save_fails('owner', 'acme', '{"tagline":"Speak English in six weeks, really."}') = 'ok'
  and jsonb_array_length((pg_temp.program('acme')).products) = 3,
  'saving without the list keeps it');
select pg_temp.check(not (pg_temp.call('fresh_owner', format('select public.workspace_program_get(%L)', pg_temp.q('fresh')))->'program' ? 'products')
  and kma_internal.program_terms(pg_temp.program('fresh')) - 'brand_name' is not null
  and not (kma_internal.program_terms(pg_temp.program('fresh')) ? 'products'),
  'a program without a list has no products in what the merchant reads or in its terms');
select pg_temp.check(pg_temp.save_fails('fresh_owner', 'fresh', jsonb_build_object('products', jsonb_build_array(pg_temp.product()))) = 'ok'
  and pg_temp.save_fails('fresh_owner', 'fresh', '{"products":null}') = 'ok'
  and (pg_temp.program('fresh')).products = '[]'::jsonb and (pg_temp.program('fresh')).commission_rate_bps = 1000,
  'null clears the list; the program-wide commission keeps the last first product''s');

-- The terms and the agreement -----------------------------------------------------------------
select pg_temp.check((select t->'products' = (pg_temp.program('acme')).products from kma_internal.program_terms(pg_temp.program('acme')) t),
  'the terms carry the whole list, codes included');
select pg_temp.check((select a->'sections'->2->'paragraphs' = jsonb_build_array(
    'You earn commission on the products below, each at its own rate. Payments for anything else do not earn commission.',
    'For English Speaking Marathon, you earn 30% of the first payment from each customer whose sale is credited to you. '
      || 'Renewals and other later payments from that customer do not earn commission.',
    'For SpeakSix Premium, you earn 20% of the first payment from each customer whose sale is credited to you. '
      || 'Renewals and other later payments from that customer do not earn commission.',
    'For Coaching, you earn $5.00 for every payment credited to you, for 3 months counted from the customer''s first payment. '
      || 'Payments after that do not earn commission.',
    'Commission is worked out on the payment amount excluding tax and, for a purchase made in an app store, after the app store''s fee.',
    'Section 4 explains which payments are credited to you.')
    and a->'sections'->2->>'heading' = '3. Commission'
    and a->'summary'->0 = '{"label":"Commission","value":"30% on English Speaking Marathon, 20% on SpeakSix Premium, $5.00 on Coaching"}'
  from pg_temp.agreement('acme') a),
  'section 3 lists each product''s rate and the summary reads "30% on English Speaking Marathon, 20% on SpeakSix Premium, $5.00 on Coaching"');
select pg_temp.check(kma_internal.program_agreement_rates('{"commission_type":"fixed","commission_fixed_minor":500,
    "commission_duration":"first_payment","currency":"USD"}') = array['You earn $5.00 for the first payment from each customer '
    || 'whose sale is credited to you. Renewals and other later payments from that customer do not earn commission.']
  and kma_internal.program_agreement_basis('{"commission_type":"fixed","currency":"USD","products":[
    {"name":"A","commission_type":"fixed"},{"name":"B","commission_type":"percent"}]}') is not null
  and kma_internal.program_agreement_basis('{"commission_type":"fixed","currency":"USD","products":[
    {"name":"A","commission_type":"fixed"}]}') is null
  and kma_internal.program_commission_headline('{"earn_from":"both","rewards":[{"key":"signup","label":"sign-up","amount_minor":100}],
    "currency":"USD","products":[{"name":"A","commission_type":"percent","commission_rate_bps":1250}]}') = '12.5% on A, plus rewards'
  and jsonb_array_length(kma_internal.program_terms_products('{"earn_from":"events","products":[{"name":"A"}]}')) = 0,
  'without a list the rate reads as it always did; the basis is explained when any product earns a percentage; a program that '
    || 'also pays rewards says so after the rates; terms that pay for events only have no products');

-- Published while program money is off; then the money is switched on ---------------------------
select pg_temp.publish('owner', 'acme', '{}');
select pg_temp.publish('rival_owner', 'rival', '{"name":"Rival Reader","category":"entertainment","tagline":"Stories worth an evening.",
  "landing_url":"https://rivalreader.co/","commission_type":"fixed","commission_fixed_minor":500,"commission_duration":"first_payment"}');
select pg_temp.check(pg_temp.state('acme') = 'live' and pg_temp.state('rival') = 'live'
  and (select t.terms->'products' = (pg_temp.program('acme')).products from public.affiliate_program_terms t
    where t.program_id = (pg_temp.program('acme')).id and t.version = 1)
  and (select not (t.terms ? 'products') from public.affiliate_program_terms t
    where t.program_id = (pg_temp.program('rival')).id and t.version = 1),
  'both go live; the published terms of SpeakSix carry its list and Rival''s have none');
select pg_temp.check(pg_temp.join(j.creator, j.workspace)->'membership'->>'status' = 'active',
  format('%s joins %s', j.creator, j.workspace))
from (values ('ada', 'acme'), ('ada', 'rival')) j(creator, workspace);
insert into qa values ('tag_ada', pg_temp.click('ada', 'acme')), ('tag_ada_rival', pg_temp.click('ada', 'rival'));
insert into qa select 'click_' || substr(q.key, 5), k.id from qa q join public.clicks k on k.public_click_id = q.value
  where q.key like 'tag\_%';
update public.affiliate_program_members set activated_at = pg_temp.ago('500 days');
select from pg_temp.money(true);
select from pg_temp.open_account('acme');
select from pg_temp.fund('acme', 100000);
select from pg_temp.open_account('rival');
select from pg_temp.fund('rival', 100000);

-- What creators see ---------------------------------------------------------------------------
select pg_temp.check((select d->'program'->'products' = '[
      {"name":"English Speaking Marathon","commission_type":"percent","commission_rate_bps":3000,"commission_fixed_minor":null,
        "commission_duration":"first_payment","commission_months":null},
      {"name":"SpeakSix Premium","commission_type":"percent","commission_rate_bps":2000,"commission_fixed_minor":null,
        "commission_duration":"first_payment","commission_months":null},
      {"name":"Coaching","commission_type":"fixed","commission_rate_bps":null,"commission_fixed_minor":500,
        "commission_duration":"months","commission_months":3}]'::jsonb
    and d->'program'->>'commission_rate_bps' = '3000'
    from public.marketplace_program((pg_temp.program('acme')).slug) d)
  and not (public.marketplace_program((pg_temp.program('rival')).slug)->'program' ? 'products'),
  'the card shows each product''s rate without its codes; a card without a list has no products');
select pg_temp.capture('product_rates_detail', pg_temp.call('ada', format('select public.partner_program_detail(%L)',
  (pg_temp.program('acme')).slug)));

-- Sales are paid at their product's rate ----------------------------------------------------------
select from pg_temp.pay('m1', 'acct_SpeakSix', 'ada', '{"kma_offer":"marathon"}');
select pg_temp.check(pg_temp.answer('evt_m1')->>'recorded' = 'true' and pg_temp.c('m1') = 'held 1470+147'
  and (select c.product_name = 'English Speaking Marathon' and c.commission_type = 'percent' and c.commission_rate_bps = 3000
      and c.terms_version = 1 from pg_temp.com('m1') c)
  and (select s.offer_key = 'marathon' and s.product_refs is null from public.program_sales s where s.id = pg_temp.q('m1')),
  'a payment whose kma_offer is marathon earns 30% of $49.00, with the product named on the commission');
select from pg_temp.pay('m2', 'acct_SpeakSix', 'ada', '{"kma_offer":" MARATHON "}');
select pg_temp.check(pg_temp.c('m2') = 'held 1470+147' and (pg_temp.com('m2')).product_name = 'English Speaking Marathon'
  and (select s.offer_key = 'MARATHON' from public.program_sales s where s.id = pg_temp.q('m2')),
  'codes are compared without letter case or surrounding spaces');
select from pg_temp.pay('r1', 'acct_SpeakSix', 'ada', '{"product_refs":["price_Other","prod_Coaching"]}');
select pg_temp.check(pg_temp.c('r1') = 'held 500+50' and (pg_temp.com('r1')).product_name = 'Coaching'
  and (select s.product_refs = array['price_Other', 'prod_Coaching'] from public.program_sales s where s.id = pg_temp.q('r1')),
  'with no kma_offer, a Stripe product id among the payment''s line items names the product: $5.00 for Coaching');
select from pg_temp.pay('e1', 'acct_SpeakSix', 'ada', '{"kma_offer":"marathon","product_refs":["price_PremiumMonthly"]}');
select pg_temp.check((pg_temp.com('e1')).product_name = 'English Speaking Marathon' and pg_temp.c('e1') = 'held 1470+147',
  'the kma_offer comes before the line items when they name different products');

-- A product named later, and products not in the program ----------------------------------------
select from pg_temp.pay('p1', 'acct_SpeakSix', 'ada');
select pg_temp.check(pg_temp.c('p1') = 'not_earned:product_not_in_program' and (pg_temp.com('p1')).product_name is null,
  'a PaymentIntent that names no product earns nothing yet: product_not_in_program');
select from pg_temp.pay('p1', 'acct_SpeakSix', 'ada', '{"product_refs":["price_PremiumMonthly"]}',
  'checkout.session.completed', 'evt_p1_session');
select pg_temp.check(pg_temp.answer('evt_p1_session')->>'created' = 'false'
  and pg_temp.c('p1') = 'held 980+98' and (pg_temp.com('p1')).product_name = 'SpeakSix Premium'
  and (select s.checkout_session_id = 'cs_p1' and s.product_refs = array['price_PremiumMonthly'] from public.program_sales s
    where s.id = pg_temp.q('p1')),
  'its Checkout Session names the Premium price: the sale is judged again and earns 20%, set aside from the balance');
select from pg_temp.pay('p1', 'acct_SpeakSix', 'ada', '{"kma_offer":"coaching","product_refs":["price_Marathon2027"]}',
  'checkout.session.completed', 'evt_p1_again');
select pg_temp.check(pg_temp.answer('evt_p1_again')->>'created' = 'false'
  and pg_temp.c('p1') = 'held 980+98' and (pg_temp.com('p1')).product_name = 'SpeakSix Premium'
  and (select s.offer_key = 'coaching' and s.product_refs = array['price_PremiumMonthly', 'price_Marathon2027']
    from public.program_sales s where s.id = pg_temp.q('p1')),
  'once earned, a commission keeps its product: later events add what they name to the sale and change nothing else');
select from pg_temp.pay('x1', 'acct_SpeakSix', 'ada', '{"kma_offer":"gift_card","product_refs":["price_Gift"]}');
select pg_temp.check(pg_temp.c('x1') = 'not_earned:product_not_in_program', 'a payment for something else earns nothing');
select from pg_temp.pay('x1', 'acct_SpeakSix', 'ada', '{"fee_minor":172,"fee_currency":"usd"}', 'payment_intent.succeeded', 'evt_x1_fee');
select pg_temp.check(pg_temp.answer('evt_x1_fee')->>'created' = 'false' and pg_temp.c('x1') = 'not_earned:product_not_in_program'
  and (select s.fee_minor = 172 from public.program_sales s where s.id = pg_temp.q('x1')),
  'and stays that way when the sale changes without naming a product');

-- What record_program_sale takes -------------------------------------------------------------------
select from pg_temp.pay('bad1', 'acct_SpeakSix', 'ada', '{"kma_offer":42}');
select from pg_temp.pay('bad2', 'acct_SpeakSix', 'ada', '{"product_refs":"price_PremiumMonthly"}');
select pg_temp.check(pg_temp.answer('evt_bad1')->>'error' = '22023' and pg_temp.answer('evt_bad2')->>'error' = '22023'
  and pg_temp.n('public.program_sales where payment_intent_id in (''pi_bad1'', ''pi_bad2'')') = 0,
  'a kma_offer that is not text, or product_refs that are not a list, are refused and nothing is recorded');
select from pg_temp.pay('dirty', 'acct_SpeakSix', 'ada', jsonb_build_object('kma_offer', '-marathon',
  'product_refs', jsonb_build_array(' price_A ', 'price_A', 7, 'has space', null) || (select jsonb_agg('price_' || g)
    from generate_series(1, 25) g)));
select pg_temp.check((select s.offer_key is null and cardinality(s.product_refs) = 20 and s.product_refs[1] = 'price_A'
      and s.product_refs[2] = 'price_1' and s.product_refs[20] = 'price_19'
    from public.program_sales s where s.id = pg_temp.q('dirty'))
  and pg_temp.c('dirty') = 'not_earned:product_not_in_program',
  'anything that cannot be a code is dropped, not refused; refs are trimmed, kept once, in order, and at most 20');

-- Subscriptions and store purchases ------------------------------------------------------------
select pg_temp.sale('c1', 'acme', 'ada', 4900, pg_temp.ago('150 days'), '{"subscription":"sub_c","sequence":1,"offer":"coaching"}');
select pg_temp.sale('c2', 'acme', 'ada', 4900, pg_temp.ago('120 days'), '{"subscription":"sub_c","sequence":2,"first":"c1"}');
select pg_temp.sale('c3', 'acme', 'ada', 4900, pg_temp.ago('30 days'), '{"subscription":"sub_c","sequence":3,"first":"c1"}');
select pg_temp.check(pg_temp.c('c1') = 'held 500+50' and pg_temp.c('c2') = 'held 500+50'
  and (pg_temp.com('c2')).product_name = 'Coaching'
  and pg_temp.c('c3') = 'not_earned:outside_duration' and (pg_temp.com('c3')).product_name = 'Coaching',
  'a renewal that names nothing takes its first sale''s product: Coaching pays $5.00 for 3 months from the first payment, '
    || 'and a renewal after that earns nothing with the product named');
select pg_temp.sale('s1', 'acme', 'ada', 4999, pg_temp.ago('2 days'), '{"store_product":"com.speaksix.annual","store_fee":1500,"sequence":1}');
select pg_temp.sale('s2', 'acme', 'ada', 4999, pg_temp.ago('1 day'), '{"store_product":"com.speaksix.annual","store_fee":1500,
  "sequence":2,"first":"s1"}');
select pg_temp.check(pg_temp.c('s1') = 'held 699+69' and (pg_temp.com('s1')).product_name = 'SpeakSix Premium'
  and pg_temp.c('s2') = 'not_earned:outside_duration' and (pg_temp.com('s2')).product_name = 'SpeakSix Premium',
  'an App Store purchase is recognised by its product id: 20% of what is left after Apple''s fee on the first payment, '
    || 'and nothing on the renewal');

-- A program without a list --------------------------------------------------------------------------
select from pg_temp.pay('rv1', 'acct_Rival', 'ada_rival', '{"kma_offer":"marathon","product_refs":["price_X"]}');
select pg_temp.check(pg_temp.c('rv1') = 'held 500+50' and (pg_temp.com('rv1')).product_name is null
  and (select s.offer_key = 'marathon' from public.program_sales s where s.id = pg_temp.q('rv1')),
  'a program without a list pays its one commission whatever the sale names, and names no product');

-- What merchants and creators read --------------------------------------------------------------
select pg_temp.check((select bool_and(case when r->>'sale_id' = pg_temp.t('m1') then r->>'product_name' = 'English Speaking Marathon'
      when r->>'sale_id' = pg_temp.t('p1') then r->>'product_name' = 'SpeakSix Premium'
      when r->>'sale_id' = pg_temp.t('x1') then not (r ? 'product_name') and r->>'reason' = 'product_not_in_program'
      else true end) and count(*) filter (where r ? 'product_name') = 10
    from jsonb_array_elements(pg_temp.call('owner', format('select public.workspace_program_sales(%L, %L)',
      pg_temp.q('acme'), '{}'))->'sales') r),
  'the merchant''s sales list names the product of each sale paid at a product''s rate, and gives the reason for the others');
select pg_temp.capture('product_rates_sales', pg_temp.call('owner', format('select public.workspace_program_sales(%L, %L)',
  pg_temp.q('acme'), '{"limit":3}')));
select pg_temp.check(not exists (select 1 from jsonb_array_elements(pg_temp.call('rival_owner',
    format('select public.workspace_program_sales(%L, %L)', pg_temp.q('rival'), '{}'))->'sales') r where r ? 'product_name'),
  'a program without a list reads as before');
select pg_temp.check((select count(*) filter (where r->>'program_name' = 'SpeakSix' and r ? 'product_name') = 8
    and count(*) filter (where r->>'program_name' = 'Rival Reader' and not (r ? 'product_name')) = 1
    and bool_and(r->>'product_name' is null or r->>'product_name' in ('English Speaking Marathon', 'SpeakSix Premium', 'Coaching'))
    from jsonb_array_elements(pg_temp.call('ada', 'select public.partner_program_earnings()')->'recent') r),
  'the creator sees which product each commission was for');
select pg_temp.capture('product_rates_earnings', pg_temp.call('ada', 'select public.partner_program_earnings()'));
select pg_temp.check((select l->'products' = (select jsonb_agg(x - 'codes') from jsonb_array_elements((pg_temp.program('acme')).products) x)
    from jsonb_array_elements(pg_temp.call('ada', 'select public.partner_program_links()')->'programs') l where l->>'slug' = (pg_temp.program('acme')).slug)
  and (select not (l ? 'products')
    from jsonb_array_elements(pg_temp.call('ada', 'select public.partner_program_links()')->'programs') l where l->>'slug' = (pg_temp.program('rival')).slug),
  'Links name each product''s rate without its codes, and say nothing new for a program with one commission');
select pg_temp.check((select s->'program'->'products' = (select jsonb_agg(x - 'codes') from jsonb_array_elements((pg_temp.program('acme')).products) x)
    and (select bool_and((b->>'slug' = (pg_temp.program('acme')).slug) = (b ? 'products')) from jsonb_array_elements(s->'programs') b)
    from pg_temp.call('ada', format('select public.partner_program_performance(%L)',
      jsonb_build_object('slug', (pg_temp.program('acme')).slug, 'days', 30))) s)
  and not (pg_temp.call('ada', format('select public.partner_program_performance(%L)',
      jsonb_build_object('slug', (pg_temp.program('rival')).slug, 'days', 30)))->'program' ? 'products'),
  'Performance names each product''s rate too, only for the program that pays per product');
select pg_temp.capture('product_rates_links', pg_temp.call('ada', 'select public.partner_program_links()'));
select pg_temp.capture('product_rates_performance', pg_temp.call('ada', format('select public.partner_program_performance(%L)',
  jsonb_build_object('slug', (pg_temp.program('acme')).slug, 'days', 30))));

-- Changing the list ---------------------------------------------------------------------------------
select from pg_temp.save('owner', 'acme', jsonb_build_object('products', jsonb_set((pg_temp.program('acme')).products,
  '{1,codes}', '["premium","price_PremiumMonthly","price_PremiumYearly","com.speaksix.weekly","com.speaksix.monthly","com.speaksix.annual"]')));
select pg_temp.check((select c.has_unpublished_changes and c.sha256 = t.agreement_sha256
    from kma_internal.program_check(pg_temp.program('acme')) c
    join public.affiliate_program_terms t on t.program_id = (pg_temp.program('acme')).id and t.version = 1),
  'a new code changes no word of the agreement, but is still something to publish');
select from pg_temp.save('owner', 'acme', jsonb_build_object('products', jsonb_set((pg_temp.program('acme')).products,
  '{0,commission_rate_bps}', '2500')));
select pg_temp.publish('owner', 'acme', '{}');
select pg_temp.check((pg_temp.program('acme')).live_terms_version = 2
  and (select t.terms->'products'->0->>'commission_rate_bps' = '2500'
    and t.terms->'products'->1->'codes' ? 'price_PremiumYearly' from public.affiliate_program_terms t
    where t.program_id = (pg_temp.program('acme')).id and t.version = 2),
  'publishing makes version 2 with the new rate and the new code');
select from pg_temp.pay('m3', 'acct_SpeakSix', 'ada', '{"kma_offer":"marathon"}');
select pg_temp.check(pg_temp.c('m3') = 'held 1470+147' and (pg_temp.com('m3')).terms_version = 1,
  'a creator who has not accepted version 2 is still paid at the rate they agreed to');
insert into public.affiliate_program_acceptances(member_id, program_id, terms_version, agreement_sha256, accepted_by, accepted_name, accepted_at)
  select m.id, m.program_id, 2, t.agreement_sha256, pg_temp.q('ada'), 'Ada Okafor', pg_temp.ago('4 days')
  from pg_temp.member('ada', 'acme') m join public.affiliate_program_terms t on t.program_id = m.program_id and t.version = 2;
select from pg_temp.pay('m4', 'acct_SpeakSix', 'ada', '{"kma_offer":"marathon"}');
select from pg_temp.pay('y1', 'acct_SpeakSix', 'ada', '{"product_refs":["price_PremiumYearly"]}');
select pg_temp.check(pg_temp.c('m4') = 'held 1225+122' and (pg_temp.com('m4')).terms_version = 2
  and pg_temp.c('y1') = 'held 980+98',
  'after accepting version 2 the Marathon pays 25%, and the new code is recognised');

-- The books and the doors ---------------------------------------------------------------------------
select pg_temp.check(pg_temp.books()
  and pg_temp.available('acme') = 100000 - (select sum(c.amount_minor + c.fee_minor) from public.program_commissions c
    where c.program_id = (pg_temp.program('acme')).id and c.status = 'held'),
  'every commission agrees with the balance: what each product earned was set aside, and nothing for the others');
select pg_temp.check((select count(*) = 7 and bool_and(not has_function_privilege('service_role', p.oid, 'execute')
    and not has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')
    and 'search_path=""' = any(p.proconfig))
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'kma_internal' and p.proname in ('program_terms_products', 'program_input_products', 'program_sale_refs',
    'program_sale_product', 'program_agreement_rate', 'program_agreement_rates', 'program_link_products')),
  'the new helpers are closed to every API role and run with an empty search path');

select 'ok ' || count(*) || ' program product rates assertions' from commission_assertions;
rollback;
