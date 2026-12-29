-- Manual creator payouts: the tables.
--
-- Until now KissMyApps paid every creator, out of a balance the merchant paid into first. Stripe
-- cannot send that money to creators in some countries (Nigeria among them), so the owner decided
-- (Dec 29 2026) that a program can instead be paid by the merchant directly:
--   * A program chooses who pays its creators (affiliate_programs.payout_method):
--       kma_balance      KissMyApps pays them from the merchant's prepaid balance, as before.
--       merchant_direct  The merchant pays them directly (bank transfer, mobile money and so on).
--     More ways can be added to the list later; every rule that depends on the way reads it from
--     kma_internal.program_payout_rules.
--   * A program paid directly needs no deposit. It pays for events only (rewards such as a
--     sign-up), never a share of sales, and not for app installs for now.
--   * KissMyApps still counts the rewards, holds them for the hold days and lets the merchant reject
--     bad ones. After the hold a reward is owed to the creator by the merchant, not by KissMyApps.
--   * The merchant records each payment it made (program_direct_payments); the creator confirms it
--     or reports that it never arrived, and KissMyApps looks at reports.
--   * Rewards approved in a month are due by the 15th of the next month. A program with an
--     overdue payment pauses until it is paid.
--   * The KissMyApps fee on those rewards is charged to the merchant's card once a month
--     (program_fee_statements), with the card saved on the program's balance account.
-- This migration only makes storage. The functions are in 20261229101000_program_direct.sql.
begin;

-- Platform switches: whether merchants may choose direct payment, and the KissMyApps fee on
-- rewards paid that way (1000 = 10%, charged monthly; 0 charges nothing and needs no card).
alter table public.platform_settings
  add column program_direct_enabled boolean not null default false,
  add column program_direct_fee_bps integer not null default 1000 check (program_direct_fee_bps between 0 and 5000);

-- Who pays the program's creators. Chosen before the program is first published, then fixed.
alter table public.affiliate_programs
  add column payout_method text not null default 'kma_balance'
    check (payout_method in ('kma_balance', 'merchant_direct'));

-- A program paid directly also pauses by itself while a payment to a creator is overdue, or
-- while KissMyApps could not charge its monthly fee.
alter table public.affiliate_programs drop constraint affiliate_programs_pause_reason_check;
alter table public.affiliate_programs add constraint affiliate_programs_pause_reason_check
  check (pause_reason in ('merchant', 'stripe_disconnected', 'admin', 'balance_empty', 'payment_overdue', 'fee_unpaid'));

