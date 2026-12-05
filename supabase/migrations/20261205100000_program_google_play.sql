-- Google Play purchases reported by Google itself, each store purchase counted once whoever sends
-- it, and every store connection's payments in the project's revenue (attribution ROI).
--
-- Google Play, straight from Google. A merchant without RevenueCat or Adapty connects "Google
-- Play" with the app's package name and the JSON key of a Google Cloud service account that the
-- merchant invited in Play Console. Google's Real-time developer notifications reach KissMyApps
-- through a Pub/Sub push subscription the merchant points at the address the console shows once:
-- program-store-webhook/google_play?token=<random>. Pub/Sub cannot add a header, so the token in
-- the address names the connection; it is kept as the SHA-256 of "Bearer <token>", like every
-- other header value, so making a new one works the same. A notification carries no money and
-- no buyer: the edge function reads the purchase and its order from Google's Play Developer API
-- with the merchant's key (program_store_google_access) and passes the plain event here, with the
-- app's package name. The key lives in Vault and is overwritten when the connection is removed.
-- When Google refuses the key, the function says so on the connection
-- (program_store_google_problem) and the console shows it; Google's next answered payment clears it.
--   * From here it is the RevenueCat and Adapty path. Google's order gives what the buyer paid,
--     the tax and the merchant's revenue, so Google's cut is what lies between them, with no rate
--     to choose. A price in another currency than the program's is converted at the reference
--     rate of its day, with its tax and cut, as for the App Store sent by the merchant's server.
--
-- One purchase, one sale. An app can have more than one connection sending the same store's
-- purchases (RevenueCat and the App Store from the merchant's server, during a move from one to
-- the other). A store transaction that another connection of the workspace already made a sale of
-- is now noted as ignored_other_sender, and a refund finds the sale whichever tool sent it. A
-- refund never takes back more than is left of a sale, so the same refund from two tools is taken
-- once. Delivery is serialized per store transaction across tools.
--
-- Revenue (ROI). attribution_store_revenue now takes the App Store sent by the merchant's server
-- and Google Play as well, and Settings > Revenue lists them. Revenue already kept one row per
-- store transaction whichever tool sent it ('txn:<transaction id>').
begin;

-- Google Play connections ------------------------------------------------------------------------
alter table public.program_store_connections drop constraint program_store_connections_provider_check;
alter table public.program_store_connections
  add constraint program_store_connections_provider_check
    check (provider in ('revenuecat', 'adapty', 'app_store_server', 'google_play')),
  -- The app's package name as Play Console shows it: com.example.app.
  add column package_name text
    check (length(package_name) <= 255 and package_name ~ '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$'),
  -- Google refused the service account (a key it does not know, or missing Play Console permissions).
  add column google_problem text check (google_problem in ('access_denied')),
  add column google_problem_at timestamptz,
  add constraint program_store_connection_google_play check ((provider = 'google_play') = (package_name is not null)),
  add constraint program_store_connection_google_problem
    check ((google_problem is null) = (google_problem_at is null) and (google_problem is null or provider = 'google_play'));
alter table public.program_sales drop constraint program_sales_source_check;
alter table public.program_sales add constraint program_sales_source_check
  check (source in ('stripe', 'revenuecat', 'adapty', 'app_store_server', 'google_play'));
alter table public.program_store_events drop constraint program_store_events_outcome_check;
alter table public.program_store_events add constraint program_store_events_outcome_check
  check (outcome in ('received', 'sale', 'sale_exists', 'refund', 'cancellation', 'ignored_sandbox', 'ignored_type',
    'ignored_free', 'ignored_store', 'ignored_no_sale', 'ignored_other_sender', 'unmatched_program', 'unmatched_person',
    'unmatched_creator'));
alter table public.attribution_revenue drop constraint attribution_revenue_store_check;
alter table public.attribution_revenue add constraint attribution_revenue_store_check
  check (store in ('revenuecat', 'adapty', 'app_store_server', 'google_play'));

-- The service account of a Google Play connection: its email, and its key in Vault.
create table kma_internal.program_store_google_keys (
  connection_id uuid primary key references public.program_store_connections(id) on delete cascade,
  client_email text not null check (length(client_email) between 3 and 254),
  secret_id uuid not null
);
revoke all on kma_internal.program_store_google_keys from public, anon, authenticated, service_role;

