import type { ReactNode } from 'react'
import { CreditCard } from 'lucide-react'
import {
  cardExpired,
  cardExpiry,
  cardLabel,
  feePercent,
  formatAmount,
  formatMonth,
  formatShortDay,
} from '../balance'
import type { BalanceProgram, DirectBilling, FeeStatement } from '../balance'
import { href } from '../routes'
import { Pill } from '../ui/Primitives'

const PAYMENTS = href({ name: 'payments' })

/**
 * The Balance page of a program whose business pays its creators itself. There is no balance to
 * fund: only the card the monthly KissMyApps fee is charged to, and the months it paid.
 */
export function DirectFee({
  billing,
  program,
  canManage,
  workspaceName,
  now,
  cardButton,
}: {
  billing: DirectBilling
  program: BalanceProgram
  canManage: boolean
  workspaceName: string
  now: number
  /** The button that opens Stripe to add or change the card, drawn by the page that owns it. */
  cardButton: ReactNode
}) {
  const currency = program.currency
  const fee = feePercent(billing.fee_bps) ?? '10%'
  const unpaid = billing.statements.filter((statement) => statement.status === 'due')
  const failed = unpaid.find((statement) => statement.failure_code)
  const paused = program.status === 'paused' && program.pause_reason === 'fee_unpaid'
  const card = billing.card
  const expiry = card ? cardExpiry(card) : null
  const expired = card ? cardExpired(card, now) : false

  return (
    <>
      {(paused || failed || (billing.card_needed && !card)) && (
        <div className="mc-bal-alert" role="status">
          <div className="mc-bal-alert-text">
            {paused ? (
              <p>
                <strong>Your program is paused.</strong> The monthly KissMyApps fee could not be
                charged for 7 days. Change the card and it is charged again at once. When it is
                paid, the program goes live again.
              </p>
            ) : failed ? (
              <p className="mc-num">
                <strong>The fee for {formatMonth(failed.month)} could not be charged</strong>
                {failed.retry_at ? `. We try again on ${formatShortDay(failed.retry_at)}` : ''}.
                Change the card to pay it now. Unpaid for 7 days, the program pauses.
              </p>
            ) : (
              <p>
                <strong>Add a card for the monthly fee.</strong> Your program cannot go live without
                one.
              </p>
            )}
          </div>
          {canManage && <div className="mc-bal-alert-actions">{cardButton}</div>}
        </div>
      )}

      <section className="mc-bal-summary" aria-label="Your KissMyApps fee">
        <dl>
          <div className="mc-bal-figure is-lead">
            <dt>Fee this month so far</dt>
            <dd className="mc-bal-value mc-num">
              {formatAmount(billing.unbilled_fee_minor, currency)}
            </dd>
            <dd className="mc-bal-about">
              {billing.next_statement_at
                ? `Charged on ${formatShortDay(billing.next_statement_at)}`
                : 'Charged on the 1st'}
            </dd>
          </div>
          <div className="mc-bal-figure">
            <dt>Unpaid</dt>
            <dd
              className={
                billing.pending_fee_minor > 0
                  ? 'mc-bal-value mc-num is-negative'
                  : 'mc-bal-value mc-num'
              }
            >
              {formatAmount(billing.pending_fee_minor, currency)}
            </dd>
            <dd className="mc-bal-about">From months already charged</dd>
          </div>
          <div className="mc-bal-figure">
            <dt>Fee</dt>
            <dd className="mc-bal-value mc-num">{fee}</dd>
            <dd className="mc-bal-about">Of each approved reward</dd>
          </div>
        </dl>
        <p className="mc-bal-rule">
          You pay your creators yourself, on <a href={PAYMENTS}>Payments</a>. KissMyApps holds no
          money for this program: on the 1st of each month it charges {fee} of the rewards approved
          the month before to your card.
        </p>
      </section>

      {!canManage && (
        <p className="mc-bal-note">
          Only an owner or admin of {workspaceName} can change the card.
        </p>
      )}

      <div className="mc-bal-layout">
        <section className="mc-panel mc-bal-settings" aria-labelledby="mc-dbill-card">
          <div className="mc-panel-head">
            <h2 id="mc-dbill-card">Card for the fee</h2>
          </div>
          {billing.card_needed ? (
            <div className="mc-bal-card">
              <CreditCard size={18} aria-hidden="true" />
              <div className="mc-bal-card-text">
                {card ? (
                  <>
                    <strong className="mc-num">{cardLabel(card)}</strong>
                    {expiry && (
                      <span className={expired ? 'mc-sub mc-num mc-warning-text' : 'mc-sub mc-num'}>
                        {expired ? 'Expired' : 'Expires'} {expiry}
                      </span>
                    )}
                  </>
                ) : (
                  <span className="mc-muted">No card saved</span>
                )}
              </div>
              {canManage && cardButton}
            </div>
          ) : (
            <p className="mc-bal-none">The fee is 0% for now, so no card is needed.</p>
          )}
        </section>

        <section
          className="mc-panel mc-panel-flush mc-bal-activity"
          aria-labelledby="mc-dbill-months"
        >
          <div className="mc-panel-head is-padded">
            <h2 id="mc-dbill-months">Monthly fees</h2>
          </div>
          {billing.statements.length === 0 ? (
            <p className="mc-empty-line mc-dbill-empty">
              Nothing charged yet. The first fee is charged on the 1st after a reward is approved.
            </p>
          ) : (
            <table className="mc-table mc-dbill-table">
              <thead>
                <tr>
                  <th scope="col">Month</th>
                  <th scope="col" className="mc-num-col">
                    Rewards approved
                  </th>
                  <th scope="col" className="mc-num-col">
                    Fee
                  </th>
                  <th scope="col">Status</th>
                </tr>
              </thead>
              <tbody>
                {billing.statements.map((statement) => (
                  <tr key={statement.id}>
                    <td>
                      <strong>{formatMonth(statement.month)}</strong>
                    </td>
                    <td className="mc-num-col mc-num" data-label="Rewards approved">
                      {formatAmount(statement.rewards_minor, statement.currency)}
                    </td>
                    <td className="mc-num-col mc-num" data-label="Fee">
                      {formatAmount(statement.amount_minor, statement.currency)}
                    </td>
                    <td data-label="Status">
                      <StatementStatus statement={statement} />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </section>
      </div>
    </>
  )
}

function StatementStatus({ statement }: { statement: FeeStatement }) {
  if (statement.status === 'paid')
    return (
      <>
        <Pill tone="positive">Paid</Pill>
        {statement.paid_at && (
          <span className="mc-sub mc-num">{formatShortDay(statement.paid_at)}</span>
        )}
      </>
    )
  if (statement.status === 'waived') return <Pill tone="neutral">Waived</Pill>
  if (statement.charging) return <Pill tone="info">Charging the card</Pill>
  if (statement.status === 'due' && statement.failure_code)
    return (
      <>
        <Pill tone="negative">Card declined</Pill>
        {statement.retry_at && (
          <span className="mc-sub mc-num">Next try {formatShortDay(statement.retry_at)}</span>
        )}
      </>
    )
  return <Pill tone="warning">Due</Pill>
}