-- The KissMyApps fee of a program paid directly, one statement per month: the fee on the rewards
-- approved before period_end that no earlier statement charged. Charged to the saved card as a
-- top-up of kind 'fee' (program_topups.fee_statement_id), which adds nothing to the balance.
--   due: to be charged (attempts counts failed charges; the next try waits for retry_at).
--   paid: a charge went through.
--   reversed: the charge was refunded or lost a dispute afterwards. Not charged again.
--   waived: KissMyApps decided not to charge it.
create table public.program_fee_statements (
  id uuid primary key default gen_random_uuid(),
  program_id uuid not null references public.affiliate_programs(id),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  -- The first moment of the month after the one the statement is for.
  period_end timestamptz not null,
  rewards_minor bigint not null check (rewards_minor > 0),
  commissions integer not null check (commissions > 0),
  amount_minor bigint not null check (amount_minor > 0),
  status text not null default 'due' check (status in ('due', 'paid', 'reversed', 'waived')),
  attempts integer not null default 0 check (attempts >= 0),
  retry_at timestamptz,
  failure_code text check (failure_code ~ '^[a-z][a-z0-9_]{1,59}$'),
  topup_id uuid references public.program_topups(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  paid_at timestamptz,
  unique (program_id, period_end),
  constraint program_fee_statement_paid check ((status in ('paid', 'reversed')) = (topup_id is not null and paid_at is not null))
);
create index program_fee_statements_due on public.program_fee_statements(retry_at) where status = 'due';

-- Who pays a commission. balance: KissMyApps, from the merchant's balance (everything until now).
-- direct: the merchant, directly. A direct commission is a reward; nothing is set aside for it,
-- it is never owed to KissMyApps' balance and never reaches program_creator_entries. Its fee is
-- charged by the monthly statement that names it.
alter table public.program_commissions
  add column settlement text not null default 'balance' check (settlement in ('balance', 'direct')),
  add column fee_statement_id uuid references public.program_fee_statements(id),
  add constraint program_commission_direct_shape check (
    settlement = 'balance' or (award_id is not null and status <> 'owed' and recovery_due_minor = 0)),
  add constraint program_commission_fee_statement check (fee_statement_id is null or settlement = 'direct');
create index program_commissions_direct on public.program_commissions(program_id, affiliate_id, approved_at)
  where settlement = 'direct' and status = 'approved';
create index program_commissions_unbilled on public.program_commissions(program_id, approved_at)
  where settlement = 'direct' and status = 'approved' and fee_statement_id is null and fee_minor > 0;

-- A charge of the monthly fee is a top-up of its own kind.
alter table public.program_topups drop constraint program_topups_kind_check;
alter table public.program_topups add constraint program_topups_kind_check check (kind in ('deposit', 'auto', 'fee'));
alter table public.program_topups
  add column fee_statement_id uuid references public.program_fee_statements(id),
  add constraint program_topup_fee_shape check ((kind = 'fee') = (fee_statement_id is not null));
create unique index program_topups_one_open_fee on public.program_topups(account_id)
  where kind = 'fee' and status in ('pending', 'processing');

-- Where a creator wants brands that pay directly to send money: a way and the details, as the
-- creator typed them. Only the brands of programs paid directly that the creator is in can read
-- them, through public.workspace_program_direct.
create table public.program_creator_payment_details (
  affiliate_id uuid primary key references public.affiliates(id),
  method text not null check (method in ('bank_transfer', 'mobile_money', 'paypal', 'wise', 'other')),
  details text not null check (length(btrim(details)) between 1 and 1000),
  updated_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- What a merchant says it paid a creator directly, outside KissMyApps.
--   sent: the merchant recorded it. It counts as paid.
--   confirmed: the creator said it arrived.
--   reported: the creator said it did not arrive. It still counts as paid until KissMyApps voids it.
--   withdrawn: the merchant took it back (recorded by mistake). It does not count.
--   voided: KissMyApps found it was not paid. It does not count.
-- A report that KissMyApps looked at and kept leaves the payment as sent, with reviewed_at set.
create table public.program_direct_payments (
  id uuid primary key default gen_random_uuid(),
  program_id uuid not null references public.affiliate_programs(id),
  affiliate_id uuid not null references public.affiliates(id),
  amount_minor bigint not null check (amount_minor between 1 and 100000000),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  method text not null check (method in ('bank_transfer', 'mobile_money', 'paypal', 'wise', 'other')),
  reference text check (length(btrim(reference)) between 1 and 120),
  note text check (length(btrim(note)) between 1 and 300),
  paid_on date not null,
  status text not null default 'sent' check (status in ('sent', 'confirmed', 'reported', 'withdrawn', 'voided')),
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  confirmed_at timestamptz,
  confirmed_by uuid references auth.users(id),
  reported_at timestamptz,
  reported_by uuid references auth.users(id),
  report_note text check (length(btrim(report_note)) between 1 and 500),
  reviewed_at timestamptz,
  reviewed_by uuid references auth.users(id),
  review_note text check (length(btrim(review_note)) between 1 and 500),
  withdrawn_at timestamptz,
  withdrawn_by uuid references auth.users(id),
  constraint program_direct_payment_confirmed check ((status = 'confirmed') = (confirmed_at is not null)),
  constraint program_direct_payment_reported check (status <> 'reported' or reported_at is not null),
  constraint program_direct_payment_withdrawn check ((status = 'withdrawn') = (withdrawn_at is not null)),
  constraint program_direct_payment_voided check (status <> 'voided' or reviewed_at is not null)
);
create index program_direct_payments_owner on public.program_direct_payments(program_id, affiliate_id, created_at desc);
create index program_direct_payments_creator on public.program_direct_payments(affiliate_id, created_at desc);
create index program_direct_payments_reported on public.program_direct_payments(reported_at) where status = 'reported';

alter table public.program_fee_statements enable row level security;
alter table public.program_creator_payment_details enable row level security;
alter table public.program_direct_payments enable row level security;
revoke all on public.program_fee_statements, public.program_creator_payment_details, public.program_direct_payments
  from public, anon, authenticated, service_role;

commit;
