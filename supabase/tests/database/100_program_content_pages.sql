-- The content hub through the real functions: a merchant lists pages of its own site, every
-- creator link can open any of them with ?content=<key>, the click is recorded and credited
-- through the one tracking path, and what each page brought is counted for the merchant and
-- for each creator. Pages off the brand's site are refused; a removed page keeps its key, so
-- a link shared for it opens the landing page and never another page.
begin;
set local time zone 'UTC';
create temporary table pages_assertions(label text);
create temporary table qa(key text primary key, value text);
create function pg_temp.check(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is distinct from true then raise exception 'Program pages assertion failed: %', label; end if;
  insert into pages_assertions values (label);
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
create function pg_temp.hub(who text default 'owner') returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_pages(%L)', pg_temp.q('workspace')))
$$;
create function pg_temp.save(input jsonb, who text default 'owner') returns jsonb language sql as $$
  select pg_temp.call(who, format('select public.workspace_program_save_page(%L, %L)', pg_temp.q('workspace'), input))
$$;
create function pg_temp.try_save(input jsonb, who text default 'owner') returns text language sql as $$
  select pg_temp.try(who, format('select public.workspace_program_save_page(%L, %L)', pg_temp.q('workspace'), input))
$$;
create function pg_temp.page_id(page_key text) returns uuid language sql as $$
  select g.id from public.program_pages g where g.program_id = (pg_temp.program()).id and g.key = page_key
$$;
create function pg_temp.keys(answer jsonb) returns text language sql as $$
  select coalesce(string_agg(g->>'key', ' ' order by o), '') from jsonb_array_elements(answer->'pages') with ordinality as x(g, o)
$$;
create function pg_temp.seen(who text) returns jsonb language sql as $$
  select pg_temp.call(who, 'select public.partner_program_pages()')->'programs'
$$;
-- The redirect function's call, as the service role.
create function pg_temp.open(path text, page text) returns jsonb language plpgsql as $$
declare result jsonb;
begin
  perform set_config('request.jwt.claims', '', true);
  set local role service_role;
  select to_jsonb(r) into result from public.register_program_page_click(path, page, '{}'::jsonb) r;
  reset role;
  return result;
exception when others then
  reset role;
  raise;
end $$;
create function pg_temp.main_path() returns text language sql as $$
  select a.path from kma_internal.tracking_link_aliases a
  join public.affiliate_program_members m on m.main_link_id = a.link_id
  where m.program_id = (pg_temp.program()).id and m.affiliate_id = 'ec990000-0000-4000-8000-000000000001'
  order by a.path limit 1
$$;
create function pg_temp.epoch(p_at timestamptz) returns bigint language sql as $$ select ceil(extract(epoch from p_at))::bigint $$;
create function pg_temp.ref(p_event text) returns jsonb language plpgsql security definer as $$
declare v_lease uuid;
begin
  update public.merchant_payment_events
    set lease_until = clock_timestamp() + interval '2 minutes', lease_token = gen_random_uuid(),
      process_attempts = process_attempts + 1
    where event_id = p_event and processed_at is null and lease_token is null;
  select lease_token into v_lease from public.merchant_payment_events where event_id = p_event;
  return jsonb_build_object('platform_account_id', 'acct_KMAPlatform', 'event_id', p_event, 'lease_token', v_lease);
end $$;
-- A buyer who came through a page link pays: the webhook's receipt, then the worker's sale.
create function pg_temp.pay(k text, tag text) returns jsonb language plpgsql as $$
declare v jsonb;
begin
  perform public.record_merchant_payment_event(jsonb_build_object(
    'platform_account_id', 'acct_KMAPlatform', 'livemode', true, 'account_id', 'acct_CohortPages',
    'event_id', 'evt_' || k, 'event_type', 'payment_intent.succeeded', 'event_created', pg_temp.epoch(clock_timestamp()) + 2,
    'object_id', 'pi_' || k, 'payment_intent_id', 'pi_' || k, 'amount_minor', 4900, 'currency', 'usd',
    'kma_click', tag, 'tag_source', 'metadata', 'payload_sha256', repeat('a', 64)));
  v := public.record_program_sale(pg_temp.ref('evt_' || k) || jsonb_build_object(
    'livemode', true, 'payment_intent_id', 'pi_' || k, 'charge_id', 'ch_' || k, 'amount_minor', 4900, 'currency', 'usd',
    'refunded_minor', 0, 'paid_at', pg_temp.epoch(clock_timestamp()), 'kma_click', tag, 'tag_source', 'metadata'));
  perform public.finish_program_sale_receipt(pg_temp.ref('evt_' || k) || '{"action":"done","code":"recorded"}');
  set constraints all immediate;
  set constraints all deferred;
  return v;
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
grant all on qa, pages_assertions to anon, authenticated, service_role;
grant execute on all functions in schema pg_temp to anon, authenticated, service_role;

insert into auth.users(id, email, email_confirmed_at, raw_user_meta_data) values
  ('eb990000-0000-4000-8000-000000000001', 'owner@cohort.example.test', now(), '{"company":"Cohort"}'),
  ('eb990000-0000-4000-8000-000000000002', 'analyst@cohort.example.test', now(), '{}'),
  ('eb990000-0000-4000-8000-000000000011', 'operations@kma.example.test', now(), '{}'),
  ('eb990000-0000-4000-8000-000000000021', 'ines@creators.example.test', now(), '{}'),
  ('eb990000-0000-4000-8000-000000000022', 'joel@creators.example.test', now(), '{}');
insert into qa values ('owner', 'eb990000-0000-4000-8000-000000000001'),
  ('analyst', 'eb990000-0000-4000-8000-000000000002'),
  ('kma_operations', 'eb990000-0000-4000-8000-000000000011'),
  ('member', 'eb990000-0000-4000-8000-000000000021'), ('browser', 'eb990000-0000-4000-8000-000000000022');
insert into public.admin_users(user_id, role) values (pg_temp.q('kma_operations'), 'operations');
insert into public.affiliates(id, public_name, slug, status) values
  ('ec990000-0000-4000-8000-000000000001', 'Ines Creator', 'pages-ines', 'active'),
  ('ec990000-0000-4000-8000-000000000002', 'Joel Creator', 'pages-joel', 'active');
insert into public.affiliate_users(affiliate_id, user_id, role, active, activation_pending, activated_at) values
  ('ec990000-0000-4000-8000-000000000001', pg_temp.q('member'), 'owner', true, false, now()),
  ('ec990000-0000-4000-8000-000000000002', pg_temp.q('browser'), 'owner', true, false, now());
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
select id, 'acct_KMAPlatform', true, 'acct_CohortPages', 'active', 'Cohort Ltd', 'GB', true, true, now(), now() from business;

-- The site of an address -------------------------------------------------------------------------
select pg_temp.check(
  kma_internal.program_site_of('https://marathon.speaksix.com/a') = 'speaksix.com'
  and kma_internal.program_site_of('https://speaksix.com') = 'speaksix.com'
  and kma_internal.program_site_of('https://shop.brand.co.uk/x?y=1') = 'brand.co.uk'
  and kma_internal.program_site_of('https://brand.co.uk') = 'brand.co.uk'
  and kma_internal.program_site_of('https://brand.vercel.app/start') = 'brand.vercel.app'
  and kma_internal.program_site_of('https://Learn.Brand.io:8443/p') = 'brand.io'
  and kma_internal.program_site_of(null) is null,
  'the site of an address is its registrable domain, with shared hosting and two-part endings kept apart');

-- No program yet --------------------------------------------------------------------------------
select pg_temp.check(pg_temp.hub() = '{"program":false,"can_manage":true,"site":null,"pages":[]}'::jsonb,
  'before there is a program the hub has no program and no pages');
select pg_temp.check(pg_temp.try_save('{"title":"Lesson","url":"https://cohort-app.io/l"}') = '22023 program_required',
  'there is nothing to add pages to before there is a program');

-- A draft program on cohort-app.io ---------------------------------------------------------------
select pg_temp.call('owner', format('select public.workspace_program_save(%L, %L)', pg_temp.q('workspace'),
  '{"name":"Cohort","category":"education","tagline":"Speak with confidence in twelve weeks.",
    "landing_url":"https://cohort-app.io/start","commission_type":"percent","commission_rate_bps":3000,
    "commission_duration":"first_payment"}'::jsonb));
select pg_temp.save('{"title":"  Ordering   coffee ","url":"https://learn.cohort-app.io/lessons/ordering-coffee",
  "description":"Order a latte without freezing."}');
select pg_temp.save('{"title":"Ordering coffee","url":"https://cohort-app.io/lessons/ordering-coffee-2","description":null}');
select pg_temp.save('{"title":"¡Small talk!","url":"https://cohort-app.io/lessons/small-talk"}');
select pg_temp.check(
  (select h->>'site' = 'cohort-app.io' and pg_temp.keys(h) = 'ordering-coffee ordering-coffee-2 small-talk'
    and h->'pages'->0 @> '{"title":"Ordering coffee","description":"Order a latte without freezing.","clicks":0,"sales":0}'
    and h->'pages'->1->'description' = 'null'::jsonb
   from pg_temp.hub() h),
  'the owner adds pages on the program''s site and subdomains; keys come from titles and never repeat');
select pg_temp.check(
  pg_temp.try_save('{"title":"Elsewhere","url":"https://lessons-elsewhere.io/x"}') = '22023 page_off_site'
  and pg_temp.try_save('{"title":"Lookalike","url":"https://cohort-app.io.evil.io/x"}') = '22023 page_off_site'
  and pg_temp.try_save('{"title":"Plain","url":"http://cohort-app.io/x"}') = '22023 invalid_page_url'
  and pg_temp.try_save('{"title":"Fragment","url":"https://cohort-app.io/x#top"}') = '22023 invalid_page_url'
  and pg_temp.try_save('{"title":"  ","url":"https://cohort-app.io/x"}') = '22023 invalid_title'
  and pg_temp.try_save(jsonb_build_object('title', repeat('a', 81), 'url', 'https://cohort-app.io/x')) = '22023 invalid_title'
  and pg_temp.try_save(jsonb_build_object('title', 'Long', 'url', 'https://cohort-app.io/x', 'description', repeat('a', 201))) = '22023 invalid_description'
  and pg_temp.try_save('{"title":"Extra","url":"https://cohort-app.io/x","price":3}') = '22023 invalid_input'
  and pg_temp.try_save('{"id":"9f0c0000-0000-4000-8000-000000000000","title":"Gone","url":"https://cohort-app.io/x"}') = 'P0002 page_not_found',
  'a page off the site, a lookalike host, plain http, a fragment, a missing or long title, a long description, other fields and an unknown page are refused');
select pg_temp.check(
  (select h->>'can_manage' = 'false' and jsonb_array_length(h->'pages') = 3 from pg_temp.hub('analyst') h)
  and pg_temp.try_save('{"title":"Mine","url":"https://cohort-app.io/x"}', 'analyst') = '42501'
  and pg_temp.try('analyst', format('select public.workspace_program_remove_page(%L, %L)', pg_temp.q('workspace'), pg_temp.page_id('small-talk'))) = '42501'
  and pg_temp.try('member', format('select public.workspace_program_pages(%L)', pg_temp.q('workspace'))) <> 'ok',
  'an analyst reads the hub but cannot change it, and a creator cannot read the merchant''s hub');

-- Changing, ordering --------------------------------------------------------------------------------
select pg_temp.save(jsonb_build_object('id', pg_temp.page_id('ordering-coffee-2'), 'title', 'Coffee, part two',
  'url', 'https://cohort-app.io/lessons/coffee-2'));
select pg_temp.call('owner', format('select public.workspace_program_move_page(%L, %L, %L)', pg_temp.q('workspace'),
  pg_temp.page_id('small-talk'), 'up'));
select pg_temp.call('owner', format('select public.workspace_program_move_page(%L, %L, %L)', pg_temp.q('workspace'),
  pg_temp.page_id('ordering-coffee'), 'up'));
select pg_temp.check(
  (select pg_temp.keys(h) = 'ordering-coffee small-talk ordering-coffee-2'
    and h->'pages'->2 @> '{"title":"Coffee, part two","url":"https://cohort-app.io/lessons/coffee-2"}' from pg_temp.hub() h)
  and pg_temp.try('owner', format('select public.workspace_program_move_page(%L, %L, %L)', pg_temp.q('workspace'),
    pg_temp.page_id('small-talk'), 'left')) = '22023 invalid_input',
  'a new title or address keeps the key; pages move one place at a time, the first stays first');
select pg_temp.check(pg_temp.seen('member') = '[]'::jsonb, 'creators see no pages of a draft');

-- Published, one creator joins ------------------------------------------------------------------
select pg_temp.call('owner', format('select public.workspace_program_mark_agreement_read(%L, %L)', pg_temp.q('workspace'),
  pg_temp.call('owner', format('select public.workspace_program_agreement(%L)', pg_temp.q('workspace')))->>'sha256'));
select pg_temp.call('owner', format('select public.workspace_program_submit(%L, %s)', pg_temp.q('workspace'), (pg_temp.program()).revision));
select pg_temp.call('kma_operations', format('select public.review_admin_program(%L)',
  jsonb_build_object('program_id', (pg_temp.program()).id, 'decision', 'approve', 'note', null)));
select pg_temp.call('member', format('select public.partner_program_join(%L)',
  jsonb_build_object('slug', d->'program'->>'slug', 'terms_version', d->'program'->'terms_version',
    'agreement_sha256', d->'program'->>'agreement_sha256')))
from (select pg_temp.call('member', format('select public.partner_program_detail(%L)', (pg_temp.program()).slug)) d) x;
select pg_temp.check(
  (select jsonb_array_length(pg_temp.seen('member')) = 1 and s->>'slug' = (pg_temp.program()).slug
    and string_agg(g->>'key', ' ' order by o) = 'ordering-coffee small-talk ordering-coffee-2'
   from jsonb_array_elements(pg_temp.seen('member')) s, jsonb_array_elements(s->'pages') with ordinality as x(g, o)
   group by s)
  and pg_temp.seen('browser') = '[]'::jsonb,
  'the member reads the pages in the brand''s order; a creator who has not joined reads none');

-- Clicks ------------------------------------------------------------------------------------------
insert into qa select 'visit', pg_temp.open(pg_temp.main_path(), 'ordering-coffee')::text;
select pg_temp.check(
  (select v->>'destination_url' = 'https://learn.cohort-app.io/lessons/ordering-coffee' and v->>'click_id' is not null
    and exists (select 1 from public.program_page_clicks c join public.clicks k on k.id = c.click_record_id
      where k.public_click_id = v->>'click_id' and c.page_id = pg_temp.page_id('ordering-coffee'))
   from (select value::jsonb v from qa where key = 'visit') x),
  'a link with ?content opens that page, records the click as any other and notes the page for it');
select pg_temp.check(
  (select v->>'destination_url' = 'https://cohort-app.io/start' and v->>'click_id' is not null
     and not exists (select 1 from public.program_page_clicks c join public.clicks k on k.id = c.click_record_id
       where k.public_click_id = v->>'click_id')
   from pg_temp.open(pg_temp.main_path(), 'no-such-page') v)
  and (select v->>'destination_url' = 'https://cohort-app.io/start' from pg_temp.open(pg_temp.main_path(), 'Not A Key') v),
  'an unknown or malformed key opens the landing page and still records the click');
select pg_temp.pay('page1', (select value::jsonb->>'click_id' from qa where key = 'visit'));
-- The commission the money path sets aside for the sale once its fee is known, written here
-- as it would be (the balance is not part of this suite).
insert into public.program_commissions(sale_id, program_id, member_id, affiliate_id, terms_version, status, currency,
  basis_minor, commission_type, commission_rate_bps, fee_bps, earned_minor, amount_minor, fee_earned_minor, fee_minor, hold_until)
select s.id, m.program_id, m.id, m.affiliate_id, m.terms_version, 'held', 'USD', 4900, 'percent', 3000, 1000, 1470, 1470,
  147, 147, now() + interval '30 days'
from public.program_sales s
join public.affiliate_program_members m on m.program_id = s.program_id and m.affiliate_id = s.affiliate_id
where s.payment_intent_id = 'pi_page1';
select 'capture workspace_program_pages ' || pg_temp.hub()::text;
select 'capture partner_program_pages ' || pg_temp.call('member', 'select public.partner_program_pages()')::text;
select pg_temp.check(
  (select h->'pages'->0 @> '{"key":"ordering-coffee","clicks":1,"sales":1}' and h->'pages'->1 @> '{"clicks":0,"sales":0}'
   from pg_temp.hub() h)
  and (select g @> '{"key":"ordering-coffee","clicks":1,"sales":1,"earnings_minor":1470}'
   from jsonb_array_elements(pg_temp.seen('member')->0->'pages') g where g->>'key' = 'ordering-coffee'),
  'the merchant and the creator see the click that opened the page and the sale it brought');

-- A paused program, a removed page -------------------------------------------------------------
update public.affiliate_programs set status = 'paused', pause_reason = 'merchant' where id = (pg_temp.program()).id;
select pg_temp.check(
  (select v->>'destination_url' = 'https://cohort-app.io/lessons/small-talk' and v->'click_id' = 'null'::jsonb
   from pg_temp.open(pg_temp.main_path(), 'small-talk') v),
  'while the program is paused a page link still opens the page, recording and crediting nothing');
update public.affiliate_programs set status = 'live', pause_reason = null where id = (pg_temp.program()).id;
select pg_temp.call('owner', format('select public.workspace_program_remove_page(%L, %L)', pg_temp.q('workspace'),
  pg_temp.page_id('ordering-coffee')));
select pg_temp.save('{"title":"Ordering coffee","url":"https://cohort-app.io/lessons/ordering-coffee-new"}');
select pg_temp.check(
  pg_temp.keys(pg_temp.hub()) = 'small-talk ordering-coffee-2 ordering-coffee-3'
  and (select v->>'destination_url' = 'https://cohort-app.io/start' from pg_temp.open(pg_temp.main_path(), 'ordering-coffee') v)
  and pg_temp.try('owner', format('select public.workspace_program_remove_page(%L, %L)', pg_temp.q('workspace'),
    pg_temp.page_id('ordering-coffee'))) = 'P0002 page_not_found',
  'a removed page leaves the hub, its links open the landing page, and its key is never given to a new page');

-- Who may call what --------------------------------------------------------------------------------
select pg_temp.check(
  not has_function_privilege('authenticated', 'public.register_program_page_click(text,text,jsonb)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.register_program_page_click(text,text,jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.partner_program_pages()', 'EXECUTE')
  and not has_table_privilege('authenticated', 'public.program_pages', 'SELECT')
  and not has_table_privilege('authenticated', 'public.program_page_clicks', 'SELECT'),
  'only the redirect may register a page click, and signed-in users read pages only through the functions');

select 'ok ' || count(*) || ' program pages assertions' from pages_assertions;
rollback;
