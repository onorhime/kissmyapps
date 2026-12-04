-- Owed commissions.
-- Until now a sale (or a reward) whose commission the merchant's balance could not cover earned
-- nothing (not_earned, balance_empty) and the program paused. The program agreement says the
-- merchant owes it, and the owner decided (Dec 4 2026) to keep it owed and collect it:
--   * The commission is recorded as owed (status owed, owed_since): worked out as usual, with
--     nothing set aside yet. The program stays live: a short balance no longer pauses it (a
--     merchant's own pause, a Stripe disconnect and a deposit taken back still do).
--   * The saved card is charged at once by the automatic top-up, for what the owed commissions
--     need beyond the balance plus the minimum balance, or the usual top-up amount when that is
--     more, within the existing limit of 5 charges a day. A declined card is tried again after
--     1, 3 and 7 days as before, and the merchant gets a notice in Program activity.
--   * Without a card (or with automatic top-up off) the next deposit pays them.
--   * Money that lands sets owed commissions aside oldest first (kma_internal.program_commission_fund);
--     a new commission waits behind older owed ones. Each one's hold is still counted from the
--     payment, so one whose hold has passed is approved on the next tick.
--   * A refund lowers what is owed, a full refund ends it (reversed); a sale moved to another
--     creator is judged again. An owed reward can be rejected.
--   * Commissions owed for more than 7 days are listed under exceptions.
--   * The merchant sees owed commissions as "funding needed" on the sales list and their total
--     on the Balance page. Creators count them as pending and see each one as waiting for the
--     brand's funds; the program is left out of the marketplace meanwhile, and its line on a
--     creator's Links page says funding_needed (its links keep crediting).
-- Commissions that earned nothing for a short balance before this change, on a program that is
-- live now, become owed (from when they were judged).
begin;

-- Storage -------------------------------------------------------------------------------------
alter table public.program_commissions drop constraint program_commissions_status_check;
alter table public.program_commissions add constraint program_commissions_status_check
  check (status in ('not_earned', 'owed', 'held', 'approved', 'reversed'));
-- When the commission started waiting for funds. Kept after it is paid, for the record.
alter table public.program_commissions add column owed_since timestamptz,
  add constraint program_commission_owed check (status <> 'owed' or owed_since is not null);
-- The queue of a program's owed commissions, oldest first.
create index program_commissions_owed on public.program_commissions(program_id, owed_since, created_at, id)
  where status = 'owed';

-- Helpers -------------------------------------------------------------------------------------

-- What a program's owed commissions in a currency need: commission and fee together.
create function kma_internal.program_owed_minor(p_program uuid, p_currency text) returns bigint
language sql stable set search_path = '' as $$
  select coalesce(sum(x.amount_minor + x.fee_minor), 0)::bigint from public.program_commissions x
  where x.program_id = p_program and x.status = 'owed' and x.currency = p_currency
$$;

-- What an automatic top-up charges for owed commissions: what they need beyond the balance plus
-- the minimum balance, or the usual top-up amount when that is more, and never more than one
-- card payment can be. Null when the balance already holds what is owed.
create function kma_internal.program_topup_owed_amount(b public.program_balance_accounts) returns bigint
language sql stable set search_path = '' as $$
  select case when o.owed > b.available_minor then
      least(greatest(b.topup_amount_minor, o.owed - b.available_minor + b.min_balance_minor), 99999999) end
  from (select kma_internal.program_owed_minor(b.program_id, b.currency) as owed) o
$$;

-- Whether the balance worker has something to do for an account's owed commissions now: the
-- balance can pay the oldest, or the saved card can be charged for them.
create function kma_internal.program_balance_owed_due(b public.program_balance_accounts, p_now timestamptz)
returns boolean language sql stable set search_path = '' as $$
  select coalesce((select x.amount_minor + x.fee_minor <= b.available_minor from public.program_commissions x
      where x.program_id = b.program_id and x.status = 'owed' and x.currency = b.currency
      order by x.owed_since, x.created_at, x.id limit 1), false)
    or (b.auto_topup and b.payment_method_id is not null and b.stripe_customer_id is not null
      and b.topup_failures < 4 and (b.topup_retry_at is null or b.topup_retry_at <= p_now)
      and kma_internal.program_topup_owed_amount(b) is not null
      and b.currency = (select p.currency from public.affiliate_programs p where p.id = b.program_id)
      and not exists (select 1 from public.program_topups o where o.account_id = b.id and o.status in ('pending', 'processing'))
      and kma_internal.program_topup_resumes_at(b.id, p_now) is null)
$$;

-- Pays a program's owed commissions from its balance, oldest first, while the balance covers the
-- next one: commission and fee are set aside together and the commission is held, with the hold
-- it was given from its payment. Stops at the first one the balance cannot cover, or that another
-- transaction is working on (the next tick goes on from there), so none jumps the queue. Only
-- commissions in the balance's currency are paid (one in another currency cannot be, and is listed
-- under exceptions once it has waited 7 days). Returns how many were paid. Locks: the balance
-- account, then each commission (without waiting).
create function kma_internal.program_commission_fund(p_account uuid) returns integer
language plpgsql volatile set search_path = '' as $$
declare
  a public.program_balance_accounts;
  c public.program_commissions;
  r record;
  v_funded integer := 0;
  v_now timestamptz := clock_timestamp();
