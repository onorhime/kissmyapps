# Paying creators directly (manual payouts)

KissMyApps pays creators through Stripe, from the merchant's prepaid balance. Stripe cannot pay
creators in every country (Nigeria, for one), so a merchant can choose instead to **pay its
creators itself**, outside KissMyApps. KissMyApps then counts what each creator earned, shows
what is owed and by when, and keeps a record of the payments the merchant says it made, which the
creator confirms or reports. KissMyApps never holds or owes this money.

Who pays creators is a program setting, `affiliate_programs.payout_method`:

| `payout_method`   | Who pays                               | Deposit | Pays for                    |
| ----------------- | -------------------------------------- | ------- | --------------------------- |
| `kma_balance`     | KissMyApps, from the prepaid balance   | Yes     | Sales, events, app installs |
| `merchant_direct` | The merchant, directly to each creator | No      | Events only                 |

The rules of each method live in `kma_internal.program_method_rules(method)`, so another payout
gateway later is one more method with its own rules, not a yes-or-no.

## The rules for a program paid directly

- **Events only.** Fixed rewards for analytics events (a sign-up, a trial). No share of sales, so
  no checkout link and no promo codes. **App installs are not allowed** for now (open question for
  the owner).
- **No deposit and no Stripe connection.** Instead a card is needed for the monthly fee, unless
  the fee is 0. Publishing is refused with `card_required` until the card is saved.
- **Chosen before the first publish, then fixed** (`payout_method_locked`), because creators agree
  to who owes them.
- **Spending cap.** The monthly reward budget and the daily limit per creator work as for any
  event program.
- **When creators are paid.** Rewards approved in a month are due by the 15th of the next month
  (the deadline is the 16th, 00:00 UTC). A creator still in the program who is owed less than the
  program's minimum payout is carried to the next month; a creator who left is owed everything.
- **Late payment.** Once something is overdue the program pauses (`pause_reason payment_overdue`):
  links stop crediting new rewards. It goes live again by itself once the merchant records the
  payment. The merchant cannot resume it before.
- **Payments.** The merchant records each payment on the console's **Payments** page (amount, day,
  how, reference). A recorded payment counts as paid at once. The creator confirms it, or reports
  that it did not arrive (once, with a note). A reported payment still counts until KissMyApps
  looks at it: the Owner or Operations keeps it, or voids it (then it is owed again, and the
  program may pause). The merchant can take back a payment the creator has not confirmed.
- **Payment details.** A creator adds where to be paid (bank transfer, mobile money, PayPal, Wise,
  other) on Account. Only owners and admins of the merchants that pay that creator directly see
  them.
- **The agreement** says the brand pays the creator directly, that KissMyApps does not hold or pay
  this money and does not guarantee it, the deadline, the carry-over under the minimum, and that
  KissMyApps pauses the program while a payment is late.

## The KissMyApps fee

`platform_settings.program_direct_fee_bps` (default 1000, so 10%) of the rewards approved in a
month, charged to the merchant's saved card on the 1st of the next month as a fee statement
(`program_fee_statements`, charged through a `program_topups` row of kind `fee`). Under $0.50 it is
carried to the next statement. A declined charge is tried again after 1, 3 and 7 days; saving a
new card tries again at once. A statement still unpaid 7 days after it was written pauses the
program (`fee_unpaid`) until it is paid.

The fee never touches a balance: a program paid directly has a balance account only to hold the
Stripe customer and its card.

## Switches

- `platform_settings.program_direct_enabled`, default **off**. Admin Settings, "Merchants paying
  creators directly", Owner only. Off stops new programs choosing it; programs that already pay
  directly keep working.
- It needs program money on (`program_money_enabled`), as every event program does.

## What ships

- Migrations `20261229100000_program_direct_base.sql` (tables, columns, settings) and
  `20261229101000_program_direct.sql` (rules, form, agreement, reward engine, fee, readers, RPCs).
  Database suite `104_program_direct_payouts.sql`.
- New functions: `workspace_program_direct`, `workspace_program_direct_pay`,
  `workspace_program_direct_withdraw`, `partner_program_direct`, `partner_program_direct_respond`,
  `partner_save_payment_details`, `get_admin_program_direct`, `configure_admin_program_direct`,
  `review_admin_program_direct_payment`.
- Edge functions `program-balance` and `program-balance-worker`: the fee charge (kind `fee`,
  described as "KissMyApps fee on affiliate rewards, <month>") and the `direct_program` refusal.
- Console: the "Creator payouts" choice on the Program form, the Payments page, the fee card and
  monthly fees on Balance. Creators: "Paid by the brand" on Earnings, Payment details on Account,
  "Paid by the brand" on marketplace cards. Admin: the switch, the fee and the reports.

## Deploy

Only with the owner.

1. Apply both migrations (after `20261205100000`).
2. Deploy the `program-balance` and `program-balance-worker` edge functions.
3. Release the console, partner and admin apps.
4. When ready, switch it on in admin Settings.

No new flag or cron job. It relies on the existing ones: `kma-program-rewards` writes the fee
statements and pauses or resumes late programs, and `kma-program-balance` charges the fee.

## Not built

- Other payout gateways (a local payout service for Nigeria, for instance). The method list is
  open for them.
- Rewards for app installs in programs paid directly.
- Currencies other than USD, as for every program today.
- A lawyer has not read the new agreement wording yet.
