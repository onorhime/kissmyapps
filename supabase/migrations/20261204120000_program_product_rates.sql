-- Rates per product in one program.
-- A program could pay one commission for every sale. The owner decided (Dec 4 2026) that one
-- program can pay each product at its own rate (SpeakSix: 30% on the Marathon, 20% on Premium):
--   * The merchant lists up to 10 products (affiliate_programs.products). Each has a name, the
--     codes that recognise its sales and its own commission (percent or fixed; first payment,
--     a number of months or every payment). With a list, the program-wide commission is the
--     first product's, so everything that reads one commission still finds one. A checkout-link
--     program sells one product and keeps one commission.
--   * A code is what the payment names: the merchant's own `kma_offer` (Stripe metadata next to
--     kma_click), a Stripe price or product id from the payment's line items, or an app store
--     product id. A sale is paid at the rate of the product it names, the kma_offer first; a
--     renewal that names nothing takes its first sale's product. A sale of a program with a list
--     that names none of its products earns nothing (product_not_in_program). Stripe can say
--     what was bought after the payment itself (a Checkout Session after its PaymentIntent), so
--     such a sale is judged again when that arrives.
--   * The list is part of the terms, so changing it is published as a new version. The
--     agreement lists each product's rate in section 3 and the summary reads like
--     "30% on Marathon, 20% on Premium". Creators see the rates on the card, Links and
--     Performance (products, without the codes); merchants and creators see which product each
--     sale was (product_name).
-- A program without a list keeps one commission: its terms, agreement and every answer are
-- what they were, byte for byte.
begin;

-- Storage -------------------------------------------------------------------------------------
alter table public.affiliate_programs add column products jsonb not null default '[]'::jsonb
  check (jsonb_typeof(products) = 'array' and jsonb_array_length(products) <= 10);
-- What a sale says was bought: the merchant's kma_offer, and the Stripe prices and products of
-- the payment.
alter table public.program_sales
  add column offer_key text check (offer_key ~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,199}$'),
  add column product_refs text[] check (cardinality(product_refs) between 1 and 20);
-- The product whose rate the commission was worked out at.
alter table public.program_commissions add column product_name text check (length(product_name) between 1 and 60);
alter table public.program_commissions drop constraint program_commissions_reason_check;
alter table public.program_commissions add constraint program_commissions_reason_check
  check (reason in (
    'no_creator', 'not_a_member', 'outside_duration', 'currency_mismatch', 'program_paused',
    'balance_empty', 'zero_amount', 'refunded', 'sales_not_rewarded', 'product_not_in_program'));

-- Helpers -------------------------------------------------------------------------------------