begin
  select * into a from public.program_balance_accounts b where b.id = p_account for no key update;
  if a.id is null then
    return 0;
  end if;
  for r in
    select x.id from public.program_commissions x
    where x.program_id = a.program_id and x.status = 'owed' and x.currency = a.currency
    order by x.owed_since, x.created_at, x.id
  loop
    select * into c from public.program_commissions x where x.id = r.id for no key update skip locked;
    if c.id is null then
      exit;
    end if;
    if c.status <> 'owed' then
      continue;
    end if;
    if c.currency <> a.currency or a.available_minor < c.amount_minor + c.fee_minor then
      exit;
    end if;
    perform kma_internal.program_balance_post(a.id, 'commission_reserved', -c.amount_minor, null, c.id);
    if c.fee_minor > 0 then
      perform kma_internal.program_balance_post(a.id, 'fee_reserved', -c.fee_minor, null, c.id);
    end if;
    update public.program_commissions set status = 'held', updated_at = v_now where id = c.id;
    if c.sale_id is not null then
      perform kma_internal.program_commission_check(c.sale_id);
    else
      perform kma_internal.program_reward_commission_check(c.id);
    end if;
    select * into a from public.program_balance_accounts b where b.id = a.id;
    v_funded := v_funded + 1;
  end loop;
  return v_funded;
end $$;

-- The definition from 20261121102000_program_store_sales.sql: a program with no balance account no longer makes
-- a sale earn nothing (balance_empty); what the sale earns is owed instead.
create or replace function kma_internal.program_commission_decide(p_sale public.program_sales, p_refunded_minor bigint)
returns public.program_commissions language plpgsql volatile set search_path = '' as $$
declare
  c public.program_commissions;
  v_member public.affiliate_program_members;
  v_terms jsonb;
  v_first_paid_at timestamptz;
  v_account public.program_balance_accounts;
  v_status text;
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

-- The definition from 20261116101000_program_commissions.sql: when the balance cannot cover a commission, or older
-- commissions are still waiting for funds, the commission is owed instead of earning nothing,
-- and the program no longer pauses.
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
      earned_minor, amount_minor, fee_earned_minor, fee_minor, hold_until)
    values (
      c.sale_id, c.program_id, c.member_id, c.affiliate_id, c.terms_version, c.status, c.reason, c.currency,
      c.basis_minor, c.commission_type, c.commission_rate_bps, c.commission_fixed_minor, c.fee_bps,
      c.earned_minor, c.amount_minor, c.fee_earned_minor, c.fee_minor, c.hold_until)
    returning id into v_id;
  else
    update public.program_commissions set
      member_id = c.member_id, affiliate_id = c.affiliate_id, terms_version = c.terms_version,
      status = c.status, reason = c.reason, currency = c.currency,
      basis_minor = c.basis_minor, commission_type = c.commission_type,
      commission_rate_bps = c.commission_rate_bps, commission_fixed_minor = c.commission_fixed_minor,
      fee_bps = c.fee_bps, earned_minor = c.earned_minor, amount_minor = c.amount_minor,
      fee_earned_minor = c.fee_earned_minor, fee_minor = c.fee_minor, hold_until = c.hold_until,
      approved_at = null, reversed_at = null, owed_since = null, updated_at = clock_timestamp()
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

-- The definition from 20261122104000_program_refund_recovery.sql, with an owed commission: a sale moved to
-- another creator is judged again, a refund lowers what is owed. No balance entry is written.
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
    -- Final, except a sale nobody was credited for that now has a creator.
    if c.reason = 'no_creator' and v_sale.affiliate_id is not null then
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

-- The definition from 20261122104000_program_refund_recovery.sql: an owed commission has nothing set aside, so
-- its balance entries add up to zero.
create or replace function kma_internal.program_commission_check(p_sale_id uuid) returns void
language plpgsql volatile set search_path = '' as $$
declare
  c public.program_commissions;
  v_balance bigint;
  v_creator bigint;
begin
  select * into c from public.program_commissions x where x.sale_id = p_sale_id;
  if not found then
    return;
  end if;
  select coalesce(sum(e.amount_minor), 0) into v_balance
  from public.program_balance_entries e where e.commission_id = c.id;
  select coalesce(sum(e.amount_minor), 0) into v_creator
  from public.program_creator_entries e where e.commission_id = c.id;
  if v_balance <> (case when c.status = 'owed' then 0 else -(c.amount_minor + c.fee_minor + c.recovery_due_minor) end)
    or v_creator <> (case when c.status = 'approved' then c.amount_minor else 0 end) then
    raise exception 'Commission % does not agree with its entries', c.id
      using errcode = 'P0001', detail = 'commission_out_of_balance';
  end if;
end $$;

-- The definition from 20261122104000_program_refund_recovery.sql, the same for a reward: an owed reward is
-- earned and has nothing set aside.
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
  if v_balance <> (case when c.status = 'owed' then 0 else -(c.amount_minor + c.fee_minor + c.recovery_due_minor) end)
    or v_creator <> (case when c.status = 'approved' then c.amount_minor else 0 end)
    or a.status is distinct from (case when c.status in ('owed', 'held', 'approved') then 'earned'
      when c.status = 'reversed' then 'rejected' end)
    or (c.status in ('owed', 'held', 'approved') and c.amount_minor <> a.amount_minor)
    or c.program_id <> a.program_id or c.affiliate_id <> a.affiliate_id then
    raise exception 'Reward commission % does not agree with its entries', c.id
      using errcode = 'P0001', detail = 'commission_out_of_balance';
  end if;
end $$;

-- The definition from 20261122104000_program_refund_recovery.sql, with owed rewards in the ledger check.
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
      where case when c.status = 'owed' then 0 else -(c.amount_minor + c.fee_minor + c.recovery_due_minor) end <> coalesce((select sum(e.amount_minor)
          from public.program_balance_entries e where e.commission_id = c.id), 0)
        or (case when c.status = 'approved' then c.amount_minor else 0 end) <> coalesce((select sum(e.amount_minor)
          from public.program_creator_entries e where e.commission_id = c.id), 0)
        or a.status is distinct from (case when c.status in ('owed', 'held', 'approved') then 'earned'
          when c.status = 'reversed' then 'rejected' end))
      + (select count(*) from public.program_reward_awards a
        where a.status <> 'not_earned' and not exists (select 1 from public.program_commissions c where c.award_id = a.id)))