-- The key is overwritten in Vault when its connection is removed.
create function kma_internal.program_store_google_forget() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform vault.update_secret(k.secret_id, 'disconnected')
  from kma_internal.program_store_google_keys k where k.connection_id = new.id;
  return null;
end $$;
create trigger program_store_google_forget
  after update of status on public.program_store_connections
  for each row when (old.status = 'active' and new.status = 'revoked' and new.provider = 'google_play')
  execute function kma_internal.program_store_google_forget();

-- A service account key as Google Cloud downloads it, reduced to what signing in needs: its
-- email and private key (PEM, PKCS #8). Null when it is not one.
create function kma_internal.program_google_account(p jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(p) = 'object' and p->>'type' = 'service_account'
    and jsonb_typeof(p->'client_email') = 'string' and jsonb_typeof(p->'private_key') = 'string'
    and length(p->>'client_email') <= 254
    and p->>'client_email' ~ '^[a-z0-9][a-z0-9._-]{0,99}@[a-z0-9][a-z0-9.-]{0,99}\.gserviceaccount\.com$'
    and length(p->>'private_key') between 200 and 8192
    and p->>'private_key' ~ '^-{5}BEGIN PRIVATE KEY-{5}\s+[A-Za-z0-9+/=\s]+-{5}END PRIVATE KEY-{5}\s*$'
    then jsonb_build_object('client_email', p->>'client_email', 'private_key', p->>'private_key') end
$$;

-- What the console shows of one connection: the App Store's bundle ID and fee, Google Play's
-- package name, service account and any access problem.
create or replace function kma_internal.program_store_connection_json(c public.program_store_connections) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', c.id, 'provider', c.provider, 'project_id', c.project_id,
    'project_name', (select pr.name from public.analytics_projects pr where pr.id = c.project_id),
    'status', c.status, 'created_at', c.created_at, 'last_event_at', c.last_event_at,
    'events_30d', n.events, 'sales_30d', n.sales, 'ignored_30d', n.ignored,
    'webhook_url', kma_internal.program_store_webhook_url(c.provider))
    || case when c.provider = 'app_store_server'
      then jsonb_build_object('bundle_id', c.bundle_id, 'store_fee_bps', c.store_fee_bps)
      when c.provider = 'google_play'
      then jsonb_build_object('package_name', c.package_name,
        'client_email', (select k.client_email from kma_internal.program_store_google_keys k where k.connection_id = c.id),
        'problem', c.google_problem, 'problem_at', c.google_problem_at)
      else '{}'::jsonb end
  from (select count(*) as events, count(*) filter (where e.outcome = 'sale') as sales,
      count(*) filter (where e.outcome like 'ignored\_%' or e.outcome like 'unmatched\_%') as ignored
    from public.program_store_events e
    where e.connection_id = c.id and e.received_at >= now() - interval '30 days') n
$$;

-- Connects Google Play for one app of the workspace (owners and admins). Returns the connection
-- with webhook_url and header_value, shown this once: the push endpoint is the address with
-- ?token= and the value after "Bearer ".
create function public.workspace_store_connection_create_google_play(p_workspace_id uuid, p_project_id uuid,
  p_package_name text, p_service_account jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  v_account jsonb := kma_internal.program_google_account(p_service_account);
  c public.program_store_connections;
  v_value text;
begin
  if p_package_name is null or length(p_package_name) > 255
    or p_package_name !~ '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$' then
    perform kma_internal.program_fail('invalid_package_name', 'Enter the app''s package name, such as com.example.app');
  end if;
  if v_account is null then
    perform kma_internal.program_fail('invalid_service_account', 'Choose the JSON key of a Google Cloud service account');
  end if;
  if not exists (select 1 from public.analytics_projects pr where pr.id = p_project_id and pr.workspace_id = p_workspace_id) then
    perform kma_internal.program_fail('project_not_found', 'Project not found', 'P0002');
  end if;
  perform pg_advisory_xact_lock(hashtextextended('kma-store-connection:' || p_project_id::text || ':google_play', 0));
  if exists (select 1 from public.program_store_connections x
    where x.project_id = p_project_id and x.provider = 'google_play' and x.status = 'active') then
    perform kma_internal.program_fail('already_connected', 'This app is already connected; make a new endpoint instead');
  end if;
  v_value := kma_internal.program_store_header_value();
  insert into public.program_store_connections(workspace_id, project_id, provider, header_sha256, created_by, package_name)
    values (p_workspace_id, p_project_id, 'google_play', encode(extensions.digest(v_value, 'sha256'), 'hex'), auth.uid(),
      p_package_name)
    returning * into c;
  insert into kma_internal.program_store_google_keys(connection_id, client_email, secret_id)
    values (c.id, v_account->>'client_email', vault.create_secret(v_account::text));
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, after_data)
    values (auth.uid(), 'system', 'program_store_connection_created', 'program_store_connections', c.id,
      jsonb_build_object('workspace_id', c.workspace_id, 'project_id', c.project_id, 'provider', c.provider, 'role', v_role,
        'package_name', c.package_name, 'client_email', v_account->>'client_email'));
  return kma_internal.program_store_connection_json(c) || jsonb_build_object('header_value', v_value);
end $$;

-- The webhook's sign-in to Google (service role): the package name, service account email and
-- private key of the active Google Play connection whose "Bearer <token>" hashes to
-- p_header_sha256. Unknown or removed: 28000.
create function public.program_store_google_access(p_header_sha256 text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v jsonb;
begin
  select jsonb_build_object('package_name', c.package_name) || s.decrypted_secret::jsonb into v
  from public.program_store_connections c
  join kma_internal.program_store_google_keys k on k.connection_id = c.id
  join vault.decrypted_secrets s on s.id = k.secret_id
  where c.header_sha256 = p_header_sha256 and c.status = 'active' and c.provider = 'google_play';
  if v is null or jsonb_typeof(v->'private_key') is distinct from 'string' then
    raise exception 'Unknown store connection' using errcode = '28000';
  end if;
  return v;
end $$;

-- The webhook says Google refused the connection's key (service role); the console shows it.
create function public.program_store_google_problem(p_header_sha256 text, p_problem text) returns void
language plpgsql volatile security definer set search_path = '' as $$
begin
  if p_problem is distinct from 'access_denied' then
    raise exception 'Unknown problem' using errcode = '22023', detail = 'invalid_input';
  end if;
  update public.program_store_connections x
    set google_problem = p_problem, google_problem_at = coalesce(x.google_problem_at, clock_timestamp())
    where x.header_sha256 = p_header_sha256 and x.status = 'active' and x.provider = 'google_play';
end $$;

-- Store events -------------------------------------------------------------------------------------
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
  v_factor numeric;
begin
  if p is null or jsonb_typeof(p) is distinct from 'object'
    or coalesce(p->>('header' || '_sha256'), '') !~ '^[a-f0-9]{64}$'
    or coalesce(p->>'provider', '') not in ('revenuecat', 'adapty', 'app_store_server', 'google_play')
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
    or not kma_internal.program_store_text_ok(p, 'package_name')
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
  -- A transaction the merchant's server sent on, or Google reported, must be for the app of the connection.
  if (c.provider = 'app_store_server' and (p->>'bundle_id') is distinct from c.bundle_id)
    or (c.provider = 'google_play' and (p->>'package_name') is distinct from c.package_name) then
    raise exception 'Transaction of another app' using errcode = '22023', detail = 'wrong_app';
  end if;

  -- Serialize delivery across connections for the same store transaction in this workspace, by
  -- store, so two tools sending the same purchase take turns.
  if v_tx is not null then
    perform pg_advisory_xact_lock(hashtextextended(c.workspace_id::text || ':' || coalesce(v_store, c.provider) || ':' || v_tx, 0));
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
    -- The refunded transaction's sale, in any program of the workspace: this tool's, or the sale
    -- another tool sent for the same store transaction. A refund never takes back more than is
    -- left of the sale, so the same refund from two tools is taken once.
    select x.* into s from public.program_sales x
    join public.affiliate_programs y on y.id = x.program_id and y.workspace_id = c.workspace_id
    where x.store_transaction_id = v_tx and (x.source = c.provider or (v_store is not null and x.store = v_store))
    order by (x.source = c.provider) desc, x.paid_at desc limit 1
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
    elsif v_store is not null and exists (select 1 from public.program_sales x
      where x.program_id = g.id and x.store = v_store and x.store_transaction_id = v_tx and x.source <> c.provider) then
      -- Another tool already sent this store transaction: it is one purchase, counted once.
      v_outcome := 'ignored_other_sender';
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
    if c.provider in ('app_store_server', 'google_play') and v_currency <> v_program_currency then
      -- Apple and Google give no figures in another currency. A price in another currency than
      -- the program's is converted at the reference rate of the day it was paid, with its tax
      -- and the store's cut (none known: it stays as it is and earns nothing).
      v_rate := kma_internal.attribution_fx_rate(v_currency, v_program_currency, (v_at at time zone 'UTC')::date);
      if v_rate > 0 then
        v_factor := v_rate * power(10::numeric,
          kma_internal.currency_exponent(v_program_currency) - kma_internal.currency_exponent(v_currency));
        v_amount := round(v_amount * v_factor)::bigint;
        v_tax := round(v_tax * v_factor)::bigint;
        v_fee := round(v_fee * v_factor)::bigint;
        v_currency := v_program_currency;
      end if;
    end if;
    if c.provider = 'app_store_server' then
      -- Apple's signed transaction has the price but neither Apple's cut nor the tax: the cut is
      -- taken at the rate set on the connection.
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
      || case when c.provider = 'app_store_server' then jsonb_build_object('bundle_id',p->'bundle_id','started_at',p->'started_at')
        when c.provider = 'google_play' then jsonb_build_object('package_name',p->'package_name','started_at',p->'started_at')
        else '{}'::jsonb end end,
    identity_digests = case when v_outcome in ('unmatched_creator','unmatched_person') and r.received_at > now() - interval '30 days' then coalesce(r.identity_digests,
      array(select encode(extensions.digest(c.project_id::text || ':' || i,'sha256'),'hex') from unnest(v_ids) i)) end,
    refund_details = case when v_outcome = 'ignored_no_sale' then coalesce(r.refund_details, v_details) end where e.id = r.id;
  if v_outcome in ('sale', 'sale_exists') then
    for pending in
      select e.id, e.connection_id, e.refund_details from public.program_store_events e
      join public.program_store_connections sc on sc.id=e.connection_id
      where sc.workspace_id=c.workspace_id and e.transaction_id=v_tx
        and (sc.provider=c.provider or (v_store is not null and e.store=v_store))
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
      last_event_at = clock_timestamp(),
      -- A payment or refund from Google means its API answered: an old access problem is over.
      google_problem = case when c.provider = 'google_play' and v_type in ('initial_purchase', 'renewal', 'refund')
        then null else x.google_problem end,
      google_problem_at = case when c.provider = 'google_play' and v_type in ('initial_purchase', 'renewal', 'refund')
        then null else x.google_problem_at end
    where x.id = c.id;

  return jsonb_build_object('received', true, 'duplicate', not v_new, 'outcome', v_outcome, 'sale_id', v_sale,
    'subscription_sequence', (select x.subscription_sequence from public.program_sales x where x.id = v_sale));
end $$;

-- Store revenue: every connection -------------------------------------------------------------------
create or replace function public.attribution_store_revenue(p jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  c public.program_store_connections;
  v_type text := p->>'type';
  v_refund boolean := p->>'type' = 'refund';
  v_tx text := kma_internal.attribution_revenue_text(p->'transaction_id');
  v_currency text := nullif(upper(btrim(p->>'currency')), '');
  v_minor numeric;
  v_amount numeric;
  v_paid public.attribution_revenue;
  v_at timestamptz := clock_timestamp();
  v_person uuid;
  v_key text;
  v_id bigint;
begin
  if p is null or jsonb_typeof(p) is distinct from 'object'
    or coalesce(p->>('header' || '_sha256'), '') !~ '^[a-f0-9]{64}$'
    or coalesce(p->>'provider', '') not in ('revenuecat', 'adapty', 'app_store_server', 'google_play')
  then
    raise exception 'Invalid store event' using errcode = '22023', detail = 'invalid_event';
  end if;
  select * into c from public.program_store_connections x
  where x.header_sha256 = p->>('header' || '_sha256') and x.status = 'active' and x.provider = p->>'provider';
  if c.id is null then
    raise exception 'Unknown store connection' using errcode = '28000';
  end if;

  if not exists (select 1 from public.attribution_settings s where s.project_id = c.project_id) then
    return jsonb_build_object('outcome', 'ignored', 'reason', 'attribution_off');
  elsif p->>'environment' is distinct from 'production' then
    return jsonb_build_object('outcome', 'ignored', 'reason', 'sandbox');
  elsif v_type is null or v_type not in ('initial_purchase', 'renewal', 'refund') then
    return jsonb_build_object('outcome', 'ignored', 'reason', 'not_a_payment');
  elsif v_tx is null then
    return jsonb_build_object('outcome', 'ignored', 'reason', 'no_transaction');
  end if;
  v_key := case when v_refund then 'refund:' else 'txn:' end || v_tx;
  if exists (select 1 from public.attribution_revenue r where r.project_id = c.project_id and r.dedupe_key = v_key) then
    return jsonb_build_object('outcome', 'duplicate');
  end if;

  if v_refund then
    select * into v_paid from public.attribution_revenue r
    where r.project_id = c.project_id and r.dedupe_key = 'txn:' || v_tx;
    if jsonb_typeof(p->'refunded_minor') = 'number' then
      v_minor := abs((p->'refunded_minor')::numeric);
    end if;
    if v_minor = 0 then
      return jsonb_build_object('outcome', 'ignored', 'reason', 'free');
    elsif v_minor is null or v_currency is null then
      -- No amount said: all of the payment, as it was recorded.
      if v_paid.id is null then
        return jsonb_build_object('outcome', 'ignored', 'reason', 'no_payment');
      end if;
      v_amount := -v_paid.amount;
      v_currency := v_paid.currency;
    end if;
  else
    if jsonb_typeof(p->'amount_minor') = 'number' then
      v_minor := (p->'amount_minor')::numeric;
    end if;
    if coalesce(v_minor, 0) <= 0 then
      return jsonb_build_object('outcome', 'ignored', 'reason', 'free');
    end if;
    if jsonb_typeof(p->'purchased_at') = 'number' and (p->>'purchased_at') ~ '^[0-9]{1,11}$' then
      if (p->>'purchased_at')::bigint > 0 then
        v_at := least(to_timestamp((p->>'purchased_at')::bigint), clock_timestamp());
      end if;
    end if;
  end if;

  if v_amount is null then
    if v_currency is null then
      perform kma_internal.attribution_revenue_skip(c.project_id, v_at, 'no_currency');
      return jsonb_build_object('outcome', 'skipped', 'reason', 'no_currency');
    elsif v_currency !~ '^[A-Z]{3}$' then
      perform kma_internal.attribution_revenue_skip(c.project_id, v_at, 'bad_currency');
      return jsonb_build_object('outcome', 'skipped', 'reason', 'bad_currency');
    end if;
    v_amount := round(v_minor / power(10::numeric, kma_internal.currency_exponent(v_currency)), 6)
      * case when v_refund then -1 else 1 end;
    if v_amount = 0 or abs(v_amount) > 1000000000 then
      perform kma_internal.attribution_revenue_skip(c.project_id, v_at, 'bad_amount');
      return jsonb_build_object('outcome', 'skipped', 'reason', 'bad_amount');
    end if;
  end if;

  -- A refund goes to whoever the payment was recorded for; otherwise the person the tool names.
  v_person := coalesce(v_paid.person_id,
    kma_internal.program_store_person(c.project_id, kma_internal.attribution_store_ids(p)));
  if v_person is null then
    perform kma_internal.attribution_revenue_skip(c.project_id, v_at, 'no_person');
    return jsonb_build_object('outcome', 'skipped', 'reason', 'no_person');
  end if;

  insert into public.attribution_revenue(project_id, person_id, environment, occurred_at, amount, currency, origin,
      store, product_id, transaction_id, dedupe_key)
    values (c.project_id, v_person, 'production', v_at, v_amount, v_currency, 'store',
      c.provider, kma_internal.attribution_revenue_text(p->'product_id'), v_tx, v_key)
    on conflict (project_id, dedupe_key) do nothing
    returning id into v_id;
  return jsonb_build_object('outcome', case when v_id is null then 'duplicate' else 'recorded' end);
end $$;

create or replace function kma_internal.attribution_revenue_setup_json(p_project uuid) returns jsonb
language sql stable set search_path = '' as $$
  with st as (
    select s.currency from public.attribution_settings s where s.project_id = p_project
  ), recent as (
    select r.person_id, r.amount, r.currency, r.origin, (r.occurred_at at time zone 'UTC')::date as day
    from public.attribution_revenue r
    where r.project_id = p_project and r.environment = 'production' and r.occurred_at >= now() - interval '7 days'
      and not exists (select 1 from public.analytics_bot_overrides b
        where b.project_id = p_project and b.verdict = 'bot' and b.person_id = r.person_id)
  ), groups as (
    select g.day, g.currency, g.amount, g.n, kma_internal.attribution_fx_rate(g.currency, st.currency, g.day) as rate
    from (select x.day, x.currency, sum(x.amount) as amount, count(*) as n from recent x group by x.day, x.currency) g
    cross join st
  )
  select jsonb_build_object(
    'currency', st.currency,
    'events', coalesce((select jsonb_agg(jsonb_build_object('event', e.event_name, 'amount_property', e.amount_property,
        'unit', e.unit, 'currency_property', e.currency_property, 'currency', e.currency) order by e.position, e.event_name)
      from public.attribution_revenue_events e where e.project_id = p_project), '[]'::jsonb),
    'stores', (select jsonb_agg(jsonb_build_object('provider', v.provider, 'connected', exists (
        select 1 from public.program_store_connections c
        where c.project_id = p_project and c.provider = v.provider and c.status = 'active')) order by v.n)
      from (values ('revenuecat', 1), ('adapty', 2), ('app_store_server', 3), ('google_play', 4)) v(provider, n)),
    'last_7d', jsonb_build_object(
      'payments', (select count(*) from recent x where x.amount > 0),
      'refunds', (select count(*) from recent x where x.amount < 0),
      'payers', (select count(distinct x.person_id) from recent x where x.amount > 0),
      'revenue', (select round(coalesce(sum(g.amount * g.rate), 0), 2) from groups g where g.rate is not null),
      'unconverted', (select coalesce(sum(g.n), 0) from groups g where g.rate is null)),
    'last_received_at', (select max(r.received_at) from public.attribution_revenue r
      where r.project_id = p_project and r.environment = 'production'),
    'last_development_at', (select max(r.received_at) from public.attribution_revenue r
      where r.project_id = p_project and r.environment = 'development'),
    'by_origin', coalesce((select jsonb_agg(jsonb_build_object('origin', o.origin, 'payments', o.n) order by o.origin)
      from (select x.origin, count(*) as n from recent x where x.amount > 0 group by x.origin) o), '[]'::jsonb),
    'skipped_7d', coalesce((select jsonb_agg(jsonb_build_object('reason', k.reason, 'events', k.n) order by k.n desc, k.reason)
      from (select s.reason, sum(s.events) as n from public.attribution_revenue_skips s
        where s.project_id = p_project and s.day >= (now() at time zone 'UTC')::date - 6
        group by s.reason) k), '[]'::jsonb),
    'rates_day', (select to_char(max(f.day), 'YYYY-MM-DD') from public.attribution_fx_rates f))
  from st
$$;

revoke all on function kma_internal.program_store_google_forget(), kma_internal.program_google_account(jsonb)
  from public, anon, authenticated, service_role;
revoke all on function public.workspace_store_connection_create_google_play(uuid, uuid, text, jsonb),
    public.program_store_google_access(text), public.program_store_google_problem(text, text)
  from public, anon, authenticated, service_role;
grant execute on function public.workspace_store_connection_create_google_play(uuid, uuid, text, jsonb) to authenticated;
grant execute on function public.program_store_google_access(text), public.program_store_google_problem(text, text)
  to service_role;

commit;
