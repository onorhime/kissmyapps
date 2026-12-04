-- Provider-free test of the attribution window on tagged sales: a Stripe payment tagged with a
-- creator click is credited only when the click is inside the window of the published terms,
-- counted back from the payment. A payment tagged with an older click is recorded with the click
-- kept and credited to nobody, with the reason click_outside_window, and the merchant sees it
-- under exceptions. Email matching, renewals and creator promo codes keep working as before.
-- The worker's Stripe reads are replaced by the inputs given here; programs, products, links,
-- clicks, connections and analytics profiles are inserted directly.
begin;
set local time zone 'UTC';
create temporary table window_assertions(label text);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Program tag window assertion failed: %', label; end if;
  insert into window_assertions values (label);
end $$;
create function pg_temp.fails(statement text) returns text language plpgsql as $$
begin
  execute statement;
  return 'ok';
exception when others then
  return sqlstate || ' ' || sqlerrm;
end $$;
-- Payments are made at t(): five days ago. now() is fixed inside the transaction.
create function pg_temp.t(p_offset interval default '0') returns timestamptz language sql as $$
  select date_trunc('second', now()) - interval '5 days' + p_offset
$$;
create function pg_temp.epoch(p_at timestamptz) returns bigint language sql as $$
  select extract(epoch from p_at)::bigint
$$;
-- Stores a receipt the way the webhook does.
create function pg_temp.receipt(p_event text, p_type text, p_object text, p_intent text,
  p_at timestamptz default pg_temp.t(), p_account text default 'acct_WinA') returns jsonb language sql as $$
  select public.record_merchant_payment_event(jsonb_build_object(
    'platform_account_id', 'acct_KMAPlatform', 'livemode', true, 'account_id', p_account,
    'event_id', p_event, 'event_type', p_type, 'event_created', pg_temp.epoch(p_at),
    'object_id', p_object, 'payment_intent_id', p_intent, 'amount_minor', 4900, 'currency', 'usd',
    'payload_sha256', repeat('a', 64)))
$$;
-- The reference a worker holds for a receipt, leased the way a claim does.
create function pg_temp.ref(p_event text) returns jsonb language plpgsql security definer as $$
declare v_token uuid;
begin
  update public.merchant_payment_events
    set lease_until = clock_timestamp() + interval '2 minutes', lease_token = gen_random_uuid(),
      process_attempts = process_attempts + 1
    where event_id = p_event and processed_at is null and lease_token is null;
  select lease_token into v_token from public.merchant_payment_events where event_id = p_event;
  return jsonb_build_object('platform_account_id', 'acct_KMAPlatform', 'event_id', p_event,
    'lease_token', coalesce(v_token, '00000000-0000-4000-8000-000000000000'));
end $$;
create function pg_temp.done(p_event text) returns jsonb language sql as $$
  select public.finish_program_sale_receipt(pg_temp.ref(p_event) || '{"action":"done","code":"recorded"}')
$$;
-- A receipt, the sale the worker records from it after reading Stripe, and its finish.
-- Returns the answer of the sale call.
create function pg_temp.paid(p_event text, p_type text, p_object text, p_intent text, overrides jsonb default '{}',
  p_at timestamptz default pg_temp.t()) returns jsonb language plpgsql as $$
declare v jsonb;
begin
  perform pg_temp.receipt(p_event, p_type, p_object, case when p_type = 'invoice.paid' then null else p_intent end, p_at);
  v := public.record_program_sale(pg_temp.ref(p_event) || jsonb_build_object(
    'livemode', true, 'payment_intent_id', p_intent, 'charge_id', 'ch_' || substr(p_intent, 4),
    'amount_minor', 4900, 'currency', 'usd', 'refunded_minor', 0, 'paid_at', pg_temp.epoch(p_at)) || overrides);
  perform pg_temp.done(p_event);
  return v;
end $$;
-- A tag as the worker reads it from the payment's metadata.
create function pg_temp.tag(p_click text) returns jsonb language sql as $$
  select jsonb_build_object('kma_click', p_click, 'tag_source', 'metadata')