$$;

-- The definition from 20261120102000_program_app_installs.sql: a reward the balance cannot cover is earned
-- and owed (like a sale's commission) instead of earning nothing, and the program no longer
-- pauses.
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

-- The definition from 20261119102000_program_reward_engine.sql: an owed reward can be rejected too.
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
    -- An owed reward had nothing set aside: there is nothing to give back.
    if c.status = 'held' then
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

-- The definition from 20261116101000_program_commissions.sql, which first sets aside owed commissions
-- where the balance can now pay them. Output gains "funded" when it paid any.
create or replace function public.program_commissions_tick(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_input jsonb := coalesce(p_input, '{}'::jsonb);
  v_limit integer;
  v_now timestamptz := clock_timestamp();
  v_approved integer := 0;
  v_funded integer := 0;
  v_retried integer := 0;
  v_remaining bigint;
  v_sale public.program_sales;
  c public.program_commissions;
  v_account uuid;
  v_code text;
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
    return jsonb_build_object('approved', 0, 'retried', 0, 'remaining', 0);
  end if;

  for r in
    select t.sale_id from public.program_commission_retries t
    where t.next_attempt_at <= v_now
    order by t.next_attempt_at, t.sale_id limit v_limit
  loop
    -- The sale first, like every other path. A sale that is being written right now is
    -- synced by its own transaction.
    perform 1 from public.program_sales s where s.id = r.sale_id for no key update skip locked;
    if not found then
      continue;
    end if;
    perform 1 from public.program_commission_retries t
    where t.sale_id = r.sale_id and t.next_attempt_at <= v_now for no key update;
    if not found then
      continue;
    end if;
    perform kma_internal.program_commission_sync(r.sale_id);
    v_retried := v_retried + 1;
  end loop;

  -- Money that arrived or came back (a refund inside the hold) pays what is owed, oldest
  -- first, before anything else is approved.
  for r in
    select distinct b.id from public.program_balance_accounts b
    join public.program_commissions x on x.program_id = b.program_id and x.status = 'owed' and x.currency = b.currency
    where b.available_minor > 0
  loop
    begin
      v_funded := v_funded + kma_internal.program_commission_fund(r.id);
    exception when others then
      -- Undone for this account; the next tick tries again.
      null;
    end;
  end loop;

  for r in
    select x.id, x.sale_id from public.program_commissions x
    join public.program_sales s on s.id = x.sale_id
    where x.status = 'held' and x.hold_until <= v_now
      and (s.status <> 'disputed' or exists (select 1 from public.program_sale_events e
        where e.sale_id = s.id and e.kind = 'dispute' and e.state = 'lost'))
    order by x.hold_until, x.id limit v_limit
  loop
    begin
      select * into v_sale from public.program_sales s where s.id = r.sale_id for no key update skip locked;
      if not found then
        continue;
      end if;
      perform kma_internal.program_commission_apply(r.sale_id);
      select * into c from public.program_commissions x where x.id = r.id for no key update;
      if c.status = 'held' and c.hold_until <= clock_timestamp()
        and not kma_internal.program_commission_disputed(v_sale) then
        if c.amount_minor = 0 then
          -- Nothing is left of it: it goes back to the merchant instead.
          if c.fee_minor > 0 then
            select a.id into v_account from public.program_balance_accounts a where a.program_id = c.program_id;
            perform kma_internal.program_balance_post(v_account, 'fee_returned', c.fee_minor, null, c.id);
          end if;
          update public.program_commissions set
            status = 'reversed', fee_minor = 0, reversed_at = v_now, updated_at = v_now
          where id = c.id;
        else
          update public.program_commissions set status = 'approved', approved_at = v_now, updated_at = v_now
          where id = c.id;
          insert into public.program_creator_entries(affiliate_id, program_id, currency, kind, amount_minor, commission_id)
          values (c.affiliate_id, c.program_id, c.currency, 'commission_approved', c.amount_minor, c.id);
          v_approved := v_approved + 1;
        end if;
        perform kma_internal.program_commission_check(r.sale_id);
      end if;
    exception when others then
      -- Everything done for this sale is undone; the others go on.
      get stacked diagnostics v_code = returned_sqlstate;
      perform kma_internal.program_commission_retry(r.sale_id, v_code);
    end;
  end loop;

  v_now := clock_timestamp();
  select (select count(*) from public.program_commissions x
      join public.program_sales s on s.id = x.sale_id
      where x.status = 'held' and x.hold_until <= v_now and s.status <> 'disputed')
    + (select count(*) from public.program_commission_retries t where t.next_attempt_at <= v_now)
    into v_remaining;
  return jsonb_build_object('approved', v_approved, 'retried', v_retried, 'remaining', v_remaining)
    || case when v_funded > 0 then jsonb_build_object('funded', v_funded) else '{}'::jsonb end;
end $$;

-- The definition from 20261116102000_program_balance.sql: money that lands pays owed commissions first, and a
-- failed automatic top-up leaves the merchant a notice.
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
    end if;
    v_changed := true;
  end if;

  select * into a from public.program_balance_accounts where id = a.id;
  return kma_internal.program_topup_json(t) || jsonb_build_object(
    'changed', v_changed, 'available_minor', a.available_minor, 'program_resumed', v_resumed,
    'topup_failures', a.topup_failures, 'replaced_payment_method_id', v_replaced, 'commissions_funded', v_funded);
end $$;

-- The definition from 20261116102000_program_balance.sql: an account with commissions waiting for funds is
-- charged at once, for what they need when that is more than the usual top-up amount.
create or replace function public.claim_program_auto_topups(p_input jsonb) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  c record;
  a public.program_balance_accounts;
  t public.program_topups;
  v_now timestamptz := clock_timestamp();
  v_topups jsonb := '[]'::jsonb;
  v_amount bigint;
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
  return jsonb_build_object('topups', v_topups);
end $$;

-- The definition from 20261116102000_program_balance.sql: the worker is also called when owed commissions
-- can be paid or charged for.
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
      where kma_internal.program_balance_owed_due(b, v_now)) then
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

-- The definition from 20261204100000_program_tag_window.sql, with commissions owed for more than 7 days listed
-- under exceptions.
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
  union all
  select c.id,c.owed_since,p.name,'Commission waiting for funds for more than 7 days',coalesce(s.store_transaction_id,s.payment_intent_id,c.award_id::text,c.id::text)
  from public.program_commissions c join public.affiliate_programs p on p.id=c.program_id left join public.program_sales s on s.id=c.sale_id
  where p_kind='exceptions' and (p_workspace is null or p.workspace_id=p_workspace) and c.status='owed' and c.owed_since<now()-interval '7 days'
 ), page as materialized(select * from entries e where (p_before_at is null or (e.created_at,e.id)<(p_before_at,p_before_id))
   and (coalesce(trim(p_search),'')='' or position(lower(trim(p_search)) in lower(concat_ws(' ',e.program,e.label,e.reference)))>0)
   order by e.created_at desc,e.id desc limit 51), visible as(select * from page order by created_at desc,id desc limit 50)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(v) order by v.created_at desc,v.id desc) from visible v),'[]'::jsonb),'more',(select count(*)>50 from page)));
