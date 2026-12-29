-- Manual creator payouts: the functions. The tables and the rules they serve are described at the
-- top of 20261229100000_program_direct_base.sql.
--
-- In short, for a program whose payout_method is merchant_direct:
--   * The form allows events (app installs included), never sales, and no deposit is asked for. Merchants
--     can choose it while platform_settings.program_direct_enabled is on (and program money is).
--     The choice is made before the program is first published and is then fixed.
--   * A reward is judged as before (the monthly budget is the merchant's spending cap). When it
--     earns, nothing is set aside: its commission is held with settlement 'direct' and its fee is
--     worked out with program_direct_fee_bps. The merchant can reject it during the hold. After the
--     hold it is approved and owed by the merchant: it never reaches program_creator_entries, so
--     KissMyApps never pays it out.
--   * The merchant records payments it made (workspace_program_direct_pay); the creator confirms
--     one or reports that it did not arrive (partner_program_direct_respond); KissMyApps keeps or
--     voids a reported payment (review_admin_program_direct_payment).
--   * Rewards approved before a month began are due by the 15th of that month (the deadline is the
--     16th, 00:00 UTC). While a creator is still in the program, an amount owed that is under the
--     program's minimum payout is carried over to a later month. A program with an overdue amount
--     pauses (payment_overdue) and goes live again by itself once it is paid.
--   * On the 1st of each month the rewards tick writes a fee statement for the fees of the rewards
--     approved before then that no statement has charged yet (once they reach 0.50). The balance
--     worker charges it to the saved card as a top-up of kind 'fee'. A failed charge is tried again
--     after 1, 3 and 7 days, and after a new card is saved. A statement still due 7 days after it
--     was written pauses the program (fee_unpaid) until it is paid.
--   * Every reader that pays creators or shows KissMyApps money leaves direct commissions out:
--     the payout sums only read program_creator_entries, partner_program_earnings counts commissions
--     with settlement 'balance' only, and the payout account is offered for programs on a balance.
--     Creators read what brands owe them with partner_program_direct.
--
-- Callers tell failures apart by the DETAIL of the error, one short code, as elsewhere in the
-- program functions.
begin;

-- Helpers -------------------------------------------------------------------------------------

-- What a way of paying creators allows. Each rule that depends on who pays creators reads it here,
-- so another way can be added with one more branch.
--   paid_by: who sends creators their money. needs_balance: a deposit is a condition of
--   publishing. earn_from: what the program may pay for. installs: whether app installs can be
--   rewarded. fee: how the KissMyApps fee is collected (reserved from the balance, or monthly).
create function kma_internal.program_method_rules(p_method text) returns jsonb
language sql immutable set search_path = '' as $$
  select case p_method
    when 'merchant_direct' then jsonb_build_object('paid_by', 'merchant', 'needs_balance', false,
      'earn_from', jsonb_build_array('events'), 'installs', true, 'fee', 'monthly')
    else jsonb_build_object('paid_by', 'kma', 'needs_balance', true,
      'earn_from', jsonb_build_array('sales', 'events', 'both'), 'installs', true, 'fee', 'reserved')
  end
$$;

-- Whether merchants may choose to pay creators directly: the switch, and program money.
create function kma_internal.program_direct_enabled() returns boolean
language sql stable set search_path = '' as $$
  select coalesce((select s.program_money_enabled and s.program_direct_enabled from public.platform_settings s
    where s.singleton), false)
$$;

-- The KissMyApps fee on a reward paid directly (1000 = 10%).
create function kma_internal.program_direct_fee_bps() returns integer
language sql stable set search_path = '' as $$
  select coalesce((select s.program_direct_fee_bps from public.platform_settings s where s.singleton), 1000)
$$;

-- When payments are due -----------------------------------------------------------------------
-- Rewards approved before a month began (its cutoff) are due by the 15th of that month: the
-- deadline is the 16th, 00:00 UTC.
create function kma_internal.program_direct_deadline(p_cutoff timestamptz) returns timestamptz
language sql immutable set search_path = '' as $$
  select p_cutoff + interval '15 days'
$$;

-- The cutoff of the latest deadline that has passed at p_now.
create function kma_internal.program_direct_last_cutoff(p_now timestamptz) returns timestamptz
language sql stable set search_path = '' as $$
  select case when p_now >= m + interval '15 days' then m else m - interval '1 month' end
  from (select date_trunc('month', p_now at time zone 'UTC') at time zone 'UTC' as m) x
$$;

-- The cutoff of the next deadline after p_now.
create function kma_internal.program_direct_next_cutoff(p_now timestamptz) returns timestamptz
language sql stable set search_path = '' as $$
  select case when p_now >= m + interval '15 days' then m + interval '1 month' else m end
  from (select date_trunc('month', p_now at time zone 'UTC') at time zone 'UTC' as m) x
$$;

-- The minimum payout of a program paid directly: the one in its published terms.
create function kma_internal.program_direct_minimum(p_program uuid) returns bigint
language sql stable set search_path = '' as $$
  select coalesce((select case when (t.terms->>'minimum_payout_minor') ~ '^[0-9]{1,12}$'
      then (t.terms->>'minimum_payout_minor')::bigint end
    from public.affiliate_programs p
    join public.affiliate_program_terms t on t.program_id = p.id and t.version = p.live_terms_version
    where p.id = p_program), kma_internal.program_platform_minimum())
$$;

-- What a program paid directly owes one creator at p_now.
--   approved_minor: every reward past its hold. pending_minor: rewards still in their hold.
--   paid_minor: what the merchant recorded as paid (sent, confirmed or reported).
--   owed_minor: approved and not paid.
--   due_minor, due_by: what must be paid by the next deadline, and that deadline.
--   overdue_minor, overdue_since: what a deadline that has passed left unpaid, and the first
--   deadline it missed.
-- Under the minimum payout, while the creator is still an active member of a program that is
-- live or paused, nothing is due: it carries over.
create function kma_internal.program_direct_dues(p_program uuid, p_affiliate uuid, p_now timestamptz,
  out approved_minor bigint, out pending_minor bigint, out paid_minor bigint, out owed_minor bigint,
  out due_minor bigint, out due_by timestamptz, out overdue_minor bigint, out overdue_since timestamptz)
language plpgsql stable set search_path = '' as $$
declare
  v_last timestamptz := kma_internal.program_direct_last_cutoff(p_now);
  v_next timestamptz := kma_internal.program_direct_next_cutoff(p_now);
  v_before_last bigint;
  v_before_next bigint;
  v_first timestamptz;
begin
  select coalesce(sum(x.amount_minor) filter (where x.status = 'approved'), 0)::bigint,
    coalesce(sum(x.amount_minor) filter (where x.status = 'held'), 0)::bigint,
    coalesce(sum(x.amount_minor) filter (where x.status = 'approved' and x.approved_at < v_last), 0)::bigint,
    coalesce(sum(x.amount_minor) filter (where x.status = 'approved' and x.approved_at < v_next), 0)::bigint
  into approved_minor, pending_minor, v_before_last, v_before_next
  from public.program_commissions x
  where x.program_id = p_program and x.affiliate_id = p_affiliate and x.settlement = 'direct';
  select coalesce(sum(d.amount_minor), 0)::bigint into paid_minor from public.program_direct_payments d
  where d.program_id = p_program and d.affiliate_id = p_affiliate and d.status in ('sent', 'confirmed', 'reported');
  owed_minor := greatest(approved_minor - paid_minor, 0);
  due_minor := greatest(v_before_next - paid_minor, 0);
  overdue_minor := greatest(v_before_last - paid_minor, 0);
  if owed_minor < kma_internal.program_direct_minimum(p_program) and exists (
      select 1 from public.affiliate_program_members m join public.affiliate_programs p on p.id = m.program_id
      where m.program_id = p_program and m.affiliate_id = p_affiliate and m.status = 'active'
        and p.status in ('live', 'paused')) then
    due_minor := 0;
    overdue_minor := 0;
  end if;
  if due_minor > 0 then
    due_by := kma_internal.program_direct_deadline(case when overdue_minor > 0 then v_last else v_next end);
  end if;
  if overdue_minor > 0 then
    -- The first approval that what was paid does not cover: its month's deadline was the first missed.
    select r.approved_at into v_first from (
      select x.approved_at, sum(x.amount_minor) over (order by x.approved_at, x.id) as running
      from public.program_commissions x
      where x.program_id = p_program and x.affiliate_id = p_affiliate and x.settlement = 'direct' and x.status = 'approved') r
    where r.running > paid_minor order by r.approved_at limit 1;
    overdue_since := kma_internal.program_direct_deadline(
      date_trunc('month', v_first at time zone 'UTC') at time zone 'UTC' + interval '1 month');
  end if;
end $$;

-- The creators a program paid directly has ever owed or paid.
create function kma_internal.program_direct_creators(p_program uuid) returns setof uuid
language sql stable set search_path = '' as $$
  select x.affiliate_id from public.program_commissions x
  where x.program_id = p_program and x.settlement = 'direct' and x.status in ('held', 'approved')
  union
  select d.affiliate_id from public.program_direct_payments d where d.program_id = p_program
$$;

-- Why a program paid directly must pause now, or null: a fee statement still due 7 days after it
-- was written comes first, then a payment to a creator that is overdue.
create function kma_internal.program_direct_problem(p_program uuid, p_now timestamptz) returns text
language sql stable set search_path = '' as $$
  select case
    when exists (select 1 from public.program_fee_statements f
      where f.program_id = p_program and f.status = 'due' and f.created_at <= p_now - interval '7 days') then 'fee_unpaid'
    when exists (select 1 from kma_internal.program_direct_creators(p_program) c(affiliate_id)
      cross join lateral kma_internal.program_direct_dues(p_program, c.affiliate_id, p_now) d
      where d.overdue_minor > 0) then 'payment_overdue'
  end
$$;

-- Pauses a live program paid directly that has a problem, and puts one that paused for a problem
-- that is gone back live (or under the problem it has now). A pause by the merchant or by
-- KissMyApps is left alone. Returns paused, resumed, changed or none. Locks: the program.
create function kma_internal.program_direct_enforce(p_program uuid) returns text
language plpgsql volatile set search_path = '' as $$
declare
  v_before public.affiliate_programs;
  v_saved public.affiliate_programs;
  v_problem text;
  v_now timestamptz := clock_timestamp();
begin
  select * into v_before from public.affiliate_programs p where p.id = p_program;
  if v_before.id is null or v_before.payout_method <> 'merchant_direct'
    or not (v_before.status = 'live' or (v_before.status = 'paused' and v_before.pause_reason in ('payment_overdue', 'fee_unpaid'))) then
    return 'none';
  end if;
  perform kma_internal.program_lock(v_before.workspace_id);
  select * into v_before from public.affiliate_programs p where p.id = p_program for no key update;
  v_problem := kma_internal.program_direct_problem(p_program, v_now);
  if v_before.status = 'live' and v_problem is not null then
    update public.affiliate_programs set status = 'paused', pause_reason = v_problem,
      revision = revision + 1, updated_at = v_now
    where id = v_before.id returning * into v_saved;
    perform kma_internal.program_audit('affiliate_program_direct_paused', 'system', v_before, v_saved);
    return 'paused';
  elsif v_before.status = 'paused' and v_before.pause_reason in ('payment_overdue', 'fee_unpaid') then
    if v_problem is null then
      update public.affiliate_programs set status = 'live', pause_reason = null,
        revision = revision + 1, updated_at = v_now
      where id = v_before.id returning * into v_saved;
      perform kma_internal.program_audit('affiliate_program_direct_resumed', 'system', v_before, v_saved);
      return 'resumed';
    elsif v_problem <> v_before.pause_reason then
      update public.affiliate_programs set pause_reason = v_problem, revision = revision + 1, updated_at = v_now
      where id = v_before.id returning * into v_saved;
      perform kma_internal.program_audit('affiliate_program_direct_paused', 'system', v_before, v_saved);
      return 'changed';
    end if;
  end if;
  return 'none';
end $$;

-- Monthly fee statements ------------------------------------------------------------------------
-- Stripe charges no less than this in US dollars; smaller fees wait for a later month.
create function kma_internal.program_fee_statement_minimum() returns bigint
language sql immutable set search_path = '' as $$ select 50::bigint $$;

-- Writes the fee statement of a program paid directly for the month before p_cutoff: the fees of
-- every approved reward before the cutoff that no statement has charged yet, once they add up to
-- the minimum. Returns the statement, or null. Locks: the program's unbilled commissions.
create function kma_internal.program_fee_statement_write(p_program uuid, p_cutoff timestamptz) returns uuid
language plpgsql volatile set search_path = '' as $$
declare
  v_id uuid := gen_random_uuid();
  v_total bigint;
  v_rewards bigint;
  v_count integer;
  v_currency text;
  v_now timestamptz := clock_timestamp();
begin
  if exists (select 1 from public.program_fee_statements f where f.program_id = p_program and f.period_end = p_cutoff) then
    return null;
  end if;
  perform 1 from public.program_commissions x
  where x.program_id = p_program and x.settlement = 'direct' and x.status = 'approved'
    and x.fee_statement_id is null and x.fee_minor > 0 and x.approved_at < p_cutoff
  for no key update;
  select coalesce(sum(x.fee_minor), 0)::bigint, coalesce(sum(x.amount_minor), 0)::bigint, count(*), max(x.currency)
  into v_total, v_rewards, v_count, v_currency
  from public.program_commissions x
  where x.program_id = p_program and x.settlement = 'direct' and x.status = 'approved'
    and x.fee_statement_id is null and x.fee_minor > 0 and x.approved_at < p_cutoff;
  if v_total < kma_internal.program_fee_statement_minimum() then
    return null;
  end if;
  insert into public.program_fee_statements(id, program_id, currency, period_end, rewards_minor, commissions,
    amount_minor, created_at, updated_at)
  values (v_id, p_program, v_currency, p_cutoff, v_rewards, v_count, v_total, v_now, v_now);
  update public.program_commissions set fee_statement_id = v_id, updated_at = v_now
  where program_id = p_program and settlement = 'direct' and status = 'approved'
    and fee_statement_id is null and fee_minor > 0 and approved_at < p_cutoff;
  insert into kma_internal.program_notices(workspace_id, reference, label, action)
  select p.workspace_id, v_id, format('KissMyApps fee for %s · %s', to_char(p_cutoff - interval '1 day', 'FMMonth YYYY'),
      kma_internal.program_money(v_total, v_currency)), 'balance'
  from public.affiliate_programs p where p.id = p_program;
  return v_id;
end $$;

-- What the program's direct work does once a minute, from the rewards tick: the month's fee
-- statements, then each program's pause or resume. Returns what it did.
create function kma_internal.program_direct_tick(p_now timestamptz) returns jsonb
language plpgsql volatile set search_path = '' as $$
declare
  v_cutoff timestamptz := date_trunc('month', p_now at time zone 'UTC') at time zone 'UTC';
  v_statements integer := 0;
  v_paused integer := 0;
  v_resumed integer := 0;
  v_outcome text;
  r record;
begin
  for r in
    select distinct x.program_id from public.program_commissions x
    where x.settlement = 'direct' and x.status = 'approved' and x.fee_statement_id is null and x.fee_minor > 0
      and x.approved_at < v_cutoff
      and not exists (select 1 from public.program_fee_statements f where f.program_id = x.program_id and f.period_end = v_cutoff)
  loop
    begin
      if kma_internal.program_fee_statement_write(r.program_id, v_cutoff) is not null then
        v_statements := v_statements + 1;
      end if;
    exception when others then
      -- Undone for this program; the next tick tries again.
      null;
    end;
  end loop;
  for r in
    select p.id from public.affiliate_programs p
    where p.payout_method = 'merchant_direct'
      and (p.status = 'live' or (p.status = 'paused' and p.pause_reason in ('payment_overdue', 'fee_unpaid')))
  loop
    begin
      v_outcome := kma_internal.program_direct_enforce(r.id);
      if v_outcome = 'paused' then
        v_paused := v_paused + 1;
      elsif v_outcome = 'resumed' then
        v_resumed := v_resumed + 1;
      end if;
    exception when others then
      null;
    end;
  end loop;
  return jsonb_build_object('statements', v_statements, 'paused', v_paused, 'resumed', v_resumed);
end $$;

-- The fee statement JSON a merchant and KissMyApps read.
create function kma_internal.program_fee_statement_json(f public.program_fee_statements) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', f.id, 'month', to_char(f.period_end - interval '1 day', 'YYYY-MM'), 'currency', f.currency,
    'rewards_minor', f.rewards_minor, 'commissions', f.commissions, 'amount_minor', f.amount_minor,
    'status', f.status, 'attempts', f.attempts, 'retry_at', f.retry_at, 'failure_code', f.failure_code,
    'created_at', f.created_at, 'paid_at', f.paid_at,
    'charging', exists (select 1 from public.program_topups t where t.fee_statement_id = f.id
      and t.status in ('pending', 'processing')))
$$;

-- Whether a program paid directly can be published: its card for the monthly fee is saved, or
-- there is no fee to charge.
create function kma_internal.program_direct_card_ready(p_program uuid) returns boolean
language sql stable set search_path = '' as $$
  select kma_internal.program_direct_fee_bps() = 0 or exists (select 1 from public.program_balance_accounts a
    where a.program_id = p_program and a.payment_method_id is not null)
$$;

-- What the merchant's program form reads about a program paid directly.
create function kma_internal.program_direct_json(p public.affiliate_programs) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'fee_bps', kma_internal.program_direct_fee_bps(),
    'card_needed', kma_internal.program_direct_fee_bps() > 0,
    'card_saved', exists (select 1 from public.program_balance_accounts a
      where a.program_id = p.id and a.payment_method_id is not null))
$$;
-- The program form ---------------------------------------------------------------------------

