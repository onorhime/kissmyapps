-- App Store purchases sent by the merchant's own server.
-- RevenueCat and Adapty report store purchases to KissMyApps. A merchant without either (SpeakSix
-- uses StoreKit 2 and its own server) can now connect "App Store, sent by your server": the
-- console shows an address and an Authorization header value once, as for the other tools, and
-- takes the app's bundle ID and Apple's commission (15% or 30%).
--   * The merchant's server posts Apple's signed transaction (JWS) for each purchase and refund.
--     The program-store-webhook Edge Function checks Apple's signature itself (certificate chain
--     to Apple Root CA - G3, Apple's markers on the intermediate and the signing certificate)
--     and passes the plain event here, with the transaction's bundle ID and the subscription's
--     start. A transaction of another app than the connection's is refused (22023 wrong_app).
--   * From here it is the RevenueCat and Adapty path: production only, the first paid payment is
--     the sale (a trial conversion counts as the first payment), renewals follow their first
--     sale, a refund takes the commission back.
--   * Apple's transaction has no tax and no cut: the cut is taken at the connection's rate, no
--     tax is taken off, and a price in another currency than the program's is converted at the
--     reference rate of its day (attribution_fx_rates; with no rate it earns nothing, as before).
--   * A first payment after a free trial counts the attribution window back from the trial's
--     start, when the store says when that was and it is at most 31 days earlier. Only this
--     connection says it for now; RevenueCat and Adapty sales are judged as before.
-- RevenueCat and Adapty connections, events and answers are unchanged.
begin;

alter table public.program_store_connections drop constraint program_store_connections_provider_check;
alter table public.program_store_connections
  add constraint program_store_connections_provider_check check (provider in ('revenuecat', 'adapty', 'app_store_server')),
  add column bundle_id text check (bundle_id ~ '^[A-Za-z0-9][A-Za-z0-9.-]{0,154}$'),
  add column store_fee_bps integer check (store_fee_bps in (1500, 3000)),
  add constraint program_store_connection_app_store
    check ((provider = 'app_store_server') = (bundle_id is not null and store_fee_bps is not null));
alter table public.program_sales drop constraint program_sales_source_check;
alter table public.program_sales add constraint program_sales_source_check
  check (source in ('stripe', 'revenuecat', 'adapty', 'app_store_server'));

-- The person's latest creator click at or before the payment and not before p_since, found as
-- program_store_click finds it.
create function kma_internal.program_store_click_since(p_product uuid, p_person uuid, p_at timestamptz,
  p_since timestamptz, out click_id text, out click_record_id uuid, out affiliate_id uuid)
language sql stable set search_path = '' as $$
  select s.creator_click, c.id, c.affiliate_id
  from (
    select x.creator_click from public.analytics_sessions x
    where x.person_id = p_person and x.creator_click is not null
    union
    select i.creator_click from public.attribution_installs i
    where i.person_id = p_person and i.creator_click is not null and i.verdict in ('counted', 'flagged')) s
  cross join lateral kma_internal.program_sale_click(p_product, s.creator_click) k
  join public.clicks c on c.id = k.click_record_id
  where c.occurred_at <= p_at and c.occurred_at >= p_since
  order by c.occurred_at desc, c.id desc
  limit 1
$$;

drop function public.workspace_store_connection_create(uuid, uuid, text);

create or replace function kma_internal.program_store_connection_json(c public.program_store_connections) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', c.id, 'provider', c.provider, 'project_id', c.project_id,
    'project_name', (select pr.name from public.analytics_projects pr where pr.id = c.project_id),
    'status', c.status, 'created_at', c.created_at, 'last_event_at', c.last_event_at,
    'events_30d', n.events, 'sales_30d', n.sales, 'ignored_30d', n.ignored,
    'webhook_url', kma_internal.program_store_webhook_url(c.provider))
    || case when c.provider = 'app_store_server'
      then jsonb_build_object('bundle_id', c.bundle_id, 'store_fee_bps', c.store_fee_bps) else '{}'::jsonb end
  from (select count(*) as events, count(*) filter (where e.outcome = 'sale') as sales,
      count(*) filter (where e.outcome like 'ignored\_%' or e.outcome like 'unmatched\_%') as ignored
    from public.program_store_events e
    where e.connection_id = c.id and e.received_at >= now() - interval '30 days') n