$$;
create function pg_temp.the_sale(p_intent text) returns public.program_sales language sql as $$
  select * from public.program_sales where payment_intent_id = p_intent
$$;
-- Credited to nobody, with the click kept and the reason given.
create function pg_temp.outside(p_intent text, p_click text) returns boolean language sql as $$
  select s.click_id = p_click and s.click_record_id is null and s.affiliate_id is null
    and s.match_source = 'metadata' and s.unmatched_reason = 'click_outside_window'
  from pg_temp.the_sale(p_intent) s
$$;
create function pg_temp.credited(p_intent text, p_click text, p_creator uuid, p_source text) returns boolean language sql as $$
  select s.click_id = p_click and s.affiliate_id = p_creator and s.click_record_id is not null
    and s.match_source = p_source and s.unmatched_reason is null
  from pg_temp.the_sale(p_intent) s
$$;
create function pg_temp.exceptions(p_user uuid, p_workspace uuid) returns jsonb language plpgsql as $$
declare v jsonb;
begin
  perform set_config('request.jwt.claims', jsonb_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  set local role authenticated;
  v := public.program_reconciliation_page(p_workspace, 'exceptions', null, null, null);
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return v;
exception when others then
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return jsonb_build_object('error', sqlstate);
end $$;
grant all on window_assertions to anon, authenticated, service_role;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

-- A workspace with a live program on one product, and another workspace ---------------------------
insert into auth.users(id, email, email_confirmed_at) values
  ('e9700000-0000-4000-8000-000000000001', 'owner@window.example', now()),
  ('e9700000-0000-4000-8000-000000000002', 'owner@other.example', now()),
  ('e9700000-0000-4000-8000-000000000003', 'creator@window.example', now());
insert into public.analytics_workspaces(id, name, created_by) values
  ('a9700000-0000-4000-8000-000000000001', 'Window', 'e9700000-0000-4000-8000-000000000001'),
  ('a9700000-0000-4000-8000-000000000002', 'Other', 'e9700000-0000-4000-8000-000000000002');
insert into public.analytics_workspace_members(workspace_id, user_id, role) values
  ('a9700000-0000-4000-8000-000000000001', 'e9700000-0000-4000-8000-000000000001', 'owner'),
  ('a9700000-0000-4000-8000-000000000002', 'e9700000-0000-4000-8000-000000000002', 'owner');
insert into public.merchant_businesses(id, business_name, email, created_by, workspace_id) values
  ('b9700000-0000-4000-8000-000000000001', 'Window business', 'owner@window.example',
    'e9700000-0000-4000-8000-000000000001', 'a9700000-0000-4000-8000-000000000001');
insert into public.merchant_connections(id, merchant_id, platform_account_id, livemode, account_id, status,
    charges_enabled, payouts_enabled, details_submitted, confirmed_at) values
  ('c9700000-0000-4000-8000-000000000001', 'b9700000-0000-4000-8000-000000000001', 'acct_KMAPlatform', true,
    'acct_WinA', 'active', true, true, true, now());
insert into public.platform_settings(singleton, tracking_base_url) values (true, 'https://tracking.example.invalid')
  on conflict (singleton) do update set tracking_base_url = excluded.tracking_base_url;
insert into public.products(id, slug, name, status) values
  ('29700000-0000-4000-8000-000000000001', 'window-fixture', 'Window fixture', 'active');
insert into public.funnels(id, product_id, key, name, destination_url, status, is_default) values
  ('79700000-0000-4000-8000-000000000001', '29700000-0000-4000-8000-000000000001', 'main', 'Main',
    'https://window.example/start', 'live', true);
-- Creators agreed to 30 days. The 60 days on the working copy are an unpublished edit.
insert into public.affiliate_programs(id, workspace_id, product_id, funnel_id, slug, status, name, category,
    tagline, landing_url, commission_type, commission_rate_bps, commission_duration, attribution_window_days,
    live_terms_version, first_published_at, created_by) values
  ('d9700000-0000-4000-8000-000000000001', 'a9700000-0000-4000-8000-000000000001', '29700000-0000-4000-8000-000000000001',
    '79700000-0000-4000-8000-000000000001', 'window-a', 'live', 'Window', 'education', 'Counts thirty days.',
    'https://window.example/start', 'percent', 3000, 'lifetime', 60, 1, now() - interval '120 days',
    'e9700000-0000-4000-8000-000000000001');
insert into public.affiliate_program_terms(program_id, version, terms, agreement, agreement_sha256, created_by) values
  ('d9700000-0000-4000-8000-000000000001', 1, '{"attribution_window_days":30}', '{}', repeat('a', 64),
    'e9700000-0000-4000-8000-000000000001');

-- Creators, links and clicks of different ages ----------------------------------------------------
insert into public.affiliates(id, public_name, slug, status) values
  ('39700000-0000-4000-8000-000000000001', 'Creator one', 'window-creator-one', 'active'),
  ('39700000-0000-4000-8000-000000000002', 'Creator two', 'window-creator-two', 'active');
alter table public.affiliate_links disable trigger affiliate_links_allocate_alias;
insert into public.affiliate_links(id, affiliate_id, product_id, funnel_id, name, public_code, tracking_url, status, tracking_environment) values
  ('49700000-0000-4000-8000-000000000001', '39700000-0000-4000-8000-000000000001', '29700000-0000-4000-8000-000000000001',
    '79700000-0000-4000-8000-000000000001', 'One', 'window_fixture_link_one',
    'https://tracking.example.invalid/r/window-creator-one/window_fixture_link_one', 'paused', 'live'),
  ('49700000-0000-4000-8000-000000000002', '39700000-0000-4000-8000-000000000002', '29700000-0000-4000-8000-000000000001',
    '79700000-0000-4000-8000-000000000001', 'Two', 'window_fixture_link_two',
    'https://tracking.example.invalid/r/window-creator-two/window_fixture_link_two', 'paused', 'live');
alter table public.affiliate_links enable trigger affiliate_links_allocate_alias;
-- Ages counted back from the payments at t(): 10 days, 45 days (outside the published 30 but
-- inside the unpublished 60), exactly 30 days, 30 days and one second, one minute after the
-- payment, 50 days, and 3 days (creator two).
insert into public.clicks(id, public_click_id, affiliate_link_id, affiliate_id, product_id, funnel_id,
    destination_url_snapshot, occurred_at, created_at, is_bot)
  select k.id::uuid, k.click, ('49700000-0000-4000-8000-00000000000' || k.creator)::uuid,
    ('39700000-0000-4000-8000-00000000000' || k.creator)::uuid, '29700000-0000-4000-8000-000000000001',
    '79700000-0000-4000-8000-000000000001', 'https://window.example/start', pg_temp.t(k.age), pg_temp.t(k.age), false
  from (values
    ('59700000-0000-4000-8000-000000000001', repeat('a1', 24), '1', interval '-10 days'),
    ('59700000-0000-4000-8000-000000000002', repeat('b2', 24), '1', interval '-45 days'),
    ('59700000-0000-4000-8000-000000000003', repeat('c3', 24), '1', interval '-30 days'),
    ('59700000-0000-4000-8000-000000000004', repeat('d4', 24), '1', interval '-30 days -1 second'),
    ('59700000-0000-4000-8000-000000000005', repeat('e5', 24), '1', interval '1 minute'),
    ('59700000-0000-4000-8000-000000000006', repeat('f6', 24), '1', interval '-50 days'),
    ('59700000-0000-4000-8000-000000000007', repeat('a7', 24), '2', interval '-3 days')
  ) k(id, click, creator, age);

-- A buyer identified with an email, who came back through creator two three days before paying.
insert into public.analytics_projects(id, workspace_id, name) values
  ('f9700000-0000-4000-8000-000000000001', 'a9700000-0000-4000-8000-000000000001', 'Window web');
insert into public.analytics_people(id, project_id, distinct_id, traits, environment, first_seen, last_seen) values
  ('99700000-0000-4000-8000-000000000001', 'f9700000-0000-4000-8000-000000000001', 'user-1',
    '{"email":"returning@window.example"}', 'production', pg_temp.t('-60 days'), pg_temp.t());
insert into public.analytics_sessions(project_id, person_id, session_key, environment, started_at, ended_at, platform, creator_click) values
  ('f9700000-0000-4000-8000-000000000001', '99700000-0000-4000-8000-000000000001', 'w1', 'production',
    pg_temp.t('-3 days'), pg_temp.t('-3 days'), 'web', repeat('a7', 24));

-- The schema --------------------------------------------------------------------------------------
select pg_temp.check((select count(*) = 0 from public.program_sales where unmatched_reason is not null),
  'no sale has a reason before any is recorded');
select pg_temp.check(not has_function_privilege('service_role', 'kma_internal.program_sale_clear_unmatched_reason()', 'execute')
  and not has_function_privilege('authenticated', 'kma_internal.program_sale_clear_unmatched_reason()', 'execute'),
  'no API role may call the trigger function');

-- One-off payments -------------------------------------------------------------------------------
select pg_temp.check(pg_temp.paid('evt_w1', 'payment_intent.succeeded', 'pi_w1', 'pi_w1', pg_temp.tag(repeat('a1', 24)))
    = jsonb_build_object('recorded', true, 'created', true, 'sale_id', (pg_temp.the_sale('pi_w1')).id,
      'status', 'paid', 'match_source', 'metadata', 'matched', true, 'fee_known', false)
  and pg_temp.credited('pi_w1', repeat('a1', 24), '39700000-0000-4000-8000-000000000001', 'metadata'),
  'a click 10 days before the payment is inside the window: the sale is the creator''s, and the answer is as before');
select pg_temp.check(pg_temp.paid('evt_w2', 'payment_intent.succeeded', 'pi_w2', 'pi_w2', pg_temp.tag(repeat('b2', 24)))
    = jsonb_build_object('recorded', true, 'created', true, 'sale_id', (pg_temp.the_sale('pi_w2')).id,
      'status', 'paid', 'match_source', 'metadata', 'matched', false, 'fee_known', false,
      'unmatched_reason', 'click_outside_window')
  and pg_temp.outside('pi_w2', repeat('b2', 24)),
  'a click 45 days before is outside the published 30 days (the unpublished 60 do not count): recorded, credited to nobody, with the reason');
select pg_temp.check(pg_temp.paid('evt_w3', 'payment_intent.succeeded', 'pi_w3', 'pi_w3', pg_temp.tag(repeat('c3', 24)))
    @> '{"matched":true}'
  and pg_temp.credited('pi_w3', repeat('c3', 24), '39700000-0000-4000-8000-000000000001', 'metadata'),
  'a click exactly 30 days before is still inside');
select pg_temp.check(pg_temp.paid('evt_w4', 'payment_intent.succeeded', 'pi_w4', 'pi_w4', pg_temp.tag(repeat('d4', 24)))
    @> '{"matched":false,"unmatched_reason":"click_outside_window"}'
  and pg_temp.outside('pi_w4', repeat('d4', 24)),
  'one second more and it is outside');
select pg_temp.check(pg_temp.paid('evt_w5', 'payment_intent.succeeded', 'pi_w5', 'pi_w5', pg_temp.tag(repeat('e5', 24)))
    @> '{"matched":true}'
  and pg_temp.credited('pi_w5', repeat('e5', 24), '39700000-0000-4000-8000-000000000001', 'metadata'),
  'a click stamped a minute after the payment (the clocks differ) is inside');
select pg_temp.check(pg_temp.paid('evt_w6', 'checkout.session.completed', 'cs_w6', 'pi_w6', jsonb_build_object(
      'checkout_session_id', 'cs_w6', 'kma_click', 'kma_' || repeat('b2', 24), 'tag_source', 'client_reference_id'))
    @> '{"matched":false,"unmatched_reason":"click_outside_window"}'
  and (select click_id = repeat('b2', 24) and click_record_id is null and match_source = 'client_reference_id'
    and unmatched_reason = 'click_outside_window' from pg_temp.the_sale('pi_w6')),
  'the same holds for a tag in client_reference_id');

-- The same sale recorded again (a later receipt, a refund) keeps the reason.
select pg_temp.check(pg_temp.paid('evt_w2_again', 'payment_intent.succeeded', 'pi_w2', 'pi_w2',
    pg_temp.tag(repeat('b2', 24)) || '{"refunded_minor":1000}') @> '{"created":false,"matched":false,"unmatched_reason":"click_outside_window"}'
  and pg_temp.outside('pi_w2', repeat('b2', 24)) and (pg_temp.the_sale('pi_w2')).refunded_minor = 1000,
  'recorded again, the sale still has its click, no creator and the reason');

-- An old tag gives way to the buyer's profile, which is matched only inside the window.
select pg_temp.check(pg_temp.paid('evt_w7', 'payment_intent.succeeded', 'pi_w7', 'pi_w7',
    pg_temp.tag(repeat('b2', 24)) || '{"buyer_email":"Returning@window.example"}') @> '{"match_source":"email","matched":true}'
  and pg_temp.credited('pi_w7', repeat('a7', 24), '39700000-0000-4000-8000-000000000002', 'email'),
  'with a tag outside the window, the buyer''s recent visit through another creator wins by email, and no reason is left');
-- A sale already matched by email keeps it when a receipt with an old tag comes later.
select pg_temp.paid('evt_w8_pi', 'payment_intent.succeeded', 'pi_w8', 'pi_w8', '{"buyer_email":"returning@window.example"}');
select pg_temp.check(pg_temp.paid('evt_w8_cs', 'checkout.session.completed', 'cs_w8', 'pi_w8', jsonb_build_object(
      'checkout_session_id', 'cs_w8', 'kma_click', repeat('b2', 24), 'tag_source', 'metadata')) @> '{"match_source":"email","matched":true}'
  and pg_temp.credited('pi_w8', repeat('a7', 24), '39700000-0000-4000-8000-000000000002', 'email'),
  'an email match made first is not undone by a tag outside the window');
-- An in-window tag still beats an email match, as before.
select pg_temp.paid('evt_w9_pi', 'payment_intent.succeeded', 'pi_w9', 'pi_w9', '{"buyer_email":"returning@window.example"}');
select pg_temp.check(pg_temp.paid('evt_w9_cs', 'checkout.session.completed', 'cs_w9', 'pi_w9', jsonb_build_object(
      'checkout_session_id', 'cs_w9') || pg_temp.tag(repeat('a1', 24))) @> '{"match_source":"metadata","matched":true}'
  and pg_temp.credited('pi_w9', repeat('a1', 24), '39700000-0000-4000-8000-000000000001', 'metadata'),
  'a tag inside the window still takes the sale from an email match');

-- Only new sales are checked: a sale credited to an old tag before this change (written here as
-- the earlier function left it) keeps its match when a later receipt records it again.
insert into public.program_sales(program_id, connection_id, account_id, payment_intent_id, charge_id, amount_minor,
    currency, paid_at, click_id, click_record_id, affiliate_id, match_source) values
  ('d9700000-0000-4000-8000-000000000001', 'c9700000-0000-4000-8000-000000000001', 'acct_WinA', 'pi_w10', 'ch_w10',
    4900, 'USD', pg_temp.t(), repeat('f6', 24), '59700000-0000-4000-8000-000000000006',
    '39700000-0000-4000-8000-000000000001', 'metadata');
select pg_temp.check(pg_temp.paid('evt_w10', 'payment_intent.succeeded', 'pi_w10', 'pi_w10',
    pg_temp.tag(repeat('f6', 24)) || '{"refunded_minor":500}') @> '{"created":false,"matched":true}'
  and pg_temp.credited('pi_w10', repeat('f6', 24), '39700000-0000-4000-8000-000000000001', 'metadata')
  and (pg_temp.the_sale('pi_w10')).refunded_minor = 500,
  'a sale credited to its tag before the change is not unmatched by a later receipt');

-- Subscriptions ----------------------------------------------------------------------------------
-- The first payment, 35 days ago, is tagged with a click made 10 days before it. Stripe copies the
-- subscription's tag onto every invoice, so the renewal carries the same click, by then 45 days
-- old and outside the window: the renewal follows the first sale, with no reason.
select pg_temp.paid('evt_s1', 'invoice.paid', 'in_s1', 'pi_s1', jsonb_build_object('invoice_id', 'in_s1',
  'subscription_id', 'sub_w1', 'billing_reason', 'subscription_create') || pg_temp.tag(repeat('b2', 24)), pg_temp.t('-35 days'));
select pg_temp.check(pg_temp.paid('evt_s1_r1', 'invoice.paid', 'in_s1r1', 'pi_s1r1', jsonb_build_object('invoice_id', 'in_s1r1',
      'subscription_id', 'sub_w1', 'billing_reason', 'subscription_cycle') || pg_temp.tag(repeat('b2', 24)))
    @> '{"match_source":"subscription","matched":true}'
  and pg_temp.credited('pi_s1', repeat('b2', 24), '39700000-0000-4000-8000-000000000001', 'metadata')
  and pg_temp.credited('pi_s1r1', repeat('b2', 24), '39700000-0000-4000-8000-000000000001', 'subscription')
  and (select subscription_sequence = 2 and first_sale_id = (pg_temp.the_sale('pi_s1')).id from pg_temp.the_sale('pi_s1r1')),
  'a renewal whose own tag is outside the window follows the first sale of its subscription');
-- A renewal recorded before its first payment stands alone with the reason, and loses the reason
-- when the first payment arrives and is matched.
select pg_temp.check(pg_temp.paid('evt_s2_r1', 'invoice.paid', 'in_s2r1', 'pi_s2r1', jsonb_build_object('invoice_id', 'in_s2r1',
      'subscription_id', 'sub_w2', 'billing_reason', 'subscription_cycle') || pg_temp.tag(repeat('b2', 24)))
    @> '{"matched":false,"unmatched_reason":"click_outside_window"}',
  'a renewal seen before its first payment, with a tag outside the window, is unmatched with the reason');
select pg_temp.paid('evt_s2', 'invoice.paid', 'in_s2', 'pi_s2', jsonb_build_object('invoice_id', 'in_s2',
  'subscription_id', 'sub_w2', 'billing_reason', 'subscription_create') || pg_temp.tag(repeat('b2', 24)), pg_temp.t('-35 days'));
select pg_temp.check(pg_temp.credited('pi_s2', repeat('b2', 24), '39700000-0000-4000-8000-000000000001', 'metadata')
  and pg_temp.credited('pi_s2r1', repeat('b2', 24), '39700000-0000-4000-8000-000000000001', 'subscription'),
  'when its first payment is recorded and matched, the renewal follows it and the reason goes');
-- A subscription whose first payment was tagged with a click outside the window: no sale of it
-- is credited.
select pg_temp.paid('evt_s3', 'invoice.paid', 'in_s3', 'pi_s3', jsonb_build_object('invoice_id', 'in_s3',
  'subscription_id', 'sub_w3', 'billing_reason', 'subscription_create') || pg_temp.tag(repeat('f6', 24)));
select pg_temp.paid('evt_s3_r1', 'invoice.paid', 'in_s3r1', 'pi_s3r1', jsonb_build_object('invoice_id', 'in_s3r1',
  'subscription_id', 'sub_w3', 'billing_reason', 'subscription_cycle') || pg_temp.tag(repeat('f6', 24)), pg_temp.t('4 days'));
select pg_temp.check(pg_temp.outside('pi_s3', repeat('f6', 24)) and pg_temp.outside('pi_s3r1', repeat('f6', 24)),
  'a subscription that began with a click outside the window is credited to nobody, renewals included');

-- Creator promo codes are not affected ---------------------------------------------------------------
insert into public.affiliate_program_members(id, program_id, affiliate_id, status, terms_version, main_link_id,
    joined_by, activated_at) values
  ('69700000-0000-4000-8000-000000000001', 'd9700000-0000-4000-8000-000000000001', '39700000-0000-4000-8000-000000000002',
    'active', 1, '49700000-0000-4000-8000-000000000002', 'e9700000-0000-4000-8000-000000000003', now() - interval '100 days');
insert into public.program_promo_codes(program_id, member_id, code, account_id, discount_bps, stripe_promotion_code_id,
    status, activated_at) values
  ('d9700000-0000-4000-8000-000000000001', '69700000-0000-4000-8000-000000000001', 'TWO10', 'acct_WinA', 1000,
    'promo_WindowTwo', 'active', now() - interval '100 days');
select pg_temp.check(pg_temp.paid('evt_p1', 'checkout.session.completed', 'cs_p1', 'pi_p1', jsonb_build_object(
      'checkout_session_id', 'cs_p1', 'promotion_code_id', 'promo_WindowTwo') || pg_temp.tag(repeat('b2', 24)))
    @> '{"match_source":"promotion_code","matched":true}'
  and (select affiliate_id = '39700000-0000-4000-8000-000000000002' and unmatched_reason is null from pg_temp.the_sale('pi_p1')),
  'a sale paid with a creator''s promo code is that creator''s, whatever the age of the tag');

-- The reason never sits on a credited sale -------------------------------------------------------------
select pg_temp.check(pg_temp.fails($q$update public.program_sales set unmatched_reason = 'something_else'
    where payment_intent_id = 'pi_w2'$q$) like '23514%'
  and pg_temp.fails($q$insert into public.program_sales(program_id, connection_id, account_id, payment_intent_id, amount_minor,
    currency, paid_at, unmatched_reason) values ('d9700000-0000-4000-8000-000000000001', 'c9700000-0000-4000-8000-000000000001',
    'acct_WinA', 'pi_bad', 100, 'USD', now(), 'click_outside_window')$q$) like '23514%',
  'only the known reason, and only on a sale that has a click id and no creator');
update public.program_sales set unmatched_reason = 'click_outside_window' where payment_intent_id = 'pi_w1';
select pg_temp.check((pg_temp.the_sale('pi_w1')).unmatched_reason is null, 'a credited sale drops a reason written onto it');
select pg_temp.check((select count(*) = 5 from public.program_sales where unmatched_reason = 'click_outside_window')
  and not exists (select 1 from public.program_sales where unmatched_reason is not null
    and (click_record_id is not null or affiliate_id is not null or click_id is null)),
  'exactly the five sales outside the window carry the reason');

-- What the merchant sees ---------------------------------------------------------------------------------
create temporary table seen as select pg_temp.exceptions('e9700000-0000-4000-8000-000000000001',
  'a9700000-0000-4000-8000-000000000001') as answer;
select pg_temp.check((select (select count(*) from jsonb_array_elements(answer->'rows') r
      where r->>'label' = 'Creator click older than the attribution window · not credited' and r->>'program' = 'Window') = 5
    and answer->'rows' @> jsonb_build_array(jsonb_build_object('id', (pg_temp.the_sale('pi_w2')).id, 'reference', 'pi_w2'))
    and not answer->'rows' @> jsonb_build_array(jsonb_build_object('reference', 'pi_w1'))
    and not answer::text ~* 'window\.example|b2b2b2' from seen),
  'the merchant sees each sale outside the window under exceptions, by its payment, without the click or the buyer');
select pg_temp.check(pg_temp.exceptions('e9700000-0000-4000-8000-000000000002', 'a9700000-0000-4000-8000-000000000001') ? 'error'
  and (select count(*) = 0 from jsonb_array_elements(pg_temp.exceptions('e9700000-0000-4000-8000-000000000002',
    'a9700000-0000-4000-8000-000000000002')->'rows') r where r->>'label' like 'Creator click older%'),
  'another workspace sees none of them');

select 'ok ' || count(*) || ' program tag window assertions' from window_assertions;
rollback;