-- The definition from 20261204140000_program_product_rates.sql, with who pays creators
-- (payout_method): chosen before the program is first published, and holding a program paid
-- directly to what kma_internal.program_method_rules allows.
create or replace function kma_internal.program_apply_input(p public.affiliate_programs, p_input jsonb)
returns public.affiliate_programs language plpgsql stable set search_path = '' as $$
declare
  n public.affiliate_programs := p;
  v_published boolean := p.status in ('live', 'paused');
  v_checkout record;
  v_rules jsonb;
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

  -- Who pays creators: KissMyApps from the balance, or the merchant directly. Chosen before the
  -- program is first published, then fixed. Paying directly needs its switch.
  n.payout_method := kma_internal.program_input_choice(p_input, 'payout_method', p.payout_method,
    array['kma_balance', 'merchant_direct'], 'kma_balance');
  if n.payout_method is distinct from p.payout_method then
    if p.first_published_at is not null then
      perform kma_internal.program_fail('payout_method_locked',
        'Who pays creators cannot change once the program has been published');
    end if;
    if n.payout_method = 'merchant_direct' and not kma_internal.program_direct_enabled() then
      perform kma_internal.program_fail('direct_unavailable', 'Paying creators yourself is not available yet');
    end if;
  end if;
  v_rules := kma_internal.program_method_rules(n.payout_method);

  -- What creators earn from. Paying for events needs program money: choosing it is refused
  -- while that is switched off. The rewards and the budget are kept whatever earn_from is.
  n.earn_from := kma_internal.program_input_choice(p_input, 'earn_from', p.earn_from, array['sales', 'events', 'both'], 'sales');
  -- A program paid directly pays for events only; the form need not say so.
  if not p_input ? 'earn_from' and not (v_rules->'earn_from') ? n.earn_from then
    n.earn_from := v_rules->'earn_from'->>0;
  end if;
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
  -- What the way of paying creators allows.
  if not (v_rules->'earn_from') ? n.earn_from then
    perform kma_internal.program_fail('invalid_earn_from', 'A program whose creators you pay yourself pays for events only');
  end if;
  if not (v_rules->>'installs')::boolean
    and exists (select 1 from jsonb_array_elements(n.rewards) r where r->>'key' = 'app_installed') then
    perform kma_internal.program_fail('invalid_rewards', 'App installs cannot be rewarded with this way of paying creators');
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


