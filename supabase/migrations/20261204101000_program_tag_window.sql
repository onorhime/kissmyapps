-- The attribution window on every tagged sale.
-- Until now a Stripe payment tagged with kma_click was credited to that click whatever its age;
-- the window was applied only to email matches (and to store purchases). The program agreement
-- says a sale is credited when the customer pays within the window of the click, so the tag
-- path now checks it too. A payment tagged with a click older than the window of the published
-- terms is still recorded, with the click kept for reporting (click_id), credited to nobody
-- (no click_record_id or affiliate_id), and the reason click_outside_window. The buyer's
-- identified profile can still match it by email to a click inside the window, and a renewal
-- still follows the first sale of its subscription: the renewal's own tag (Stripe copies the
-- subscription's metadata onto every invoice) is usually older than the window by then.
-- Creator promo codes are not affected. Only sales recorded from now on are checked: a sale
-- already matched to its tag keeps its match when it is recorded again.
begin;

alter table public.program_sales
  add column unmatched_reason text check (unmatched_reason in ('click_outside_window')),
  add constraint program_sale_unmatched_reason_shape
    check (unmatched_reason is null or (click_id is not null and click_record_id is null));
create index program_sales_unmatched_reason on public.program_sales(program_id, created_at)
  where unmatched_reason is not null;

-- The reason explains why a sale is unmatched, so it goes as soon as the sale is matched another
-- way (email, the first sale of its subscription) or loses its click id.
create function kma_internal.program_sale_clear_unmatched_reason() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.click_record_id is not null or new.click_id is null then
    new.unmatched_reason := null;
  end if;
  return new;
end $$;
revoke all on function kma_internal.program_sale_clear_unmatched_reason() from public, anon, authenticated, service_role;
-- Runs after preserve_approved_creator (triggers fire in name order), so it sees the final match.
create trigger program_sale_unmatched_reason before update on public.program_sales
  for each row when (new.unmatched_reason is not null)
  execute function kma_internal.program_sale_clear_unmatched_reason();

-- The definition from 20261121101000_program_checkout_promo.sql, with the window on the tag and
-- the reason in the answer.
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

-- The definition from 20261122105000_merchant_creator_reconciliation.sql, with tagged sales whose
-- click was older than the window listed under exceptions, so the merchant can see why a creator
-- was not credited.
create or replace function public.program_reconciliation_page(p_workspace uuid,p_kind text,p_search text,p_before_at timestamptz,p_before_id uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if p_workspace is null then perform public.assert_admin_password(array['owner','operations']::text[],'review affiliate programs');
 else perform kma_internal.analytics_require_workspace(p_workspace,'admin'); end if;
 if p_kind not in ('exceptions','history') or length(coalesce(p_search,''))>200 or (p_kind='history' and p_workspace is not null) then raise exception 'Invalid review filter' using errcode='22023';end if;
 return (with entries as (
  select e.id,e.received_at created_at,coalesce(p.name,c.provider) program,c.provider||' · '||replace(e.outcome,'_',' ') label,
    coalesce(e.transaction_id,e.event_id) reference
  from public.program_store_events e join public.program_store_connections c on c.id=e.connection_id left join public.affiliate_programs p on p.workspace_id=c.workspace_id
  where p_kind='exceptions' and (p_workspace is null or c.workspace_id=p_workspace) and (e.outcome in ('unmatched_person','unmatched_program','unmatched_creator') or e.outcome='ignored_no_sale' and e.type='refund')
  union all
  select s.id,r.received_at,p.name,'Approved commission held with original creator',coalesce(s.store_transaction_id,s.payment_intent_id,s.id::text)
  from kma_internal.program_attribution_reviews r join public.program_sales s on s.id=r.sale_id join public.affiliate_programs p on p.id=s.program_id
  where p_kind='exceptions' and (p_workspace is null or p.workspace_id=p_workspace)
  union all
  select e.id,e.created_at,p.name,case e.action when 'affiliate_program_approved' then 'Approved' else 'Changes requested' end,p.slug
  from public.audit_logs e join public.affiliate_programs p on p.id=e.target_id
  where p_kind='history' and e.target_table='affiliate_programs' and e.action in ('affiliate_program_approved','affiliate_program_changes_requested')
  union all
  select c.id,c.created_at,p.name,'Unfunded commission · '||replace(c.reason,'_',' '),coalesce(s.store_transaction_id,s.payment_intent_id,s.id::text,c.id::text)
  from public.program_commissions c join public.affiliate_programs p on p.id=c.program_id left join public.program_sales s on s.id=c.sale_id
  where p_kind='exceptions' and (p_workspace is null or p.workspace_id=p_workspace) and c.status='not_earned' and c.reason in ('balance_empty','program_paused')
  union all
  select s.id,s.created_at,p.name,'Creator click older than the attribution window · not credited',s.payment_intent_id
  from public.program_sales s join public.affiliate_programs p on p.id=s.program_id
  where p_kind='exceptions' and (p_workspace is null or p.workspace_id=p_workspace) and s.unmatched_reason='click_outside_window'
 ), page as materialized(select * from entries e where (p_before_at is null or (e.created_at,e.id)<(p_before_at,p_before_id))
   and (coalesce(trim(p_search),'')='' or position(lower(trim(p_search)) in lower(concat_ws(' ',e.program,e.label,e.reference)))>0)
   order by e.created_at desc,e.id desc limit 51), visible as(select * from page order by created_at desc,id desc limit 50)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v) order by v.created_at desc,v.id desc) from visible v),'[]'::jsonb),'more',(select count(*)>50 from page)));
end $$;

commit;