$$;

create function public.workspace_store_connection_create(p_workspace_id uuid, p_project_id uuid, p_provider text,
  p_bundle_id text default null, p_store_fee_bps integer default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  c public.program_store_connections;
  v_value text;
begin
  if p_provider is null or p_provider not in ('revenuecat', 'adapty', 'app_store_server') then
    perform kma_internal.program_fail('invalid_provider', 'Choose RevenueCat, Adapty or the App Store');
  end if;
  -- The App Store, sent by the merchant's server: the app's bundle ID and Apple's cut.
  if p_provider = 'app_store_server' then
    if p_bundle_id is null or p_bundle_id !~ '^[A-Za-z0-9][A-Za-z0-9.-]{0,154}$' then
      perform kma_internal.program_fail('invalid_bundle_id', 'Enter the app''s bundle ID, such as com.example.app');
    end if;
    if p_store_fee_bps is null or p_store_fee_bps not in (1500, 3000) then
      perform kma_internal.program_fail('invalid_store_fee', 'Choose Apple''s commission: 15% or 30%');
    end if;
  elsif p_bundle_id is not null or p_store_fee_bps is not null then
    perform kma_internal.program_fail('invalid_input', 'Only the App Store connection takes a bundle ID and a fee');
  end if;
  if not exists (select 1 from public.analytics_projects pr where pr.id = p_project_id and pr.workspace_id = p_workspace_id) then
    perform kma_internal.program_fail('project_not_found', 'Project not found', 'P0002');
  end if;
  perform pg_advisory_xact_lock(hashtextextended('kma-store-connection:' || p_project_id::text || ':' || p_provider, 0));
  if exists (select 1 from public.program_store_connections x
    where x.project_id = p_project_id and x.provider = p_provider and x.status = 'active') then
    perform kma_internal.program_fail('already_connected', 'This app is already connected; rotate the header value instead');
  end if;
  v_value := kma_internal.program_store_header_value();
  insert into public.program_store_connections(workspace_id, project_id, provider, header_sha256, created_by,
      bundle_id, store_fee_bps)
    values (p_workspace_id, p_project_id, p_provider, encode(extensions.digest(v_value, 'sha256'), 'hex'), auth.uid(),
      p_bundle_id, p_store_fee_bps)
    returning * into c;
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, after_data)
    values (auth.uid(), 'system', 'program_store_connection_created', 'program_store_connections', c.id,
      jsonb_build_object('workspace_id', c.workspace_id, 'project_id', c.project_id, 'provider', c.provider, 'role', v_role)
        || case when c.bundle_id is not null then jsonb_build_object('bundle_id', c.bundle_id, 'store_fee_bps', c.store_fee_bps)
          else '{}'::jsonb end);
  return kma_internal.program_store_connection_json(c) || jsonb_build_object('header_value', v_value);
end $$;