-- The definition from 20261204140000_program_product_rates.sql, saving who pays creators
-- (payout_method).
create or replace function public.workspace_program_save(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  v_fields constant text[] := array['name', 'category', 'tagline', 'logo_path', 'landing_url', 'commission_type',
    'commission_rate_bps', 'commission_fixed_minor', 'currency', 'commission_duration', 'commission_months',
    'attribution_window_days', 'hold_days', 'minimum_payout_minor', 'approval_mode', 'marketplace_listed', 'extra_terms',
    'earn_from', 'rewards', 'reward_budget_minor', 'payment_mode', 'checkout', 'buyer_discount_bps', 'products',
    'payout_method'];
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
    buyer_discount_bps = n.buyer_discount_bps, products = n.products, payout_method = n.payout_method,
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


-- The definition from 20261204140000_program_product_rates.sql, saying payout_method when the
-- merchant pays creators directly (only then, so the terms of every other program are what they
-- were).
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
    || case when p.payout_method = 'merchant_direct' then jsonb_build_object('payout_method', 'merchant_direct')
      else '{}'::jsonb end
  from (select p.earn_from <> 'events' as sales, p.earn_from <> 'sales' as events) e
  where p.name is not null and p.landing_url is not null
    and (not e.sales or (p.commission_type is not null and p.commission_duration is not null))
    and (not e.events or (jsonb_array_length(p.rewards) > 0 and p.reward_budget_minor is not null))
    and (p.payment_mode <> 'kma_checkout'
      or (p.checkout_name is not null and p.checkout_amount_minor is not null and p.checkout_success_url is not null))
$$;


-- The definition from 20261204140000_program_product_rates.sql, where a program whose creators the
-- merchant pays directly needs no Stripe account: it pays for events, not sales.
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
  stripe_connected := p.payout_method = 'merchant_direct' or (v_connection is not null
    and (not v_kma or coalesce((v_connection->>'charges_enabled')::boolean, false)));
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


-- The definition from 20261204140000_program_product_rates.sql, with who pays creators and, for a
-- program paid directly, the fee and whether its card is saved (only then, so every other answer is
-- what it was).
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
    || case when p.payout_method = 'merchant_direct' then jsonb_build_object('payout_method', p.payout_method,
      'direct', kma_internal.program_direct_json(p)) else '{}'::jsonb end
  from kma_internal.program_check(p) c
$$;


-- The definition from 20261204140000_program_product_rates.sql, saying payout_method when the brand
-- pays creators directly (only then, so every other card is what it was).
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
    || case when t.terms->>'payout_method' = 'merchant_direct' then jsonb_build_object('payout_method', 'merchant_direct')
      else '{}'::jsonb end
  from public.affiliate_program_terms t
  where t.program_id = p.id and t.version = p.live_terms_version
$$;


-- The definition from 20261122105000_merchant_creator_reconciliation.sql, saying when merchants may
-- choose to pay creators themselves (only while they may), and needing the card for the monthly fee
-- before a program paid directly is sent.
create or replace function kma_internal.program_state(p_workspace uuid, p_role text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare
  p public.affiliate_programs := kma_internal.program_of(p_workspace);
  c record;
  v_connection jsonb := kma_internal.workspace_stripe_connection(p_workspace);
  v_checklist jsonb;
  v_app_links boolean := exists (select 1 from kma_internal.program_app_link_rows(p_workspace));
  v_charges boolean := coalesce((v_connection->>'charges_enabled')::boolean, false);
begin
  if p.id is null then
    return jsonb_build_object(
      'platform_minimum_minor', kma_internal.program_platform_minimum(),
    'can_manage', p_role in ('owner', 'admin'),
      'stripe_connected', v_connection is not null,
      'stripe_charges_enabled', v_charges,
      'brand_name', v_connection->>'business_name',
      'events_available', kma_internal.program_money_enabled(),
      'app_links_available', v_app_links,
      'program', null)
      || case when kma_internal.program_direct_enabled() then jsonb_build_object('direct_available', true,
        'direct_fee_bps', kma_internal.program_direct_fee_bps()) else '{}'::jsonb end
      || jsonb_build_object(
      'checklist', jsonb_build_object('stripe_connected', v_connection is not null, 'details', false,
        'landing_page', false, 'commission', false, 'agreement_read', false),
      'can_submit', false);
  end if;
  select * into c from kma_internal.program_check(p);
  v_checklist := jsonb_build_object('stripe_connected', c.stripe_connected, 'details', c.details,
    'landing_page', c.landing_page, 'commission', c.commission, 'agreement_read', c.agreement_read);
  return jsonb_build_object(
    'platform_minimum_minor', kma_internal.program_platform_minimum(),
    'can_manage', p_role in ('owner', 'admin'),
    'stripe_connected', c.stripe_connected,
    'stripe_charges_enabled', v_charges,
    'brand_name', v_connection->>'business_name',
    'events_available', kma_internal.program_money_enabled(),
    'app_links_available', v_app_links,
    'program', kma_internal.program_json(p),
    'checklist', v_checklist || case when p.payout_method = 'merchant_direct'
      then jsonb_build_object('card_saved', kma_internal.program_direct_card_ready(p.id)) else '{}'::jsonb end,
    -- A first listing can be sent for review; a published program only has something to
    -- publish when its terms changed. A program paid directly needs its card first.
    'can_submit', c.stripe_connected and c.complete and c.agreement_read
      and (p.payout_method <> 'merchant_direct' or kma_internal.program_direct_card_ready(p.id))
      and (p.status in ('draft', 'changes_requested') or c.has_unpublished_changes))
    || case when kma_internal.program_direct_enabled() or p.payout_method = 'merchant_direct'
      then jsonb_build_object('direct_available', kma_internal.program_direct_enabled(),
        'direct_fee_bps', kma_internal.program_direct_fee_bps()) else '{}'::jsonb end;
end $$;

-- Publishing, pausing and resuming --------------------------------------------------------------

-- The definition from 20261116101000_program_commissions.sql, where a program paid directly needs
-- no deposit: it needs the card its monthly fee is charged to, unless there is no fee.
create or replace function kma_internal.program_require_balance() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.payout_method = 'merchant_direct' then
    if kma_internal.program_money_enabled() and not kma_internal.program_direct_card_ready(new.id) then
      perform kma_internal.program_fail('card_required', 'Add a card for the monthly KissMyApps fee first');
    end if;
    return new;
  end if;
  if kma_internal.program_money_enabled() and not exists (
    select 1 from public.program_balance_accounts a where a.program_id = new.id and a.available_minor > 0) then
    perform kma_internal.program_fail('balance_required', 'Add funds to the program balance first');
  end if;
  return new;
end $$;


-- The definition from 20261114101000_affiliate_program_functions.sql, where a program paid directly
-- needs no Stripe account to go live again, and cannot go live while a payment to a creator is
-- overdue or its monthly fee is unpaid: it goes live by itself once they are paid.
create or replace function public.workspace_program_set_status(p_workspace_id uuid, p_status text, p_revision integer) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  v_before public.affiliate_programs;
  v_saved public.affiliate_programs;
  v_now timestamptz := clock_timestamp();
begin
  if p_status is null or p_status not in ('paused', 'live') then
    perform kma_internal.program_fail('invalid_status', 'A program can be paused or resumed');
  end if;
  perform kma_internal.program_lock_stripe(p_workspace_id);
  v_before := kma_internal.program_for_update(p_workspace_id);
  if v_before.id is null then
    perform kma_internal.program_fail('status_not_allowed', 'There is no program to pause or resume');
  end if;
  perform kma_internal.program_require_revision(v_before, p_revision);
  if p_status = 'paused' then
    if v_before.status <> 'live' then
      perform kma_internal.program_fail('status_not_allowed', 'Only a live program can be paused');
    end if;
  elsif v_before.status <> 'paused' then
    perform kma_internal.program_fail('status_not_allowed', 'Only a paused program can be resumed');
  elsif v_before.pause_reason = 'admin' then
    perform kma_internal.program_fail('program_paused_by_admin', 'KissMyApps paused this program');
  elsif v_before.payout_method = 'merchant_direct' then
    if kma_internal.program_direct_problem(v_before.id, v_now) = 'fee_unpaid' then
      perform kma_internal.program_fail('fee_unpaid', 'The monthly KissMyApps fee is unpaid. Update the card to pay it');
    elsif kma_internal.program_direct_problem(v_before.id, v_now) = 'payment_overdue' then
      perform kma_internal.program_fail('payment_overdue', 'Pay what is overdue to your creators first');
    end if;
  elsif kma_internal.workspace_stripe_connection(p_workspace_id) is null then
    perform kma_internal.program_fail('stripe_not_connected', 'Connect Stripe before resuming');
  end if;
  update public.affiliate_programs set
    status = p_status, pause_reason = case when p_status = 'paused' then 'merchant' end,
    revision = revision + 1, updated_by = auth.uid(), updated_at = v_now
  where id = v_before.id returning * into v_saved;
  perform kma_internal.program_audit(
    case when p_status = 'paused' then 'affiliate_program_paused' else 'affiliate_program_resumed' end, 'system', v_before, v_saved);
  return kma_internal.program_state(p_workspace_id, v_role);
end $$;


-- The definition from 20261114101000_affiliate_program_functions.sql, leaving out programs whose
-- creators the merchant pays directly: they pay for events and do not need Stripe.
create or replace function kma_internal.pause_programs_on_stripe_disconnect() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_before public.affiliate_programs;
  v_saved public.affiliate_programs;
  v_now timestamptz := clock_timestamp();
begin
  for v_before in
    select p.* from public.affiliate_programs p
    join public.merchant_businesses b on b.workspace_id = p.workspace_id
    where b.id = old.merchant_id and p.status = 'live' and p.payout_method <> 'merchant_direct'
    for update of p
  loop
    update public.affiliate_programs set
      status = 'paused', pause_reason = 'stripe_disconnected',
      revision = revision + 1, updated_at = v_now
    where id = v_before.id returning * into v_saved;
    perform kma_internal.program_audit('affiliate_program_stripe_paused', 'system', v_before, v_saved);
  end loop;
  return null;
end $$;


-- The definition from 20261114101000_affiliate_program_functions.sql, where a program paid directly
-- needs no Stripe account, and stays paused for its overdue payment or unpaid fee when KissMyApps
-- lifts its own pause.
create or replace function public.set_admin_program_status(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_before public.affiliate_programs;
  v_saved public.affiliate_programs;
  v_note text;
  v_status text;
  v_connected boolean;
  v_problem text;
  v_now timestamptz := clock_timestamp();
begin
  perform public.assert_admin_password(array['owner', 'operations']::text[], 'pause affiliate programs');
  v_before := kma_internal.program_for_review(p_input, array['program_id', 'status', 'note']);
  v_status := p_input->>'status';
  if jsonb_typeof(p_input->'status') is distinct from 'string' or v_status not in ('paused', 'live') then
    perform kma_internal.program_fail('invalid_status', 'Choose paused or live');
  end if;
  v_note := kma_internal.program_review_note(p_input);
  if (v_status = 'paused' and v_before.status <> 'live')
    or (v_status = 'live' and (v_before.status <> 'paused' or v_before.pause_reason <> 'admin')) then
    perform kma_internal.program_fail('status_not_allowed',
      'Only a live program can be paused, and only a pause by KissMyApps can be lifted');
  end if;
  v_connected := kma_internal.workspace_stripe_connection(v_before.workspace_id) is not null
    or v_before.payout_method = 'merchant_direct';
  v_problem := case when v_before.payout_method = 'merchant_direct' and v_status = 'live'
    then kma_internal.program_direct_problem(v_before.id, v_now) end;
  update public.affiliate_programs set
    status = case when v_status = 'live' and v_connected and v_problem is null then 'live' else 'paused' end,
    pause_reason = case when v_status = 'paused' then 'admin' when not v_connected then 'stripe_disconnected'
      else v_problem end,
    -- The merchant sees why KissMyApps paused the program, when a reason was given.
    review_note = case when v_status = 'paused' then v_note end,
    revision = revision + 1, updated_at = v_now
  where id = v_before.id returning * into v_saved;
  perform kma_internal.program_audit(
    case when v_status = 'paused' then 'affiliate_program_admin_paused' else 'affiliate_program_admin_pause_lifted' end,
    'admin', v_before, v_saved, v_note);
  return jsonb_build_object('program_id', v_saved.id, 'status', v_saved.status, 'pause_reason', v_saved.pause_reason);
end $$;


-- The definition from 20261121101000_program_checkout_promo.sql, where a program whose creators the
-- merchant pays directly is approved without a Stripe account.
create or replace function public.review_admin_program(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_before public.affiliate_programs;
  v_saved public.affiliate_programs;
  v_note text;
  v_product uuid;
  v_funnel uuid;
  v_version integer;
  v_connection jsonb;
  v_now timestamptz := clock_timestamp();
begin
  perform public.assert_admin_password(array['owner', 'operations']::text[], 'review affiliate programs');
  v_before := kma_internal.program_for_review(p_input, array['program_id', 'decision', 'note']);
  if jsonb_typeof(p_input->'decision') is distinct from 'string'
    or p_input->>'decision' not in ('approve', 'request_changes') then
    perform kma_internal.program_fail('invalid_decision', 'Choose approve or request_changes');
  end if;
  v_note := kma_internal.program_review_note(p_input);
  if v_before.status <> 'in_review' then
    perform kma_internal.program_fail('status_not_allowed', 'Only a program in review can be reviewed');
  end if;

  if p_input->>'decision' = 'request_changes' then
    if v_note is null then
      perform kma_internal.program_fail('invalid_note', 'Say what needs to change');
    end if;
    update public.affiliate_programs set
      status = 'changes_requested', review_note = v_note,
      reviewed_by = auth.uid(), reviewed_at = v_now,
      revision = revision + 1, updated_at = v_now
    where id = v_before.id returning * into v_saved;
    perform kma_internal.program_audit('affiliate_program_changes_requested', 'admin', v_before, v_saved, v_note);
    return jsonb_build_object('program_id', v_saved.id, 'status', v_saved.status);
  end if;

  v_connection := kma_internal.workspace_stripe_connection(v_before.workspace_id);
  if v_connection is null and v_before.payout_method <> 'merchant_direct' then
    perform kma_internal.program_fail('stripe_not_connected', 'The workspace no longer has a connected Stripe account');
  end if;
  if v_before.payment_mode = 'kma_checkout' and not coalesce((v_connection->>'charges_enabled')::boolean, false) then
    perform kma_internal.program_fail('stripe_charges_disabled', 'The workspace''s Stripe account cannot take payments yet');
  end if;
  -- The brand comes from the Stripe account, which can change while a listing waits.
  if not (select c.agreement_read from kma_internal.program_check(v_before) c) then
    perform kma_internal.program_fail('agreement_not_read',
      'The agreement changed after the merchant read it. Request changes so they read it again');
  end if;
  insert into public.products(name, slug, status, tracking_mode)
  values (v_before.name, kma_internal.program_product_slug(v_before.slug), 'active', 'commercial')
  returning id into v_product;
  insert into public.funnels(product_id, key, name, destination_url, status, is_default)
  values (v_product, 'main', 'Main', v_before.landing_url, 'live', true)
  returning id into v_funnel;
  -- Version 1 is what the merchant sent for review, in their name.
  v_version := kma_internal.program_publish_terms(v_before, coalesce(v_before.updated_by, v_before.created_by));
  update public.affiliate_programs set
    status = 'live', product_id = v_product, funnel_id = v_funnel, review_note = null,
    live_terms_version = v_version,
    first_published_at = v_now, reviewed_by = auth.uid(), reviewed_at = v_now,
    revision = revision + 1, updated_at = v_now
  where id = v_before.id returning * into v_saved;
  perform kma_internal.program_audit('affiliate_program_approved', 'admin', v_before, v_saved, v_note);
  return jsonb_build_object('program_id', v_saved.id, 'status', v_saved.status);
end $$;

-- The agreement ------------------------------------------------------------------------------

-- The definition from 20261204140000_program_product_rates.sql, saying, when the brand pays
-- creators directly, that the brand pays and owes the rewards, not KissMyApps, when they are due,
-- and what happens when a payment is late. Every other agreement reads as it did.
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
  -- The brand pays creators itself, outside KissMyApps.
  v_direct boolean := p_terms->>'payout_method' = 'merchant_direct';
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
    case when v_direct then
      format('This agreement is between you, the creator, and %s. KissMyApps is the platform the program runs on. '
        || 'It tracks what people do after they open your link and records what %s owes you. KissMyApps does not hold '
        || 'or pay this money.',
        case when v_brand = v_program then v_brand else format('%s, the business behind %s', v_brand, v_program) end,
        v_brand)
    else
    format('This agreement is between you, the creator, and %s. KissMyApps is the platform the program runs on. '
      || 'It tracks what people do after they open your link and pays your %s on behalf of %s.',
      case when v_brand = v_program then v_brand else format('%s, the business behind %s', v_brand, v_program) end,
      v_earnings, v_brand) end,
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

  if v_direct then
    s := kma_internal.program_section_add(s, 'How you are paid',
      format('%s pays you directly. KissMyApps does not pay these %s. %s sends them using the payment details you add '
        || 'to your KissMyApps account.', v_brand, v_earnings, v_brand),
      format('%s are owed to you once %s. %s approved in a calendar month are paid by the 15th of the next month.%s',
        v_earnings_first,
        case when v_hold > 0 then 'they have passed the hold' else 'KissMyApps has recorded them' end,
        v_earnings_first,
        case when v_minimum > 0 then format(' While you are in the program, if what %s owes you is less than %s, it is '
          || 'carried over to the next month.', v_brand, v_minimum_text) else '' end),
      format('These %s are owed to you by %s, not by KissMyApps. KissMyApps does not guarantee them.', v_earnings, v_brand),
      format('%s records each payment on KissMyApps. You can confirm that it arrived or report that it did not. '
        || 'While a payment is late, KissMyApps pauses the program, so nobody earns from it until %s has paid.', v_brand, v_brand));
  else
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
  end if;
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
  if v_direct then
    v_summary := v_summary || jsonb_build_array(
      jsonb_build_object('label', 'Paid by', 'value', v_brand || ', directly'),
      jsonb_build_object('label', 'Paid', 'value', 'By the 15th of the next month'));
  end if;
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

-- The reward engine ---------------------------------------------------------------------------

-- The definition from 20261204110000_program_owed_commissions.sql, where a reward of a program paid
-- directly earns without anything set aside: its commission is held with settlement direct and the
-- fee of program_direct_fee_bps, owed by the merchant to the creator after the hold.
create or replace function kma_internal.program_reward_judge(q public.program_reward_queue) returns text
language plpgsql volatile set search_path = '' as $$
declare
  a public.program_reward_awards;
  p public.affiliate_programs;
  m public.affiliate_program_members;
  v_account public.program_balance_accounts;
  v_person uuid;
  v_published jsonb;
  v_listed jsonb;
  v_terms jsonb;
  v_reward jsonb;
  v_window integer;
  v_click record;
  v_email text;
  v_budget bigint;
  v_used bigint;
  v_cap bigint;
  v_from timestamptz;
  v_fee_bps integer;
  v_fee bigint;
  v_commission uuid := gen_random_uuid();
  v_detail text;
  v_short boolean := false;
  v_install record;
begin
  -- An event is judged once.
  if exists (select 1 from public.program_reward_awards w where w.event_id = q.event_id) then
    return 'none';
  end if;

  -- 1. The program that pays for this event, and the reward as it is published now.
  select g.* into p from public.program_reward_events e
  join public.affiliate_programs g on g.id = e.program_id
  where e.project_id = q.project_id and e.event_name = q.event_name;
  if p.id is null then
    return 'none';
  end if;
  select t.terms into v_published from public.affiliate_program_terms t
  where t.program_id = p.id and t.version = p.live_terms_version;
  v_listed := kma_internal.program_reward_of(v_published, q.event_name);
  if v_listed is null then
    return 'none';
  end if;

  -- The person as analytics knows them now: a profile that was anonymous when the event
  -- arrived may since have been folded into the profile of the user it turned out to be.
  select e.person_id into v_person from public.analytics_events e where e.id = q.event_id;
  v_person := coalesce(v_person, q.person_id);

  -- 2. The last creator link of the program's product the person opened before the event:
  -- on a visit, or through the smart link their app install was matched to.
  select c.id as click_record_id, c.affiliate_id, c.occurred_at into v_click
  from (
    select s.creator_click from public.analytics_sessions s
    where s.person_id = v_person and s.creator_click is not null
    union
    select i.creator_click from public.attribution_installs i
    where i.person_id = v_person and i.creator_click is not null and i.verdict in ('counted', 'flagged')) s
  cross join lateral kma_internal.program_sale_click(p.product_id, s.creator_click) k
  join public.clicks c on c.id = k.click_record_id
  where c.occurred_at <= q.occurred_at
  order by c.occurred_at desc, c.id desc limit 1;
  if not found then
    return 'none';
  end if;

  a.id := gen_random_uuid();
  a.program_id := p.id;
  a.reward_key := q.event_name;
  a.reward_label := v_listed->>'label';
  a.amount_minor := (v_listed->>'amount_minor')::bigint;
  a.currency := coalesce(v_published->>'currency', p.currency);
  a.event_id := q.event_id;
  a.person_id := v_person;
  a.occurred_at := q.occurred_at;
  a.affiliate_id := v_click.affiliate_id;
  a.click_record_id := v_click.click_record_id;
  a.status := 'not_earned';
  a.created_at := now();

  -- 3. The creator was an active member of the program when the event happened.
  select x.* into m from public.affiliate_program_members x
  where x.program_id = p.id and x.affiliate_id = v_click.affiliate_id
    and x.activated_at <= q.occurred_at
    and ((x.ended_at is null and x.status = 'active') or x.ended_at > q.occurred_at);
  if m.id is null then
    -- Nobody's terms apply, so the published counting window decides whether the click is
    -- still worth a line in the merchant's list.
    v_window := case when (v_published->>'attribution_window_days') ~ '^[0-9]{1,3}$'
      then (v_published->>'attribution_window_days')::integer else p.attribution_window_days end;
    if v_click.occurred_at < q.occurred_at - make_interval(days => v_window) then
      return 'none';
    end if;
    a.reason := 'not_a_member';
    insert into public.program_reward_awards values (a.*);
    return 'not_earned';
  end if;
  a.member_id := m.id;

  -- 4. The terms they had accepted by then; before any acceptance, the first they accepted.
  a.terms_version := coalesce(
    (select c.terms_version from public.affiliate_program_acceptances c
      where c.member_id = m.id and c.accepted_at <= q.occurred_at
      order by c.accepted_at desc, c.terms_version desc limit 1),
    (select c.terms_version from public.affiliate_program_acceptances c
      where c.member_id = m.id
      order by c.accepted_at, c.terms_version limit 1),
    m.terms_version);
  select t.terms into v_terms from public.affiliate_program_terms t
  where t.program_id = p.id and t.version = a.terms_version;
  if v_terms is null then
    raise exception 'Terms version % of program % not found', a.terms_version, p.id using errcode = 'P0002';
  end if;
  v_window := case when (v_terms->>'attribution_window_days') ~ '^[0-9]{1,3}$'
    then (v_terms->>'attribution_window_days')::integer else p.attribution_window_days end;
  if v_click.occurred_at < q.occurred_at - make_interval(days => v_window) then
    return 'none';
  end if;
  v_reward := kma_internal.program_reward_of(v_terms, q.event_name);
  if v_reward is null then
    a.reason := 'not_in_terms';
    insert into public.program_reward_awards values (a.*);
    return 'not_earned';
  end if;
  -- From here on the reward is what this creator agreed to.
  a.reward_label := v_reward->>'label';
  a.amount_minor := (v_reward->>'amount_minor')::bigint;
  a.currency := coalesce(v_terms->>'currency', p.currency);

  -- 5. Money to pay it from, in the right currency, and a program that is live.
  select b.* into v_account from public.program_balance_accounts b where b.program_id = p.id;
  -- Without a balance yet, the currency its balance will be opened in.
  if coalesce(v_account.currency, p.currency) <> a.currency then
    a.reason := 'currency_mismatch';
  elsif (select g.status from public.affiliate_programs g where g.id = p.id) is distinct from 'live' then
    a.reason := 'program_paused';
  end if;
  if a.reason is not null then
    insert into public.program_reward_awards values (a.*);
    return 'not_earned';
  end if;

  -- 6 to 10, one event of the program at a time.
  perform kma_internal.program_reward_lock(p.id);

  -- 6. An app install earns once per phone, and never when KissMyApps rejected it (the
  -- click came after the install began). A reinstall of a phone seen inside the
  -- reattribution window had its install judged the first time.
  if a.reward_key = 'app_installed' then
    select i.verdict, i.method into v_install from public.attribution_installs i
    where i.project_id = q.project_id and i.person_id = v_person;
    if v_install.verdict = 'rejected' or v_install.method = 'reinstall' then
      a.reason := case when v_install.verdict = 'rejected' then 'install_rejected' else 'already_rewarded' end;
      insert into public.program_reward_awards values (a.*);
      return 'not_earned';
    end if;
  end if;

  -- 6. Once per person. The second test finds the person through their events, so a reward
  -- earned by a profile that has since been folded into this one still counts.
  if exists (select 1 from public.program_reward_awards w
      where w.program_id = p.id and w.reward_key = a.reward_key and w.person_id = v_person
        and w.status in ('earned', 'rejected'))
    or exists (select 1 from public.analytics_events e
      join public.program_reward_awards w on w.event_id = e.id
      where e.person_id = v_person and e.name = a.reward_key and e.id <> q.event_id
        and w.program_id = p.id and w.reward_key = a.reward_key and w.status in ('earned', 'rejected')) then
    a.reason := 'already_rewarded';
    insert into public.program_reward_awards values (a.*);
    return 'not_earned';
  end if;

  -- 7. A creator earns nothing from their own actions: the person has the email of
  -- somebody on the creator's account. The email is compared and never written anywhere.
  select lower(btrim(pe.traits->>'email')) into v_email from public.analytics_people pe where pe.id = v_person;
  if v_email is not null and v_email <> '' and exists (
    select 1 from public.affiliate_users au join auth.users u on u.id = au.user_id
    where au.affiliate_id = a.affiliate_id and lower(btrim(u.email)) = v_email) then
    a.reason := 'own_action';
    insert into public.program_reward_awards values (a.*);
    return 'not_earned';
  end if;

  -- 8. The monthly budget, in the calendar month (UTC) the event happened in.
  select g.reward_budget_minor into v_budget from public.affiliate_programs g where g.id = p.id;
  v_from := date_trunc('month', q.occurred_at at time zone 'UTC') at time zone 'UTC';
  select coalesce(sum(w.amount_minor), 0) into v_used from public.program_reward_awards w
  where w.program_id = p.id and w.status = 'earned'
    and w.occurred_at >= v_from and w.occurred_at < v_from + interval '1 month';
  if v_budget is null or v_used + a.amount_minor > v_budget then
    a.reason := 'budget_reached';
    insert into public.program_reward_awards values (a.*);
    return 'not_earned';
  end if;

  -- 9. What one creator can earn in one day (UTC).
  v_cap := kma_internal.program_reward_daily_cap(v_budget, kma_internal.program_reward_list(v_terms));
  v_from := date_trunc('day', q.occurred_at at time zone 'UTC') at time zone 'UTC';
  select coalesce(sum(w.amount_minor), 0) into v_used from public.program_reward_awards w
  where w.program_id = p.id and w.affiliate_id = a.affiliate_id and w.status = 'earned'
    and w.occurred_at >= v_from and w.occurred_at < v_from + interval '1 day';
  if v_used + a.amount_minor > v_cap then
    a.reason := 'daily_limit';
    insert into public.program_reward_awards values (a.*);
    return 'not_earned';
  end if;

  -- 10. A program paid directly sets nothing aside: after the hold the merchant owes the reward
  -- to the creator, and the fee is charged with the month's statement.
  if p.payout_method = 'merchant_direct' then
    v_fee_bps := kma_internal.program_direct_fee_bps();
    v_fee := div(a.amount_minor::numeric * v_fee_bps, 10000)::bigint;
    a.status := 'earned';
    insert into public.program_reward_awards values (a.*);
    insert into public.program_commissions(
      id, award_id, program_id, member_id, affiliate_id, terms_version, status, settlement, currency,
      basis_minor, commission_type, commission_fixed_minor, fee_bps,
      earned_minor, amount_minor, fee_earned_minor, fee_minor, hold_until)
    values (
      v_commission, a.id, p.id, m.id, a.affiliate_id, a.terms_version, 'held', 'direct', a.currency,
      a.amount_minor, 'reward', a.amount_minor, v_fee_bps,
      a.amount_minor, a.amount_minor, v_fee, v_fee,
      greatest(q.occurred_at, clock_timestamp() - interval '1 day')
        + make_interval(days => coalesce((v_terms->>'hold_days')::integer, p.hold_days)));
    perform kma_internal.program_reward_commission_check(v_commission);
    return 'earned';
  end if;

  -- 10. It earns: the reward and the fee are set aside together, or not at all.
  select s.program_fee_bps into v_fee_bps from public.platform_settings s where s.singleton;
  v_fee := div(a.amount_minor::numeric * v_fee_bps, 10000)::bigint;
  -- Commissions waiting for funds are set aside oldest first, so a new one waits behind them.
  v_short := v_account.id is null or exists (select 1 from public.program_commissions x
    where x.program_id = p.id and x.status = 'owed' and x.currency = a.currency);
  if not v_short then
  begin
    a.status := 'earned';
    insert into public.program_reward_awards values (a.*);
    insert into public.program_commissions(
      id, award_id, program_id, member_id, affiliate_id, terms_version, status, currency,
      basis_minor, commission_type, commission_fixed_minor, fee_bps,
      earned_minor, amount_minor, fee_earned_minor, fee_minor, hold_until)
    values (
      v_commission, a.id, p.id, m.id, a.affiliate_id, a.terms_version, 'held', a.currency,
      a.amount_minor, 'reward', a.amount_minor, v_fee_bps,
      a.amount_minor, a.amount_minor, v_fee, v_fee,
      -- An event sent late still waits out a full hold, less a day.
      greatest(q.occurred_at, clock_timestamp() - interval '1 day')
        + make_interval(days => coalesce((v_terms->>'hold_days')::integer, p.hold_days)));
    perform kma_internal.program_balance_post(v_account.id, 'commission_reserved', -a.amount_minor, null, v_commission);
    if v_fee > 0 then
      perform kma_internal.program_balance_post(v_account.id, 'fee_reserved', -v_fee, null, v_commission);
    end if;
    perform kma_internal.program_reward_commission_check(v_commission);
  exception when raise_exception then
    -- Leaving this block undoes the award, the commission and whatever was set aside.
    get stacked diagnostics v_detail = pg_exception_detail;
    if v_detail is distinct from 'balance_insufficient' then
      raise;
    end if;
    v_short := true;
  end;
  end if;
  if v_short then
    -- The balance cannot cover it: it is earned and owed. Nothing is set aside now, the
    -- program stays live, and the reward is set aside when money arrives
    -- (kma_internal.program_commission_fund), with its hold counted as above.
    a.status := 'earned';
    insert into public.program_reward_awards values (a.*);
    insert into public.program_commissions(
      id, award_id, program_id, member_id, affiliate_id, terms_version, status, owed_since, currency,
      basis_minor, commission_type, commission_fixed_minor, fee_bps,
      earned_minor, amount_minor, fee_earned_minor, fee_minor, hold_until)
    values (
      v_commission, a.id, p.id, m.id, a.affiliate_id, a.terms_version, 'owed', clock_timestamp(), a.currency,
      a.amount_minor, 'reward', a.amount_minor, v_fee_bps,
      a.amount_minor, a.amount_minor, v_fee, v_fee,
      greatest(q.occurred_at, clock_timestamp() - interval '1 day')
        + make_interval(days => coalesce((v_terms->>'hold_days')::integer, p.hold_days)));
    perform kma_internal.program_reward_commission_check(v_commission);
  end if;
  return 'earned';
end $$;


-- The definition from 20261119102000_program_reward_engine.sql, where a reward paid directly is
-- approved without a creator entry (KissMyApps does not pay it), and which then writes the month's
-- fee statements and pauses or resumes programs paid directly (kma_internal.program_direct_tick).
-- Its answer gains "direct" when that did anything.
create or replace function public.program_rewards_tick(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_input jsonb := coalesce(p_input, '{}'::jsonb);
  v_limit integer;
  v_now timestamptz := clock_timestamp();
  v_judged integer := 0;
  v_earned integer := 0;
  v_approved integer := 0;
  v_remaining bigint;
  v_direct jsonb := '{}'::jsonb;
  v_outcome text;
  v_code text;
  q public.program_reward_queue;
  c public.program_commissions;
  r record;
begin
  if jsonb_typeof(v_input) <> 'object'
    or exists (select 1 from jsonb_object_keys(v_input) k where k <> 'limit')
    or (v_input ? 'limit' and (jsonb_typeof(v_input->'limit') <> 'number' or v_input->>'limit' !~ '^[0-9]{1,4}$'
      or (v_input->>'limit')::integer not between 1 and 1000)) then
    perform kma_internal.program_fail('invalid_input', 'The tick takes a limit from 1 to 1000');
  end if;
  v_limit := coalesce((v_input->>'limit')::integer, 500);
  if not kma_internal.program_money_enabled() then
    return jsonb_build_object('judged', 0, 'earned', 0, 'approved', 0, 'remaining', 0);
  end if;

  if pg_try_advisory_xact_lock(hashtextextended('kma-program-rewards-tick', 0)) then
    for q in
      select w.* from public.program_reward_queue w
      where w.next_attempt_at <= v_now
      order by w.next_attempt_at, w.event_id limit v_limit
      for update skip locked
    loop
      v_outcome := null;
      begin
        v_outcome := kma_internal.program_reward_judge(q);
        delete from public.program_reward_queue where event_id = q.event_id;
      exception when others then
        -- Everything done for this event is undone; the others go on.
        get stacked diagnostics v_code = returned_sqlstate;
        v_outcome := null;
        begin
          update public.program_reward_queue set
            attempts = attempts + 1, last_error = coalesce(v_code, 'XX000'),
            next_attempt_at = clock_timestamp() + make_interval(mins => least(360, power(2, least(attempts, 10))::integer))
          where event_id = q.event_id;
        exception when others then
          null;
        end;
      end;
      if v_outcome is not null then
        v_judged := v_judged + 1;
        if v_outcome = 'earned' then
          v_earned := v_earned + 1;
        end if;
      end if;
    end loop;

    for r in
      select x.id, x.award_id from public.program_commissions x
      where x.status = 'held' and x.award_id is not null and x.hold_until <= v_now
      order by x.hold_until, x.id limit v_limit
    loop
      begin
        -- The award first, then its commission, like a rejection. One that is being
        -- rejected right now is left to that.
        perform 1 from public.program_reward_awards w where w.id = r.award_id for no key update skip locked;
        if not found then
          continue;
        end if;
        select * into c from public.program_commissions x where x.id = r.id for no key update;
        if c.status = 'held' and c.hold_until <= clock_timestamp() then
          update public.program_commissions set status = 'approved', approved_at = v_now, updated_at = v_now
          where id = c.id;
          -- A reward paid directly is the merchant's to pay: nothing is added to what KissMyApps owes.
          if c.settlement = 'balance' then
            insert into public.program_creator_entries(affiliate_id, program_id, currency, kind, amount_minor, commission_id)
            values (c.affiliate_id, c.program_id, c.currency, 'commission_approved', c.amount_minor, c.id);
          end if;
          perform kma_internal.program_reward_commission_check(c.id);
          v_approved := v_approved + 1;
        end if;
      exception when others then
        -- Undone as a whole and left held: the next tick tries it again.
        null;
      end;
    end loop;

    v_direct := kma_internal.program_direct_tick(clock_timestamp());
  end if;

  v_now := clock_timestamp();
  select (select count(*) from public.program_reward_queue w where w.next_attempt_at <= v_now)
    + (select count(*) from public.program_commissions x
      where x.status = 'held' and x.award_id is not null and x.hold_until <= v_now)
    into v_remaining;
  return jsonb_build_object('judged', v_judged, 'earned', v_earned, 'approved', v_approved, 'remaining', v_remaining)
    || case when coalesce((v_direct->>'statements')::integer, 0) + coalesce((v_direct->>'paused')::integer, 0)
        + coalesce((v_direct->>'resumed')::integer, 0) > 0 then jsonb_build_object('direct', v_direct)
      else '{}'::jsonb end;
end $$;


-- The definition from 20261204110000_program_owed_commissions.sql, where a reward paid directly had
-- nothing set aside either: there is nothing to give back.
create or replace function public.workspace_program_reward_reject(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_ids uuid[];
  v_left uuid[];
  v_note text;
  v_account uuid;
  v_now timestamptz := clock_timestamp();
  v_returned bigint := 0;
  a public.program_reward_awards;
  c public.program_commissions;
begin
  perform kma_internal.program_member_input(p_input, array['award_ids', 'reason', 'note']);
  if jsonb_typeof(p_input->'award_ids') is distinct from 'array'
    or jsonb_array_length(p_input->'award_ids') not between 1 and 100
    or exists (select 1 from jsonb_array_elements(p_input->'award_ids') e
      where jsonb_typeof(e) <> 'string' or kma_internal.workspace_stripe_uuid(e #>> '{}') is null) then
    perform kma_internal.program_fail('invalid_input', 'award_ids must be 1 to 100 UUIDs');
  end if;
  if jsonb_typeof(p_input->'reason') is distinct from 'string'
    or p_input->>'reason' not in ('fake', 'duplicate', 'own_action', 'low_quality', 'other') then
    perform kma_internal.program_fail('invalid_input', 'reason must be fake, duplicate, own_action, low_quality or other');
  end if;
  if jsonb_typeof(p_input->'note') not in ('string', 'null') or length(btrim(p_input->>'note')) > 300 then
    perform kma_internal.program_fail('invalid_input', 'note must be text of up to 300 characters');
  end if;
  v_note := nullif(btrim(p_input->>'note'), '');
  select array_agg(distinct kma_internal.workspace_stripe_uuid(e #>> '{}')) into v_ids
  from jsonb_array_elements(p_input->'award_ids') e;
  v_left := v_ids;

  -- The awards in one order, each before its commission.
  for a in
    select w.* from public.program_reward_awards w
    where w.id = any(v_ids) and w.program_id = p.id
    order by w.id for no key update
  loop
    select * into c from public.program_commissions x where x.award_id = a.id for no key update;
    if a.status <> 'earned' or c.id is null or c.status not in ('owed', 'held') then
      perform kma_internal.program_fail('not_rejectable', 'Only rewards that are still on hold can be rejected');
    end if;
    -- An owed reward, or one the merchant pays directly, had nothing set aside: there is nothing
    -- to give back.
    if c.status = 'held' and c.settlement = 'balance' then
      select b.id into v_account from public.program_balance_accounts b where b.program_id = c.program_id;
      if c.amount_minor > 0 then
        perform kma_internal.program_balance_post(v_account, 'commission_returned', c.amount_minor, null, c.id);
      end if;
      if c.fee_minor > 0 then
        perform kma_internal.program_balance_post(v_account, 'fee_returned', c.fee_minor, null, c.id);
      end if;
      v_returned := v_returned + c.amount_minor + c.fee_minor;
    end if;
    update public.program_commissions set
      status = 'reversed', amount_minor = 0, fee_minor = 0, reversed_at = v_now, updated_at = v_now
    where id = c.id;
    update public.program_reward_awards set
      status = 'rejected', rejected_by = auth.uid(), rejected_at = v_now,
      reject_reason = p_input->>'reason', reject_note = v_note
    where id = a.id;
    perform kma_internal.program_reward_commission_check(c.id);
    v_left := array_remove(v_left, a.id);
  end loop;
  -- Anything left names no reward of this workspace's program.
  if cardinality(v_left) > 0 then
    perform kma_internal.program_fail('not_rejectable', 'Only rewards that are still on hold can be rejected');
  end if;

  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, reason, after_data)
  values (auth.uid(), 'system', 'affiliate_program_rewards_rejected', 'affiliate_programs', p.id, p_input->>'reason',
    jsonb_build_object('award_ids', to_jsonb(v_ids), 'returned_minor', v_returned, 'note', v_note));
  return jsonb_build_object('rejected', cardinality(v_ids), 'returned_minor', v_returned);
end $$;


-- The definition from 20261204110000_program_owed_commissions.sql, where a reward paid directly has
-- no balance entries and no creator entry.
create or replace function kma_internal.program_reward_commission_check(p_commission uuid) returns void
language plpgsql volatile set search_path = '' as $$
declare
  c public.program_commissions;
  a public.program_reward_awards;
  v_balance bigint;
  v_creator bigint;
begin
  select * into c from public.program_commissions x where x.id = p_commission and x.award_id is not null;
  if not found then
    return;
  end if;
  select * into a from public.program_reward_awards w where w.id = c.award_id;
  select coalesce(sum(e.amount_minor), 0) into v_balance
  from public.program_balance_entries e where e.commission_id = c.id;
  select coalesce(sum(e.amount_minor), 0) into v_creator
  from public.program_creator_entries e where e.commission_id = c.id;
  if v_balance <> (case when c.status = 'owed' or c.settlement = 'direct' then 0
      else -(c.amount_minor + c.fee_minor + c.recovery_due_minor) end)
    or v_creator <> (case when c.status = 'approved' and c.settlement = 'balance' then c.amount_minor else 0 end)
    or a.status is distinct from (case when c.status in ('owed', 'held', 'approved') then 'earned'
      when c.status = 'reversed' then 'rejected' end)
    or (c.status in ('owed', 'held', 'approved') and c.amount_minor <> a.amount_minor)
    or c.program_id <> a.program_id or c.affiliate_id <> a.affiliate_id then
    raise exception 'Reward commission % does not agree with its entries', c.id
      using errcode = 'P0001', detail = 'commission_out_of_balance';
  end if;
end $$;


-- The definition from 20261204110000_program_owed_commissions.sql, with rewards paid directly in
-- the ledger check: they have no balance entries and no creator entry.
create or replace function public.program_reward_health() returns jsonb
language sql stable security definer set search_path = '' as $$
  with wanted as (
    select pr.id as project_id, w->>'key' as event_name, p.id as program_id
    from public.affiliate_programs p
    join public.affiliate_program_terms t on t.program_id = p.id and t.version = p.live_terms_version
    join public.analytics_projects pr on pr.workspace_id = p.workspace_id
    cross join lateral jsonb_array_elements(kma_internal.program_reward_list(t.terms)) w
    where p.status in ('live', 'paused'))
  select jsonb_build_object(
    'enabled', kma_internal.program_money_enabled(),
    'programs', (select count(distinct e.program_id) from public.program_reward_events e),
    'events_out_of_step',
      (select count(*) from wanted w where not exists (select 1 from public.program_reward_events e
        where e.project_id = w.project_id and e.event_name = w.event_name and e.program_id = w.program_id))
      + (select count(*) from public.program_reward_events e where not exists (select 1 from wanted w
        where e.project_id = w.project_id and e.event_name = w.event_name and e.program_id = w.program_id)),
    'queue', (select jsonb_build_object(
        'due', count(*) filter (where q.next_attempt_at <= now()),
        'waiting', count(*) filter (where q.next_attempt_at > now()),
        'failing', count(*) filter (where q.attempts > 0),
        'oldest_enqueued_at', min(q.enqueued_at))
      from public.program_reward_queue q),
    'errors', (select coalesce(jsonb_object_agg(r.last_error, r.n), '{}'::jsonb)
      from (select q.last_error, count(*) as n from public.program_reward_queue q
        where q.last_error is not null group by q.last_error) r),
    'awards_last_day', (select coalesce(jsonb_object_agg(r.label, r.n), '{}'::jsonb)
      from (select coalesce(a.reason, a.status) as label, count(*) as n from public.program_reward_awards a
        where a.created_at > now() - interval '1 day' group by 1) r),
    'held_due', (select count(*) from public.program_commissions x
      where x.status = 'held' and x.award_id is not null and x.hold_until <= now()),
    'ledger_mismatches', (select count(*) from public.program_commissions c
      join public.program_reward_awards a on a.id = c.award_id
      where case when c.status = 'owed' or c.settlement = 'direct' then 0
          else -(c.amount_minor + c.fee_minor + c.recovery_due_minor) end <> coalesce((select sum(e.amount_minor)
          from public.program_balance_entries e where e.commission_id = c.id), 0)
        or (case when c.status = 'approved' and c.settlement = 'balance' then c.amount_minor else 0 end) <> coalesce((select sum(e.amount_minor)
          from public.program_creator_entries e where e.commission_id = c.id), 0)
        or a.status is distinct from (case when c.status in ('owed', 'held', 'approved') then 'earned'
          when c.status = 'reversed' then 'rejected' end))
      + (select count(*) from public.program_reward_awards a
        where a.status <> 'not_earned' and not exists (select 1 from public.program_commissions c where c.award_id = a.id)))
$$;

-- The card and the monthly fee ------------------------------------------------------------------

-- The definition from 20261116102000_program_balance.sql, saying which fee statement a charge of
-- the monthly fee pays, and for which month (only for such a charge).
create or replace function kma_internal.program_topup_json(t public.program_topups) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'topup_id', t.id, 'account_id', t.account_id, 'kind', t.kind, 'status', t.status,
    'amount_minor', t.amount_minor, 'reversed_minor', t.reversed_minor, 'currency', t.currency,
    'checkout_session_id', t.checkout_session_id, 'payment_intent_id', t.payment_intent_id,
    'failure_code', t.failure_code, 'checks', t.checks,
    'created_at', extract(epoch from t.created_at)::bigint,
    'program_id', a.program_id, 'workspace_id', a.workspace_id,
    'stripe_customer_id', a.stripe_customer_id, 'platform_account_id', a.platform_account_id,
    'payment_method_id', a.payment_method_id)
    || case when t.kind = 'fee' then jsonb_build_object('fee_statement_id', t.fee_statement_id,
      'fee_month', (select to_char(f.period_end - interval '1 day', 'YYYY-MM') from public.program_fee_statements f
        where f.id = t.fee_statement_id)) else '{}'::jsonb end
  from public.program_balance_accounts a where a.id = t.account_id
$$;


-- The definition from 20261116102000_program_balance.sql, counting a charge of the monthly fee too:
-- it charges the saved card as well.
create or replace function kma_internal.program_balance_charging(p_account uuid) returns boolean
language sql stable set search_path = '' as $$
  select exists (select 1 from public.program_topups o
    where o.account_id = p_account and o.kind in ('auto', 'fee') and o.status in ('pending', 'processing'))
$$;


-- The definition from 20261116102000_program_balance.sql, where a program paid directly opens its
-- account for its card (it never takes a deposit), with automatic top-up off.
-- Opens the balance account of a workspace's program, or returns the one it has. The
-- account is in the program's currency. With create false nothing is made: an account that
-- does not exist yet is balance_not_started.
-- Input: workspace_id, user_id, platform_account_id, create (default true).
create or replace function public.open_program_balance(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_workspace uuid;
  v_user uuid;
  v_platform text;
  v_create boolean := true;
  p public.affiliate_programs;
  a public.program_balance_accounts;
  v_now timestamptz := clock_timestamp();
begin
  perform kma_internal.program_balance_keys(p_input,
    array['workspace_id', 'user_id', 'platform_account_id', 'create'], array['workspace_id', 'user_id', 'platform_account_id']);
  v_workspace := kma_internal.workspace_stripe_uuid(p_input->>'workspace_id');
  v_user := kma_internal.workspace_stripe_uuid(p_input->>'user_id');
  v_platform := p_input->>'platform_account_id';
  perform kma_internal.workspace_stripe_role(v_workspace, v_user, true);
  if v_platform !~ '^acct_[A-Za-z0-9]+$'
    or (p_input ? 'create' and jsonb_typeof(p_input->'create') <> 'boolean') then
    perform kma_internal.program_fail('invalid_input', 'Check the details and try again');
  end if;
  v_create := coalesce((p_input->>'create')::boolean, true);
  if not kma_internal.program_balance_enabled() then
    perform kma_internal.program_fail('program_money_disabled', 'Balances are not switched on yet');
  end if;
  p := kma_internal.program_of(v_workspace);
  if p.id is null then
    perform kma_internal.program_fail('no_program', 'Create the program first');
  end if;

  -- A program paid directly has no deposit to open its account with: saving the card opens it.
  if p.payout_method = 'merchant_direct' then
    v_create := true;
  end if;
  if v_create then
    insert into public.program_balance_accounts(program_id, workspace_id, currency, platform_account_id, created_by, created_at, updated_at,
      auto_topup, min_balance_minor)
    values (p.id, v_workspace, p.currency, v_platform, v_user, v_now, v_now,
      p.payout_method <> 'merchant_direct', case when p.payout_method = 'merchant_direct' then 0 else 5000 end)
    on conflict (program_id) do nothing;
    if found then
      insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, after_data)
      select v_user, 'system', 'program_balance_opened', 'program_balance_accounts', b.id,
        jsonb_build_object('program_id', p.id, 'currency', b.currency, 'platform_account_id', v_platform)
      from public.program_balance_accounts b where b.program_id = p.id;
    end if;
  end if;
  select * into a from public.program_balance_accounts where program_id = p.id for no key update;
  if a.id is null then
    perform kma_internal.program_fail('balance_not_started', 'Make a first deposit first');
  end if;
  if a.platform_account_id is distinct from v_platform then
    perform kma_internal.program_fail('platform_mismatch', 'This balance belongs to another Stripe platform account');
  end if;
  -- An account nothing has happened on yet follows the program's currency.
  if a.currency <> p.currency
    and not exists (select 1 from public.program_balance_entries e where e.account_id = a.id)
    and not exists (select 1 from public.program_topups t where t.account_id = a.id
      and t.status in ('pending', 'processing', 'succeeded', 'reversed')) then
    update public.program_balance_accounts set currency = p.currency, updated_at = v_now where id = a.id returning * into a;
  end if;
  return jsonb_build_object(
    'account_id', a.id, 'program_id', p.id, 'workspace_id', v_workspace, 'currency', a.currency,
    'program_currency', p.currency, 'program_name', p.name,
    'business_name', left(coalesce(
      nullif(btrim(kma_internal.workspace_stripe_connection(v_workspace)->>'business_name'), ''),
      (select nullif(btrim(w.name), '') from public.analytics_workspaces w where w.id = v_workspace),
      'KissMyApps merchant'), 200),
    'stripe_customer_id', a.stripe_customer_id, 'has_card', a.payment_method_id is not null,
    'min_deposit_minor', kma_internal.program_balance_min_deposit(a.id), 'max_deposit_minor', 100000000);
end $$;


-- The definition from 20261116102000_program_balance.sql, refusing a deposit for a program whose
-- creators the merchant pays directly: it has no balance.
create or replace function public.begin_program_deposit(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_workspace uuid;
  v_user uuid;
  v_amount bigint;
  p public.affiliate_programs;
  a public.program_balance_accounts;
  t public.program_topups;
  v_superseded jsonb;
  v_now timestamptz := clock_timestamp();
begin
  perform kma_internal.program_balance_keys(p_input,
    array['workspace_id', 'user_id', 'platform_account_id', 'amount_minor'],
    array['workspace_id', 'user_id', 'platform_account_id', 'amount_minor']);
  v_workspace := kma_internal.workspace_stripe_uuid(p_input->>'workspace_id');
  v_user := kma_internal.workspace_stripe_uuid(p_input->>'user_id');
  perform kma_internal.workspace_stripe_role(v_workspace, v_user, true);
  if not kma_internal.program_balance_enabled() then
    perform kma_internal.program_fail('program_money_disabled', 'Balances are not switched on yet');
  end if;
  p := kma_internal.program_of(v_workspace);
  if p.id is null then
    perform kma_internal.program_fail('no_program', 'Create the program first');
  end if;
  if p.payout_method = 'merchant_direct' then
    perform kma_internal.program_fail('direct_program', 'You pay your creators yourself, so the program has no balance');
  end if;
  select * into a from public.program_balance_accounts where program_id = p.id for no key update;
  if a.id is null or a.stripe_customer_id is null then
    perform kma_internal.program_fail('balance_not_started', 'The balance has not been opened yet');
  end if;
  if a.platform_account_id is distinct from p_input->>'platform_account_id' then
    perform kma_internal.program_fail('platform_mismatch', 'This balance belongs to another Stripe platform account');
  end if;
  if a.currency <> p.currency then
    perform kma_internal.program_fail('currency_mismatch', 'The balance is in another currency than the program');
  end if;
  v_amount := kma_internal.program_balance_int(p_input, 'amount_minor');
  if v_amount is null or v_amount < kma_internal.program_balance_min_deposit(a.id) or v_amount > 100000000 then
    perform kma_internal.program_fail('invalid_amount_minor', 'Choose an amount within the allowed range');
  end if;

  with closed as (
    update public.program_topups o set
      status = 'canceled', failure_code = 'superseded', settled_at = v_now, updated_at = v_now,
      lease_token = null, lease_until = null
    where o.account_id = a.id and o.kind = 'deposit' and o.status in ('pending', 'processing')
    returning o.id, o.checkout_session_id
  )
  select coalesce(jsonb_agg(jsonb_build_object('topup_id', c.id, 'checkout_session_id', c.checkout_session_id)), '[]'::jsonb)
    into v_superseded from closed c;

  -- The worker first looks at an unpaid deposit ten minutes from now.
  insert into public.program_topups(account_id, kind, amount_minor, currency, requested_by, created_at, updated_at, lease_until)
  values (a.id, 'deposit', v_amount, a.currency, v_user, v_now, v_now, v_now + interval '10 minutes')
  returning * into t;
  return kma_internal.program_topup_json(t) || jsonb_build_object(
    'program_name', p.name, 'superseded', v_superseded);
end $$;


-- The definition from 20261116102000_program_balance.sql, refusing automatic top-up settings for a
-- program paid directly: it has no balance.
create or replace function public.workspace_program_balance_settings(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs;
  a public.program_balance_accounts;
  n public.program_balance_accounts;
begin
  perform kma_internal.program_balance_keys(p_input, array['auto_topup', 'min_balance_minor', 'topup_amount_minor']);
  if p_input = '{}'::jsonb then
    perform kma_internal.program_fail('invalid_input', 'Nothing to change');
  end if;
  p := kma_internal.program_of(p_workspace_id);
  if p.payout_method = 'merchant_direct' then
    perform kma_internal.program_fail('direct_program', 'You pay your creators yourself, so the program has no balance');
  end if;
  select * into a from public.program_balance_accounts where program_id = p.id for no key update;
  if a.id is null then
    perform kma_internal.program_fail('balance_not_started', 'Make a first deposit before changing these settings');
  end if;
  n := a;
  if p_input ? 'auto_topup' then
    if jsonb_typeof(p_input->'auto_topup') is distinct from 'boolean' then
      perform kma_internal.program_fail('invalid_auto_topup', 'Automatic top-up is on or off');
    end if;
    n.auto_topup := (p_input->>'auto_topup')::boolean;
  end if;
  if p_input ? 'min_balance_minor' then
    n.min_balance_minor := kma_internal.program_balance_int(p_input, 'min_balance_minor');
    if n.min_balance_minor is null or n.min_balance_minor > 100000000 then
      perform kma_internal.program_fail('invalid_min_balance_minor', 'Choose a minimum balance up to 1,000,000.00');
    end if;
  end if;
  if p_input ? 'topup_amount_minor' then
    n.topup_amount_minor := kma_internal.program_balance_int(p_input, 'topup_amount_minor');
    if n.topup_amount_minor is null or n.topup_amount_minor not between 1000 and 100000000 then
      perform kma_internal.program_fail('invalid_topup_amount_minor', 'Choose a top-up amount from 10.00 to 1,000,000.00');
    end if;
  end if;
  -- Asking for automatic top-up needs a card to charge.
  if p_input ? 'auto_topup' and n.auto_topup and a.payment_method_id is null then
    perform kma_internal.program_fail('card_required', 'Add a card before switching automatic top-up on');
  end if;
  if (n.auto_topup, n.min_balance_minor, n.topup_amount_minor)
      is distinct from (a.auto_topup, a.min_balance_minor, a.topup_amount_minor) then
    update public.program_balance_accounts set
      auto_topup = n.auto_topup, min_balance_minor = n.min_balance_minor, topup_amount_minor = n.topup_amount_minor,
      updated_at = clock_timestamp()
    where id = a.id;
    insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, before_data, after_data)
    values (auth.uid(), 'system', 'program_balance_settings_changed', 'program_balance_accounts', a.id,
      jsonb_build_object('auto_topup', a.auto_topup, 'min_balance_minor', a.min_balance_minor,
        'topup_amount_minor', a.topup_amount_minor),
      jsonb_build_object('auto_topup', n.auto_topup, 'min_balance_minor', n.min_balance_minor,
        'topup_amount_minor', n.topup_amount_minor));
  end if;
  return kma_internal.program_balance_state(p_workspace_id, v_role);
end $$;


-- The definition from 20261204110000_program_owed_commissions.sql, where a charge of the monthly
-- fee adds nothing to the balance: it pays its fee statement, and a program paused for that fee
-- goes live again. A failed charge is tried again after 1, 3 and 7 days, and the merchant gets a
-- notice.
create or replace function public.settle_program_topup(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_topup uuid;
  v_outcome text;
  v_intent text;
  v_code text;
  v_card jsonb;
  t public.program_topups;
  a public.program_balance_accounts;
  v_now timestamptz := clock_timestamp();
  v_changed boolean := false;
  v_resumed boolean := false;
  v_replaced text;
  v_funded integer := 0;
  v_owed integer;
begin
  perform kma_internal.program_balance_keys(p_input,
    array['topup_id', 'outcome', 'payment_intent_id', 'livemode', 'amount_minor', 'currency', 'customer_id', 'card', 'failure_code'],
    array['topup_id', 'outcome']);
  v_topup := kma_internal.workspace_stripe_uuid(p_input->>'topup_id');
  v_outcome := p_input->>'outcome';
  v_intent := p_input->>'payment_intent_id';
  v_code := p_input->>'failure_code';
  v_card := nullif(p_input->'card', 'null'::jsonb);
  if v_topup is null or v_outcome not in ('succeeded', 'failed', 'canceled')
    or (v_intent is not null and v_intent !~ '^pi_[A-Za-z0-9_]{1,252}$')
    or (v_code is not null and v_code !~ '^[a-z][a-z0-9_]{1,59}$')
    or (v_outcome = 'succeeded' and v_intent is null)
    or (v_outcome = 'failed' and v_code is null)
    or (v_card is not null and not kma_internal.program_balance_card_ok(v_card)) then
    perform kma_internal.program_fail('invalid_input', 'Check the details and try again');
  end if;
  select * into t from public.program_topups where id = v_topup for no key update;
  if t.id is null then
    perform kma_internal.program_fail('topup_not_found', 'Top-up not found', 'P0002');
  end if;
  select * into a from public.program_balance_accounts where id = t.account_id for no key update;
  if v_intent is not null and t.payment_intent_id is not null and t.payment_intent_id <> v_intent then
    perform kma_internal.program_fail('topup_mismatch', 'This top-up belongs to another Stripe payment');
  end if;

  if v_outcome = 'succeeded' then
    if jsonb_typeof(p_input->'livemode') is distinct from 'boolean' or not (p_input->>'livemode')::boolean
      or kma_internal.program_balance_int(p_input, 'amount_minor') is distinct from t.amount_minor
      or upper(coalesce(p_input->>'currency', '')) <> t.currency
      or a.stripe_customer_id is null or p_input->>'customer_id' is distinct from a.stripe_customer_id then
      perform kma_internal.program_fail('topup_mismatch', 'The payment is not the one this top-up asked for');
    end if;
    if t.status not in ('succeeded', 'reversed') then
      begin
        update public.program_topups set
          payment_intent_id = v_intent, status = 'succeeded', failure_code = null, settled_at = v_now, updated_at = v_now,
          lease_token = null, lease_until = null
        where id = t.id returning * into t;
      exception when unique_violation then
        perform kma_internal.program_fail('topup_mismatch', 'This Stripe payment belongs to another top-up');
      end;
      if t.kind = 'fee' then
        -- The monthly fee: KissMyApps' own money, not the merchant's balance.
        update public.program_fee_statements set
          status = 'paid', topup_id = t.id, paid_at = v_now, failure_code = null, retry_at = null, updated_at = v_now
        where id = t.fee_statement_id and status = 'due';
        if v_card->>'payment_method_id' is distinct from a.payment_method_id then
          v_card := null;
        end if;
        update public.program_balance_accounts set
          card_brand = coalesce(v_card->>'brand', card_brand),
          card_last4 = coalesce(v_card->>'last4', card_last4),
          card_exp_month = coalesce((v_card->>'exp_month')::integer, card_exp_month),
          card_exp_year = coalesce((v_card->>'exp_year')::integer, card_exp_year),
          updated_at = v_now
        where id = a.id;
        v_resumed := kma_internal.program_direct_enforce(a.program_id) = 'resumed';
        v_changed := true;
      else
        perform kma_internal.program_balance_post(a.id, 'deposit', t.amount_minor, t.id, null, null);
        -- A deposit's card becomes the saved card. An automatic top-up charged the saved
        -- card: if the merchant has chosen another one since, that choice stays.
        if t.kind = 'auto' and v_card->>'payment_method_id' is distinct from a.payment_method_id then
          v_card := null;
        end if;
        if v_card is not null and a.payment_method_id <> v_card->>'payment_method_id'
          and not kma_internal.program_balance_charging(a.id) then
          v_replaced := a.payment_method_id;
        end if;
        update public.program_balance_accounts set
          topup_failures = 0, topup_retry_at = null, topup_failure_code = null,
          payment_method_id = coalesce(v_card->>'payment_method_id', payment_method_id),
          card_brand = coalesce(v_card->>'brand', card_brand),
          card_last4 = coalesce(v_card->>'last4', card_last4),
          card_exp_month = coalesce((v_card->>'exp_month')::integer, card_exp_month),
          card_exp_year = coalesce((v_card->>'exp_year')::integer, card_exp_year),
          updated_at = v_now
        where id = a.id;
        -- What is owed is paid first, oldest first.
        if kma_internal.program_money_enabled() then
          v_funded := kma_internal.program_commission_fund(a.id);
        end if;
        v_resumed := kma_internal.program_balance_resume(a.id);
        v_changed := true;
      end if;
    end if;
  elsif t.status in ('pending', 'processing') then
    begin
      update public.program_topups set
        payment_intent_id = coalesce(payment_intent_id, v_intent),
        status = v_outcome, failure_code = v_code, settled_at = v_now, updated_at = v_now,
        lease_token = null, lease_until = null
      where id = t.id returning * into t;
    exception when unique_violation then
      perform kma_internal.program_fail('topup_mismatch', 'This Stripe payment belongs to another top-up');
    end;
    if v_outcome = 'failed' and t.kind = 'auto' then
      update public.program_balance_accounts set
        topup_failures = topup_failures + 1, topup_failure_code = v_code,
        topup_retry_at = case topup_failures
          when 0 then v_now + interval '1 day' when 1 then v_now + interval '3 days'
          when 2 then v_now + interval '7 days' end,
        updated_at = v_now
      where id = a.id;
      -- The merchant hears of it in Program activity, with what is waiting on it.
      select count(*) into v_owed from public.program_commissions x
        where x.program_id = a.program_id and x.status = 'owed' and x.currency = a.currency;
      insert into kma_internal.program_notices(workspace_id, reference, label, action)
      values (a.workspace_id, t.id, 'Automatic top-up failed' || case
          when v_owed = 1 then ' · 1 commission is waiting for funds'
          when v_owed > 1 then format(' · %s commissions are waiting for funds', v_owed)
          else '' end, 'balance');
    elsif v_outcome = 'failed' and t.kind = 'fee' then
      update public.program_fee_statements set
        attempts = attempts + 1, failure_code = v_code,
        retry_at = case attempts when 0 then v_now + interval '1 day' when 1 then v_now + interval '3 days'
          when 2 then v_now + interval '7 days' end,
        updated_at = v_now
      where id = t.fee_statement_id and status = 'due';
      insert into kma_internal.program_notices(workspace_id, reference, label, action)
      values (a.workspace_id, t.id, 'The monthly KissMyApps fee could not be charged to your card', 'balance');
    end if;
    v_changed := true;
  end if;

  select * into a from public.program_balance_accounts where id = a.id;
  return kma_internal.program_topup_json(t) || jsonb_build_object(
    'changed', v_changed, 'available_minor', a.available_minor, 'program_resumed', v_resumed,
    'topup_failures', a.topup_failures, 'replaced_payment_method_id', v_replaced, 'commissions_funded', v_funded);
end $$;


-- The definition from 20261116102000_program_balance.sql, where a charge of the monthly fee that is
-- refunded or lost a dispute takes nothing from the balance: its fee statement is marked reversed
-- once the whole charge went back, and is not charged again.
create or replace function public.reverse_program_topup(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_intent text;
  v_reason text;
  v_target bigint;
  v_delta bigint;
  t public.program_topups;
  a public.program_balance_accounts;
  v_paused boolean := false;
  v_now timestamptz := clock_timestamp();
begin
  perform kma_internal.program_balance_keys(p_input,
    array['payment_intent_id', 'reason', 'refunded_minor'], array['payment_intent_id', 'reason']);
  v_intent := p_input->>'payment_intent_id';
  v_reason := p_input->>'reason';
  if v_intent !~ '^pi_[A-Za-z0-9_]{1,252}$' or v_reason not in ('refunded', 'dispute_lost')
    or (v_reason = 'refunded' and kma_internal.program_balance_int(p_input, 'refunded_minor') is null) then
    perform kma_internal.program_fail('invalid_input', 'Check the details and try again');
  end if;
  select * into t from public.program_topups where payment_intent_id = v_intent for no key update;
  if t.id is null then
    return jsonb_build_object('found', false);
  end if;
  select * into a from public.program_balance_accounts where id = t.account_id for no key update;
  -- Only money that was added can be taken back.
  if t.status in ('succeeded', 'reversed') then
    v_target := case when v_reason = 'dispute_lost' then t.amount_minor
      else least(kma_internal.program_balance_int(p_input, 'refunded_minor'), t.amount_minor) end;
    v_delta := v_target - t.reversed_minor;
  end if;
  if coalesce(v_delta, 0) > 0 and t.kind = 'fee' then
    update public.program_topups set
      reversed_minor = v_target, status = case when v_target = amount_minor then 'reversed' else status end,
      updated_at = v_now
    where id = t.id returning * into t;
    if t.status = 'reversed' then
      update public.program_fee_statements set status = 'reversed', updated_at = v_now
      where id = t.fee_statement_id and status = 'paid' and topup_id = t.id;
    end if;
  elsif coalesce(v_delta, 0) > 0 then
    perform kma_internal.program_balance_post(a.id, 'deposit_reversed', -v_delta, t.id, null,
      case when v_reason = 'dispute_lost' then 'Card payment dispute lost' else 'Card payment refunded' end);
    update public.program_topups set
      reversed_minor = v_target, status = case when v_target = amount_minor then 'reversed' else status end,
      updated_at = v_now
    where id = t.id returning * into t;
    v_paused := kma_internal.program_balance_pause(a.id);
  end if;
  select * into a from public.program_balance_accounts where id = a.id;
  return jsonb_build_object('found', true) || kma_internal.program_topup_json(t) || jsonb_build_object(
    'changed', coalesce(v_delta, 0) > 0, 'available_minor', a.available_minor, 'program_paused', v_paused);
end $$;


-- The definition from 20261116102000_program_balance.sql, where a new card is also the merchant
-- acting on a monthly fee that could not be charged: the fee is tried again at once.
create or replace function public.save_program_balance_card(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_account uuid;
  v_card jsonb;
  a public.program_balance_accounts;
  v_changed boolean;
  v_replaced text;
begin
  perform kma_internal.program_balance_keys(p_input,
    array['account_id', 'customer_id', 'card'], array['account_id', 'customer_id', 'card']);
  v_account := kma_internal.workspace_stripe_uuid(p_input->>'account_id');
  v_card := p_input->'card';
  if v_account is null or not kma_internal.program_balance_card_ok(v_card) then
    perform kma_internal.program_fail('invalid_input', 'Check the details and try again');
  end if;
  select * into a from public.program_balance_accounts where id = v_account for no key update;
  if a.id is null then
    perform kma_internal.program_fail('account_not_found', 'Balance account not found', 'P0002');
  end if;
  if a.stripe_customer_id is null or a.stripe_customer_id is distinct from p_input->>'customer_id' then
    perform kma_internal.program_fail('card_mismatch', 'This card belongs to another Stripe customer');
  end if;
  v_changed := a.payment_method_id is distinct from v_card->>'payment_method_id';
  v_replaced := case when v_changed and not kma_internal.program_balance_charging(a.id) then a.payment_method_id end;
  update public.program_balance_accounts set
    payment_method_id = v_card->>'payment_method_id', card_brand = v_card->>'brand', card_last4 = v_card->>'last4',
    card_exp_month = (v_card->>'exp_month')::integer, card_exp_year = (v_card->>'exp_year')::integer,
    topup_failures = 0, topup_retry_at = null, topup_failure_code = null, updated_at = clock_timestamp()
  where id = a.id;
  if v_changed then
    update public.program_fee_statements set attempts = 0, retry_at = null, updated_at = clock_timestamp()
    where program_id = a.program_id and status = 'due' and (attempts > 0 or retry_at is not null);
  end if;
  if v_changed then
    insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, before_data, after_data)
    values (null, 'system', 'program_balance_card_saved', 'program_balance_accounts', a.id,
      jsonb_build_object('card_brand', a.card_brand, 'card_last4', a.card_last4,
        'card_exp_month', a.card_exp_month, 'card_exp_year', a.card_exp_year),
      jsonb_build_object('card_brand', v_card->'brand', 'card_last4', v_card->'last4',
        'card_exp_month', v_card->'exp_month', 'card_exp_year', v_card->'exp_year'));
  end if;
  return jsonb_build_object('account_id', a.id, 'changed', v_changed, 'replaced_payment_method_id', v_replaced);
end $$;


-- The definition from 20261204110000_program_owed_commissions.sql, also handing the worker the
-- monthly fees to charge: a fee statement that is due, of an account with a saved card, with no
-- charge of it open, whose next try has come. At most four failed tries; a new card starts again.
create or replace function public.claim_program_auto_topups(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  c record;
  a public.program_balance_accounts;
  t public.program_topups;
  v_now timestamptz := clock_timestamp();
  v_topups jsonb := '[]'::jsonb;
  v_amount bigint;
  f record;
begin
  select * into c from kma_internal.program_balance_claim_input(p_input);
  if not kma_internal.program_balance_enabled() then
    return jsonb_build_object('topups', v_topups);
  end if;
  for a in
    select b.* from public.program_balance_accounts b
    join public.affiliate_programs p on p.id = b.program_id
    where b.platform_account_id = c.platform and b.auto_topup
      and b.payment_method_id is not null and b.stripe_customer_id is not null
      and b.topup_failures < 4 and (b.topup_retry_at is null or b.topup_retry_at <= v_now)
      and b.currency = p.currency
      -- Commissions waiting for funds are charged for whatever the program's state; a low
      -- balance only while the program can earn.
      and (kma_internal.program_topup_owed_amount(b) is not null
        or (b.available_minor < b.min_balance_minor
          and (p.status = 'live' or (p.status = 'paused' and p.pause_reason = 'balance_empty'))))
      and not exists (select 1 from public.program_topups o where o.account_id = b.id and o.status in ('pending', 'processing'))
      and kma_internal.program_topup_resumes_at(b.id, v_now) is null
    order by b.available_minor - b.min_balance_minor, b.id
    limit c.lot
    for no key update of b skip locked
  loop
    -- Looked at again now that the account is locked: whoever held it may have just
    -- made a top-up, or changed what made the account due.
    select * into a from public.program_balance_accounts where id = a.id;
    v_amount := coalesce(kma_internal.program_topup_owed_amount(a),
      case when a.available_minor < a.min_balance_minor then a.topup_amount_minor end);
    if not a.auto_topup or a.payment_method_id is null or v_amount is null
      or a.topup_failures >= 4 or a.topup_retry_at > v_now
      or exists (select 1 from public.program_topups o where o.account_id = a.id and o.status in ('pending', 'processing'))
      or kma_internal.program_topup_resumes_at(a.id, v_now) is not null then
      continue;
    end if;
    begin
      insert into public.program_topups(account_id, kind, amount_minor, currency, created_at, updated_at, lease_token, lease_until)
      values (a.id, 'auto', v_amount, a.currency, v_now, v_now, gen_random_uuid(),
        v_now + make_interval(secs => c.lease))
      returning * into t;
    exception when unique_violation then
      continue;
    end;
    v_topups := v_topups || jsonb_build_array(kma_internal.program_topup_json(t) || jsonb_build_object('lease_token', t.lease_token));
  end loop;

  -- The monthly fees of programs paid directly.
  for f in
    select s.id, b.id as account_id, s.amount_minor, s.currency from public.program_fee_statements s
    join public.program_balance_accounts b on b.program_id = s.program_id
    where b.platform_account_id = c.platform and s.status = 'due'
      and b.payment_method_id is not null and b.stripe_customer_id is not null and b.currency = s.currency
      and s.attempts < 4 and (s.retry_at is null or s.retry_at <= v_now)
      and not exists (select 1 from public.program_topups o where o.account_id = b.id and o.kind = 'fee'
        and o.status in ('pending', 'processing'))
    order by s.created_at, s.id
    limit c.lot
    for no key update of s skip locked
  loop
    begin
      insert into public.program_topups(account_id, kind, amount_minor, currency, fee_statement_id, created_at, updated_at,
        lease_token, lease_until)
      values (f.account_id, 'fee', f.amount_minor, f.currency, f.id, v_now, v_now, gen_random_uuid(),
        v_now + make_interval(secs => c.lease))
      returning * into t;
    exception when unique_violation then
      continue;
    end;
    v_topups := v_topups || jsonb_build_array(kma_internal.program_topup_json(t) || jsonb_build_object('lease_token', t.lease_token));
  end loop;
  return jsonb_build_object('topups', v_topups);
end $$;


-- The definition from 20261204110000_program_owed_commissions.sql, also calling the worker when a
-- monthly fee can be charged.
create or replace function kma_internal.tick_program_balance_schedule() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_schedule kma_internal.program_balance_schedule;
  v_credential text;
  v_request bigint;
  v_now timestamptz := clock_timestamp();
begin
  if not pg_try_advisory_xact_lock(hashtextextended('kma-program-balance-scheduler', 0)) then
    return jsonb_build_object('status', 'locked');
  end if;
  update kma_internal.program_balance_schedule set last_tick_at = v_now where singleton
    returning * into v_schedule;
  if not v_schedule.enabled then
    return jsonb_build_object('status', 'paused');
  end if;
  if not kma_internal.program_balance_enabled() then
    return jsonb_build_object('status', 'money_disabled');
  end if;
  if v_schedule.last_dispatch_at > v_now - interval '5 minutes'
    and not exists (select 1 from public.program_topups t
      where t.status in ('pending', 'processing') and (t.lease_until is null or t.lease_until < v_now))
    and not exists (select 1 from public.program_commissions c where c.status = 'held' and c.hold_until <= v_now)
    and not exists (select 1 from public.program_balance_accounts b
      join public.affiliate_programs p on p.id = b.program_id
      where b.auto_topup and b.payment_method_id is not null and b.stripe_customer_id is not null
        and b.currency = p.currency and b.available_minor < b.min_balance_minor
        and b.topup_failures < 4 and (b.topup_retry_at is null or b.topup_retry_at <= v_now)
        and (p.status = 'live' or (p.status = 'paused' and p.pause_reason = 'balance_empty'))
        and not exists (select 1 from public.program_topups o where o.account_id = b.id and o.status in ('pending', 'processing')))
    -- Commissions waiting for funds: the balance can pay the oldest, or the card can be charged.
    and not exists (select 1 from public.program_balance_accounts b
      where kma_internal.program_balance_owed_due(b, v_now))
    -- A monthly fee of a program paid directly that can be charged now.
    and not exists (select 1 from public.program_fee_statements s
      join public.program_balance_accounts b on b.program_id = s.program_id
      where s.status = 'due' and b.payment_method_id is not null and b.stripe_customer_id is not null
        and s.attempts < 4 and (s.retry_at is null or s.retry_at <= v_now)
        and not exists (select 1 from public.program_topups o where o.account_id = b.id and o.kind = 'fee'
          and o.status in ('pending', 'processing'))) then
    return jsonb_build_object('status', 'idle');
  end if;
  select decrypted_secret into v_credential from vault.decrypted_secrets where name = 'kma_program_balance_scheduler';
  if v_credential is null or length(v_credential) < 32 then
    return jsonb_build_object('status', 'credential_missing');
  end if;
  v_request := net.http_post(
    url := 'https://mmyruzjemjecqyivhrgr.supabase.co/functions/v1/program-balance-worker',
    body := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-kma-scheduler-secret', v_credential),
    timeout_milliseconds := 80000);
  update kma_internal.program_balance_schedule
    set last_dispatch_at = clock_timestamp(), last_request_id = v_request where singleton;
  return jsonb_build_object('status', 'dispatched');
end $$;


-- The definition from 20261116102000_program_balance.sql, with the fee statements of programs paid
-- directly: how many are due, failing or stopped, and charges of a fee that a statement does not
-- name (a fee charged twice).
create or replace function public.program_balance_health() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'enabled', kma_internal.program_balance_enabled(),
    'schedule', (select to_jsonb(s) - 'last_request_id' - 'singleton' from kma_internal.program_balance_schedule s),
    'accounts', (select jsonb_build_object(
        'total', count(*), 'with_card', count(*) filter (where a.payment_method_id is not null),
        'below_minimum', count(*) filter (where a.auto_topup and a.available_minor < a.min_balance_minor),
        'negative', count(*) filter (where a.available_minor < 0),
        'retrying', count(*) filter (where a.topup_failures between 1 and 3),
        'stopped', count(*) filter (where a.topup_failures >= 4))
      from public.program_balance_accounts a),
    'topups', (select coalesce(jsonb_object_agg(r.label, r.n), '{}'::jsonb)
      from (select t.kind || '_' || t.status as label, count(*) as n from public.program_topups t group by 1) r),
    'open_topups', (select jsonb_build_object(
        'due_for_check', count(*) filter (where t.lease_until is null or t.lease_until < now()),
        'oldest_created_at', min(t.created_at))
      from public.program_topups t where t.status in ('pending', 'processing')),
    'failures', (select coalesce(jsonb_object_agg(r.code, r.n), '{}'::jsonb)
      from (select coalesce(t.failure_code, 'unknown') as code, count(*) as n from public.program_topups t
        where t.status in ('failed', 'canceled') and t.settled_at > now() - interval '30 days' group by 1) r),
    'events', (select jsonb_build_object(
        'unfinished', count(*) filter (where e.processed_at is null),
        'oldest_unfinished_at', min(e.received_at) filter (where e.processed_at is null),
        'outcomes_last_day', (select coalesce(jsonb_object_agg(r.outcome, r.n), '{}'::jsonb)
          from (select o.outcome, count(*) as n from public.program_balance_events o
            where o.processed_at > now() - interval '1 day' group by o.outcome) r))
      from public.program_balance_events e),
    'fee_statements', (select jsonb_build_object(
        'due', count(*) filter (where f.status = 'due'),
        'retrying', count(*) filter (where f.status = 'due' and f.attempts between 1 and 3),
        'stopped', count(*) filter (where f.status = 'due' and f.attempts >= 4),
        'oldest_due_at', min(f.created_at) filter (where f.status = 'due'),
        'paid', count(*) filter (where f.status = 'paid'),
        'reversed', count(*) filter (where f.status = 'reversed'),
        'extra_charges', (select count(*) from public.program_topups t
          join public.program_fee_statements s on s.id = t.fee_statement_id
          where t.kind = 'fee' and t.status = 'succeeded' and s.topup_id is distinct from t.id))
      from public.program_fee_statements f),
    'ledger_mismatches', (select count(*) from public.program_balance_accounts a
      where a.available_minor <> coalesce((select sum(e.amount_minor) from public.program_balance_entries e
        where e.account_id = a.id), 0)))
$$;

-- What creators and merchants read --------------------------------------------------------------

-- The definition from 20261204140000_program_product_rates.sql, counting only what KissMyApps pays:
-- rewards a brand pays directly are left out (partner_program_direct reads them), and the payout
-- account is offered for programs on a balance only.
create or replace function public.partner_program_earnings() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_affiliate uuid := public.current_partner_affiliate_id(true);
  v_platform text := kma_internal.program_payout_platform();
begin
  -- The payout account is offered to a creator who is in a program on the platform.
  if v_platform is not null and not exists (
    select 1 from public.program_balance_accounts b
    join public.affiliate_programs g on g.id = b.program_id and g.payout_method = 'kma_balance'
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
          and x.settlement = 'balance'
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
        where x.program_id = p.id and x.affiliate_id = v_affiliate and x.settlement = 'balance') cm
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
          and x.settlement = 'balance'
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


-- The definition from 20261204110000_program_owed_commissions.sql, where a program paid directly
-- reads its money from what the brand owes: approved is what it owes now, paid what it recorded as
-- paid.
create or replace function kma_internal.program_link_money(p_program uuid, p_affiliate uuid) returns jsonb
language sql stable set search_path = '' as $$
  select case when (select g.payout_method from public.affiliate_programs g where g.id = p_program) = 'merchant_direct'
    then (select jsonb_build_object('pending_minor', cm.pending_minor, 'approved_minor', d.owed_minor, 'paying_minor', 0,
        'paid_minor', d.paid_minor, 'next_release_at', cm.next_release_at, 'payout_method', 'merchant_direct')
      from kma_internal.program_direct_dues(p_program, p_affiliate, now()) d)
    else jsonb_build_object('pending_minor', cm.pending_minor, 'approved_minor', en.approved_minor,
      'paying_minor', en.paying_minor, 'paid_minor', en.paid_minor, 'next_release_at', cm.next_release_at) end
  from (
    select coalesce(sum(x.amount_minor) filter (where x.status in ('owed', 'held')), 0)::bigint as pending_minor,
      min(x.hold_until) filter (where x.status = 'held') as next_release_at
    from public.program_commissions x
    where x.program_id = p_program and x.affiliate_id = p_affiliate) cm
  cross join (
    select greatest(coalesce(sum(e.amount_minor), 0), 0)::bigint as approved_minor,
      coalesce(-sum(e.amount_minor) filter (where e.kind = 'payout' and o.status in ('approved', 'processing')), 0)::bigint
        as paying_minor,
      coalesce(-sum(e.amount_minor) filter (where e.kind = 'payout' and o.status = 'paid'), 0)::bigint as paid_minor
    from public.program_creator_entries e
    left join public.program_payouts o on o.id = e.payout_id
    where e.program_id = p_program and e.affiliate_id = p_affiliate) en
$$;


-- The definition from 20261204110000_program_owed_commissions.sql, saying payment_overdue or
-- fee_unpaid when a program paid directly paused for its brand's late payment.
create or replace function kma_internal.program_links_json(p public.affiliate_programs, p_affiliate uuid) returns jsonb
language plpgsql stable set search_path = '' as $$
declare
  v_zone text := kma_internal.program_link_timezone(p_affiliate);
  v_today date := (now() at time zone v_zone)::date;
  v_from timestamptz := (v_today - 29)::timestamp at time zone v_zone;
  v_to timestamptz := (v_today + 1)::timestamp at time zone v_zone;
  v_working boolean;
begin
  v_working := kma_internal.program_links_live(p) and exists (
    select 1 from public.affiliate_program_members m
    join public.affiliate_links l on l.id = m.main_link_id and l.status = 'active'
    where m.program_id = p.id and m.affiliate_id = p_affiliate and m.status = 'active');
  return (
    select jsonb_build_object(
      'program_id', p.id, 'slug', p.slug, 'name', p.name, 'currency', kma_internal.program_link_currency(p),
      'earn_from', kma_internal.program_link_earn_from(p),
      'working', v_working,
      'paused_reason', case when v_working then null
        when p.status = 'paused' and p.pause_reason = 'balance_empty' then 'balance_empty'
        when p.status = 'paused' and p.pause_reason in ('payment_overdue', 'fee_unpaid') then 'payment_overdue'
        else 'program_paused' end,
      'promo_code', (select kma_internal.program_promo_code_json(p.id, m.id) from public.affiliate_program_members m
        where m.program_id = p.id and m.affiliate_id = p_affiliate),
      'custom_links', count(*) filter (where r.kind = 'custom'),
      'links', coalesce(jsonb_agg(jsonb_build_object(
          'link_id', r.link_id, 'kind', r.kind, 'channel', r.channel, 'name', r.name, 'url', r.url,
          'created_at', r.created_at,
          'clicks', coalesce(t.clicks, 0), 'sales', coalesce(t.sales, 0), 'events', coalesce(t.events, 0),
          'earnings_minor', coalesce(t.earnings_minor, 0),
          'removable', r.kind = 'custom'
            and not exists (select 1 from public.clicks k where k.affiliate_link_id = r.link_id))
        order by r.place), '[]'::jsonb))
    from kma_internal.program_link_rows(p.id, p_affiliate) r
    left join kma_internal.program_link_stats(p.id, p_affiliate, v_from, v_to) t on t.link_id = r.link_id
    where r.status <> 'archived')
    -- Said only while the brand owes commissions it has not funded yet.
    || case when exists (select 1 from public.program_commissions x where x.program_id = p.id and x.status = 'owed')
      then '{"funding_needed":true}'::jsonb else '{}'::jsonb end;
end $$;


-- The definition from 20261204110000_program_owed_commissions.sql, where a program whose creators
-- the merchant pays directly has no balance: the page reads its card and the monthly fee statements
-- instead (direct), and account stays null.
create or replace function kma_internal.program_balance_state(p_workspace uuid, p_role text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare
  p public.affiliate_programs := kma_internal.program_of(p_workspace);
  a public.program_balance_accounts;
  v_settings record;
  v_page jsonb;
  v_held record;
  v_approved bigint;
  v_fees bigint;
  v_deposited bigint;
  v_problem jsonb;
  v_activity jsonb;
  v_pending jsonb;
  v_resumes timestamptz;
  v_owed record;
begin
  select coalesce(s.program_money_enabled, false) as enabled, coalesce(s.program_fee_bps, 1000) as fee_bps,
      coalesce(s.program_min_deposit_minor, 5000) as min_deposit
    into v_settings
    from (select true) one left join public.platform_settings s on s.singleton;
  v_page := jsonb_build_object(
    'enabled', v_settings.enabled, 'can_manage', p_role in ('owner', 'admin'),
    'program', case when p.id is null then null else jsonb_build_object(
      'id', p.id, 'name', p.name, 'status', p.status, 'pause_reason', p.pause_reason, 'currency', p.currency) end,
    'account', null, 'min_deposit_minor', v_settings.min_deposit, 'fee_bps', v_settings.fee_bps,
    'activity', '[]'::jsonb, 'pending_topup', null);
  if p.id is null then
    return v_page;
  end if;
  select * into a from public.program_balance_accounts where program_id = p.id;
  if p.payout_method = 'merchant_direct' then
    return v_page || jsonb_build_object('payout_method', p.payout_method,
      'direct', kma_internal.program_direct_billing_json(p, a));
  end if;
  if a.id is null then
    return v_page;
  end if;

  select coalesce(sum(c.amount_minor + c.fee_minor), 0)::bigint as reserved, coalesce(sum(c.amount_minor), 0)::bigint as pending
    into v_held from public.program_commissions c where c.program_id = p.id and c.status = 'held';
  select count(*) as n, coalesce(sum(c.amount_minor + c.fee_minor), 0)::bigint as amount, min(c.owed_since) as since
    into v_owed from public.program_commissions c where c.program_id = p.id and c.status = 'owed' and c.currency = a.currency;
  select coalesce(sum(e.amount_minor), 0)::bigint into v_approved from public.program_creator_entries e
    where e.program_id = p.id and e.kind in ('commission_approved', 'clawback');
  select coalesce(sum(c.fee_minor), 0)::bigint into v_fees from public.program_commissions c
    where c.program_id = p.id and c.status in ('held', 'approved');
  select coalesce(sum(e.amount_minor), 0)::bigint into v_deposited from public.program_balance_entries e
    where e.account_id = a.id and e.kind in ('deposit', 'deposit_reversed');

  -- The next try is only promised while automatic top-up is on and has tries left.
  if a.topup_failures > 0 then
    v_problem := jsonb_build_object(
      'code', coalesce(a.topup_failure_code, 'payment_failed'),
      'failed_at', (select max(t.settled_at) from public.program_topups t
        where t.account_id = a.id and t.kind = 'auto' and t.status = 'failed'),
      'retry_at', case when a.auto_topup and a.topup_failures < 4 then a.topup_retry_at end);
  end if;

  -- Set while the day's limit on automatic charges holds the next one back.
  v_resumes := kma_internal.program_topup_resumes_at(a.id, clock_timestamp());

  -- Newest first. Entries written in one transaction share created_at; seq keeps them in
  -- the order they were posted. An entry about a reward's commission carries the reward's
  -- label and no sale amount.
  select coalesce(jsonb_agg(x.entry order by x.created_at desc, x.seq desc), '[]'::jsonb) into v_activity
  from (
    select e.created_at, e.seq, jsonb_build_object(
      'id', e.id, 'kind', e.kind, 'amount_minor', e.amount_minor, 'available_after_minor', e.available_after_minor,
      'created_at', e.created_at, 'creator_name', f.public_name, 'sale_amount_minor', s.amount_minor,
      'reward_label', w.reward_label, 'topup_kind', t.kind, 'note', e.note) as entry
    from public.program_balance_entries e
    left join public.program_commissions c on c.id = e.commission_id
    left join public.affiliates f on f.id = c.affiliate_id
    left join public.program_sales s on s.id = c.sale_id
    left join public.program_reward_awards w on w.id = c.award_id
    left join public.program_topups t on t.id = e.topup_id
    where e.account_id = a.id
    order by e.created_at desc, e.seq desc limit 100) x;

  select jsonb_build_object('id', t.id, 'amount_minor', t.amount_minor, 'status', t.status, 'created_at', t.created_at)
    into v_pending
    from public.program_topups t
    where t.account_id = a.id and t.kind = 'deposit' and t.status in ('pending', 'processing')
    order by t.created_at desc, t.id limit 1;

  return v_page || jsonb_build_object(
    'account', jsonb_build_object(
      'currency', a.currency, 'available_minor', a.available_minor, 'reserved_minor', v_held.reserved,
      'creators_pending_minor', v_held.pending, 'creators_approved_minor', v_approved, 'fees_minor', v_fees,
      'deposited_minor', v_deposited,
      'card', case when a.payment_method_id is null then null else jsonb_build_object(
        'brand', a.card_brand, 'last4', a.card_last4, 'exp_month', a.card_exp_month, 'exp_year', a.card_exp_year) end,
      'auto_topup', a.auto_topup, 'min_balance_minor', a.min_balance_minor, 'topup_amount_minor', a.topup_amount_minor,
      'topup_problem', v_problem,
      -- Commissions the balance could not cover yet: commission and fee, and since when.
      'owed', case when v_owed.n > 0 then jsonb_build_object(
        'count', v_owed.n, 'amount_minor', v_owed.amount, 'since', v_owed.since) end,
      'topup_limit', case when a.auto_topup and v_resumes is not null then jsonb_build_object(
        'per_day', kma_internal.program_topup_day_limit(), 'resumes_at', v_resumes) end),
    'activity', v_activity, 'pending_topup', v_pending);
end $$;

-- The merchant's billing page ---------------------------------------------------------------------
-- The card the monthly fee is charged to, the fee statements, and what the next statement holds.
create function kma_internal.program_direct_billing_json(p public.affiliate_programs, a public.program_balance_accounts)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'fee_bps', kma_internal.program_direct_fee_bps(),
    'card_needed', kma_internal.program_direct_fee_bps() > 0,
    'card', case when a.payment_method_id is null then null else jsonb_build_object(
      'brand', a.card_brand, 'last4', a.card_last4, 'exp_month', a.card_exp_month, 'exp_year', a.card_exp_year) end,
    -- The fee of rewards approved and not on a statement yet, and of rewards still in their hold.
    'unbilled_fee_minor', (select coalesce(sum(x.fee_minor), 0)::bigint from public.program_commissions x
      where x.program_id = p.id and x.settlement = 'direct' and x.status = 'approved' and x.fee_statement_id is null),
    'pending_fee_minor', (select coalesce(sum(x.fee_minor), 0)::bigint from public.program_commissions x
      where x.program_id = p.id and x.settlement = 'direct' and x.status = 'held'),
    'next_statement_at', date_trunc('month', now() at time zone 'UTC') at time zone 'UTC' + interval '1 month',
    'statements', coalesce((select jsonb_agg(kma_internal.program_fee_statement_json(f) order by f.period_end desc)
      from (select f.* from public.program_fee_statements f where f.program_id = p.id
        order by f.period_end desc limit 24) f), '[]'::jsonb))
$$;

-- Creators' payment details --------------------------------------------------------------------
create function kma_internal.program_payment_details_json(p_affiliate uuid) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('method', d.method, 'details', d.details, 'updated_at', d.updated_at)
  from public.program_creator_payment_details d where d.affiliate_id = p_affiliate
$$;

create function kma_internal.program_payment_method_ok(p_value jsonb) returns boolean
language sql immutable set search_path = '' as $$
  select jsonb_typeof(p_value) = 'string' and p_value #>> '{}' in ('bank_transfer', 'mobile_money', 'paypal', 'wise', 'other')
$$;

-- A payment as the merchant and the creator read it.
create function kma_internal.program_direct_payment_json(d public.program_direct_payments) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', d.id, 'program_id', d.program_id, 'affiliate_id', d.affiliate_id,
    'creator_name', (select f.public_name from public.affiliates f where f.id = d.affiliate_id),
    'program_name', (select p.name from public.affiliate_programs p where p.id = d.program_id),
    'amount_minor', d.amount_minor, 'currency', d.currency, 'method', d.method, 'reference', d.reference,
    'note', d.note, 'paid_on', d.paid_on, 'status', d.status, 'created_at', d.created_at,
    'confirmed_at', d.confirmed_at, 'reported_at', d.reported_at, 'report_note', d.report_note,
    'reviewed_at', d.reviewed_at, 'review_note', d.review_note, 'withdrawn_at', d.withdrawn_at)
$$;

-- One creator's line on the merchant's page.
create function kma_internal.program_direct_creator_json(p public.affiliate_programs, p_affiliate uuid, p_details boolean,
  p_now timestamptz) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'affiliate_id', f.id, 'name', f.public_name, 'country_code', f.country_code,
    'member_status', (select m.status from public.affiliate_program_members m
      where m.program_id = p.id and m.affiliate_id = f.id),
    'approved_minor', d.approved_minor, 'pending_minor', d.pending_minor, 'paid_minor', d.paid_minor,
    'owed_minor', d.owed_minor, 'due_minor', d.due_minor, 'due_by', d.due_by,
    'overdue_minor', d.overdue_minor, 'overdue_since', d.overdue_since,
    'last_paid_on', (select max(x.paid_on) from public.program_direct_payments x
      where x.program_id = p.id and x.affiliate_id = f.id and x.status in ('sent', 'confirmed', 'reported')),
    'reported', (select count(*) from public.program_direct_payments x
      where x.program_id = p.id and x.affiliate_id = f.id and x.status = 'reported'),
    -- Only an owner or admin, who records payments, reads where to send them.
    'payment_details', case when p_details then kma_internal.program_payment_details_json(f.id) end)
  from public.affiliates f
  cross join lateral kma_internal.program_direct_dues(p.id, f.id, p_now) d
  where f.id = p_affiliate
$$;

-- What the merchant reads: who is owed what, by when, and the payments recorded.
-- Input: {} or {affiliate_id} to list only that creator's payments.
create function public.workspace_program_direct(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id);
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_input jsonb := coalesce(p_input, '{}'::jsonb);
  v_only uuid;
  v_now timestamptz := clock_timestamp();
  v_creators jsonb;
begin
  perform kma_internal.program_member_input(v_input, array['affiliate_id']);
  if v_input ? 'affiliate_id' then
    v_only := kma_internal.workspace_stripe_uuid(v_input->>'affiliate_id');
    if v_only is null then
      perform kma_internal.program_fail('invalid_input', 'affiliate_id must be a UUID');
    end if;
  end if;
  if p.id is null or p.payout_method <> 'merchant_direct' then
    return jsonb_build_object('enabled', kma_internal.program_direct_enabled(), 'can_manage', v_role in ('owner', 'admin'),
      'program', case when p.id is not null then jsonb_build_object('id', p.id, 'name', p.name, 'status', p.status,
        'payout_method', p.payout_method) end,
      'creators', '[]'::jsonb, 'payments', '[]'::jsonb);
  end if;
  select coalesce(jsonb_agg(kma_internal.program_direct_creator_json(p, c.affiliate_id, v_role in ('owner', 'admin'), v_now)
      order by (select f.public_name from public.affiliates f where f.id = c.affiliate_id), c.affiliate_id), '[]'::jsonb)
  into v_creators
  from (select x.affiliate_id from kma_internal.program_direct_creators(p.id) x(affiliate_id)) c;
  return jsonb_build_object(
    'enabled', kma_internal.program_direct_enabled(), 'can_manage', v_role in ('owner', 'admin'),
    'program', jsonb_build_object('id', p.id, 'name', p.name, 'status', p.status, 'pause_reason', p.pause_reason,
      'currency', p.currency, 'payout_method', p.payout_method),
    'rules', jsonb_build_object('deadline_day', 15, 'minimum_payout_minor', kma_internal.program_direct_minimum(p.id),
      'fee_bps', kma_internal.program_direct_fee_bps(), 'hold_days', p.hold_days),
    'next_deadline', kma_internal.program_direct_deadline(kma_internal.program_direct_next_cutoff(v_now)),
    'totals', jsonb_build_object(
      'owed_minor', coalesce((select sum((c->>'owed_minor')::bigint) from jsonb_array_elements(v_creators) c), 0),
      'due_minor', coalesce((select sum((c->>'due_minor')::bigint) from jsonb_array_elements(v_creators) c), 0),
      'overdue_minor', coalesce((select sum((c->>'overdue_minor')::bigint) from jsonb_array_elements(v_creators) c), 0),
      'pending_minor', coalesce((select sum((c->>'pending_minor')::bigint) from jsonb_array_elements(v_creators) c), 0),
      'paid_minor', coalesce((select sum((c->>'paid_minor')::bigint) from jsonb_array_elements(v_creators) c), 0)),
    'creators', v_creators,
    'payments', coalesce((select jsonb_agg(kma_internal.program_direct_payment_json(d) order by d.created_at desc, d.id)
      from (select d.* from public.program_direct_payments d
        where d.program_id = p.id and (v_only is null or d.affiliate_id = v_only)
        order by d.created_at desc, d.id limit 50) d), '[]'::jsonb));
end $$;

-- The merchant records a payment it made to a creator.
-- Input: affiliate_id, amount_minor, paid_on (YYYY-MM-DD), method, and reference and note if any.
-- A payment is at most what the creator is owed now.
create function public.workspace_program_direct_pay(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_affiliate uuid;
  v_amount bigint;
  v_paid_on date;
  v_reference text;
  v_note text;
  v_owed bigint;
  d public.program_direct_payments;
  v_now timestamptz := clock_timestamp();
begin
  perform kma_internal.program_member_input(p_input,
    array['affiliate_id', 'amount_minor', 'paid_on', 'method', 'reference', 'note']);
  if p.id is null or p.payout_method <> 'merchant_direct' then
    perform kma_internal.program_fail('not_direct', 'This program''s creators are paid by KissMyApps');
  end if;
  v_affiliate := kma_internal.workspace_stripe_uuid(p_input->>'affiliate_id');
  if v_affiliate is null then
    perform kma_internal.program_fail('invalid_input', 'affiliate_id must be a UUID');
  end if;
  if jsonb_typeof(p_input->'amount_minor') is distinct from 'number' or p_input->>'amount_minor' !~ '^[0-9]{1,9}$'
    or (p_input->>'amount_minor')::bigint not between 1 and 100000000 then
    perform kma_internal.program_fail('invalid_amount_minor', 'Enter the amount you paid');
  end if;
  v_amount := (p_input->>'amount_minor')::bigint;
  if jsonb_typeof(p_input->'paid_on') is distinct from 'string' or p_input->>'paid_on' !~ '^\d{4}-\d{2}-\d{2}$' then
    perform kma_internal.program_fail('invalid_paid_on', 'Enter the day you paid');
  end if;
  begin
    v_paid_on := (p_input->>'paid_on')::date;
  exception when others then
    perform kma_internal.program_fail('invalid_paid_on', 'Enter the day you paid');
  end;
  -- Today anywhere in the world is at most a day ahead of UTC.
  if v_paid_on > (v_now at time zone 'UTC')::date + 1 or v_paid_on < (v_now at time zone 'UTC')::date - 366 then
    perform kma_internal.program_fail('invalid_paid_on', 'The day you paid must be within the last year');
  end if;
  if not kma_internal.program_payment_method_ok(p_input->'method') then
    perform kma_internal.program_fail('invalid_method', 'Choose how you paid');
  end if;
  if jsonb_typeof(p_input->'reference') not in ('string', 'null') or length(btrim(p_input->>'reference')) > 120 then
    perform kma_internal.program_fail('invalid_reference', 'The reference can be up to 120 characters');
  end if;
  if jsonb_typeof(p_input->'note') not in ('string', 'null') or length(btrim(p_input->>'note')) > 300 then
    perform kma_internal.program_fail('invalid_note', 'The note can be up to 300 characters');
  end if;
  v_reference := nullif(btrim(p_input->>'reference'), '');
  v_note := nullif(btrim(p_input->>'note'), '');

  -- One payment to a creator at a time, so two cannot both fit in what is owed.
  perform pg_advisory_xact_lock(hashtextextended('kma-program-direct-' || p.id::text || '-' || v_affiliate::text, 0));
  select x.owed_minor into v_owed from kma_internal.program_direct_dues(p.id, v_affiliate, v_now) x;
  if not exists (select 1 from kma_internal.program_direct_creators(p.id) c(affiliate_id) where c.affiliate_id = v_affiliate) then
    perform kma_internal.program_fail('not_owed', 'This creator has not earned anything in your program');
  end if;
  if v_amount > v_owed then
    perform kma_internal.program_fail('more_than_owed', 'The amount is more than you owe this creator');
  end if;
  insert into public.program_direct_payments(program_id, affiliate_id, amount_minor, currency, method, reference, note,
    paid_on, created_by, created_at, updated_at)
  values (p.id, v_affiliate, v_amount, p.currency, p_input->>'method', v_reference, v_note, v_paid_on, auth.uid(), v_now, v_now)
  returning * into d;
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, after_data)
  values (auth.uid(), 'system', 'program_direct_payment_recorded', 'program_direct_payments', d.id,
    jsonb_build_object('program_id', p.id, 'affiliate_id', v_affiliate, 'amount_minor', v_amount, 'currency', d.currency,
      'method', d.method, 'paid_on', d.paid_on));
  insert into kma_internal.program_notices(affiliate_id, reference, label, action)
  values (v_affiliate, d.id, format('%s · Payment of %s recorded. Confirm it when it arrives',
    coalesce(p.name, 'Program'), kma_internal.program_money(v_amount, d.currency)), 'earnings');
  perform kma_internal.program_direct_enforce(p.id);
  return public.workspace_program_direct(p_workspace_id, jsonb_build_object('affiliate_id', v_affiliate));
end $$;

-- The merchant takes back a payment it recorded by mistake. A payment the creator confirmed
-- cannot be taken back. Input: payment_id.
create function public.workspace_program_direct_withdraw(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id, 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_id uuid;
  d public.program_direct_payments;
  v_now timestamptz := clock_timestamp();
begin
  perform kma_internal.program_member_input(p_input, array['payment_id']);
  v_id := kma_internal.workspace_stripe_uuid(p_input->>'payment_id');
  select * into d from public.program_direct_payments x where x.id = v_id and x.program_id = p.id for no key update;
  if d.id is null then
    perform kma_internal.program_fail('payment_not_found', 'Payment not found', 'P0002');
  end if;
  if d.status not in ('sent', 'reported') then
    perform kma_internal.program_fail('not_withdrawable', 'Only a payment the creator has not confirmed can be taken back');
  end if;
  update public.program_direct_payments set status = 'withdrawn', withdrawn_at = v_now, withdrawn_by = auth.uid(),
    updated_at = v_now
  where id = d.id returning * into d;
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, after_data)
  values (auth.uid(), 'system', 'program_direct_payment_withdrawn', 'program_direct_payments', d.id,
    jsonb_build_object('program_id', p.id, 'affiliate_id', d.affiliate_id, 'amount_minor', d.amount_minor));
  insert into kma_internal.program_notices(affiliate_id, reference, label, action)
  values (d.affiliate_id, d.id, format('%s · A payment of %s was taken back by the brand',
    coalesce(p.name, 'Program'), kma_internal.program_money(d.amount_minor, d.currency)), 'earnings');
  perform kma_internal.program_direct_enforce(p.id);
  return public.workspace_program_direct(p_workspace_id, jsonb_build_object('affiliate_id', d.affiliate_id));
end $$;

-- What a creator reads -----------------------------------------------------------------------------
-- The programs whose brands pay the signed-in creator directly: what each owes and when it is
-- due, the payments the brands recorded, recent rewards, and the creator's payment details.
create function public.partner_program_direct() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_affiliate uuid := public.current_partner_affiliate_id(true);
  v_now timestamptz := clock_timestamp();
begin
  return jsonb_build_object(
    'programs', coalesce((
      select jsonb_agg(jsonb_build_object(
          'program_id', p.id, 'slug', p.slug, 'name', p.name,
          'brand_name', coalesce((select t.terms->>'brand_name' from public.affiliate_program_terms t
            where t.program_id = p.id and t.version = p.live_terms_version), p.name),
          'currency', p.currency, 'status', p.status, 'pause_reason', p.pause_reason,
          'pending_minor', d.pending_minor, 'approved_minor', d.approved_minor, 'paid_minor', d.paid_minor,
          'owed_minor', d.owed_minor, 'due_minor', d.due_minor, 'due_by', d.due_by,
          'overdue_minor', d.overdue_minor, 'overdue_since', d.overdue_since,
          'minimum_payout_minor', kma_internal.program_direct_minimum(p.id),
          'next_release_at', (select min(x.hold_until) from public.program_commissions x
            where x.program_id = p.id and x.affiliate_id = v_affiliate and x.settlement = 'direct' and x.status = 'held'),
          'rewards', (select count(*) from public.program_commissions x
            where x.program_id = p.id and x.affiliate_id = v_affiliate and x.settlement = 'direct'
              and x.status in ('held', 'approved')))
        order by p.name, p.id)
      from public.affiliate_programs p
      cross join lateral kma_internal.program_direct_dues(p.id, v_affiliate, v_now) d
      where p.payout_method = 'merchant_direct' and p.status <> 'draft' and (
        exists (select 1 from public.affiliate_program_members m where m.program_id = p.id and m.affiliate_id = v_affiliate)
        or v_affiliate in (select c.affiliate_id from kma_internal.program_direct_creators(p.id) c(affiliate_id)))), '[]'::jsonb),
    'payments', coalesce((select jsonb_agg(kma_internal.program_direct_payment_json(d)
        || jsonb_build_object('can_confirm', d.status in ('sent', 'reported'),
          'can_report', d.status = 'sent' and d.reviewed_at is null)
        order by d.created_at desc, d.id)
      from (select d.* from public.program_direct_payments d where d.affiliate_id = v_affiliate
        and d.status <> 'withdrawn' order by d.created_at desc, d.id limit 50) d), '[]'::jsonb),
    'recent', coalesce((select jsonb_agg(jsonb_build_object(
          'id', q.id, 'program_id', q.program_id, 'program_name', q.program_name, 'status', q.status,
          'amount_minor', q.amount_minor, 'earned_minor', q.earned_minor, 'currency', q.currency, 'reward_label', q.reward_label,
          'occurred_at', q.occurred_at, 'hold_until', q.hold_until, 'approved_at', q.approved_at)
        order by q.occurred_at desc, q.id)
      from (select x.id, x.program_id, p.name as program_name, x.status, x.amount_minor, x.earned_minor, x.currency, w.reward_label,
          w.occurred_at, x.hold_until, x.approved_at
        from public.program_commissions x
        join public.program_reward_awards w on w.id = x.award_id
        join public.affiliate_programs p on p.id = x.program_id
        where x.affiliate_id = v_affiliate and x.settlement = 'direct' and x.status in ('held', 'approved', 'reversed')
        order by w.occurred_at desc, x.id limit 50) q), '[]'::jsonb),
    'details', kma_internal.program_payment_details_json(v_affiliate),
    'rules', jsonb_build_object('deadline_day', 15));
end $$;

-- The creator confirms that a payment arrived, or reports that it did not (once, with a note).
-- Input: payment_id, response (confirm or report), note.
create function public.partner_program_direct_respond(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_affiliate uuid := public.current_partner_affiliate_id(true);
  v_id uuid;
  v_note text;
  d public.program_direct_payments;
  p public.affiliate_programs;
  v_now timestamptz := clock_timestamp();
begin
  perform kma_internal.program_member_input(p_input, array['payment_id', 'response', 'note']);
  v_id := kma_internal.workspace_stripe_uuid(p_input->>'payment_id');
  if jsonb_typeof(p_input->'response') is distinct from 'string' or p_input->>'response' not in ('confirm', 'report') then
    perform kma_internal.program_fail('invalid_input', 'response must be confirm or report');
  end if;
  if jsonb_typeof(p_input->'note') not in ('string', 'null') or length(btrim(p_input->>'note')) > 500 then
    perform kma_internal.program_fail('invalid_note', 'The note can be up to 500 characters');
  end if;
  v_note := nullif(btrim(p_input->>'note'), '');
  select * into d from public.program_direct_payments x where x.id = v_id and x.affiliate_id = v_affiliate for no key update;
  if d.id is null then
    perform kma_internal.program_fail('payment_not_found', 'Payment not found', 'P0002');
  end if;
  select * into p from public.affiliate_programs g where g.id = d.program_id;
  if p_input->>'response' = 'confirm' then
    if d.status not in ('sent', 'reported') then
      perform kma_internal.program_fail('not_answerable', 'This payment cannot be confirmed');
    end if;
    update public.program_direct_payments set status = 'confirmed', confirmed_at = v_now, confirmed_by = auth.uid(),
      updated_at = v_now
    where id = d.id returning * into d;
  else
    if d.status <> 'sent' or d.reviewed_at is not null then
      perform kma_internal.program_fail('not_answerable', 'This payment cannot be reported again');
    end if;
    if v_note is null then
      perform kma_internal.program_fail('invalid_note', 'Say what happened');
    end if;
    update public.program_direct_payments set status = 'reported', reported_at = v_now, reported_by = auth.uid(),
      report_note = v_note, updated_at = v_now
    where id = d.id returning * into d;
    insert into kma_internal.program_notices(workspace_id, reference, label, action)
    values (p.workspace_id, d.id, format('%s says a payment of %s did not arrive',
      (select f.public_name from public.affiliates f where f.id = d.affiliate_id),
      kma_internal.program_money(d.amount_minor, d.currency)), 'payments');
  end if;
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, after_data)
  values (auth.uid(), 'affiliate', case when d.status = 'confirmed' then 'program_direct_payment_confirmed'
      else 'program_direct_payment_reported' end, 'program_direct_payments', d.id,
    jsonb_build_object('program_id', d.program_id, 'affiliate_id', d.affiliate_id, 'note', v_note));
  return public.partner_program_direct();
end $$;

-- The creator saves where brands that pay directly send money, or removes it (details null).
-- Input: method, details.
create function public.partner_save_payment_details(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_affiliate uuid := public.current_partner_affiliate_id(true);
  v_now timestamptz := clock_timestamp();
begin
  perform kma_internal.program_member_input(p_input, array['method', 'details']);
  if jsonb_typeof(p_input->'details') = 'null' or not p_input ? 'details' then
    delete from public.program_creator_payment_details where affiliate_id = v_affiliate;
  else
    if not kma_internal.program_payment_method_ok(p_input->'method') then
      perform kma_internal.program_fail('invalid_method', 'Choose how brands should pay you');
    end if;
    if jsonb_typeof(p_input->'details') <> 'string' or length(btrim(p_input->>'details')) not between 1 and 1000 then
      perform kma_internal.program_fail('invalid_details', 'Enter your payment details, up to 1,000 characters');
    end if;
    insert into public.program_creator_payment_details(affiliate_id, method, details, updated_by, created_at, updated_at)
    values (v_affiliate, p_input->>'method', btrim(p_input->>'details'), auth.uid(), v_now, v_now)
    on conflict (affiliate_id) do update set method = excluded.method, details = excluded.details,
      updated_by = excluded.updated_by, updated_at = excluded.updated_at;
  end if;
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id)
  values (auth.uid(), 'affiliate', 'program_payment_details_saved', 'program_creator_payment_details', v_affiliate);
  return jsonb_build_object('details', kma_internal.program_payment_details_json(v_affiliate));
end $$;

-- What KissMyApps reads and decides ------------------------------------------------------------------
create function kma_internal.program_direct_admin_json() returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'enabled', coalesce(s.program_direct_enabled, false),
    'money_enabled', coalesce(s.program_money_enabled, false),
    'fee_bps', coalesce(s.program_direct_fee_bps, 1000),
    'updated_at', s.updated_at,
    'programs', (select count(*) from public.affiliate_programs p
      where p.payout_method = 'merchant_direct' and p.status in ('live', 'paused')),
    'paused_overdue', (select count(*) from public.affiliate_programs p
      where p.payout_method = 'merchant_direct' and p.status = 'paused' and p.pause_reason = 'payment_overdue'),
    'paused_fee', (select count(*) from public.affiliate_programs p
      where p.payout_method = 'merchant_direct' and p.status = 'paused' and p.pause_reason = 'fee_unpaid'),
    'fees_due_minor_by_currency', (select coalesce(jsonb_object_agg(x.currency, x.total), '{}'::jsonb)
      from (select f.currency, sum(f.amount_minor)::bigint as total from public.program_fee_statements f
        where f.status = 'due' group by f.currency) x),
    'reports', coalesce((select jsonb_agg(kma_internal.program_direct_payment_json(d)
        || jsonb_build_object('workspace_name', (select w.name from public.analytics_workspaces w
          join public.affiliate_programs p on p.workspace_id = w.id where p.id = d.program_id))
        order by d.reported_at, d.id)
      from (select d.* from public.program_direct_payments d where d.status = 'reported'
        order by d.reported_at, d.id limit 100) d), '[]'::jsonb))
  from (select true as present) one
  left join public.platform_settings s on s.singleton
$$;

create function public.get_admin_program_direct() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.uid() is null then
    raise exception 'authentication is required' using errcode = '28000';
  end if;
  if not public.current_user_is_admin(array['owner', 'operations', 'finance', 'analyst']::text[]) then
    raise exception 'admin role cannot view direct payouts' using errcode = '42501';
  end if;
  return kma_internal.program_direct_admin_json();
end $$;

-- The owner switches direct payment for merchants on or off, or changes its monthly fee. A key
-- that is left out keeps its value. expected_updated_at is the updated_at that was read.
create function public.configure_admin_program_direct(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_keys constant text[] := array['enabled', 'fee_bps', 'expected_updated_at'];
  v_expected timestamptz;
  v_before public.platform_settings;
  v_saved public.platform_settings;
begin
  perform public.assert_admin_password(array['owner']::text[], 'configure direct payouts');
  if p_input is null or jsonb_typeof(p_input) <> 'object'
    or exists (select 1 from jsonb_object_keys(p_input) k where k <> all(v_keys))
    or not p_input ? 'expected_updated_at' then
    perform kma_internal.program_fail('invalid_input', 'Send expected_updated_at with enabled or fee_bps');
  end if;
  if p_input ? 'enabled' and jsonb_typeof(p_input->'enabled') <> 'boolean' then
    perform kma_internal.program_fail('invalid_enabled', 'enabled must be true or false');
  end if;
  if p_input ? 'fee_bps' and (jsonb_typeof(p_input->'fee_bps') <> 'number' or p_input->>'fee_bps' !~ '^[0-9]{1,4}$'
    or (p_input->>'fee_bps')::integer > 5000) then
    perform kma_internal.program_fail('invalid_fee_bps', 'The fee must be between 0% and 50%');
  end if;
  if jsonb_typeof(p_input->'expected_updated_at') not in ('string', 'null') then
    perform kma_internal.program_fail('invalid_expected_updated_at', 'expected_updated_at must be a timestamp or null');
  end if;
  if jsonb_typeof(p_input->'expected_updated_at') = 'string' then
    begin
      v_expected := (p_input->>'expected_updated_at')::timestamptz;
    exception when invalid_datetime_format or datetime_field_overflow then
      perform kma_internal.program_fail('invalid_expected_updated_at', 'expected_updated_at must be a timestamp or null');
    end;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('platform-tracking-configuration', 0));
  select * into v_before from public.platform_settings s where s.singleton for update;
  if not found then
    perform kma_internal.program_fail('settings_missing', 'Set up program money first', '40001');
  end if;
  if v_expected is null or v_before.updated_at is distinct from v_expected then
    perform kma_internal.program_fail('settings_changed', 'platform settings changed; reload before saving', '40001');
  end if;
  update public.platform_settings set
    program_direct_enabled = coalesce((p_input->>'enabled')::boolean, program_direct_enabled),
    program_direct_fee_bps = coalesce((p_input->>'fee_bps')::integer, program_direct_fee_bps)
  where singleton returning * into v_saved;
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, before_data, after_data)
  values (auth.uid(), 'admin', 'program_direct_configured', 'platform_settings',
    jsonb_build_object('enabled', v_before.program_direct_enabled, 'fee_bps', v_before.program_direct_fee_bps),
    jsonb_build_object('enabled', v_saved.program_direct_enabled, 'fee_bps', v_saved.program_direct_fee_bps));
  return kma_internal.program_direct_admin_json();
end $$;

-- KissMyApps looks at a payment a creator reported: keep it (it stands as paid) or void it (it
-- no longer counts, and the amount is owed again). Input: payment_id, decision, note.
create function public.review_admin_program_direct_payment(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_id uuid;
  v_note text;
  d public.program_direct_payments;
  p public.affiliate_programs;
  v_now timestamptz := clock_timestamp();
begin
  perform public.assert_admin_password(array['owner', 'operations']::text[], 'review direct payments');
  perform kma_internal.program_member_input(p_input, array['payment_id', 'decision', 'note']);
  v_id := kma_internal.workspace_stripe_uuid(p_input->>'payment_id');
  if jsonb_typeof(p_input->'decision') is distinct from 'string' or p_input->>'decision' not in ('keep', 'void') then
    perform kma_internal.program_fail('invalid_decision', 'Choose keep or void');
  end if;
  if jsonb_typeof(p_input->'note') not in ('string', 'null') or length(btrim(p_input->>'note')) > 500 then
    perform kma_internal.program_fail('invalid_note', 'The note can be up to 500 characters');
  end if;
  v_note := nullif(btrim(p_input->>'note'), '');
  select * into d from public.program_direct_payments x where x.id = v_id for no key update;
  if d.id is null then
    perform kma_internal.program_fail('payment_not_found', 'Payment not found', 'P0002');
  end if;
  if d.status <> 'reported' then
    perform kma_internal.program_fail('not_reported', 'Only a reported payment can be reviewed');
  end if;
  select * into p from public.affiliate_programs g where g.id = d.program_id;
  update public.program_direct_payments set
    status = case when p_input->>'decision' = 'void' then 'voided' else 'sent' end,
    reviewed_at = v_now, reviewed_by = auth.uid(), review_note = v_note, updated_at = v_now
  where id = d.id returning * into d;
  insert into public.audit_logs(actor_user_id, actor_type, action, target_table, target_id, reason, after_data)
  values (auth.uid(), 'admin', case when d.status = 'voided' then 'program_direct_payment_voided'
      else 'program_direct_payment_kept' end, 'program_direct_payments', d.id, v_note,
    jsonb_build_object('program_id', d.program_id, 'affiliate_id', d.affiliate_id, 'amount_minor', d.amount_minor));
  insert into kma_internal.program_notices(workspace_id, reference, label, action)
  values (p.workspace_id, d.id, case when d.status = 'voided'
      then format('KissMyApps found a payment of %s was not received. It is owed again',
        kma_internal.program_money(d.amount_minor, d.currency))
      else format('KissMyApps kept a payment of %s as paid', kma_internal.program_money(d.amount_minor, d.currency)) end,
    'payments');
  insert into kma_internal.program_notices(affiliate_id, reference, label, action)
  values (d.affiliate_id, d.id, case when d.status = 'voided'
      then format('%s · KissMyApps agreed the payment of %s did not arrive. It is owed to you again',
        coalesce(p.name, 'Program'), kma_internal.program_money(d.amount_minor, d.currency))
      else format('%s · KissMyApps looked at your report and kept the payment of %s as paid',
        coalesce(p.name, 'Program'), kma_internal.program_money(d.amount_minor, d.currency)) end,
    'earnings');
  perform kma_internal.program_direct_enforce(p.id);
  return kma_internal.program_direct_admin_json();
end $$;

-- Who may call what ------------------------------------------------------------------------

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as signature from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'kma_internal' and p.proname like 'program\_%'
  loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role', f.signature);
  end loop;
end $$;

revoke all on function
  public.workspace_program_direct(uuid, jsonb),
  public.workspace_program_direct_pay(uuid, jsonb),
  public.workspace_program_direct_withdraw(uuid, jsonb),
  public.partner_program_direct(),
  public.partner_program_direct_respond(jsonb),
  public.partner_save_payment_details(jsonb),
  public.get_admin_program_direct(),
  public.configure_admin_program_direct(jsonb),
  public.review_admin_program_direct_payment(jsonb)
from public, anon, authenticated, service_role;
grant execute on function
  public.workspace_program_direct(uuid, jsonb),
  public.workspace_program_direct_pay(uuid, jsonb),
  public.workspace_program_direct_withdraw(uuid, jsonb),
  public.partner_program_direct(),
  public.partner_program_direct_respond(jsonb),
  public.partner_save_payment_details(jsonb),
  public.get_admin_program_direct(),
  public.configure_admin_program_direct(jsonb),
  public.review_admin_program_direct_payment(jsonb)
to authenticated;

commit;