end $$;

-- The definition from 20261121102000_program_store_sales.sql: an owed commission is shown as funding_needed and
-- counts in the totals.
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

-- The definition from 20261122105000_merchant_creator_reconciliation.sql: owed commissions count with the rest.
create or replace function public.partner_program_performance(p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_affiliate uuid := kma_internal.program_creator(false);
  v_days integer;
  v_zone text;
  v_today date;
  v_start date;
  v_from timestamptz;
  v_to timestamptz;
  v_programs public.affiliate_programs[];
  p public.affiliate_programs;
  v_answer jsonb;
begin
  perform kma_internal.program_member_input(p_input, array['slug', 'days']);
  if jsonb_typeof(p_input->'days') is distinct from 'number' or p_input->>'days' not in ('7', '30', '90') then
    perform kma_internal.program_fail('invalid_input', 'days must be 7, 30 or 90');
  end if;
  if p_input ? 'slug' and jsonb_typeof(p_input->'slug') not in ('string', 'null') then
    perform kma_internal.program_fail('invalid_input', 'slug must be text');
  end if;
  v_days := (p_input->>'days')::integer;
  v_zone := kma_internal.program_link_timezone(v_affiliate);
  v_today := (now() at time zone v_zone)::date;
  v_start := v_today - (v_days - 1);
  v_from := v_start::timestamp at time zone v_zone;
  v_to := (v_today + 1)::timestamp at time zone v_zone;

  -- Every program the creator is or was an active member of, or has earned in.
  select coalesce(array_agg(q order by q.name, q.id), '{}') into v_programs
  from public.affiliate_programs q
  where exists (select 1 from public.affiliate_program_members m
      where m.program_id = q.id and m.affiliate_id = v_affiliate and m.activated_at is not null)
    or exists (select 1 from public.program_commissions x
      where x.program_id = q.id and x.affiliate_id = v_affiliate and x.status in ('owed', 'held', 'approved', 'reversed'))
    or exists (select 1 from public.program_creator_entries e
      where e.program_id = q.id and e.affiliate_id = v_affiliate);
  if p_input->>'slug' is not null then
    select q.* into p from unnest(v_programs) q where q.slug = p_input->>'slug';
    if p.id is null then
      perform kma_internal.program_fail('program_not_found', 'Program not found', 'P0002');
    end if;
  elsif cardinality(v_programs) > 0 then
    p := v_programs[1];
  end if;

  v_answer := jsonb_build_object(
    'days', v_days, 'timezone', v_zone, 'starts_on', v_start, 'ends_on', v_today,
    'programs', coalesce((select jsonb_agg(kma_internal.program_link_brief(v_programs[n]) order by n)
      from generate_subscripts(v_programs, 1) n), '[]'::jsonb));
  if p.id is null then
    return v_answer || jsonb_build_object(
      'program', null,
      'totals', '{"clicks":0,"sales":0,"events":0,"earnings_minor":0}'::jsonb,
      'previous', '{"clicks":0,"sales":0,"events":0,"earnings_minor":0}'::jsonb,
      'daily', '[]'::jsonb, 'channels', '[]'::jsonb, 'rewards', '[]'::jsonb, 'budget_reached', false,
      'money', null, 'latest', '[]'::jsonb);
  end if;

  return v_answer || jsonb_build_object(
    'program', kma_internal.program_link_brief(p),
    'totals', kma_internal.program_link_totals(p.id, v_affiliate, v_from, v_to),
    'previous', kma_internal.program_link_totals(p.id, v_affiliate,
      (v_start - v_days)::timestamp at time zone v_zone, v_from),
    'daily', (
      select jsonb_agg(jsonb_build_object('day', d.day, 'clicks', coalesce(c.clicks, 0),
          'sales', coalesce(s.sales, 0), 'events', coalesce(e.events, 0),
          'earnings_minor', coalesce(s.earnings_minor, 0) + coalesce(e.earnings_minor, 0)) order by d.day)
      from (select g::date as day from generate_series(v_start::timestamp, v_today::timestamp, interval '1 day') g) d
      left join (
        select (k.occurred_at at time zone v_zone)::date as day, count(*) as clicks
        from public.clicks k
        join public.affiliate_links l on l.id = k.affiliate_link_id and coalesce(l.tracking_environment, 'live') = 'live'
        where k.affiliate_id = v_affiliate and k.product_id = p.product_id and not k.is_bot and not exists (select 1 from public.program_promo_code_uses u where u.click_record_id = k.id)
          and k.occurred_at >= v_from and k.occurred_at < v_to
        group by 1) c on c.day = d.day
      left join (
        select (s.paid_at at time zone v_zone)::date as day, count(*) as sales, sum(x.amount_minor)::bigint as earnings_minor
        from public.program_sales s
        join public.program_commissions x on x.sale_id = s.id and x.status in ('owed', 'held', 'approved')
        where s.program_id = p.id and s.affiliate_id = v_affiliate and s.paid_at >= v_from and s.paid_at < v_to
        group by 1) s on s.day = d.day
      left join (
        select (w.occurred_at at time zone v_zone)::date as day, count(*) as events, sum(x.amount_minor)::bigint as earnings_minor
        from public.program_reward_awards w
        join public.program_commissions x on x.award_id = w.id and x.status in ('owed', 'held', 'approved')
        where w.program_id = p.id and w.affiliate_id = v_affiliate and w.status = 'earned'
          and w.occurred_at >= v_from and w.occurred_at < v_to
        group by 1) e on e.day = d.day),
    'channels', (
      -- The links that are not archived, then one line for whatever belongs to no such link.
      select coalesce(jsonb_agg(q.line order by q.place), '[]'::jsonb)
      from (
        select r.place, jsonb_build_object('link_id', r.link_id, 'kind', r.kind, 'channel', r.channel, 'name', r.name,
          'clicks', coalesce(t.clicks, 0), 'sales', coalesce(t.sales, 0), 'events', coalesce(t.events, 0),
          'earnings_minor', coalesce(t.earnings_minor, 0)) as line
        from kma_internal.program_link_rows(p.id, v_affiliate) r
        left join kma_internal.program_link_stats(p.id, v_affiliate, v_from, v_to) t on t.link_id = r.link_id
        where r.status <> 'archived'
        union all
        select 1000000, jsonb_build_object('link_id', null, 'kind', 'none', 'channel', null, 'name', 'No link',
          'clicks', coalesce(sum(t.clicks), 0)::bigint, 'sales', coalesce(sum(t.sales), 0)::bigint,
          'events', coalesce(sum(t.events), 0)::bigint,
          'earnings_minor', coalesce(sum(t.earnings_minor), 0)::bigint)
        from kma_internal.program_link_stats(p.id, v_affiliate, v_from, v_to) t
        where not exists (select 1 from kma_internal.program_link_rows(p.id, v_affiliate) r
          where r.link_id = t.link_id and r.status <> 'archived')
        having coalesce(sum(t.sales), 0) + coalesce(sum(t.events), 0) > 0) q),
    -- The rewards the program pays now, each with the events of the window that count.
    'rewards', coalesce((
      select jsonb_agg(jsonb_build_object('key', r.key, 'label', r.label, 'amount_minor', r.amount_minor,
          'count', coalesce(e.events, 0), 'earnings_minor', coalesce(e.earnings_minor, 0)) order by r.place)
      from kma_internal.program_link_rewards(p) r
      left join (
        select w.reward_key, count(*) as events, sum(x.amount_minor)::bigint as earnings_minor
        from public.program_reward_awards w
        join public.program_commissions x on x.award_id = w.id and x.status in ('owed', 'held', 'approved')
        where w.program_id = p.id and w.affiliate_id = v_affiliate and w.status = 'earned'
          and w.occurred_at >= v_from and w.occurred_at < v_to
        group by w.reward_key) e on e.reward_key = r.key), '[]'::jsonb),
    'budget_reached', kma_internal.program_link_budget_reached(p),
    'money', kma_internal.program_link_money(p.id, v_affiliate),
    'latest', coalesce((
      select jsonb_agg(jsonb_build_object('paid_at', q.paid_at, 'link_name', q.link_name,
          'amount_minor', q.amount_minor, 'status', q.status, 'kind', q.kind, 'reward_label', q.reward_label)
        order by q.place)
      from (
        -- A sale is placed by when it was paid, a reward by when its event happened. A creator
        -- sees a commission owed by the merchant as on hold, like any other.
        select coalesce(s.paid_at, w.occurred_at) as paid_at, coalesce(b.name, 'No link') as link_name,
          x.amount_minor, case when x.status = 'owed' then 'held' else x.status end as status, case when x.award_id is null then 'sale' else 'reward' end as kind, w.reward_label,
          row_number() over (order by coalesce(s.paid_at, w.occurred_at) desc, x.created_at desc, x.id) as place
        from public.program_commissions x
        left join public.program_sales s on s.id = x.sale_id
        left join public.program_reward_awards w on w.id = x.award_id
        left join public.clicks k on k.id = coalesce(s.click_record_id, w.click_record_id)
        left join public.affiliate_links l on l.id = k.affiliate_link_id
        left join lateral kma_internal.program_link_label(p.funnel_id, l) b on l.id is not null
        where x.program_id = p.id and x.affiliate_id = v_affiliate and x.status in ('owed', 'held', 'approved', 'reversed')
        order by place limit 5) q), '[]'::jsonb));
end $$;

-- The definition from 20261122104000_program_refund_recovery.sql: owed commissions are pending, like held ones.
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
        order by q.place)
      from (
        -- A reward has no payment: it is placed by when its event happened. A commission the
        -- brand owes keeps its status, so the creator sees it is waiting for the brand's funds.
        select x.id, x.program_id, p.name as program_name, x.status, x.amount_minor, x.earned_minor, x.currency,
          s.amount_minor as sale_amount_minor, coalesce(s.paid_at, w.occurred_at) as paid_at, x.hold_until, x.approved_at,
          case when x.award_id is null then 'sale' else 'reward' end as kind, w.reward_label,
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

-- The definition from 20261122104000_program_refund_recovery.sql: owed commissions are pending, like held ones.
create or replace function kma_internal.program_link_money(p_program uuid, p_affiliate uuid) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object('pending_minor', cm.pending_minor, 'approved_minor', en.approved_minor,
    'paying_minor', en.paying_minor, 'paid_minor', en.paid_minor, 'next_release_at', cm.next_release_at)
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

-- The definition from 20261122105000_merchant_creator_reconciliation.sql: owed commissions count with the rest.
create or replace function kma_internal.program_link_stats(p_program uuid, p_affiliate uuid, p_from timestamptz, p_to timestamptz)
returns table (link_id uuid, clicks bigint, sales bigint, earnings_minor bigint, events bigint)
language sql stable set search_path = '' as $$
  select q.link_id, sum(q.clicks)::bigint, sum(q.sales)::bigint, sum(q.earnings_minor)::bigint, sum(q.events)::bigint
  from (
    select k.affiliate_link_id as link_id, count(*) as clicks, 0::bigint as sales, 0::bigint as earnings_minor,
      0::bigint as events
    from public.affiliate_programs p
    join public.clicks k on k.affiliate_id = p_affiliate and k.product_id = p.product_id and not k.is_bot and not exists (select 1 from public.program_promo_code_uses u where u.click_record_id = k.id)
      and k.occurred_at >= p_from and k.occurred_at < p_to
    join public.affiliate_links l on l.id = k.affiliate_link_id and coalesce(l.tracking_environment, 'live') = 'live'
    where p.id = p_program
    group by k.affiliate_link_id
    union all
    select k.affiliate_link_id, 0, count(*), coalesce(sum(x.amount_minor), 0)::bigint, 0
    from public.program_sales s
    join public.program_commissions x on x.sale_id = s.id and x.status in ('owed', 'held', 'approved')
    left join public.clicks k on k.id = s.click_record_id
    where s.program_id = p_program and s.affiliate_id = p_affiliate and s.paid_at >= p_from and s.paid_at < p_to
    group by k.affiliate_link_id
    union all
    select k.affiliate_link_id, 0, 0, coalesce(sum(x.amount_minor), 0)::bigint, count(*)
    from public.program_reward_awards w
    join public.program_commissions x on x.award_id = w.id and x.status in ('owed', 'held', 'approved')
    left join public.clicks k on k.id = w.click_record_id
    where w.program_id = p_program and w.affiliate_id = p_affiliate and w.status = 'earned'
      and w.occurred_at >= p_from and w.occurred_at < p_to
    group by k.affiliate_link_id) q
  group by q.link_id
$$;

-- The definition from 20261122105000_merchant_creator_reconciliation.sql: owed commissions count with the rest, as pending.
create or replace function kma_internal.program_link_member_stats(m public.affiliate_program_members,
  out clicks bigint, out last_click_at timestamptz, out sales bigint, out sales_amount_minor bigint,
  out commission_minor bigint, out pending_minor bigint, out events bigint)
language sql stable set search_path = '' as $$
  select c.clicks, c.last_click_at, s.sales, s.sales_amount_minor,
    s.commission_minor + e.commission_minor, s.pending_minor + e.pending_minor, e.events
  from (
    -- Naming the creator lets the clicks index find them.
    select count(*) as clicks, max(k.occurred_at) as last_click_at
    from public.affiliate_programs p
    join public.clicks k on k.affiliate_id = m.affiliate_id and k.product_id = p.product_id and not k.is_bot and not exists (select 1 from public.program_promo_code_uses u where u.click_record_id = k.id)
    join public.affiliate_links l on l.id = k.affiliate_link_id and coalesce(l.tracking_environment, 'live') = 'live'
    where p.id = m.program_id) c
  cross join (
    select count(*) filter (where x.id is null or x.status in ('owed', 'held', 'approved')) as sales,
      coalesce(sum(s.amount_minor) filter (where x.id is null or x.status in ('owed', 'held', 'approved')), 0)::bigint
        as sales_amount_minor,
      coalesce(sum(x.amount_minor) filter (where x.status in ('owed', 'held', 'approved')), 0)::bigint as commission_minor,
      coalesce(sum(x.amount_minor) filter (where x.status in ('owed', 'held')), 0)::bigint as pending_minor
    from public.program_sales s
    left join public.program_commissions x on x.sale_id = s.id
    where s.program_id = m.program_id and s.affiliate_id = m.affiliate_id) s
  cross join (
    select count(*) as events,
      coalesce(sum(x.amount_minor), 0)::bigint as commission_minor,
      coalesce(sum(x.amount_minor) filter (where x.status in ('owed', 'held')), 0)::bigint as pending_minor
    from public.program_reward_awards w
    join public.program_commissions x on x.award_id = w.id and x.status in ('owed', 'held', 'approved')
    where w.program_id = m.program_id and w.affiliate_id = m.affiliate_id and w.status = 'earned') e
$$;

-- The definition from 20261119102000_program_reward_engine.sql: owed rewards count with the rest, as pending.
create or replace function public.workspace_program_rewards(p_workspace_id uuid, p_input jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_role text := kma_internal.analytics_require_workspace(p_workspace_id);
  v_can_manage boolean := v_role in ('owner', 'admin');
  p public.affiliate_programs := kma_internal.program_of(p_workspace_id);
  v_limit integer := 50;
  v_before timestamptz;
  v_member uuid;
  v_affiliate uuid;
  v_status text;
  v_terms jsonb;
  v_earn_from text;
  v_rewards jsonb;
  v_first text;
  v_others text[];
  v_cut timestamptz;
  v_more boolean := false;
  v_awards jsonb := '[]'::jsonb;
  v_month timestamptz := date_trunc('month', now() at time zone 'UTC') at time zone 'UTC';
  v_since timestamptz := ((now() at time zone 'UTC')::date - 29)::timestamp at time zone 'UTC';
begin
  perform kma_internal.program_member_input(p_input, array['limit', 'before', 'member_id', 'status']);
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
  if jsonb_typeof(p_input->'status') not in ('string', 'null')
    or p_input->>'status' not in ('pending', 'approved', 'rejected', 'not_counted') then
    perform kma_internal.program_fail('invalid_input', 'status must be pending, approved, rejected or not_counted');
  end if;
  v_member := kma_internal.workspace_stripe_uuid(p_input->>'member_id');
  v_status := p_input->>'status';

  select t.terms into v_terms from public.affiliate_program_terms t
  where t.program_id = p.id and t.version = p.live_terms_version;
  v_earn_from := kma_internal.program_terms_earn_from(v_terms);
  -- No program, or one that pays for sales only. A program that used to pay for events
  -- still shows the rewards it has, so the ones on hold can be looked at and rejected.
  if p.id is null or (v_earn_from = 'sales'
    and not exists (select 1 from public.program_reward_awards a where a.program_id = p.id)) then
    return jsonb_build_object('can_manage', v_can_manage, 'program', null, 'currency', null, 'budget', null,
      'rewards', '[]'::jsonb, 'creators', '[]'::jsonb, 'awards', '[]'::jsonb, 'next_before', null);
  end if;
  v_rewards := kma_internal.program_reward_list(v_terms);
  v_first := v_rewards->0->>'key';
  select array_agg(r->>'key') into v_others from jsonb_array_elements(v_rewards) r where r->>'key' <> v_first;
  -- A member of another program matches nothing.
  select m.affiliate_id into v_affiliate from public.affiliate_program_members m
  where m.id = v_member and m.program_id = p.id;

  -- A page ends on a whole moment: awards of the same instant as its last one come with it,
  -- so the next page can start strictly before that instant and miss nothing.
  select min(q.occurred_at) into v_cut from (
    select r.occurred_at from kma_internal.program_reward_rows(p.id, v_member, v_affiliate, v_status) r
    where v_before is null or r.occurred_at < v_before
    order by r.occurred_at desc, r.award_id desc limit v_limit) q;
  v_more := exists (select 1 from kma_internal.program_reward_rows(p.id, v_member, v_affiliate, v_status) r
    where r.occurred_at < v_cut);
  select coalesce(jsonb_agg(jsonb_build_object(
      'award_id', a.id, 'occurred_at', a.occurred_at,
      'member_id', (select m.id from public.affiliate_program_members m
        where m.program_id = a.program_id and m.affiliate_id = a.affiliate_id),
      'creator_name', f.public_name, 'link_name', coalesce(b.name, 'No link'),
      'reward_key', a.reward_key, 'reward_label', a.reward_label, 'amount_minor', a.amount_minor,
      'status', r.shown, 'reason', a.reason, 'hold_until', r.hold_until, 'reject_reason', a.reject_reason,
      'can_reject', v_can_manage and r.shown = 'pending')
    order by a.occurred_at desc, a.id desc), '[]'::jsonb) into v_awards
  from kma_internal.program_reward_rows(p.id, v_member, v_affiliate, v_status) r
  join public.program_reward_awards a on a.id = r.award_id
  join public.affiliates f on f.id = a.affiliate_id
  left join public.clicks k on k.id = a.click_record_id
  left join public.affiliate_links l on l.id = k.affiliate_link_id
  left join lateral kma_internal.program_link_label(p.funnel_id, l) b on l.id is not null
  where r.occurred_at >= v_cut and (v_before is null or r.occurred_at < v_before);

  return jsonb_build_object(
    'can_manage', v_can_manage,
    'program', jsonb_build_object('id', p.id, 'slug', p.slug, 'name', p.name, 'status', p.status, 'earn_from', v_earn_from),
    'currency', kma_internal.program_link_currency(p),
    'budget', jsonb_build_object(
      'month', to_char(now() at time zone 'UTC', 'YYYY-MM'),
      'budget_minor', p.reward_budget_minor,
      'used_minor', (select coalesce(sum(a.amount_minor), 0)::bigint from public.program_reward_awards a
        where a.program_id = p.id and a.status = 'earned'
          and a.occurred_at >= v_month and a.occurred_at < v_month + interval '1 month'),
      'daily_limit_minor', kma_internal.program_reward_daily_cap(p.reward_budget_minor, v_rewards),
      'fee_bps', coalesce((select s.program_fee_bps from public.platform_settings s where s.singleton), 1000)),
    'rewards', (
      select coalesce(jsonb_agg(w.r || jsonb_build_object('count', s.events, 'amount_total_minor', s.total) order by w.n),
        '[]'::jsonb)
      from jsonb_array_elements(v_rewards) with ordinality w(r, n)
      cross join lateral (
        select count(*) as events, coalesce(sum(x.amount_minor), 0)::bigint as total
        from public.program_reward_awards a
        join public.program_commissions x on x.award_id = a.id and x.status in ('owed', 'held', 'approved')
        where a.program_id = p.id and a.reward_key = w.r->>'key' and a.status = 'earned'
          and a.occurred_at >= v_month and a.occurred_at < v_month + interval '1 month') s),
    'creators', coalesce((
      select jsonb_agg(c.line order by c.earned_minor desc, c.name, c.member_id)
      from (
        select m.id as member_id, f.public_name as name, s.earned_minor,
          jsonb_build_object(
            'member_id', m.id, 'name', f.public_name,
            'clicks', (select count(*) from public.clicks k
              join public.affiliate_links l on l.id = k.affiliate_link_id and coalesce(l.tracking_environment, 'live') = 'live'
              where k.affiliate_id = m.affiliate_id and k.product_id = p.product_id and not k.is_bot
                and k.occurred_at >= v_since),
            'people', s.people,
            'went_further', case when jsonb_array_length(v_rewards) > 1 then s.went_further end,
            'counts', (
              select coalesce(jsonb_agg(jsonb_build_object('key', w.r->>'key', 'count', (
                  select count(*) from public.program_reward_awards a
                  join public.program_commissions x on x.award_id = a.id and x.status in ('owed', 'held', 'approved')
                  where a.program_id = p.id and a.affiliate_id = m.affiliate_id and a.reward_key = w.r->>'key'
                    and a.status = 'earned' and a.occurred_at >= v_since)) order by w.n), '[]'::jsonb)
              from jsonb_array_elements(v_rewards) with ordinality w(r, n)),
            'earned_minor', s.earned_minor, 'pending_minor', s.pending_minor,
            'rejected', s.rejected, 'not_counted', s.not_counted) as line
        from (
          select a.affiliate_id,
            -- The people this creator sent who did the first-listed event and were rewarded
            -- for it, and how many of them were also rewarded for another event of the program.
            count(distinct a.person_id) filter (where a.reward_key = v_first and a.status = 'earned'
              and x.status in ('owed', 'held', 'approved')) as people,
            count(distinct a.person_id) filter (where a.reward_key = v_first and a.status = 'earned'
              and x.status in ('owed', 'held', 'approved') and exists (
                select 1 from public.program_reward_awards o
                join public.program_commissions y on y.award_id = o.id and y.status in ('owed', 'held', 'approved')
                where o.program_id = a.program_id and o.reward_key = any(v_others) and o.person_id = a.person_id
                  and o.status = 'earned')) as went_further,
            coalesce(sum(x.amount_minor) filter (where x.status in ('owed', 'held', 'approved')), 0)::bigint as earned_minor,
            coalesce(sum(x.amount_minor) filter (where x.status in ('owed', 'held')), 0)::bigint as pending_minor,
            count(*) filter (where a.status = 'rejected') as rejected,
            count(*) filter (where a.status = 'not_earned') as not_counted
          from public.program_reward_awards a
          left join public.program_commissions x on x.award_id = a.id
          where a.program_id = p.id and a.occurred_at >= v_since
          group by a.affiliate_id) s
        join public.affiliate_program_members m on m.program_id = p.id and m.affiliate_id = s.affiliate_id
        join public.affiliates f on f.id = m.affiliate_id
        order by s.earned_minor desc, f.public_name, m.id limit 500) c), '[]'::jsonb),
    'awards', v_awards,
    'next_before', case when v_more then v_cut end);
end $$;

-- The definition from 20261119103000_program_reward_numbers.sql, with what is owed.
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

-- Creators while a brand owes commissions --------------------------------------------------------

-- The definition from 20261115101000_program_join.sql: a program that owes commissions it has not funded
-- is left out of the marketplace until it has, so no new creator joins a program that is behind.
create or replace function kma_internal.program_marketplace() returns table (program public.affiliate_programs, place bigint)
language sql stable set search_path = '' as $$
  select p, row_number() over (order by p.first_published_at desc, p.id)
  from public.affiliate_programs p
  where p.status = 'live' and p.marketplace_listed
    and not exists (select 1 from public.program_commissions x where x.program_id = p.id and x.status = 'owed')
  order by p.first_published_at desc, p.id
  limit 200
$$;

-- The definition from 20261121101000_program_checkout_promo.sql: the program's line on a creator's Links page
-- says funding_needed while the brand owes commissions; its links keep crediting.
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

-- Commissions that earned nothing for a short balance before this change --------------------
-- A sale of a program that is live now is judged again; when it earns, it is owed from when it
-- was first judged and waits for funds like any other. Anything else stays as it was.
do $$
declare
  r record;
  v_sale public.program_sales;
  c public.program_commissions;
begin
  for r in
    select x.id, x.sale_id, x.created_at from public.program_commissions x
    where x.status = 'not_earned' and x.reason = 'balance_empty' and x.sale_id is not null
    order by x.created_at, x.id
  loop
    select * into v_sale from public.program_sales s where s.id = r.sale_id;
    c := kma_internal.program_commission_decide(v_sale, kma_internal.program_commission_refunded(v_sale));
    if c.status = 'held' then
      update public.program_commissions set
        member_id = c.member_id, affiliate_id = c.affiliate_id, terms_version = c.terms_version,
        status = 'owed', reason = null, owed_since = r.created_at,
        basis_minor = c.basis_minor, commission_type = c.commission_type,
        commission_rate_bps = c.commission_rate_bps, commission_fixed_minor = c.commission_fixed_minor,
        fee_bps = c.fee_bps, earned_minor = c.earned_minor, amount_minor = c.amount_minor,
        fee_earned_minor = c.fee_earned_minor, fee_minor = c.fee_minor, hold_until = c.hold_until,
        updated_at = clock_timestamp()
      where id = r.id;
      perform kma_internal.program_commission_check(r.sale_id);
    end if;
  end loop;
end $$;

-- Who may call what ------------------------------------------------------------------------------
-- The functions made here are internal, closed to every API role like the rest of the program
-- engine. The functions replaced here keep the grants they had.
revoke all on function
    kma_internal.program_owed_minor(uuid, text),
    kma_internal.program_topup_owed_amount(public.program_balance_accounts),
    kma_internal.program_balance_owed_due(public.program_balance_accounts, timestamptz),
    kma_internal.program_commission_fund(uuid)
  from public, anon, authenticated, service_role;

commit;