-- The product list of terms that pay for sales; an empty list otherwise.
create function kma_internal.program_terms_products(p_terms jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select case when kma_internal.program_terms_earn_from(p_terms) <> 'events' and jsonb_typeof(p_terms->'products') = 'array'
    then p_terms->'products' else '[]'::jsonb end
$$;

-- The product list a merchant sends, checked and kept as
-- [{name, codes, commission_type, commission_rate_bps, commission_fixed_minor, commission_duration,
--   commission_months}]. Left out: the list as it is. Null: no list.
create function kma_internal.program_input_products(p_input jsonb, p_current jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare
  v_list jsonb := p_input->'products';
  v_item jsonb;
  v_value jsonb;
  v_name text;
  v_code text;
  v_codes jsonb;
  v_seen text[] := '{}';
  v_type text;
  v_rate bigint;
  v_fixed bigint;
  v_duration text;
  v_months bigint;
  v_products jsonb := '[]'::jsonb;
begin
  if not p_input ? 'products' then
    return p_current;
  end if;
  if jsonb_typeof(v_list) = 'null' then
    return v_products;
  end if;
  if jsonb_typeof(v_list) <> 'array' then
    perform kma_internal.program_fail('invalid_products', 'products must be a list');
  end if;
  if jsonb_array_length(v_list) > 10 then
    perform kma_internal.program_fail('invalid_products', 'A program can have up to 10 products');
  end if;
  for v_item in select x.item from jsonb_array_elements(v_list) with ordinality x(item, place) order by x.place loop
    if jsonb_typeof(v_item) <> 'object' or exists (select 1 from jsonb_object_keys(v_item) k
      where k not in ('name', 'codes', 'commission_type', 'commission_rate_bps', 'commission_fixed_minor',
        'commission_duration', 'commission_months')) then
      perform kma_internal.program_fail('invalid_products', 'Each product has a name, codes and a commission');
    end if;
    v_name := case when jsonb_typeof(v_item->'name') = 'string' then btrim(v_item->>'name', E' \t\r\n') end;
    if v_name is null or length(v_name) not between 1 and 60 or v_name ~ '[\x01-\x1f\x7f]' then
      perform kma_internal.program_fail('invalid_products', 'A product name must be 1 to 60 characters on one line');
    end if;
    if exists (select 1 from jsonb_array_elements(v_products) r where lower(r->>'name') = lower(v_name)) then
      perform kma_internal.program_fail('invalid_products', 'Two products have the same name');
    end if;

    -- The codes that recognise its sales, unique across the list (letter case aside).
    if jsonb_typeof(v_item->'codes') is distinct from 'array' or jsonb_array_length(v_item->'codes') not between 1 and 10 then
      perform kma_internal.program_fail('invalid_products', 'Give each product 1 to 10 codes that recognise its sales');
    end if;
    v_codes := '[]'::jsonb;
    for v_value in select x.code from jsonb_array_elements(v_item->'codes') with ordinality x(code, place) order by x.place loop
      v_code := case when jsonb_typeof(v_value) = 'string' then btrim(v_value #>> '{}', E' \t\r\n') end;
      if v_code is null or v_code !~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,199}$' then
        perform kma_internal.program_fail('invalid_products',
          'A product code is up to 200 letters, digits and _ . : - and starts with a letter or digit');
      end if;
      if lower(v_code) = any(v_seen) then
        perform kma_internal.program_fail('invalid_products', 'The same code is given twice');
      end if;
      v_seen := v_seen || lower(v_code);
      v_codes := v_codes || to_jsonb(v_code);
    end loop;

    -- Its commission, the way the program-wide one is checked.
    v_type := case when jsonb_typeof(v_item->'commission_type') = 'string' then v_item->>'commission_type' end;
    v_duration := case when jsonb_typeof(v_item->'commission_duration') = 'string' then v_item->>'commission_duration' end;
    v_rate := case when jsonb_typeof(v_item->'commission_rate_bps') = 'number' and v_item->>'commission_rate_bps' ~ '^[0-9]{1,15}$'
      then (v_item->>'commission_rate_bps')::bigint end;
    v_fixed := case when jsonb_typeof(v_item->'commission_fixed_minor') = 'number' and v_item->>'commission_fixed_minor' ~ '^[0-9]{1,15}$'
      then (v_item->>'commission_fixed_minor')::bigint end;
    v_months := case when jsonb_typeof(v_item->'commission_months') = 'number' and v_item->>'commission_months' ~ '^[0-9]{1,15}$'
      then (v_item->>'commission_months')::bigint end;
    if v_type is null or v_type not in ('percent', 'fixed') then
      perform kma_internal.program_fail('invalid_products', 'Choose a percentage or a fixed amount for each product');
    end if;
    if v_type = 'percent' and (v_rate is null or v_rate not between 1 and 10000) then
      perform kma_internal.program_fail('invalid_products', 'A product''s percentage must be between 0.01% and 100%');
    end if;
    if v_type = 'fixed' and (v_fixed is null or v_fixed not between 1 and 100000000) then
      perform kma_internal.program_fail('invalid_products', 'A product''s fixed amount must be between 1 and 100000000');
    end if;
    if v_duration is null or v_duration not in ('first_payment', 'months', 'lifetime') then
      perform kma_internal.program_fail('invalid_products', 'Say which payments of each product earn commission');
    end if;
    if v_duration = 'months' and (v_months is null or v_months not between 1 and 36) then
      perform kma_internal.program_fail('invalid_products', 'A product paid for a number of months needs 1 to 36 months');
    end if;
    v_products := v_products || jsonb_build_object(
      'name', v_name, 'codes', v_codes, 'commission_type', v_type,
      'commission_rate_bps', case when v_type = 'percent' then v_rate end,
      'commission_fixed_minor', case when v_type = 'fixed' then v_fixed end,
      'commission_duration', v_duration,
      'commission_months', case when v_duration = 'months' then v_months end);
  end loop;
  return v_products;
end $$;

-- The codes a payment names, as record_program_sale keeps them: up to 20, in the order first
-- named, without repeats; null when there are none. Anything that cannot be a code is dropped.
create function kma_internal.program_sale_refs(p_refs jsonb) returns text[]
language sql immutable set search_path = '' as $$
  select array_agg(r.ref order by r.place)
  from (
    select x.ref, min(x.place) as place
    from (
      select btrim(e.value #>> '{}') as ref, e.place
      from jsonb_array_elements(case when jsonb_typeof(p_refs) = 'array' then p_refs else '[]'::jsonb end)
        with ordinality e(value, place)
      where jsonb_typeof(e.value) = 'string') x
    where x.ref ~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,199}$'
    group by x.ref
    order by min(x.place)
    limit 20) r
$$;

-- The product of the terms' list that a sale names, or null. Best first: the merchant's
-- kma_offer, the store's product id, the payment's prices and products; then the same of the
-- first sale of its subscription. Codes are compared without letter case. Among products named
-- equally well, the first in the list.
create function kma_internal.program_sale_product(p_sale public.program_sales, p_terms jsonb) returns jsonb
language sql stable set search_path = '' as $$
  with named as (
    select p_sale.offer_key as offer_key, p_sale.store_product_id as store_product_id,
      p_sale.product_refs as product_refs, 0 as depth
    union all
    select f.offer_key, f.store_product_id, f.product_refs, 1
    from public.program_sales f where f.id = p_sale.first_sale_id and f.id <> p_sale.id
  ), refs as (
    select lower(x.ref) as ref, n.depth * 3 + x.rank as rank
    from named n
    cross join lateral (
      select n.offer_key as ref, 0 as rank
      union all select n.store_product_id, 1
      union all select u.ref, 2 from unnest(n.product_refs) u(ref)) x
    where x.ref is not null
  )
  select x.product
  from jsonb_array_elements(kma_internal.program_terms_products(p_terms)) with ordinality x(product, place)
  cross join lateral (
    select min(r.rank) as rank from refs r
    where r.ref in (select lower(k.code) from jsonb_array_elements_text(x.product->'codes') k(code))) m
  where m.rank is not null
  order by m.rank, x.place
  limit 1
$$;

-- What a commission pays, in the agreement's words: p_rate holds commission_type,
-- commission_rate_bps, commission_fixed_minor, commission_duration and commission_months (the
-- terms themselves, or one product); p_lead starts the sentence.
create function kma_internal.program_agreement_rate(p_rate jsonb, p_currency text, p_lead text) returns text
language sql immutable set search_path = '' as $$
  select case p_rate->>'commission_duration'
      when 'first_payment' then format('%s %s the first payment from each customer whose sale is credited to you. '
        || 'Renewals and other later payments from that customer do not earn commission.', p_lead, a.amount)
      when 'months' then format('%s %s every payment credited to you, for %s counted from the customer''s first payment. '
        || 'Payments after that do not earn commission.', p_lead, a.amount,
        kma_internal.program_count((p_rate->>'commission_months')::integer, 'month'))
      else format('%s %s every payment credited to you, with no time limit.', p_lead, a.amount)
    end
  from (select case p_rate->>'commission_type'
      when 'percent' then kma_internal.program_percent((p_rate->>'commission_rate_bps')::integer) || ' of'
      else kma_internal.program_money((p_rate->>'commission_fixed_minor')::bigint, p_currency) || ' for'
    end as amount) a
$$;

-- The commission paragraphs of the agreement (section 3), before the basis: one rate, worded as
-- it always was, or one paragraph per product of the list.
create function kma_internal.program_agreement_rates(p_terms jsonb) returns text[]
language sql immutable set search_path = '' as $$
  select case when jsonb_array_length(kma_internal.program_terms_products(p_terms)) = 0
    then array[kma_internal.program_agreement_rate(p_terms, p_terms->>'currency', 'You earn')]
    else array['You earn commission on the products below, each at its own rate. '
        || 'Payments for anything else do not earn commission.']
      || (select array_agg(kma_internal.program_agreement_rate(x.product, p_terms->>'currency',
          format('For %s, you earn', x.product->>'name')) order by x.place)
        from jsonb_array_elements(kma_internal.program_terms_products(p_terms)) with ordinality x(product, place))
  end
$$;

-- Redefined -------------------------------------------------------------------------------------

-- The definition from 20261122105000_merchant_creator_reconciliation.sql, with the product list (products).
create or replace function kma_internal.program_apply_input(p public.affiliate_programs, p_input jsonb)
returns public.affiliate_programs language plpgsql stable set search_path = '' as $$
declare
  n public.affiliate_programs := p;
  v_published boolean := p.status in ('live', 'paused');
  v_checkout record;
begin
  -- Product card
  n.name := kma_internal.program_input_text(p_input, 'name', p.name, 120);
  n.category := kma_internal.program_input_choice(p_input, 'category', p.category, array[
    'education', 'productivity', 'health_fitness', 'lifestyle', 'finance', 'entertainment', 'games', 'social',
    'utilities', 'business', 'shopping', 'travel', 'food_drink', 'developer_tools', 'other']);
  n.tagline := kma_internal.program_input_text(p_input, 'tagline', p.tagline, 160);
  n.logo_path := kma_internal.program_input_text(p_input, 'logo_path', p.logo_path, 300);
  if n.logo_path is distinct from p.logo_path and n.logo_path is not null and (
    left(n.logo_path, 37) <> p.workspace_id::text || '/' or length(n.logo_path) < 38
    or not exists (select 1 from storage.objects o where o.bucket_id = 'program-logos' and o.name = n.logo_path)
  ) then
    perform kma_internal.program_fail('invalid_logo_path', 'Upload the logo before saving it');
  end if;

  -- How buyers pay, and so where creator links lead.
  n.payment_mode := kma_internal.program_input_choice(p_input, 'payment_mode', p.payment_mode,
    array['own_checkout', 'kma_checkout'], 'own_checkout');
  if n.payment_mode = 'kma_checkout' then
    n.landing_url := kma_internal.program_checkout_url(n.slug);
    select * into v_checkout from kma_internal.program_input_checkout(p_input, p);
    n.checkout_name := v_checkout.o_name;
    n.checkout_amount_minor := v_checkout.o_amount_minor;
    n.checkout_interval := v_checkout.o_interval;
    n.checkout_success_url := v_checkout.o_success_url;
  else
    if p_input ? 'checkout' and jsonb_typeof(p_input->'checkout') not in ('object', 'null') then
      perform kma_internal.program_fail('invalid_checkout', 'The product has fields that cannot be saved');
    end if;
    n.checkout_name := null;
    n.checkout_amount_minor := null;
    n.checkout_interval := null;
    n.checkout_success_url := null;
    n.landing_url := kma_internal.program_input_text(p_input, 'landing_url',
      case when p.payment_mode = 'kma_checkout' then null else p.landing_url end, 2000);
    if n.landing_url is distinct from p.landing_url and n.landing_url is not null
      and not public.is_production_https_url(n.landing_url, true) then
      perform kma_internal.program_fail('invalid_landing_url', 'The landing page must be a public https address');
    end if;
  end if;
  n.buyer_discount_bps := kma_internal.program_input_int(p_input, 'buyer_discount_bps', p.buyer_discount_bps, 100, 9000);

  if p_input ? 'marketplace_listed' then
    if jsonb_typeof(p_input->'marketplace_listed') not in ('boolean', 'null') then
      perform kma_internal.program_fail('invalid_marketplace_listed', 'marketplace_listed must be true or false');
    end if;
    n.marketplace_listed := coalesce((p_input->>'marketplace_listed')::boolean, true);
  end if;

  -- Commission
  n.commission_type := kma_internal.program_input_choice(p_input, 'commission_type', p.commission_type, array['percent', 'fixed']);
  n.commission_rate_bps := kma_internal.program_input_int(p_input, 'commission_rate_bps', p.commission_rate_bps, 1, 10000);
  n.commission_fixed_minor := kma_internal.program_input_int(p_input, 'commission_fixed_minor', p.commission_fixed_minor, 1, 100000000);
  n.commission_duration := kma_internal.program_input_choice(p_input, 'commission_duration', p.commission_duration,
    array['first_payment', 'months', 'lifetime']);
  n.commission_months := kma_internal.program_input_int(p_input, 'commission_months', p.commission_months, 1, 36);
  n.currency := kma_internal.program_input_text(p_input, 'currency', p.currency, 3);
  n.currency := coalesce(n.currency, 'USD');
  -- Amounts are stored in hundredths, so only currencies that Stripe counts in plain
  -- hundredths are taken: none with zero or three decimals, or with whole-unit rules.
  if n.currency !~ '^[A-Z]{3}$' or n.currency = any(array[
    'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA', 'PYG', 'RWF', 'UGX', 'VND', 'VUV', 'XAF', 'XOF', 'XPF',
    'BHD', 'JOD', 'KWD', 'OMR', 'TND', 'ISK', 'HUF', 'TWD']) then
    perform kma_internal.program_fail('invalid_currency', 'Choose a currency with two decimal places');
  end if;
  -- Programs pay creators in US dollars for now. A program saved in another currency before
  -- this rule keeps it and can still be saved in it, but no program moves to another one.
  if n.currency <> 'USD' and n.currency is distinct from p.currency then
    perform kma_internal.program_fail('invalid_input', 'Programs pay creators in US dollars for now.');
  end if;

  -- What creators earn from. Paying for events needs program money: choosing it is refused
  -- while that is switched off. The rewards and the budget are kept whatever earn_from is.
  n.earn_from := kma_internal.program_input_choice(p_input, 'earn_from', p.earn_from, array['sales', 'events', 'both'], 'sales');
  if n.earn_from <> 'sales' and n.earn_from is distinct from p.earn_from and not kma_internal.program_money_enabled() then
    perform kma_internal.program_fail('events_unavailable', 'Paying for events is not available yet');
  end if;
  n.rewards := kma_internal.program_input_rewards(p_input, p.rewards);
  -- Rates per product. With a list, the program-wide commission is the first product's, so
  -- everything that reads one commission still finds a complete one.
  n.products := kma_internal.program_input_products(p_input, p.products);
  if jsonb_array_length(n.products) > 0 then
    if n.payment_mode = 'kma_checkout' then
      perform kma_internal.program_fail('invalid_products',
        'A checkout link sells one product: set its commission instead of a product list');
    end if;
    n.commission_type := n.products->0->>'commission_type';
    n.commission_rate_bps := (n.products->0->>'commission_rate_bps')::integer;
    n.commission_fixed_minor := (n.products->0->>'commission_fixed_minor')::bigint;
    n.commission_duration := n.products->0->>'commission_duration';
    n.commission_months := (n.products->0->>'commission_months')::integer;
  end if;
  n.reward_budget_minor := kma_internal.program_input_int(p_input, 'reward_budget_minor', p.reward_budget_minor, 100, 100000000);
  if n.reward_budget_minor < (select max((r->>'amount_minor')::bigint) from jsonb_array_elements(n.rewards) r) then
    perform kma_internal.program_fail('invalid_reward_budget_minor', 'The monthly budget must cover at least the largest reward');
  end if;
  if n.earn_from = 'events' and n.payment_mode = 'kma_checkout' then
    perform kma_internal.program_fail('invalid_payment_mode', 'A program that pays for events only cannot sell through a checkout link');
  end if;
  if n.earn_from = 'events' and n.buyer_discount_bps is not null then
    perform kma_internal.program_fail('invalid_buyer_discount_bps', 'A program that pays for events only has no promo codes');
  end if;

  -- More options
  n.attribution_window_days := kma_internal.program_input_int(p_input, 'attribution_window_days', p.attribution_window_days, 1, 365, 30);
  n.hold_days := kma_internal.program_input_int(p_input, 'hold_days', p.hold_days, 0, 90, 30);
  -- Validate legacy clients' field without allowing them to override the platform payout policy.
  perform kma_internal.program_input_int(p_input, 'minimum_payout_minor', p.minimum_payout_minor, 0, 100000000, 2500);
  n.minimum_payout_minor := kma_internal.program_platform_minimum();
  n.approval_mode := kma_internal.program_input_choice(p_input, 'approval_mode', p.approval_mode, array['automatic', 'manual'], 'automatic');
  n.extra_terms := kma_internal.program_input_text(p_input, 'extra_terms', p.extra_terms, 4000, false);

  -- A commission type keeps only its own amount, and only "months" keeps a month count.
  if n.commission_type = 'percent' then
    n.commission_fixed_minor := null;
  elsif n.commission_type = 'fixed' then
    n.commission_rate_bps := null;
  end if;
  if n.commission_duration is distinct from 'months' then
    n.commission_months := null;
  elsif n.commission_months is null then
    perform kma_internal.program_fail('invalid_commission_months', 'Say how many months commission is paid for');
  end if;
  -- A type with no amount yet is not a commission. A draft goes back to "not chosen";
  -- a published program that pays for sales must keep a full commission.
  if n.commission_type is not null and coalesce(n.commission_rate_bps, n.commission_fixed_minor) is null then
    if v_published and n.earn_from <> 'events' then
      perform kma_internal.program_fail(
        case n.commission_type when 'percent' then 'invalid_commission_rate_bps' else 'invalid_commission_fixed_minor' end,
        'Enter the commission amount');
    end if;
    n.commission_type := null;
  end if;

  -- A published program cannot lose what it was approved with, and must stay complete for
  -- what it pays for: a commission for sales, a reward and a budget for events, a product for
  -- a checkout link.
  if v_published then
    if n.name is null then perform kma_internal.program_fail('invalid_name', 'A published program needs a name'); end if;
    if n.category is null then perform kma_internal.program_fail('invalid_category', 'A published program needs a category'); end if;
    if n.tagline is null then perform kma_internal.program_fail('invalid_tagline', 'A published program needs a description'); end if;
    if n.landing_url is null then
      perform kma_internal.program_fail('invalid_landing_url', 'A published program needs a landing page');
    end if;
    if n.payment_mode = 'kma_checkout'
      and (n.checkout_name is null or n.checkout_amount_minor is null or n.checkout_success_url is null) then
      perform kma_internal.program_fail('invalid_checkout', 'A published checkout link needs a product name, a price and a page after payment');
    end if;
    if n.earn_from <> 'events' then
      if n.commission_type is null then
        perform kma_internal.program_fail('invalid_commission_type', 'A published program needs a commission');
      end if;
      if n.commission_duration is null then
        perform kma_internal.program_fail('invalid_commission_duration', 'A published program needs a commission duration');
      end if;
    end if;
    if n.earn_from <> 'sales' then
      if jsonb_array_length(n.rewards) = 0 then
        perform kma_internal.program_fail('invalid_rewards', 'A published program that pays for events needs a reward');
      end if;
      if n.reward_budget_minor is null then
        perform kma_internal.program_fail('invalid_reward_budget_minor', 'A published program that pays for events needs a monthly budget');
      end if;
    end if;
  end if;
  return n;
end $$;

-- The definition from 20261121101000_program_checkout_promo.sql, saving the product list.
create or replace function public.workspace_program_save(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  v_fields constant text[] := array['name', 'category', 'tagline', 'logo_path', 'landing_url', 'commission_type',
    'commission_rate_bps', 'commission_fixed_minor', 'currency', 'commission_duration', 'commission_months',
    'attribution_window_days', 'hold_days', 'minimum_payout_minor', 'approval_mode', 'marketplace_listed', 'extra_terms',
    'earn_from', 'rewards', 'reward_budget_minor', 'payment_mode', 'checkout', 'buyer_discount_bps', 'products'];
  v_before public.affiliate_programs;
  v_saved public.affiliate_programs;
  n public.affiliate_programs;
  v_created boolean := false;
  v_now timestamptz := clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object'
    or exists (select 1 from jsonb_object_keys(p_input) k where k <> 'revision' and k <> all(v_fields)) then
    perform kma_internal.program_fail('invalid_input', 'The program form has fields that cannot be saved');
  end if;
  if p_input ? 'revision' and (jsonb_typeof(p_input->'revision') not in ('number', 'null')
    or (jsonb_typeof(p_input->'revision') = 'number' and p_input->>'revision' !~ '^[0-9]{1,9}$')) then
    perform kma_internal.program_fail('invalid_revision', 'revision must be a whole number');
  end if;
  v_before := kma_internal.program_for_update(p_workspace_id);
  if v_before.id is null then
    v_created := true;
    insert into public.affiliate_programs(workspace_id, slug, created_by, updated_by)
    values (p_workspace_id, kma_internal.program_slug(null, null), auth.uid(), auth.uid())
    returning * into n;
  else
    perform kma_internal.program_require_revision(v_before, (p_input->>'revision')::integer);
    if v_before.status = 'in_review' then
      perform kma_internal.program_fail('program_in_review', 'The program cannot be edited while it is in review');
    elsif v_before.status not in ('draft', 'changes_requested', 'live', 'paused') then
      perform kma_internal.program_fail('status_not_allowed', 'This program cannot be edited');
    end if;
    n := v_before;
  end if;

  n := kma_internal.program_apply_input(n, p_input);
  -- Until the first approval the marketplace address follows the name.
  if n.first_published_at is null and n.name is not null and (v_created or n.name is distinct from v_before.name) then
    n.slug := kma_internal.program_slug(n.name, n.id);
  end if;
  if n.payment_mode = 'kma_checkout' then
    n.landing_url := kma_internal.program_checkout_url(n.slug);
  end if;

  update public.affiliate_programs set
    slug = n.slug, name = n.name, category = n.category, tagline = n.tagline, logo_path = n.logo_path,
    landing_url = n.landing_url, commission_type = n.commission_type, commission_rate_bps = n.commission_rate_bps,
    commission_fixed_minor = n.commission_fixed_minor, currency = n.currency,
    commission_duration = n.commission_duration, commission_months = n.commission_months,
    attribution_window_days = n.attribution_window_days, hold_days = n.hold_days,
    minimum_payout_minor = n.minimum_payout_minor, approval_mode = n.approval_mode,
    marketplace_listed = n.marketplace_listed, extra_terms = n.extra_terms,
    earn_from = n.earn_from, rewards = n.rewards, reward_budget_minor = n.reward_budget_minor,
    payment_mode = n.payment_mode, checkout_name = n.checkout_name, checkout_amount_minor = n.checkout_amount_minor,
    checkout_interval = n.checkout_interval, checkout_success_url = n.checkout_success_url,
    buyer_discount_bps = n.buyer_discount_bps, products = n.products,
    revision = case when v_created then 1 else revision + 1 end,
    updated_by = auth.uid(), updated_at = v_now
  where id = n.id returning * into v_saved;

  -- The card is live at once: the product and its link destination follow it. The terms
  -- wait on the working copy until they are published.
  if v_saved.status in ('live', 'paused') then
    update public.products set name = v_saved.name
    where id = v_saved.product_id and name is distinct from v_saved.name;
    update public.funnels set destination_url = v_saved.landing_url
    where id = v_saved.funnel_id and destination_url is distinct from v_saved.landing_url;
  end if;
  perform kma_internal.program_audit(
    case when v_created then 'affiliate_program_created' else 'affiliate_program_saved' end, 'system', v_before, v_saved);
  return kma_internal.program_state(p_workspace_id, v_role);
end $$;

-- The definition from 20261122105000_merchant_creator_reconciliation.sql, with the product list of a program that pays for sales.
create or replace function kma_internal.program_terms(p public.affiliate_programs) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'program_name', p.name, 'payout_policy', 'pooled',
    'brand_name', coalesce(
      kma_internal.workspace_stripe_connection(p.workspace_id)->>'business_name',
      (select t.terms->>'brand_name' from public.affiliate_program_terms t
        where t.program_id = p.id and t.version = p.live_terms_version),
      p.name),
    'landing_url', p.landing_url,
    'commission_type', case when e.sales then p.commission_type end,
    'commission_rate_bps', case when e.sales then p.commission_rate_bps end,
    'commission_fixed_minor', case when e.sales then p.commission_fixed_minor end,
    'currency', p.currency,
    'commission_duration', case when e.sales then p.commission_duration end,
    'commission_months', case when e.sales then p.commission_months end,
    'attribution_window_days', p.attribution_window_days,
    'hold_days', p.hold_days,
    'minimum_payout_minor', kma_internal.program_platform_minimum(),
    'approval_mode', p.approval_mode,
    'extra_terms', p.extra_terms,
    'earn_from', p.earn_from,
    'rewards', case when e.events then p.rewards else '[]'::jsonb end)
    || case when p.payment_mode = 'kma_checkout' then jsonb_build_object('payment_mode', 'kma_checkout',
        'checkout', jsonb_build_object('name', p.checkout_name, 'amount_minor', p.checkout_amount_minor,
          'interval', p.checkout_interval))
      else '{}'::jsonb end
    || case when p.buyer_discount_bps is not null then jsonb_build_object('buyer_discount_bps', p.buyer_discount_bps)
      else '{}'::jsonb end
    -- Only with a list, so the terms of every other program are what they were.
    || case when e.sales and jsonb_array_length(p.products) > 0 then jsonb_build_object('products', p.products)
      else '{}'::jsonb end
  from (select p.earn_from <> 'events' as sales, p.earn_from <> 'sales' as events) e
  where p.name is not null and p.landing_url is not null
    and (not e.sales or (p.commission_type is not null and p.commission_duration is not null))
    and (not e.events or (jsonb_array_length(p.rewards) > 0 and p.reward_budget_minor is not null))
    and (p.payment_mode <> 'kma_checkout'
      or (p.checkout_name is not null and p.checkout_amount_minor is not null and p.checkout_success_url is not null))
$$;

-- The definition from 20261121101000_program_checkout_promo.sql: a change to the product list, its codes included, is
-- something to publish.
create or replace function kma_internal.program_check(
  p public.affiliate_programs,
  out stripe_connected boolean, out details boolean, out landing_page boolean, out commission boolean,
  out complete boolean, out terms jsonb, out agreement jsonb, out sha256 text,
  out agreement_read boolean, out has_unpublished_changes boolean
) language plpgsql stable set search_path = '' as $$
declare
  v_live public.affiliate_program_terms;
  v_commission boolean;
  v_rewards boolean;
  v_connection jsonb := kma_internal.workspace_stripe_connection(p.workspace_id);
  v_kma boolean := p.payment_mode = 'kma_checkout';
begin
  stripe_connected := v_connection is not null
    and (not v_kma or coalesce((v_connection->>'charges_enabled')::boolean, false));
  details := p.name is not null and p.category is not null and p.tagline is not null;
  landing_page := p.landing_url is not null and (not v_kma
    or (p.checkout_name is not null and p.checkout_amount_minor is not null and p.checkout_success_url is not null));
  v_commission := p.commission_type is not null and p.commission_duration is not null;
  v_rewards := coalesce(jsonb_array_length(p.rewards) > 0 and p.reward_budget_minor is not null, false);
  commission := case p.earn_from
    when 'events' then v_rewards
    when 'both' then v_commission and v_rewards
    else v_commission
  end;
  complete := details and landing_page and commission;
  terms := kma_internal.program_terms(p);
  agreement := kma_internal.program_agreement(terms);
  sha256 := kma_internal.program_agreement_sha256(agreement);
  agreement_read := sha256 is not null and p.agreement_read_sha256 is not distinct from sha256;
  select t.* into v_live from public.affiliate_program_terms t
  where t.program_id = p.id and t.version = p.live_terms_version;
  -- The agreement names a reward by its label and amount. The event behind a reward is in
  -- the terms only, so a change of it alone is also something to publish. So are the codes
  -- that recognise a product's sales.
  has_unpublished_changes := p.status in ('live', 'paused') and (
    sha256 is distinct from v_live.agreement_sha256
    or (terms is not null and (
      terms->>'earn_from' is distinct from kma_internal.program_terms_earn_from(v_live.terms)
      or terms->'rewards' is distinct from kma_internal.program_terms_rewards(v_live.terms)
      or kma_internal.program_terms_payment_mode(terms) is distinct from kma_internal.program_terms_payment_mode(v_live.terms)
      or kma_internal.program_terms_checkout(terms) is distinct from kma_internal.program_terms_checkout(v_live.terms)
      or kma_internal.program_terms_discount(terms) is distinct from kma_internal.program_terms_discount(v_live.terms)
      or kma_internal.program_terms_products(terms) is distinct from kma_internal.program_terms_products(v_live.terms))));
end $$;

-- The definition from 20261119101000_program_reward_terms.sql, with each product's rate when there is a list.
create or replace function kma_internal.program_commission_headline(p_terms jsonb) returns text
language sql immutable set search_path = '' as $$
  select case kma_internal.program_terms_earn_from(p_terms)
    when 'events' then r.rewards
    when 'both' then coalesce(l.products, s.sales) || ', plus rewards'
    else coalesce(l.products, s.sales)
  end
  from (
    select case p_terms->>'commission_type'
        when 'percent' then kma_internal.program_percent((p_terms->>'commission_rate_bps')::integer) || ' of '
        else kma_internal.program_money((p_terms->>'commission_fixed_minor')::bigint, p_terms->>'currency') || ' on '
      end
      || case p_terms->>'commission_duration'
        when 'first_payment' then 'the first payment'
        when 'months' then 'every payment for ' || kma_internal.program_count((p_terms->>'commission_months')::integer, 'month')
        else 'every payment'
      end
      as sales) s
  -- With a product list: each product's rate, as in "30% on Marathon, 20% on Premium".
  cross join (
    select string_agg(case x.product->>'commission_type'
        when 'percent' then kma_internal.program_percent((x.product->>'commission_rate_bps')::integer)
        else kma_internal.program_money((x.product->>'commission_fixed_minor')::bigint, p_terms->>'currency')
      end || ' on ' || (x.product->>'name'), ', ' order by x.place) as products
    from jsonb_array_elements(kma_internal.program_terms_products(p_terms)) with ordinality x(product, place)) l
  cross join (
    select string_agg(kma_internal.program_money((x.reward->>'amount_minor')::bigint, p_terms->>'currency')
      || ' per ' || (x.reward->>'label'), ', ' order by x.place) as rewards
    from jsonb_array_elements(kma_internal.program_terms_rewards(p_terms)) with ordinality x(reward, place)) r
$$;

-- The definition from 20261122105000_merchant_creator_reconciliation.sql: with a product list, the basis is explained when
-- any product earns a percentage.
create or replace function kma_internal.program_agreement_basis(p_terms jsonb) returns text
language sql immutable set search_path = '' as $$
  select case when kma_internal.program_terms_earn_from(p_terms) <> 'events' and (p_terms->>'commission_type' = 'percent'
      or exists (select 1 from jsonb_array_elements(kma_internal.program_terms_products(p_terms)) x
        where x->>'commission_type' = 'percent'))
    then case when p_terms->>'payout_policy' = 'pooled' then 'Commission is worked out on the payment amount excluding tax and, for a purchase made in an app store, ' else 'Commission is worked out on what the customer paid after tax and, for a purchase made in an app store, ' end
      || 'after the app store''s fee.' end
$$;

-- The definition from 20261122105000_merchant_creator_reconciliation.sql, with the rates written by
-- kma_internal.program_agreement_rates (the same words when there is no product list).
create or replace function kma_internal.program_agreement(p_terms jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare
  v_program text := p_terms->>'program_name';
  v_brand text := coalesce(p_terms->>'brand_name', p_terms->>'program_name');
  v_url text := p_terms->>'landing_url';
  v_type text := p_terms->>'commission_type';
  v_duration text := p_terms->>'commission_duration';
  v_hold integer := (p_terms->>'hold_days')::integer;
  v_minimum bigint := (p_terms->>'minimum_payout_minor')::bigint;
  v_extra text := p_terms->>'extra_terms';
  v_checkout jsonb := kma_internal.program_terms_checkout(p_terms);
  v_discount integer := kma_internal.program_terms_discount(p_terms);
  v_price text;
  v_amount text;
  v_minimum_text text;
  v_window text;
  v_names text;
  v_cleared text;
  v_promote text;
  v_code_offer text;
  v_code_rule text;
  v_basis text;
  v_extra_summary jsonb := '[]'::jsonb;
  v_sections jsonb;
begin
  if kma_internal.program_terms_earn_from(p_terms) <> 'sales' then
    return kma_internal.program_agreement_rewards(p_terms);
  end if;
  if v_program is null or v_url is null or v_type is null or v_duration is null then
    return null;
  end if;
  v_amount := case v_type
    when 'percent' then kma_internal.program_percent((p_terms->>'commission_rate_bps')::integer) || ' of'
    else kma_internal.program_money((p_terms->>'commission_fixed_minor')::bigint, p_terms->>'currency') || ' for'
  end;
  v_minimum_text := kma_internal.program_money(v_minimum, p_terms->>'currency');
  v_window := kma_internal.program_count((p_terms->>'attribution_window_days')::integer, 'day');
  v_names := case when v_brand = v_program then v_program else v_program || ' or ' || v_brand end;
  v_cleared := case when v_hold > 0 then 'once it has passed the hold' else 'once KissMyApps has confirmed the payment' end;
  v_basis := kma_internal.program_agreement_basis(p_terms);
  v_promote := format('You promote %s. KissMyApps gives you your own link, and people who click it land on %s.', v_program, v_url);
  if v_checkout is not null then
    v_price := kma_internal.program_checkout_price((v_checkout->>'amount_minor')::bigint, p_terms->>'currency',
      v_checkout->>'interval');
    v_promote := format('You promote %s. KissMyApps gives you your own link, and people who click it go to a checkout '
      || 'where they can buy %s for %s.', v_program, v_checkout->>'name', v_price);
    v_extra_summary := v_extra_summary || jsonb_build_object('label', 'Product', 'value', (v_checkout->>'name') || ', ' || v_price);
  end if;
  if v_discount is not null then
    v_code_offer := format('KissMyApps also gives you your own promo code, which gives buyers %s off%s.',
      kma_internal.program_percent(v_discount),
      case when v_checkout is not null then ' and is applied by itself on the checkout your link opens' else '' end);
    v_code_rule := 'A sale paid with your promo code is credited to you, even if the customer did not click your link '
      || 'or clicked another creator''s link. Commission is worked out on what the customer paid after the discount.';
    v_extra_summary := v_extra_summary || jsonb_build_object('label', 'Buyer discount', 'value',
      kma_internal.program_percent(v_discount) || ' off with your code');
  end if;

  v_sections := jsonb_build_array(
    kma_internal.program_section('1. Who this agreement is between',
      format('This agreement is between you, the creator, and %s. KissMyApps is the platform the program runs on. '
        || 'It tracks sales and pays commission on behalf of %s.',
        case when v_brand = v_program then v_brand else format('%s, the business behind %s', v_brand, v_program) end, v_brand),
      format('You sign this agreement by accepting it on KissMyApps. %s agreed to these terms when it published them, '
        || 'so nobody needs to countersign.', v_brand)),
    kma_internal.program_section('2. What you promote',
      v_promote,
      case p_terms->>'approval_mode'
        when 'manual' then format('%s approves each creator. You can start once you have been approved.', v_brand)
        else 'You can start as soon as you accept this agreement.'
      end),
    kma_internal.program_section('3. Commission', variadic array_remove(
      kma_internal.program_agreement_rates(p_terms)
      || array[v_basis, 'Section 4 explains which payments are credited to you.'],
      null)),
    kma_internal.program_section('4. How a sale is credited to you', variadic array_remove(array[
      format('A sale is credited to you when a customer clicks your link and pays %s within %s of that click.', v_brand, v_window),
      'If the customer clicked more than one creator''s link in that time, the sale goes to the last link they clicked before paying.',
      v_code_offer,
      v_code_rule,
      'When a sale credited to you starts a subscription, the renewals of that subscription are credited to you as well.',
      kma_internal.program_agreement_counted(v_brand, v_checkout is not null)],
      null)),
    kma_internal.program_section('5. Hold, refunds and chargebacks',
      case when v_hold > 0
        then format('Commission is held for %s after each payment before it can be paid out. This leaves time for refunds and disputes.',
          kma_internal.program_count(v_hold, 'day'))
        else 'There is no hold. Commission is ready for payout once KissMyApps has confirmed the payment.'
      end,
      'If a payment is refunded, disputed or charged back, the commission on it is cancelled, or reduced to match a partial refund.',
      'If that happens after the commission was approved, even after it was paid out to you, the amount is taken from '
        || 'your later commission in this program. You are never billed for it.'),
    kma_internal.program_section('6. Payouts',
      format('KissMyApps pays your commission on behalf of %s, to the payout account you connect on KissMyApps.', v_brand),
      case when v_minimum > 0
        then format(case when p_terms->>'payout_policy' = 'pooled' then 'Commission becomes payable %s. KissMyApps combines approved earnings across your programs in this currency. The platform payout minimum at publication is %s. Your Earnings page shows the current minimum.' else 'Commission becomes payable %s. It is paid when your payable commission reaches %s.' end, v_cleared, v_minimum_text)
        else format('Commission becomes payable %s. There is no minimum payout.', v_cleared)
      end,
      format('KissMyApps pays out only from money %s has provided for commission. Until %s provides it, the commission is owed to you by %s, '
        || 'not by KissMyApps.', v_brand, v_brand, v_brand)),
    kma_internal.program_section('7. How you may promote',
      format('Be honest. Only say things about %s that are true.', v_program),
      'Tell your audience clearly that you earn commission when they buy through your link.',
      format('Do not send spam. Do not bid on the %s name in paid search ads. Do not buy through your own link. '
        || 'Do not send fake, automated or paid-for clicks or sign-ups.', v_names),
      'Sales that break these rules earn no commission.'),
    kma_internal.program_section(format('8. The %s name and logo', v_program),
      format('While this agreement is in force you may use the %s name and logo, unchanged, to promote it. '
        || 'Do not present yourself as %s or suggest that you speak for it. Stop using the name and logo when this agreement ends.',
        v_program, v_brand)),
    kma_internal.program_section('9. Changes to these terms',
      format('%s can change these terms by publishing a new version. KissMyApps will ask you to accept it.', v_brand),
      'Commission you have already earned keeps the terms it was earned under.'),
    kma_internal.program_section('10. Ending this agreement',
      format('You or %s can end this agreement at any time.', v_brand),
      case when v_hold > 0
        then 'Commission you earned before it ended is still paid once it has passed the hold.'
        else 'Commission you earned before it ended is still paid.'
      end,
      'Payments made after it ends do not earn commission.'),
    kma_internal.program_section('11. Independent relationship',
      format('You promote %s as an independent creator. You are not an employee, agent or partner of %s or of KissMyApps, '
        || 'and you cannot make commitments on their behalf.', v_program, v_brand)));
  -- The brand's own words come last, exactly as typed, under this heading.
  if v_extra is not null then
    v_sections := v_sections || kma_internal.program_section(format('12. Additional terms from %s', v_brand),
      format('%s added the terms below. They are part of this agreement, but they cannot reduce commission you have already earned.', v_brand));
  end if;

  return jsonb_build_object(
    'title', v_program || ' Affiliate Agreement',
    'brand_name', v_brand,
    'program_name', v_program,
    'summary', jsonb_build_array(
        jsonb_build_object('label', 'Commission', 'value', kma_internal.program_commission_headline(p_terms)))
      || v_extra_summary
      || jsonb_build_array(
        jsonb_build_object('label', 'Attribution window', 'value', v_window),
        jsonb_build_object('label', 'Hold before payout', 'value',
          case when v_hold > 0 then kma_internal.program_count(v_hold, 'day') else 'None' end),
        jsonb_build_object('label', 'Minimum payout', 'value', case when v_minimum > 0 then v_minimum_text else 'None' end)),
    'sections', v_sections,
    'extra_terms', v_extra);
end $$;

-- The definition from 20261122105000_merchant_creator_reconciliation.sql, the same way.
create or replace function kma_internal.program_agreement_rewards(p_terms jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare
  v_both boolean := kma_internal.program_terms_earn_from(p_terms) = 'both';
  v_program text := p_terms->>'program_name';
  v_brand text := coalesce(p_terms->>'brand_name', p_terms->>'program_name');
  v_url text := p_terms->>'landing_url';
  v_type text := p_terms->>'commission_type';
  v_duration text := p_terms->>'commission_duration';
  v_currency text := p_terms->>'currency';
  v_hold integer := (p_terms->>'hold_days')::integer;
  v_minimum bigint := (p_terms->>'minimum_payout_minor')::bigint;
  v_extra text := p_terms->>'extra_terms';
  v_rewards jsonb := kma_internal.program_terms_rewards(p_terms);
  v_checkout jsonb := kma_internal.program_terms_checkout(p_terms);
  v_discount integer := kma_internal.program_terms_discount(p_terms);
  -- What the creator is paid, as it reads inside a sentence and at the start of one.
  v_earnings text;
  v_earnings_first text;
  v_amount text;
  v_minimum_text text;
  v_window text;
  v_names text;
  v_reward_lines text[];
  v_summary jsonb;
  v_price text;
  v_promote text;
  v_code_offer text;
  v_code_rule text;
  v_extra_summary jsonb := '[]'::jsonb;
  s jsonb := '[]'::jsonb;
begin
  if v_program is null or v_url is null or jsonb_array_length(v_rewards) = 0
    or (v_both and (v_type is null or v_duration is null)) then
    return null;
  end if;
  v_earnings := case when v_both then 'commission and rewards' else 'rewards' end;
  v_earnings_first := case when v_both then 'Commission and rewards' else 'Rewards' end;
  v_minimum_text := kma_internal.program_money(v_minimum, v_currency);
  v_window := kma_internal.program_count((p_terms->>'attribution_window_days')::integer, 'day');
  v_names := case when v_brand = v_program then v_program else v_program || ' or ' || v_brand end;
  select array_agg(format('%s: %s.', x.reward->>'label',
      kma_internal.program_money((x.reward->>'amount_minor')::bigint, v_currency)) order by x.place)
  into v_reward_lines
  from jsonb_array_elements(v_rewards) with ordinality x(reward, place);
  v_promote := format('You promote %s. KissMyApps gives you your own link, and people who click it land on %s.', v_program, v_url);
  if v_checkout is not null then
    v_price := kma_internal.program_checkout_price((v_checkout->>'amount_minor')::bigint, v_currency, v_checkout->>'interval');
    v_promote := format('You promote %s. KissMyApps gives you your own link, and people who click it go to a checkout '
      || 'where they can buy %s for %s.', v_program, v_checkout->>'name', v_price);
    v_extra_summary := v_extra_summary || jsonb_build_object('label', 'Product', 'value', (v_checkout->>'name') || ', ' || v_price);
  end if;
  if v_discount is not null and v_both then
    v_code_offer := format('KissMyApps also gives you your own promo code, which gives buyers %s off%s.',
      kma_internal.program_percent(v_discount),
      case when v_checkout is not null then ' and is applied by itself on the checkout your link opens' else '' end);
    v_code_rule := 'A sale paid with your promo code is credited to you, even if the customer did not click your link '
      || 'or clicked another creator''s link. Commission is worked out on what the customer paid after the discount.';
    v_extra_summary := v_extra_summary || jsonb_build_object('label', 'Buyer discount', 'value',
      kma_internal.program_percent(v_discount) || ' off with your code');
  end if;

  s := kma_internal.program_section_add(s, 'Who this agreement is between',
    format('This agreement is between you, the creator, and %s. KissMyApps is the platform the program runs on. '
      || 'It tracks what people do after they open your link and pays your %s on behalf of %s.',
      case when v_brand = v_program then v_brand else format('%s, the business behind %s', v_brand, v_program) end,
      v_earnings, v_brand),
    format('You sign this agreement by accepting it on KissMyApps. %s agreed to these terms when it published them, '
      || 'so nobody needs to countersign.', v_brand));
  s := kma_internal.program_section_add(s, 'What you promote',
    v_promote,
    case p_terms->>'approval_mode'
      when 'manual' then format('%s approves each creator. You can start once you have been approved.', v_brand)
      else 'You can start as soon as you accept this agreement.'
    end);

  if v_both then
    v_amount := case v_type
      when 'percent' then kma_internal.program_percent((p_terms->>'commission_rate_bps')::integer) || ' of'
      else kma_internal.program_money((p_terms->>'commission_fixed_minor')::bigint, v_currency) || ' for'
    end;
    s := kma_internal.program_section_add(s, 'Commission', variadic
      kma_internal.program_agreement_rates(p_terms)
      || array[kma_internal.program_agreement_basis(p_terms), 'Section 4 explains which payments are credited to you.']);
    s := kma_internal.program_section_add(s, 'How a sale is credited to you',
      format('A sale is credited to you when a customer clicks your link and pays %s within %s of that click.', v_brand, v_window),
      'If the customer clicked more than one creator''s link in that time, the sale goes to the last link they clicked before paying.',
      v_code_offer,
      v_code_rule,
      'When a sale credited to you starts a subscription, the renewals of that subscription are credited to you as well.',
      kma_internal.program_agreement_counted(v_brand, v_checkout is not null));
  end if;

  s := kma_internal.program_section_add(s, 'Rewards', variadic
    array[case when v_both
      then 'You also earn a reward when a person who opened your link does one of the things below, whether or not they buy. '
        || 'Each reward is a fixed amount.'
      else 'You earn a reward when a person who opened your link does one of the things below. Each reward is a fixed amount.'
    end]
    || v_reward_lines
    || array['Each reward is earned once per person. If the same person does the same thing again, you earn nothing more for it.',
      case when not v_both then 'This program pays these rewards only. Sales made through your link earn no commission.' end]);
  s := kma_internal.program_section_add(s, 'How a reward is credited to you',
    format('A reward is credited to you when a person opens your link and, within %s of that click, does what the reward is for.',
      v_window),
    'If that person opened more than one creator''s link in that time, the reward goes to the last link they opened.',
    format('Only actions that KissMyApps has tracked count. Your own actions earn nothing: you cannot earn a reward by signing up '
      || 'to %s or using it yourself.', v_program));
  s := kma_internal.program_section_add(s, 'Limits on rewards',
    format('%s sets a budget for rewards for each calendar month and can change it at any time. '
      || 'KissMyApps sets a limit on what one creator can earn in rewards in one day.', v_brand),
    'Rewards stop when the monthly budget or your daily limit is reached, and start again with the next month or the next day. '
      || 'Actions in between earn no reward.');

  if v_both then
    s := kma_internal.program_section_add(s, 'Hold, refunds and chargebacks',
      case when v_hold > 0
        then format('Commission is held for %s after each payment before it can be paid out. This leaves time for refunds and disputes.',
          kma_internal.program_count(v_hold, 'day'))
        else 'There is no hold. Commission is ready for payout once KissMyApps has confirmed the payment.'
      end,
      'If a payment is refunded, disputed or charged back, the commission on it is cancelled, or reduced to match a partial refund.',
      'If that happens after the commission was approved, even after it was paid out to you, the amount is taken from '
        || 'what you earn later in this program. You are never billed for it.');
  end if;
  if v_hold > 0 then
    s := kma_internal.program_section_add(s, 'Hold and rejected rewards',
      format('A reward is held for %s after it is earned before it can be paid out.', kma_internal.program_count(v_hold, 'day')),
      format('During the hold %s may reject a reward that is fake, a duplicate or your own action. '
        || 'A rejected reward is cancelled and pays nothing.', v_brand));
  else
    s := kma_internal.program_section_add(s, 'Hold on rewards',
      'Rewards are not held. A reward is ready for payout once KissMyApps has recorded it.');
  end if;

  s := kma_internal.program_section_add(s, 'Payouts',
    format('KissMyApps pays your %s on behalf of %s, to the payout account you connect on KissMyApps.', v_earnings, v_brand),
    format('%s become payable %s. %s', v_earnings_first,
      case when v_hold > 0 then 'once they have passed the hold' else 'once KissMyApps has confirmed them' end,
      case when v_minimum > 0
        then format(case when p_terms->>'payout_policy' = 'pooled' then 'KissMyApps combines approved earnings across programs in this currency. The platform payout minimum at publication is %s. Your Earnings page shows the current minimum.' else 'They are paid when what is payable to you reaches %s.' end, v_minimum_text)
        else 'There is no minimum payout.'
      end),
    format('KissMyApps pays out only from money %s has provided for %s. Until %s provides it, what you have earned is owed to you by %s, '
      || 'not by KissMyApps.', v_brand, v_earnings, v_brand, v_brand));
  s := kma_internal.program_section_add(s, 'How you may promote',
    format('Be honest. Only say things about %s that are true.', v_program),
    'Tell your audience clearly that you earn money when they use your link.',
    format('Do not send spam. Do not bid on the %s name in paid search ads. Do not use or buy through your own link. '
      || 'Do not send fake, automated or paid-for clicks, sign-ups or other actions.', v_names),
    case when v_both then 'Sales and actions that break these rules earn nothing.'
      else 'Actions that break these rules earn no reward.' end);
  s := kma_internal.program_section_add(s, format('The %s name and logo', v_program),
    format('While this agreement is in force you may use the %s name and logo, unchanged, to promote it. '
      || 'Do not present yourself as %s or suggest that you speak for it. Stop using the name and logo when this agreement ends.',
      v_program, v_brand));
  s := kma_internal.program_section_add(s, 'Changes to these terms',
    format('%s can change these terms by publishing a new version. KissMyApps will ask you to accept it.', v_brand),
    'What you have already earned keeps the terms it was earned under.');
  s := kma_internal.program_section_add(s, 'Ending this agreement',
    format('You or %s can end this agreement at any time.', v_brand),
    case when v_hold > 0
      then 'What you earned before it ended is still paid once it has passed the hold.'
      else 'What you earned before it ended is still paid.'
    end,
    case when v_both then 'Payments and actions that happen after it ends earn nothing.'
      else 'Actions that happen after it ends earn no reward.' end);
  s := kma_internal.program_section_add(s, 'Independent relationship',
    format('You promote %s as an independent creator. You are not an employee, agent or partner of %s or of KissMyApps, '
      || 'and you cannot make commitments on their behalf.', v_program, v_brand));
  -- The brand's own words come last, exactly as typed, under this heading.
  if v_extra is not null then
    s := kma_internal.program_section_add(s, format('Additional terms from %s', v_brand),
      format('%s added the terms below. They are part of this agreement, but they cannot reduce what you have already earned.', v_brand));
  end if;

  v_summary := jsonb_build_array(
    jsonb_build_object('label', 'Rewards', 'value',
      kma_internal.program_commission_headline(p_terms || '{"earn_from":"events"}'::jsonb)),
    jsonb_build_object('label', 'Attribution window', 'value', v_window),
    jsonb_build_object('label', 'Hold before payout', 'value',
      case when v_hold > 0 then kma_internal.program_count(v_hold, 'day') else 'None' end),
    jsonb_build_object('label', 'Minimum payout', 'value', case when v_minimum > 0 then v_minimum_text else 'None' end));
  if v_both then
    v_summary := jsonb_build_array(jsonb_build_object('label', 'Commission', 'value',
      kma_internal.program_commission_headline(p_terms || '{"earn_from":"sales"}'::jsonb))) || v_extra_summary || v_summary;
  elsif v_checkout is not null then
    v_summary := v_extra_summary || v_summary;
  end if;
  return jsonb_build_object(
    'title', v_program || ' Affiliate Agreement',
    'brand_name', v_brand,
    'program_name', v_program,
    'summary', v_summary,
    'sections', s,
    'extra_terms', v_extra);
end $$;

-- The definition from 20261121101000_program_checkout_promo.sql, with each product's rate (products) when the
-- published terms have a list.
create or replace function kma_internal.program_card(p public.affiliate_programs) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'slug', p.slug, 'name', p.name, 'category', p.category, 'tagline', p.tagline, 'logo_path', p.logo_path,
    'brand_name', coalesce(t.terms->>'brand_name', p.name),
    'commission_type', t.terms->'commission_type', 'commission_rate_bps', t.terms->'commission_rate_bps',
    'commission_fixed_minor', t.terms->'commission_fixed_minor', 'currency', t.terms->'currency',
    'commission_duration', t.terms->'commission_duration', 'commission_months', t.terms->'commission_months',
    'attribution_window_days', t.terms->'attribution_window_days', 'hold_days', t.terms->'hold_days',
    'minimum_payout_minor', t.terms->'minimum_payout_minor',
    'approval_mode', t.terms->'approval_mode', 'terms_version', t.version,
    'earn_from', kma_internal.program_terms_earn_from(t.terms),
    'rewards', kma_internal.program_terms_rewards(t.terms))
    || jsonb_build_object(
    'payment_mode', kma_internal.program_terms_payment_mode(t.terms),
    'checkout', kma_internal.program_terms_checkout(t.terms),
    'buyer_discount_bps', kma_internal.program_terms_discount(t.terms))
    -- Only with a list, so every other card is what it was. The codes stay with the merchant.
    || case when jsonb_array_length(kma_internal.program_terms_products(t.terms)) > 0 then jsonb_build_object(
      'products', (select jsonb_agg(x.product - 'codes' order by x.place)
        from jsonb_array_elements(kma_internal.program_terms_products(t.terms)) with ordinality x(product, place)))
      else '{}'::jsonb end
  from public.affiliate_program_terms t
  where t.program_id = p.id and t.version = p.live_terms_version
$$;

-- The definition from 20261122105000_merchant_creator_reconciliation.sql, with the product list when there is one.
create or replace function kma_internal.program_json(p public.affiliate_programs) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', p.id, 'revision', p.revision, 'status', p.status, 'pause_reason', p.pause_reason,
    'review_note', p.review_note, 'slug', p.slug,
    'name', p.name, 'category', p.category, 'tagline', p.tagline, 'logo_path', p.logo_path,
    'landing_url', p.landing_url,
    'commission_type', p.commission_type, 'commission_rate_bps', p.commission_rate_bps,
    'commission_fixed_minor', p.commission_fixed_minor, 'currency', p.currency,
    'commission_duration', p.commission_duration, 'commission_months', p.commission_months,
    'attribution_window_days', p.attribution_window_days, 'hold_days', p.hold_days,
    'minimum_payout_minor', kma_internal.program_platform_minimum(),
    'approval_mode', p.approval_mode, 'marketplace_listed', p.marketplace_listed, 'extra_terms', p.extra_terms)
    || jsonb_build_object(
    'earn_from', p.earn_from, 'rewards', p.rewards, 'reward_budget_minor', p.reward_budget_minor,
    'agreement_read', c.agreement_read,
    'has_unpublished_changes', c.has_unpublished_changes,
    'live_terms_version', p.live_terms_version,
    'submitted_at', p.submitted_at, 'first_published_at', p.first_published_at, 'updated_at', p.updated_at)
    || jsonb_build_object('app_link', kma_internal.program_app_link(p))
    || jsonb_build_object(
    'payment_mode', p.payment_mode,
    'checkout', case when p.payment_mode = 'kma_checkout' then jsonb_build_object(
      'name', p.checkout_name, 'amount_minor', p.checkout_amount_minor, 'interval', p.checkout_interval,
      'success_url', p.checkout_success_url) end,
    'buyer_discount_bps', p.buyer_discount_bps,
    'promo_codes', (select case when p.buyer_discount_bps is not null or count(*) > 0 then jsonb_build_object(
        'active', count(*) filter (where x.status = 'active'),
        'pending', count(*) filter (where x.status = 'pending'),
        'failed', count(*) filter (where x.status = 'failed'),
        'last_error', (select f.last_error from public.program_promo_codes f
          where f.program_id = p.id and f.status = 'failed'
          order by f.next_attempt_at desc, f.created_at desc, f.id limit 1)) end
      from public.program_promo_codes x where x.program_id = p.id and x.status <> 'retired'))
    || case when jsonb_array_length(p.products) > 0 then jsonb_build_object('products', p.products) else '{}'::jsonb end
  from kma_internal.program_check(p) c
$$;

-- The definition from 20261204101000_program_tag_window.sql, with what was bought: kma_offer and product_refs
-- (both optional).
create or replace function public.record_program_sale(p_input jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_receipt public.merchant_payment_events;
  v_program public.affiliate_programs;
  v_sale public.program_sales;
  v_intent text := p_input->>'payment_intent_id';
  v_charge text := p_input->>'charge_id';
  v_session text := p_input->>'checkout_session_id';
  v_invoice text := p_input->>'invoice_id';
  v_subscription text := p_input->>'subscription_id';
  v_customer text := p_input->>'customer_id';
  v_reason text := p_input->>'billing_reason';
  v_currency text := upper(p_input->>'currency');
  v_fee_currency text := upper(p_input->>'fee_currency');
  v_email text := lower(btrim(p_input->>'buyer_email'));
  v_promo text := p_input->>'promotion_code_id';
  v_offer text := btrim(p_input->>'kma_offer');
  v_refs text[];
  v_code public.program_promo_codes;
  v_use record;
  v_amount bigint;
  v_tax bigint;
  v_fee bigint;
  v_refunded bigint;
  v_paid_at timestamptz;
  v_tag text;
  v_tag_source text;
  v_window integer;
  v_created boolean;
  v_email_allowed boolean;
  v_id uuid;
  v_click record;
  v_outside boolean := false;
begin
  v_receipt := kma_internal.program_sale_leased_receipt(p_input);
  -- One sale at a time per merchant account: recording a sale can renumber and re-match
  -- the other sales of its subscription.
  perform pg_advisory_xact_lock(hashtextextended('kma-program-sale:' || v_receipt.account_id, 0));
  if v_receipt.event_type not in ('checkout.session.completed', 'checkout.session.async_payment_succeeded',
      'payment_intent.succeeded', 'invoice.paid')
    or p_input->'livemode' is distinct from 'true'::jsonb
    or coalesce(v_intent, '') !~ '^pi_[A-Za-z0-9_]{1,252}$'
    or (v_receipt.payment_intent_id is not null and v_receipt.payment_intent_id <> v_intent)
    or coalesce(v_charge, '') !~ '^[a-z]{2,4}_[A-Za-z0-9_]{1,250}$'
    or (v_session is not null and v_session !~ '^cs_[A-Za-z0-9_]{1,252}$')
    or (v_invoice is not null and v_invoice !~ '^in_[A-Za-z0-9_]{1,252}$')
    or (v_subscription is not null and v_subscription !~ '^sub_[A-Za-z0-9_]{1,251}$')
    or (v_customer is not null and v_customer !~ '^cus_[A-Za-z0-9_]{1,251}$')
    or (v_reason is not null and v_reason !~ '^[a-z_]{1,60}$')
    or coalesce(v_currency, '') !~ '^[A-Z]{3}$'
    or not kma_internal.program_sale_amount_ok(p_input, 'amount_minor', true)
    or not kma_internal.program_sale_amount_ok(p_input, 'tax_minor', false)
    or not kma_internal.program_sale_amount_ok(p_input, 'fee_minor', false)
    or not kma_internal.program_sale_amount_ok(p_input, 'refunded_minor', false)
    or not kma_internal.program_sale_amount_ok(p_input, 'paid_at', true)
    or ((p_input->>'fee_minor') is null) <> (v_fee_currency is null)
    or (v_fee_currency is not null and v_fee_currency !~ '^[A-Z]{3}$')
    or (p_input ? 'kma_click' and jsonb_typeof(p_input->'kma_click') not in ('string', 'null'))
    or ((p_input->>'kma_click') is not null and coalesce(p_input->>'tag_source', '') not in ('metadata', 'client_reference_id'))
    or (p_input ? 'buyer_email' and jsonb_typeof(p_input->'buyer_email') not in ('string', 'null'))
    or (p_input ? 'promotion_code_id' and jsonb_typeof(p_input->'promotion_code_id') not in ('string', 'null'))
    or (v_promo is not null and v_promo !~ '^promo_[A-Za-z0-9]{1,250}$')
    or (p_input ? 'kma_offer' and jsonb_typeof(p_input->'kma_offer') not in ('string', 'null'))
    or (p_input ? 'product_refs' and jsonb_typeof(p_input->'product_refs') not in ('array', 'null'))
  then
    raise exception 'Invalid program sale' using errcode = '22023';
  end if;
  v_amount := (p_input->>'amount_minor')::bigint;
  v_tax := (p_input->>'tax_minor')::bigint;
  v_fee := (p_input->>'fee_minor')::bigint;
  v_refunded := (p_input->>'refunded_minor')::bigint;
  v_paid_at := to_timestamp((p_input->>'paid_at')::bigint);
  if v_amount <= 0 or (p_input->>'paid_at')::bigint <= 0 or v_paid_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'Invalid program sale' using errcode = '22023';
  end if;
  -- What was bought: the merchant's kma_offer, and the prices and products of the payment.
  -- Anything that cannot be a code is ignored, not refused.
  if v_offer is null or v_offer !~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,199}$' then
    v_offer := null;
  end if;
  v_refs := kma_internal.program_sale_refs(p_input->'product_refs');
  -- Anything that is not an email address is ignored, not refused.
  if v_email is null or length(v_email) > 254 or v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
    v_email := null;
  end if;
  -- The tag the worker read from Stripe, else the one the signed event carried.
  v_tag := kma_internal.program_sale_clean_tag(p_input->>'kma_click', p_input->>'tag_source');
  v_tag_source := p_input->>'tag_source';
  if v_tag is null then
    v_tag := kma_internal.program_sale_clean_tag(v_receipt.kma_click, v_receipt.tag_source);
    v_tag_source := v_receipt.tag_source;
  end if;

  select * into v_program from kma_internal.program_sale_program(v_receipt.connection_id, v_receipt.account_id);
  if v_program.id is null then
    return jsonb_build_object('recorded', false, 'reason', 'no_program');
  end if;
  -- The window creators agreed to: the published terms, not an unpublished edit.
  v_window := coalesce((select (t.terms->>'attribution_window_days')::integer
    from public.affiliate_program_terms t
    where t.program_id = v_program.id and t.version = v_program.live_terms_version
      and (t.terms->>'attribution_window_days') ~ '^[0-9]{1,3}$'), v_program.attribution_window_days);

  insert into public.program_sales(program_id, connection_id, account_id, payment_intent_id, charge_id,
      amount_minor, currency, paid_at)
    values (v_program.id, v_receipt.connection_id, v_receipt.account_id, v_intent, v_charge,
      v_amount, v_currency, v_paid_at)
    on conflict (account_id, payment_intent_id) do nothing
    returning id into v_id;
  v_created := v_id is not null;
  select * into v_sale from public.program_sales s
    where s.account_id = v_receipt.account_id and s.payment_intent_id = v_intent
    for update;
  -- Stripe never changes what a succeeded payment received.
  if v_sale.amount_minor <> v_amount or v_sale.currency <> v_currency then
    return jsonb_build_object('recorded', false, 'reason', 'sale_conflict');
  end if;

  update public.program_sales s set
      charge_id = coalesce(v_charge, s.charge_id),
      checkout_session_id = coalesce(s.checkout_session_id, v_session),
      invoice_id = coalesce(s.invoice_id, v_invoice),
      subscription_id = coalesce(s.subscription_id, v_subscription),
      subscription_sequence = case when coalesce(s.subscription_id, v_subscription) is null then null
        else coalesce(s.subscription_sequence, 1) end,
      customer_id = coalesce(s.customer_id, v_customer),
      billing_reason = coalesce(s.billing_reason, v_reason),
      tax_minor = coalesce(v_tax, s.tax_minor),
      fee_minor = coalesce(v_fee, s.fee_minor),
      fee_currency = case when v_fee is null then s.fee_currency else v_fee_currency end,
      refunded_minor = coalesce(v_refunded, s.refunded_minor),
      promotion_code_id = coalesce(s.promotion_code_id, v_promo),
      offer_key = coalesce(s.offer_key, v_offer),
      product_refs = kma_internal.program_sale_refs(to_jsonb(coalesce(s.product_refs, '{}') || coalesce(v_refs, '{}'))),
      verified_at = clock_timestamp()
    where s.id = v_sale.id
    returning * into v_sale;

  -- Matching, in order: the creator's promo code the buyer paid with, the creator tag, the
  -- first sale of the subscription, the buyer's identified profile. A renewal is never
  -- matched by email: its buyer subscribed before.
  v_email_allowed := v_sale.billing_reason is null or v_sale.billing_reason in ('subscription_create', 'manual');
  if v_sale.match_source = 'email' and not v_email_allowed then
    update public.program_sales s
      set click_id = null, click_record_id = null, affiliate_id = null, match_source = 'none'
      where s.id = v_sale.id returning * into v_sale;
  end if;
  -- A code counts when it is one of this program's creator codes and was live when the buyer
  -- paid: active now, or retired after the payment. The sale is tied to a click on that
  -- creator's main link, made for it (kma_internal.program_promo_code_click).
  if v_sale.promotion_code_id is not null then
    select c.* into v_code from public.program_promo_codes c
      where c.account_id = v_sale.account_id and c.stripe_promotion_code_id = v_sale.promotion_code_id
        and c.program_id = v_program.id
        and (c.status = 'active' or (c.status = 'retired' and c.retired_at > v_sale.paid_at));
    if v_code.id is not null then
      select * into v_use from kma_internal.program_promo_code_click(v_code, v_sale);
      if v_use.click_record_id is not null
        and (v_sale.match_source <> 'promotion_code' or v_sale.click_record_id is distinct from v_use.click_record_id) then
        update public.program_sales s
          set click_id = v_use.click_id, click_record_id = v_use.click_record_id,
            affiliate_id = (select k.affiliate_id from public.clicks k where k.id = v_use.click_record_id),
            match_source = 'promotion_code'
          where s.id = v_sale.id returning * into v_sale;
      end if;
    end if;
  end if;
  if v_tag is not null and v_sale.match_source <> 'promotion_code'
    and not (v_sale.match_source in ('metadata', 'client_reference_id') and v_sale.click_record_id is not null) then
    select * into v_click from kma_internal.program_sale_click(v_program.product_id, v_tag);
    -- The window counts back from the payment. A click stamped after the payment (the two
    -- clocks differ) is inside it.
    v_outside := v_click.click_record_id is not null and (select c.occurred_at from public.clicks c
      where c.id = v_click.click_record_id) < v_sale.paid_at - make_interval(days => v_window);
    if v_click.click_record_id is not null and not v_outside then
      update public.program_sales s
        set click_id = v_tag, click_record_id = v_click.click_record_id, affiliate_id = v_click.affiliate_id,
          match_source = v_tag_source
        where s.id = v_sale.id returning * into v_sale;
    elsif v_outside and v_sale.click_record_id is null then
      -- A click older than the window is kept for reporting and credited to nobody, with the
      -- reason. A sale already matched another way (email, the first sale of its
      -- subscription) keeps that match.
      update public.program_sales s
        set click_id = v_tag, match_source = v_tag_source, unmatched_reason = 'click_outside_window'
        where s.id = v_sale.id returning * into v_sale;
    elsif v_sale.match_source = 'none' then
      -- A tag that names no click of this product is kept, unmatched, so it can be explained.
      update public.program_sales s set click_id = v_tag, match_source = v_tag_source
        where s.id = v_sale.id returning * into v_sale;
    end if;
  end if;
  if v_sale.subscription_id is not null then
    perform kma_internal.program_sale_resequence(v_sale.account_id, v_sale.subscription_id);
    select * into v_sale from public.program_sales s where s.id = v_sale.id;
  end if;
  if v_sale.click_record_id is null and v_email is not null and v_email_allowed
    and coalesce(v_sale.subscription_sequence, 1) = 1 then
    select * into v_click from kma_internal.program_sale_email_click(
      v_program.workspace_id, v_program.product_id, v_email, v_sale.paid_at, v_window);
    if v_click.click_record_id is not null then
      update public.program_sales s
        set click_id = v_click.click_id, click_record_id = v_click.click_record_id,
          affiliate_id = v_click.affiliate_id, match_source = 'email'
        where s.id = v_sale.id returning * into v_sale;
      if v_sale.subscription_id is not null then
        perform kma_internal.program_sale_resequence(v_sale.account_id, v_sale.subscription_id);
      end if;
    end if;
  end if;

  return jsonb_build_object('recorded', true, 'created', v_created, 'sale_id', v_sale.id,
    'status', kma_internal.program_sale_refresh_status(v_sale.id),
    'match_source', v_sale.match_source, 'matched', v_sale.click_record_id is not null,
    'fee_known', v_sale.fee_minor is not null)
    -- Only when there is one, so the answer of every other sale is what it was.
    || case when v_sale.unmatched_reason is not null
      then jsonb_build_object('unmatched_reason', v_sale.unmatched_reason) else '{}'::jsonb end;
end $$;

-- The definition from 20261204110000_program_owed_commissions.sql, with rates per product.
create or replace function kma_internal.program_commission_decide(p_sale public.program_sales, p_refunded_minor bigint)
returns public.program_commissions language plpgsql volatile set search_path = '' as $$
declare
  c public.program_commissions;
  v_member public.affiliate_program_members;
  v_terms jsonb;
  v_first_paid_at timestamptz;
  v_account public.program_balance_accounts;
  v_status text;
  v_product jsonb;
begin
  c.sale_id := p_sale.id;
  c.program_id := p_sale.program_id;
  c.affiliate_id := p_sale.affiliate_id;
  c.currency := p_sale.currency;
  c.status := 'not_earned';
  c.earned_minor := 0;
  c.amount_minor := 0;
  c.fee_earned_minor := 0;
  c.fee_minor := 0;

  if p_refunded_minor >= p_sale.amount_minor then
    c.reason := 'refunded';
    return c;
  end if;
  if p_sale.affiliate_id is null then
    c.reason := 'no_creator';
    return c;
  end if;

  -- The creator was an active member of the program when the buyer paid.
  select m.* into v_member from public.affiliate_program_members m
  where m.program_id = p_sale.program_id and m.affiliate_id = p_sale.affiliate_id
    and m.activated_at <= p_sale.paid_at
    and ((m.ended_at is null and m.status = 'active') or m.ended_at > p_sale.paid_at);
  if v_member.id is null then
    c.reason := 'not_a_member';
    return c;
  end if;
  c.member_id := v_member.id;

  -- The terms they had accepted by then; before any acceptance, the first they accepted.
  c.terms_version := coalesce(
    (select a.terms_version from public.affiliate_program_acceptances a
      where a.member_id = v_member.id and a.accepted_at <= p_sale.paid_at
      order by a.accepted_at desc, a.terms_version desc limit 1),
    (select a.terms_version from public.affiliate_program_acceptances a
      where a.member_id = v_member.id
      order by a.accepted_at, a.terms_version limit 1),
    v_member.terms_version);
  select t.terms into v_terms from public.affiliate_program_terms t
  where t.program_id = p_sale.program_id and t.version = c.terms_version;
  if v_terms is null then
    raise exception 'Terms version % of program % not found', c.terms_version, p_sale.program_id using errcode = 'P0002';
  end if;
  -- Those terms pay for events only: a sale earns nothing.
  if kma_internal.program_terms_earn_from(v_terms) = 'events' then
    c.reason := 'sales_not_rewarded';
    return c;
  end if;
  -- Terms with a product list pay each product at its own rate, and nothing for anything else.
  if jsonb_array_length(kma_internal.program_terms_products(v_terms)) > 0 then
    v_product := kma_internal.program_sale_product(p_sale, v_terms);
    if v_product is null then
      c.reason := 'product_not_in_program';
      return c;
    end if;
    c.product_name := v_product->>'name';
    v_terms := v_terms || jsonb_build_object(
      'commission_type', v_product->'commission_type',
      'commission_rate_bps', v_product->'commission_rate_bps',
      'commission_fixed_minor', v_product->'commission_fixed_minor',
      'commission_duration', v_product->'commission_duration',
      'commission_months', v_product->'commission_months');
  end if;

  case v_terms->>'commission_duration'
    when 'first_payment' then
      if coalesce(p_sale.subscription_sequence, 1) <> 1 then
        c.reason := 'outside_duration';
      end if;
    when 'months' then
      -- Counted from the first sale of the subscription. A sale outside a subscription, and
      -- the first sale itself, always earn. A store renewal whose first payment is no sale
      -- of the program cannot be counted, and earns nothing.
      if p_sale.first_sale_id is not null then
        select f.paid_at into v_first_paid_at from public.program_sales f where f.id = p_sale.first_sale_id;
        if p_sale.paid_at >= v_first_paid_at + make_interval(months => (v_terms->>'commission_months')::integer) then
          c.reason := 'outside_duration';
        end if;
      elsif coalesce(p_sale.subscription_sequence, 1) > 1 then
        c.reason := 'outside_duration';
      end if;
    when 'lifetime' then
      null;
    else
      raise exception 'Unknown commission duration in terms version %', c.terms_version using errcode = 'P0001';
  end case;
  if c.reason is not null then
    return c;
  end if;

  if p_sale.currency is distinct from v_terms->>'currency' then
    c.reason := 'currency_mismatch';
    return c;
  end if;
  select a.* into v_account from public.program_balance_accounts a where a.program_id = p_sale.program_id;
  -- A program without a balance account yet still owes what its sales earn
  -- (kma_internal.program_commission_evaluate), in the currency its balance will be opened in.
  if coalesce(v_account.currency, (select p.currency from public.affiliate_programs p where p.id = p_sale.program_id))
      <> p_sale.currency then
    c.reason := 'currency_mismatch';
    return c;
  end if;

  select p.status into v_status from public.affiliate_programs p where p.id = p_sale.program_id;
  if v_status is distinct from 'live' then
    c.reason := 'program_paused';
    return c;
  end if;

  -- The payment without tax (and the store's cut); the commission on it; what is left of
  -- both after any refund.
  c.basis_minor := kma_internal.program_sale_basis(p_sale);
  c.commission_type := v_terms->>'commission_type';
  c.commission_rate_bps := (v_terms->>'commission_rate_bps')::integer;
  c.commission_fixed_minor := (v_terms->>'commission_fixed_minor')::bigint;
  c.earned_minor := kma_internal.program_commission_of(
    c.commission_type, c.commission_rate_bps, c.commission_fixed_minor, c.basis_minor);
  if c.earned_minor is null then
    raise exception 'Unknown commission in terms version %', c.terms_version using errcode = 'P0001';
  end if;
  c.amount_minor := kma_internal.program_commission_part(c.earned_minor, p_sale.amount_minor, p_refunded_minor);
  if c.amount_minor <= 0 then
    c.reason := 'zero_amount';
    c.basis_minor := null;
    c.commission_type := null;
    c.commission_rate_bps := null;
    c.commission_fixed_minor := null;
    c.earned_minor := 0;
    c.amount_minor := 0;
    return c;
  end if;
  select s.program_fee_bps into c.fee_bps from public.platform_settings s where s.singleton;
  c.fee_earned_minor := div(c.earned_minor::numeric * c.fee_bps, 10000)::bigint;
  c.fee_minor := kma_internal.program_commission_part(c.fee_earned_minor, p_sale.amount_minor, p_refunded_minor);
  c.hold_until := p_sale.paid_at + make_interval(days => (v_terms->>'hold_days')::integer);
  c.status := 'held';
  return c;
end $$;

-- The definition from 20261204110000_program_owed_commissions.sql, keeping the product the sale was paid at.
create or replace function kma_internal.program_commission_evaluate(
  p_sale public.program_sales, p_refunded_minor bigint, p_existing uuid
) returns void language plpgsql volatile set search_path = '' as $$
declare
  c public.program_commissions := kma_internal.program_commission_decide(p_sale, p_refunded_minor);
  v_id uuid := p_existing;
  v_account uuid;
  v_detail text;
  v_short boolean := false;
begin
  if p_existing is null then
    insert into public.program_commissions(
      sale_id, program_id, member_id, affiliate_id, terms_version, status, reason, currency,
      basis_minor, commission_type, commission_rate_bps, commission_fixed_minor, fee_bps,
      earned_minor, amount_minor, fee_earned_minor, fee_minor, hold_until, product_name)
    values (
      c.sale_id, c.program_id, c.member_id, c.affiliate_id, c.terms_version, c.status, c.reason, c.currency,
      c.basis_minor, c.commission_type, c.commission_rate_bps, c.commission_fixed_minor, c.fee_bps,
      c.earned_minor, c.amount_minor, c.fee_earned_minor, c.fee_minor, c.hold_until, c.product_name)
    returning id into v_id;
  else
    update public.program_commissions set
      member_id = c.member_id, affiliate_id = c.affiliate_id, terms_version = c.terms_version,
      status = c.status, reason = c.reason, currency = c.currency,
      basis_minor = c.basis_minor, commission_type = c.commission_type,
      commission_rate_bps = c.commission_rate_bps, commission_fixed_minor = c.commission_fixed_minor,
      fee_bps = c.fee_bps, earned_minor = c.earned_minor, amount_minor = c.amount_minor,
      fee_earned_minor = c.fee_earned_minor, fee_minor = c.fee_minor, hold_until = c.hold_until,
      product_name = c.product_name, approved_at = null, reversed_at = null, owed_since = null, updated_at = clock_timestamp()
    where id = p_existing;
  end if;

  if c.status = 'held' then
    select a.id into v_account from public.program_balance_accounts a where a.program_id = c.program_id;
    -- Commissions waiting for funds are set aside oldest first, so a new one waits behind them.
    v_short := v_account is null or exists (select 1 from public.program_commissions x
      where x.program_id = c.program_id and x.status = 'owed' and x.currency = c.currency and x.id <> v_id);
  end if;
  if c.status = 'held' and not v_short then
    begin
      perform kma_internal.program_balance_post(v_account, 'commission_reserved', -c.amount_minor, null, v_id);
      if c.fee_minor > 0 then
        perform kma_internal.program_balance_post(v_account, 'fee_reserved', -c.fee_minor, null, v_id);
      end if;
    exception when raise_exception then
      -- Leaving this block undoes whatever of the two was set aside.
      get stacked diagnostics v_detail = pg_exception_detail;
      if v_detail is distinct from 'balance_insufficient' then
        raise;
      end if;
      v_short := true;
    end;
  end if;
  if v_short then
    -- The merchant owes it: nothing is set aside now, the program stays live, and the
    -- commission is set aside when money arrives (kma_internal.program_commission_fund), with
    -- the hold still counted from the payment.
    update public.program_commissions set status = 'owed', owed_since = clock_timestamp(), updated_at = clock_timestamp()
    where id = v_id;
  end if;
end $$;

-- The definition from 20261204110000_program_owed_commissions.sql: a sale whose product was not recognised is judged
-- again when it changes.
create or replace function kma_internal.program_commission_apply(p_sale_id uuid) returns void
language plpgsql volatile set search_path = '' as $$
declare
  v_sale public.program_sales;
  c public.program_commissions;
  v_refunded bigint;
  v_account uuid;
  v_cap bigint;
  v_amount bigint;
  v_fee bigint;
  v_owed bigint;
  v_take bigint;
  v_covered bigint;
  v_now timestamptz := clock_timestamp();
begin
  select * into v_sale from public.program_sales s where s.id = p_sale_id for no key update;
  if not found then
    return;
  end if;
  select * into c from public.program_commissions x where x.sale_id = p_sale_id for no key update;
  v_refunded := kma_internal.program_commission_refunded(v_sale);

  if c.id is null then
    -- A sale recorded before the switch was turned on is never judged.
    if v_sale.created_at < (select s.program_money_enabled_at from public.platform_settings s where s.singleton) then
      return;
    end if;
    perform kma_internal.program_commission_evaluate(v_sale, v_refunded, null);

  elsif c.status = 'not_earned' then
    -- Final, except a sale nobody was credited for that now has a creator, and a sale whose
    -- product was not recognised: Stripe can say what was bought in a later event than the
    -- payment's (a Checkout Session after its PaymentIntent).
    if (c.reason = 'no_creator' and v_sale.affiliate_id is not null) or c.reason = 'product_not_in_program' then
      perform kma_internal.program_commission_evaluate(v_sale, v_refunded, c.id);
    else
      return;
    end if;

  elsif c.status = 'owed' and v_sale.affiliate_id is distinct from c.affiliate_id then
    -- Nothing was set aside: the sale is judged again from the top.
    perform kma_internal.program_commission_evaluate(v_sale, v_refunded, c.id);

  elsif c.status = 'owed' then
    -- Nothing was set aside yet: a refund lowers what is owed, worked out the way the hold
    -- works it out, and a full refund ends it.
    v_cap := least(c.earned_minor, kma_internal.program_commission_of(c.commission_type, c.commission_rate_bps,
      c.commission_fixed_minor, kma_internal.program_sale_basis(v_sale)));
    v_amount := least(c.amount_minor, kma_internal.program_commission_part(v_cap, v_sale.amount_minor, v_refunded));
    if v_amount is null then
      raise exception 'Commission % cannot be worked out again', c.id using errcode = 'P0001';
    end if;
    v_fee := case when v_amount = 0 then 0 else least(c.fee_minor, kma_internal.program_commission_part(
      div(v_cap::numeric * c.fee_bps, 10000)::bigint, v_sale.amount_minor, v_refunded)) end;
    if v_amount = c.amount_minor and v_fee = c.fee_minor then
      return;
    end if;
    update public.program_commissions set
      amount_minor = v_amount, fee_minor = v_fee,
      status = case when v_amount = 0 then 'reversed' else 'owed' end,
      reversed_at = case when v_amount = 0 then v_now end,
      updated_at = v_now
    where id = c.id;

  elsif c.status = 'held' and v_sale.affiliate_id is distinct from c.affiliate_id then
    -- The sale moved to another creator, or to nobody: everything set aside goes back and
    -- the sale is judged again from the top.
    select a.id into v_account from public.program_balance_accounts a where a.program_id = c.program_id;
    if c.amount_minor > 0 then
      perform kma_internal.program_balance_post(v_account, 'commission_returned', c.amount_minor, null, c.id);
    end if;
    if c.fee_minor > 0 then
      perform kma_internal.program_balance_post(v_account, 'fee_returned', c.fee_minor, null, c.id);
    end if;
    perform kma_internal.program_commission_evaluate(v_sale, v_refunded, c.id);

  elsif c.status in ('held', 'approved') then
    -- What the commission may still be: never more than it is, less when part of the
    -- payment was refunded (or tax turned out higher than first known).
    v_cap := least(c.earned_minor, kma_internal.program_commission_of(c.commission_type, c.commission_rate_bps,
      c.commission_fixed_minor, kma_internal.program_sale_basis(v_sale)));
    v_amount := least(c.amount_minor, kma_internal.program_commission_part(v_cap, v_sale.amount_minor, v_refunded));
    if v_amount is null then
      raise exception 'Commission % cannot be worked out again', c.id using errcode = 'P0001';
    end if;

    if c.status = 'held' then
      v_fee := case when v_amount = 0 then 0 else least(c.fee_minor, kma_internal.program_commission_part(
        div(v_cap::numeric * c.fee_bps, 10000)::bigint, v_sale.amount_minor, v_refunded)) end;
      if v_amount = c.amount_minor and v_fee = c.fee_minor then
        return;
      end if;
      select a.id into v_account from public.program_balance_accounts a where a.program_id = c.program_id;
      if v_amount < c.amount_minor then
        perform kma_internal.program_balance_post(v_account, 'commission_returned', c.amount_minor - v_amount, null, c.id);
      end if;
      if v_fee < c.fee_minor then
        perform kma_internal.program_balance_post(v_account, 'fee_returned', c.fee_minor - v_fee, null, c.id);
      end if;
      update public.program_commissions set
        amount_minor = v_amount, fee_minor = v_fee,
        status = case when v_amount = 0 then 'reversed' else 'held' end,
        reversed_at = case when v_amount = 0 then v_now end,
        updated_at = v_now
      where id = c.id;

    else
      -- Approved: the commission is the creator's. A refund takes back the whole refunded
      -- share from what the creator has coming from this program, even when that takes their
      -- sum below zero. The merchant gets back now the part their sum covered; the rest is
      -- owed back to the merchant (recovery_due_minor) and is paid from the creator's later
      -- earnings in the program (kma_internal.program_creator_recover). The fee on the
      -- refunded share goes back now, worked out the way the hold works it out.
      v_fee := case when v_amount = 0 then 0 else least(c.fee_minor, kma_internal.program_commission_part(
        div(v_cap::numeric * c.fee_bps, 10000)::bigint, v_sale.amount_minor, v_refunded)) end;
      if v_amount = c.amount_minor and v_fee = c.fee_minor then
        return;
      end if;
      v_take := c.amount_minor - v_amount;
      perform kma_internal.program_creator_lock(c.program_id, c.affiliate_id);
      perform kma_internal.program_recovery_lock(c.program_id, c.affiliate_id, true);
      select coalesce(sum(e.amount_minor), 0) into v_owed from public.program_creator_entries e
      where e.affiliate_id = c.affiliate_id and e.program_id = c.program_id;
      v_covered := least(v_take, greatest(v_owed, 0));
      select a.id into v_account from public.program_balance_accounts a where a.program_id = c.program_id;
      if v_take > 0 then
        insert into public.program_creator_entries(affiliate_id, program_id, currency, kind, amount_minor, commission_id)
        values (c.affiliate_id, c.program_id, c.currency, 'clawback', -v_take, c.id);
      end if;
      if v_covered > 0 then
        perform kma_internal.program_balance_post(v_account, 'commission_returned', v_covered, null, c.id);
      end if;
      if v_fee < c.fee_minor then
        perform kma_internal.program_balance_post(v_account, 'fee_returned', c.fee_minor - v_fee, null, c.id);
      end if;
      update public.program_commissions set
        amount_minor = v_amount, fee_minor = v_fee, recovery_due_minor = recovery_due_minor + v_take - v_covered,
        updated_at = v_now
      where id = c.id;
    end if;

  else
    -- Reversed: nothing more can happen to it.
    return;
  end if;

  perform kma_internal.program_commission_check(p_sale_id);
  if c.status = 'approved' then
    perform kma_internal.program_creator_recovery_check(c.program_id, c.affiliate_id);
  end if;
end $$;

-- The definition from 20261116101000_program_commissions.sql, following what was bought too.
create or replace function kma_internal.program_commission_changed() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_table_name = 'program_sale_events' then
    perform kma_internal.program_commission_sync(new.sale_id);
  elsif exists (select 1 from public.program_sales s where s.id = new.id
    and (s.affiliate_id, s.refunded_minor, s.status, s.tax_minor, s.offer_key, s.product_refs)
      is not distinct from (new.affiliate_id, new.refunded_minor, new.status, new.tax_minor, new.offer_key,
        new.product_refs)) then
    perform kma_internal.program_commission_sync(new.id);
  end if;
  return null;
end $$;
drop trigger program_sales_commission_update on public.program_sales;
create constraint trigger program_sales_commission_update
  after update on public.program_sales
  deferrable initially deferred
  for each row when (
    old.affiliate_id is distinct from new.affiliate_id
    or old.refunded_minor is distinct from new.refunded_minor
    or old.status is distinct from new.status
    or old.tax_minor is distinct from new.tax_minor
    or old.offer_key is distinct from new.offer_key
    or old.product_refs is distinct from new.product_refs)
  execute function kma_internal.program_commission_changed();

-- The definition from 20261204110000_program_owed_commissions.sql, with the product of a sale paid at a product's rate.
create or replace function public.workspace_program_sales(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id);
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_limit integer := 50;
  v_before timestamptz;
  v_member uuid;
  v_affiliate uuid;
  v_cut timestamptz;
  v_more boolean := false;
  v_sales jsonb := '[]'::jsonb;
  v_since timestamptz := ((now() at time zone 'UTC')::date - 29)::timestamp at time zone 'UTC';
begin
  perform kma_internal.program_member_input(p_input, array['limit', 'before', 'member_id']);
  if jsonb_typeof(p_input->'limit') = 'number' and p_input->>'limit' ~ '^[0-9]{1,3}$' then
    v_limit := (p_input->>'limit')::integer;
  elsif jsonb_typeof(p_input->'limit') <> 'null' then
    v_limit := 0;
  end if;
  if v_limit not between 1 and 100 then
    perform kma_internal.program_fail('invalid_input', 'limit must be a whole number from 1 to 100');
  end if;
  if jsonb_typeof(p_input->'before') not in ('string', 'null') then
    perform kma_internal.program_fail('invalid_input', 'before must be a time');
  end if;
  begin
    v_before := (p_input->>'before')::timestamptz;
  exception when others then
    perform kma_internal.program_fail('invalid_input', 'before must be a time');
  end;
  if jsonb_typeof(p_input->'member_id') not in ('string', 'null')
    or (p_input->>'member_id' is not null and kma_internal.workspace_stripe_uuid(p_input->>'member_id') is null) then
    perform kma_internal.program_fail('invalid_input', 'member_id must be a UUID');
  end if;
  v_member := kma_internal.workspace_stripe_uuid(p_input->>'member_id');
  -- A member of another program matches nothing.
  select m.affiliate_id into v_affiliate from public.affiliate_program_members m
  where m.id = v_member and m.program_id = p.id;

  if p.id is not null then
    -- A page ends on a whole moment: sales paid in the same instant as its last one come with
    -- it, so the next page can start strictly before that instant and miss nothing.
    select min(q.paid_at) into v_cut from (
      select s.paid_at from public.program_sales s
      where s.program_id = p.id and s.affiliate_id is not null
        and (v_before is null or s.paid_at < v_before) and (v_member is null or s.affiliate_id = v_affiliate)
      order by s.paid_at desc, s.id desc limit v_limit) q;
    v_more := exists (select 1 from public.program_sales s
      where s.program_id = p.id and s.affiliate_id is not null and s.paid_at < v_cut
        and (v_member is null or s.affiliate_id = v_affiliate));
    select coalesce(jsonb_agg(jsonb_build_object(
        'sale_id', s.id, 'paid_at', s.paid_at, 'amount_minor', s.amount_minor, 'currency', s.currency,
        'refunded_minor', s.refunded_minor,
        'member_id', (select m.id from public.affiliate_program_members m
          where m.program_id = s.program_id and m.affiliate_id = s.affiliate_id),
        'creator_name', a.public_name, 'link_name', coalesce(b.name, 'No link'), 'match_source', s.match_source,
        'status', case x.status when 'owed' then 'funding_needed' when 'held' then 'pending' when 'approved' then 'approved'
          when 'reversed' then 'returned' when 'not_earned' then 'not_earned' else 'not_judged' end,
        'reason', x.reason, 'commission_minor', coalesce(x.amount_minor, 0), 'fee_minor', coalesce(x.fee_minor, 0),
        'hold_until', x.hold_until,
        'source', s.source, 'store', s.store,
        'promotion_code', case when s.promotion_code_id is not null then (
          select pc.code from public.program_promo_codes pc
          where pc.program_id = s.program_id and pc.account_id = s.account_id
            and pc.stripe_promotion_code_id = s.promotion_code_id
          order by pc.created_at desc limit 1) end)
        -- Only for a sale paid at a product's rate, so every other sale reads as it did.
        || case when x.product_name is not null then jsonb_build_object('product_name', x.product_name)
          else '{}'::jsonb end
      order by s.paid_at desc, s.id desc), '[]'::jsonb) into v_sales
    from public.program_sales s
    join public.affiliates a on a.id = s.affiliate_id
    left join public.program_commissions x on x.sale_id = s.id
    left join public.clicks k on k.id = s.click_record_id
    left join public.affiliate_links l on l.id = k.affiliate_link_id
    left join lateral kma_internal.program_link_label(p.funnel_id, l) b on l.id is not null
    where s.program_id = p.id and s.affiliate_id is not null and s.paid_at >= v_cut
      and (v_before is null or s.paid_at < v_before) and (v_member is null or s.affiliate_id = v_affiliate);
  end if;

  return jsonb_build_object(
    'program', case when p.id is not null then
      jsonb_build_object('id', p.id, 'slug', p.slug, 'name', p.name, 'status', p.status) end,
    'currency', case when p.id is not null then kma_internal.program_link_currency(p) end,
    'summary', (
      select jsonb_build_object('days', 30, 'sales', count(*),
        'sales_amount_minor', coalesce(sum(s.amount_minor), 0)::bigint,
        'commission_minor', coalesce(sum(x.amount_minor), 0)::bigint,
        'fee_minor', coalesce(sum(x.fee_minor), 0)::bigint)
      from public.program_sales s
      join public.program_commissions x on x.sale_id = s.id and x.status in ('owed', 'held', 'approved')
      where s.program_id = p.id and s.affiliate_id is not null and s.paid_at >= v_since),
    'sales', v_sales,
    'next_before', case when v_more then v_cut end);
end $$;

-- The definition from 20261204110000_program_owed_commissions.sql, with the product of a commission paid at a
-- product's rate.
create or replace function public.partner_program_earnings() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_affiliate uuid := public.current_partner_affiliate_id(true);
  v_platform text := kma_internal.program_payout_platform();
begin
  -- The payout account is offered to a creator who is in a program on the platform.
  if v_platform is not null and not exists (
    select 1 from public.program_balance_accounts b
    where b.platform_account_id = v_platform and (
      exists (select 1 from public.affiliate_program_members m
        where m.program_id = b.program_id and m.affiliate_id = v_affiliate)
      or exists (select 1 from public.program_creator_entries e
        where e.program_id = b.program_id and e.affiliate_id = v_affiliate))) then
    v_platform := null;
  end if;
  return jsonb_build_object(
    'programs', coalesce((
      select jsonb_agg(jsonb_build_object(
          'program_id', p.id, 'slug', p.slug, 'name', p.name,
          'currency', coalesce(
            (select a.currency from public.program_balance_accounts a where a.program_id = p.id),
            cm.currency, en.currency),
          'pending_minor', cm.pending_minor, 'approved_minor', en.approved_minor,
          'paying_minor', en.paying_minor, 'paid_minor', en.paid_minor,
          'sales', cm.sales, 'events', cm.events, 'next_release_at', cm.next_release_at)
        order by p.name, p.id)
      from (
        select x.program_id from public.program_commissions x
        where x.affiliate_id = v_affiliate and x.status in ('owed', 'held', 'approved', 'reversed')
        union
        select e.program_id from public.program_creator_entries e where e.affiliate_id = v_affiliate) k
      join public.affiliate_programs p on p.id = k.program_id
      cross join lateral (
        select coalesce(sum(x.amount_minor) filter (where x.status in ('owed', 'held')), 0)::bigint as pending_minor,
          count(*) filter (where x.status in ('owed', 'held', 'approved') and x.award_id is null) as sales,
          count(*) filter (where x.status in ('owed', 'held', 'approved') and w.status = 'earned') as events,
          min(x.hold_until) filter (where x.status = 'held') as next_release_at,
          max(x.currency) filter (where x.status <> 'not_earned') as currency
        from public.program_commissions x
        left join public.program_reward_awards w on w.id = x.award_id
        where x.program_id = p.id and x.affiliate_id = v_affiliate) cm
      cross join lateral (
        select greatest(coalesce(sum(e.amount_minor), 0), 0)::bigint as approved_minor,
          coalesce(-sum(e.amount_minor) filter (where e.kind = 'payout' and o.status in ('approved', 'processing')), 0)::bigint
            as paying_minor,
          coalesce(-sum(e.amount_minor) filter (where e.kind = 'payout' and o.status = 'paid'), 0)::bigint as paid_minor,
          max(e.currency) as currency
        from public.program_creator_entries e
        left join public.program_payouts o on o.id = e.payout_id
        where e.program_id = p.id and e.affiliate_id = v_affiliate) en), '[]'::jsonb),
    'recent', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', q.id, 'program_id', q.program_id, 'program_name', q.program_name, 'status', q.status,
          'amount_minor', q.amount_minor, 'earned_minor', q.earned_minor, 'currency', q.currency,
          'sale_amount_minor', q.sale_amount_minor, 'paid_at', q.paid_at,
          'hold_until', q.hold_until, 'approved_at', q.approved_at,
          'kind', q.kind, 'reward_label', q.reward_label)
          || case when q.product_name is not null then jsonb_build_object('product_name', q.product_name)
            else '{}'::jsonb end
        order by q.place)
      from (
        -- A reward has no payment: it is placed by when its event happened. A commission the
        -- brand owes keeps its status, so the creator sees it is waiting for the brand's funds.
        select x.id, x.program_id, p.name as program_name, x.status, x.amount_minor, x.earned_minor, x.currency,
          s.amount_minor as sale_amount_minor, coalesce(s.paid_at, w.occurred_at) as paid_at, x.hold_until, x.approved_at,
          case when x.award_id is null then 'sale' else 'reward' end as kind, w.reward_label, x.product_name,
          row_number() over (order by coalesce(s.paid_at, w.occurred_at) desc, x.created_at desc, x.id) as place
        from public.program_commissions x
        left join public.program_sales s on s.id = x.sale_id
        left join public.program_reward_awards w on w.id = x.award_id
        join public.affiliate_programs p on p.id = x.program_id
        where x.affiliate_id = v_affiliate and x.status in ('owed', 'held', 'approved', 'reversed')
        order by place limit 50) q), '[]'::jsonb),
    'payouts', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', q.id, 'amount_minor', q.amount_minor, 'currency', q.currency, 'status', q.status,
          'created_at', q.created_at, 'paid_at', q.paid_at)
        order by q.created_at desc, q.id)
      from (
        select o.id, o.amount_minor, o.currency, o.status, o.created_at, o.paid_at
        from public.program_payouts o where o.affiliate_id = v_affiliate
        order by o.created_at desc, o.id limit 20) q), '[]'::jsonb),
    'payout', jsonb_build_object(
      'enabled', kma_internal.program_payouts_enabled(),
      'min_payout_minor', coalesce((select s.program_min_payout_minor from public.platform_settings s where s.singleton), 2500),
      'platform_account_id', v_platform,
      'payable', coalesce((
        select jsonb_agg(jsonb_build_object('currency', x.currency, 'amount_minor', x.total) order by x.currency)
        from (select s.currency, sum(s.amount_minor)::bigint as total
          from kma_internal.program_payout_sums(v_platform, v_affiliate) s group by s.currency) x), '[]'::jsonb)));