create or replace function public.record_program_store_event(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c public.program_store_connections;
  r public.program_store_events;
  g public.affiliate_programs;
  s public.program_sales;
  v_first public.program_sales;
  v_click record;
  v_type text := p->>'type';
  v_env text := p->>'environment';
  v_store text := p->>'store';
  v_tx text := p->>'transaction_id';
  v_original text := coalesce(p->>'original_transaction_id', p->>'transaction_id');
  v_currency text := upper(p->>'currency');
  v_at timestamptz;
  v_amount bigint;
  v_tax bigint;
  v_fee bigint;
  v_usd_amount bigint;
  v_usd_proceeds bigint;
  v_terms jsonb;
  v_program_currency text;
  v_window integer;
  v_ids text[];
  v_person uuid;
  v_seq bigint;
  v_first_tx text;
  pending record;
  v_details jsonb := jsonb_build_object('currency', v_currency, 'refunded_minor', p->'refunded_minor', 'usd_minor', p->'usd'->'amount_minor');
  v_outcome text;
  v_sale uuid;
  v_new boolean;
  v_started timestamptz;
  v_since timestamptz;
  v_rate numeric;
begin
  if p is null or jsonb_typeof(p) is distinct from 'object'
    or coalesce(p->>('header' || '_sha256'), '') !~ '^[a-f0-9]{64}$'
    or coalesce(p->>'provider', '') not in ('revenuecat', 'adapty', 'app_store_server')
    or jsonb_typeof(p->'event_id') is distinct from 'string' or (p->>'event_id') !~ '^[[:print:]]{1,200}$'
    or coalesce(v_type, '') not in ('initial_purchase', 'renewal', 'refund', 'cancellation', 'other')
    or coalesce(v_env, '') not in ('production', 'sandbox')
    or (v_store is not null and v_store not in ('app_store', 'play_store', 'stripe', 'amazon', 'other'))
    or not kma_internal.program_store_text_ok(p, 'app_user_id')
    or not kma_internal.program_store_text_ok(p, 'product_id')
    or not kma_internal.program_store_text_ok(p, 'transaction_id')
    or not kma_internal.program_store_text_ok(p, 'original_transaction_id')
    or (p ? 'aliases' and jsonb_typeof(p->'aliases') not in ('array', 'null'))
    or (jsonb_typeof(p->'aliases') = 'array' and jsonb_array_length(p->'aliases') > 50)
    or not kma_internal.program_sale_amount_ok(p, 'purchased_at', false)
    or not kma_internal.program_sale_amount_ok(p, 'started_at', false)
    or not kma_internal.program_store_text_ok(p, 'bundle_id')
    or (v_currency is not null and v_currency !~ '^[A-Z]{3}$')
    or not kma_internal.program_sale_amount_ok(p, 'amount_minor', false)
    or not kma_internal.program_sale_amount_ok(p, 'tax_minor', false)
    or not kma_internal.program_sale_amount_ok(p, 'store_fee_minor', false)
    or not kma_internal.program_sale_amount_ok(p, 'refunded_minor', false)
    or (p ? 'usd' and jsonb_typeof(p->'usd') not in ('object', 'null'))
    or (jsonb_typeof(p->'usd') = 'object' and (not kma_internal.program_sale_amount_ok(p->'usd', 'amount_minor', false)
      or not kma_internal.program_sale_amount_ok(p->'usd', 'proceeds_minor', false)))
  then
    raise exception 'Invalid store event' using errcode = '22023', detail = 'invalid_event';
  end if;
  v_amount := (p->>'amount_minor')::bigint;
  if (p->>'purchased_at') is not null then
    v_at := to_timestamp((p->>'purchased_at')::bigint);
  end if;
  if v_at is not null and ((p->>'purchased_at')::bigint <= 0 or v_at > clock_timestamp() + interval '10 minutes') then
    raise exception 'Invalid store event' using errcode = '22023', detail = 'invalid_event';
  end if;
  if (p->>'started_at') is not null then
    v_started := to_timestamp((p->>'started_at')::bigint);
  end if;
  -- What a sale or a refund needs.
  if v_env = 'production' and v_type in ('initial_purchase', 'renewal', 'refund')
    and (v_tx is null or (v_type <> 'refund' and (v_at is null or v_store is null or (v_amount > 0 and v_currency is null))))
  then
    raise exception 'Invalid store event' using errcode = '22023', detail = 'invalid_event';
  end if;

  select * into c from public.program_store_connections x
  where x.header_sha256 = p->>('header' || '_sha256') and x.status = 'active' and x.provider = p->>'provider';
  if c.id is null then
    raise exception 'Unknown store connection' using errcode = '28000';
  end if;
  -- A transaction the merchant's server sent on must be for the app of the connection.
  if c.provider = 'app_store_server' and (p->>'bundle_id') is distinct from c.bundle_id then
    raise exception 'Transaction of another app' using errcode = '22023', detail = 'wrong_app';
  end if;

  -- Serialize delivery across connections for the same store transaction in this workspace.
  if v_tx is not null then
    perform pg_advisory_xact_lock(hashtextextended(c.workspace_id::text || ':' || c.provider || ':' || v_tx, 0));
  end if;
  insert into public.program_store_events(connection_id, event_id, type, environment, store, product_id,
      transaction_id, original_transaction_id, occurred_at, currency, amount_minor)
    values (c.id, p->>'event_id', v_type, v_env, v_store, p->>'product_id', v_tx,
      case when v_tx is not null then v_original end, v_at, v_currency, v_amount)
    on conflict (connection_id, event_id) do nothing
    returning * into r;
  v_new := r.id is not null;
  if not v_new then
    select * into r from public.program_store_events e where e.connection_id = c.id and e.event_id = p->>'event_id';
    if r.outcome not in ('ignored_no_sale','unmatched_person','unmatched_creator','unmatched_program') then
      return jsonb_build_object('received', true, 'duplicate', true, 'outcome', r.outcome, 'sale_id', r.sale_id,
      'subscription_sequence', (select x.subscription_sequence from public.program_sales x where x.id = r.sale_id));
    end if;
    if r.type <> v_type or r.transaction_id is distinct from v_tx or r.environment <> v_env then
      raise exception 'Conflicting store redelivery' using errcode = '22023';
    end if;
  end if;

  -- The workspace's approved program.
  select x.* into g from public.affiliate_programs x
  where x.workspace_id = c.workspace_id and x.status in ('live', 'paused');
  if g.id is not null then
    perform pg_advisory_xact_lock(hashtextextended('kma-program-store:' || g.id::text, 0));
  end if;

  if v_env = 'sandbox' then
    v_outcome := 'ignored_sandbox';
  elsif v_type = 'other' then
    v_outcome := 'ignored_type';
  elsif v_type = 'cancellation' then
    v_outcome := 'cancellation';

  elsif v_type = 'refund' then
    -- The refunded transaction's sale, in any program of the workspace.
    select x.* into s from public.program_sales x
    join public.affiliate_programs y on y.id = x.program_id and y.workspace_id = c.workspace_id
    where x.source = c.provider and x.store_transaction_id = v_tx
    order by x.paid_at desc limit 1
    for update of x;
    if s.id is null then
      v_outcome := 'ignored_no_sale';
    else
      perform kma_internal.apply_store_refund(r.id, s.id, coalesce(r.refund_details, v_details));
      v_outcome := 'refund';
      v_sale := s.id;
    end if;

  elsif coalesce(v_amount, 0) = 0 then
    v_outcome := 'ignored_free';
  elsif v_store = 'stripe' then
    v_outcome := 'ignored_store';
  elsif g.id is null or v_at < g.first_published_at then
    v_outcome := 'unmatched_program';
  else
    select x.* into s from public.program_sales x
    where x.program_id = g.id and x.source = c.provider and x.store_transaction_id = v_tx;
    if s.id is not null then
      v_outcome := 'sale_exists';
      v_sale := s.id;
    end if;
  end if;

  if v_outcome is null then
    -- A purchase or renewal: its place in the store subscription, then its creator.
    select ch.n into v_seq from kma_internal.program_store_chain(c.project_id, c.provider, v_original) ch
    where ch.transaction_id = v_tx;
    select ch.transaction_id into v_first_tx from kma_internal.program_store_chain(c.project_id, c.provider, v_original) ch
    where ch.n = 1;
    select x.* into v_first from public.program_sales x
    where x.program_id = g.id and x.source = c.provider and x.store_transaction_id = v_first_tx;
    if v_seq > 1 and v_first.click_record_id is not null then
      select v_first.click_id as click_id, v_first.click_record_id as click_record_id,
        v_first.affiliate_id as affiliate_id, 'subscription'::text as match_source into v_click;
    else
      v_ids := array(select distinct on (lower(i.v)) i.v from (
          select p->>'app_user_id' as v, 0 as place
          union all
          select a.value #>> '{}', a.place from jsonb_array_elements(coalesce(p->'aliases', '[]'::jsonb))
            with ordinality a(value, place) where jsonb_typeof(a.value) = 'string') i
        where i.v ~ '^[[:print:]]{1,200}$' order by lower(i.v), i.place);
      -- The app user ID first.
      v_ids := array(select u.v from unnest(v_ids) with ordinality u(v, n)
        order by (u.v = p->>'app_user_id') desc, u.n limit 20);
      v_person := kma_internal.program_store_person(c.project_id, v_ids);
      if v_person is null and r.identity_digests is not null then
        select pe.id into v_person from public.analytics_people pe
        where pe.project_id = c.project_id and exists (
          select from unnest(array_prepend(pe.distinct_id, pe.anonymous_ids)) i
          where encode(extensions.digest(c.project_id::text || ':' || i,'sha256'),'hex') = any(r.identity_digests)
        )
        order by coalesce(encode(extensions.digest(c.project_id::text || ':' || pe.distinct_id,'sha256'),'hex')=r.identity_digests[1],false) desc,
          coalesce(encode(extensions.digest(c.project_id::text || ':' || pe.distinct_id,'sha256'),'hex')=any(r.identity_digests),false) desc, pe.last_seen desc, pe.id limit 1;
      end if;
      if v_person is null then
        v_outcome := 'unmatched_person';
      else
        -- The window creators agreed to: the published terms.
        v_window := coalesce((select (t.terms->>'attribution_window_days')::integer
          from public.affiliate_program_terms t
          where t.program_id = g.id and t.version = g.live_terms_version
            and (t.terms->>'attribution_window_days') ~ '^[0-9]{1,3}$'), g.attribution_window_days);
        -- A first payment after a free trial counts the window back from the trial's start,
        -- when the store says when that was and it is at most 31 days before the payment.
        v_since := v_at - make_interval(days => v_window);
        if coalesce(v_seq, 1) = 1 and v_started < v_at and v_started >= v_at - interval '31 days' then
          v_since := v_started - make_interval(days => v_window);
        end if;
        select k.click_id, k.click_record_id, k.affiliate_id, 'app_user'::text as match_source into v_click
        from kma_internal.program_store_click_since(g.product_id, v_person, v_at, v_since) k;
        if v_click.click_record_id is null then
          v_outcome := 'unmatched_creator';
        end if;
      end if;
    end if;
  end if;

  if v_outcome is null then
    -- The sale: the gross price, tax and the store's cut in the purchase currency, or in USD
    -- for a USD program when the tool gave USD figures.
    select t.terms into v_terms from public.affiliate_program_terms t
    where t.program_id = g.id and t.version = g.live_terms_version;
    v_program_currency := coalesce(v_terms->>'currency', g.currency);
    v_tax := (p->>'tax_minor')::bigint;
    v_fee := (p->>'store_fee_minor')::bigint;
    v_usd_amount := (p->'usd'->>'amount_minor')::bigint;
    v_usd_proceeds := (p->'usd'->>'proceeds_minor')::bigint;
    if c.provider = 'app_store_server' then
      -- Apple's signed transaction has the price but neither Apple's cut nor the tax. A price
      -- in another currency than the program's is converted at the reference rate of the day
      -- it was paid (none known: it stays as it is and earns nothing), and the cut is taken at
      -- the rate set on the connection.
      if v_currency <> v_program_currency then
        v_rate := kma_internal.attribution_fx_rate(v_currency, v_program_currency, (v_at at time zone 'UTC')::date);
        if v_rate > 0 then
          v_amount := round(v_amount * v_rate * power(10::numeric,
            kma_internal.currency_exponent(v_program_currency) - kma_internal.currency_exponent(v_currency)))::bigint;
          v_currency := v_program_currency;
        end if;
      end if;
      v_fee := round(v_amount::numeric * c.store_fee_bps / 10000)::bigint;
    end if;
    -- (least() skips nulls, so an unknown tax or fee is kept unknown by hand.)
    if v_currency <> v_program_currency and v_program_currency = 'USD' and v_usd_amount > 0 then
      -- The tax in USD in the same share of the price; the store's cut is what is left
      -- between the price, the tax and the proceeds.
      v_tax := case when v_tax is not null
        then least(round(v_tax::numeric * v_usd_amount / v_amount)::bigint, v_usd_amount) end;
      v_fee := case when v_usd_proceeds is not null
        then greatest(v_usd_amount - least(v_usd_proceeds, v_usd_amount) - coalesce(v_tax, 0), 0) end;
      v_amount := v_usd_amount;
      v_currency := 'USD';
    else
      v_tax := case when v_tax is not null then least(v_tax, v_amount) end;
      v_fee := case when v_fee is not null then least(v_fee, v_amount - coalesce(v_tax, 0)) end;
    end if;

    insert into public.program_sales(program_id, amount_minor, currency, tax_minor, store_fee_minor, paid_at,
        click_id, click_record_id, affiliate_id, match_source, source, store, store_transaction_id,
        store_original_transaction_id, store_product_id, subscription_sequence, first_sale_id)
      values (g.id, v_amount, v_currency, v_tax, v_fee, v_at,
        v_click.click_id, v_click.click_record_id, v_click.affiliate_id, v_click.match_source, c.provider, v_store, v_tx,
        v_original, p->>'product_id', coalesce(v_seq, 1), case when v_seq > 1 then v_first.id end)
      returning id into v_sale;
    perform kma_internal.program_store_resequence(g.id, c.project_id, c.provider, v_original);
    v_outcome := 'sale';
  end if;

  update public.program_store_events e set outcome = v_outcome, sale_id = v_sale,
    retry_after = case when v_outcome in ('unmatched_creator','unmatched_person') and r.received_at > now() - interval '30 days' then now() + interval '5 minutes' end,
    retry_input = case when v_outcome in ('unmatched_creator','unmatched_person') and r.received_at > now() - interval '30 days' then jsonb_build_object(
      'event_id',r.event_id,'provider',c.provider,'type',v_type,'environment',v_env,'store',v_store,'transaction_id',v_tx,
      'original_transaction_id',v_original,'product_id',p->'product_id','purchased_at',p->'purchased_at',
      'amount_minor',p->'amount_minor','tax_minor',p->'tax_minor','store_fee_minor',p->'store_fee_minor','currency',v_currency,'usd',p->'usd')
      || case when c.provider = 'app_store_server' then jsonb_build_object('bundle_id',p->'bundle_id','started_at',p->'started_at') else '{}'::jsonb end end,
    identity_digests = case when v_outcome in ('unmatched_creator','unmatched_person') and r.received_at > now() - interval '30 days' then coalesce(r.identity_digests,
      array(select encode(extensions.digest(c.project_id::text || ':' || i,'sha256'),'hex') from unnest(v_ids) i)) end,
    refund_details = case when v_outcome = 'ignored_no_sale' then coalesce(r.refund_details, v_details) end where e.id = r.id;
  if v_outcome in ('sale', 'sale_exists') then
    for pending in
      select e.id, e.connection_id, e.refund_details from public.program_store_events e
      join public.program_store_connections sc on sc.id=e.connection_id
      where sc.workspace_id=c.workspace_id and sc.provider=c.provider and e.transaction_id=v_tx
        and e.outcome='ignored_no_sale' and e.refund_details is not null
      order by e.received_at, e.id for update of e
    loop
      perform kma_internal.apply_store_refund(pending.id, v_sale, pending.refund_details);
      update public.program_store_events set outcome='refund', sale_id=v_sale, refund_details=null where id=pending.id;
      update public.program_store_connections set ignored_count=greatest(0,ignored_count-1) where id=pending.connection_id;
    end loop;
  end if;
  update public.program_store_connections x set
      events_count = x.events_count + v_new::int,
      sales_count = x.sales_count + (v_outcome = 'sale')::int,
      ignored_count = greatest(0, x.ignored_count - (not v_new)::int) + (v_outcome like 'ignored\_%' or v_outcome like 'unmatched\_%')::int,
      last_event_at = clock_timestamp()
    where x.id = c.id;

  return jsonb_build_object('received', true, 'duplicate', not v_new, 'outcome', v_outcome, 'sale_id', v_sale,
    'subscription_sequence', (select x.subscription_sequence from public.program_sales x where x.id = v_sale));
end $$;

revoke all on function kma_internal.program_store_click_since(uuid, uuid, timestamptz, timestamptz)
  from public, anon, authenticated, service_role;
revoke all on function public.workspace_store_connection_create(uuid, uuid, text, text, integer)
  from public, anon, authenticated, service_role;
grant execute on function public.workspace_store_connection_create(uuid, uuid, text, text, integer) to authenticated;

commit;