end $$;


-- Creator links and performance ---------------------------------------------------------------
-- Links and Performance name each product's rate, as the program's live terms have them and
-- without the codes. Said only for a program that pays per product.
create function kma_internal.program_link_products(p public.affiliate_programs) returns jsonb
language sql stable set search_path = '' as $$
  select coalesce((
    select case when jsonb_array_length(kma_internal.program_terms_products(t.terms)) > 0 then jsonb_build_object(
      'products', (select jsonb_agg(x.product - 'codes' order by x.place)
        from jsonb_array_elements(kma_internal.program_terms_products(t.terms)) with ordinality x(product, place)))
    end
    from public.affiliate_program_terms t
    where t.program_id = p.id and t.version = p.live_terms_version), '{}'::jsonb)
$$;

create or replace function kma_internal.program_link_brief(p public.affiliate_programs) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('program_id', p.id, 'slug', p.slug, 'name', p.name,
    'currency', kma_internal.program_link_currency(p), 'earn_from', kma_internal.program_link_earn_from(p))
    || kma_internal.program_link_products(p)
$$;

create or replace function public.partner_program_links() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_affiliate uuid := kma_internal.program_creator(false);
begin
  return jsonb_build_object(
    'stats_days', 30,
    'max_custom_links', 20,
    'channels', (select jsonb_agg(jsonb_build_object('key', c.key, 'name', c.name) order by c.place)
      from kma_internal.program_link_channels() c),
    'programs', coalesce((
      select jsonb_agg(kma_internal.program_links_json(p, v_affiliate) || kma_internal.program_link_products(p)
          order by p.name, p.id)
      from public.affiliate_program_members m
      join public.affiliate_programs p on p.id = m.program_id
      where m.affiliate_id = v_affiliate and m.status = 'active'), '[]'::jsonb));
end $$;

commit;
