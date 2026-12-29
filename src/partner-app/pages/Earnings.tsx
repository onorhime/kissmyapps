import { useState } from 'react'
import type { ReactNode } from 'react'
import { formatMoney } from '../../merchant/programs'
import { Dialog, PageHeader, Panel, Pill, ShowMore, Skeleton } from '../../merchant/ui/Primitives'
import type { PillTone } from '../../merchant/ui/Primitives'
import type { PartnerDataGateway } from '../../features/partner/api'
import type { ConnectClient, ConnectGateway } from '../../features/creator-settlements/connect'
import { marketplaceHash } from '../../features/marketplace/routing'
import { CommissionInquiries } from '../../features/program-activity/CommissionInquiries'
import { ProgramActivity } from '../../features/program-activity/ProgramActivity'
import { PayoutAccountCard } from '../../features/partner/earnings/PayoutAccountCard'
import { StatementHistory } from '../../features/partner/earnings/StatementHistory'
import {
  commissionAmount,
  commissionStatusLine,
  earningsErrorMessage,
  hasEarnings,
  hasRewards,
  payableNow,
  payoutRuleLine,
  payoutStatusLine,
  payoutTone,
  payoutsOn,
  programActivity,
  programHasEarnings,
  rewardLine,
  shortDay,
} from '../../features/partner/earnings/earnings'
import type {
  ProgramEarnings,
  ProgramEarningsRow,
  ProgramPayout,
  RecentCommission,
} from '../../features/partner/earnings/earnings'
import { useProgramEarnings } from '../../features/partner/earnings/useProgramEarnings'
import '../../features/partner/earnings/ProgramEarnings.css'
import type { CreatorDirectApi } from '../../features/partner/direct/direct'
import { PaidByBrand, useCreatorDirect } from './PaidByBrand'
import { JoinFirst, LoadFailed } from './shared'

/**
 * Money from every program the creator joined, together: what is still inside a hold, what has
 * passed it, what is on its way and what was paid. Then the payout account (while payouts are
 * on), each program's share, the payouts, and every recent sale or reward with its maths.
 *
 * It promises no payout date: a payout is sent by a person at KissMyApps, for each currency
 * once its approved money reaches the smallest payout.
 */

const RECENT_SHOWN = 10
const PAYOUTS_SHOWN = 5

export function EarningsPage({
  gateway,
  client,
  accountGateway,
  directApi,
}: {
  gateway: PartnerDataGateway
  client?: ConnectClient | null
  /** Test seam for the payout account. */
  accountGateway?: ConnectGateway
  /** Test seam for the brands that pay the creator themselves. */
  directApi?: CreatorDirectApi
}) {
  const { state, retry } = useProgramEarnings(gateway)
  const direct = useCreatorDirect(directApi)
  // Money from brands that pay the creator themselves is shown on its own, below.
  const paidByBrand =
    direct.load.status === 'ready' &&
    direct.load.data.programs.some((program) => program.approved_minor + program.pending_minor > 0)
  const earnings = state.status === 'ready' ? state.earnings : null
  const terms = payoutsOn(earnings)
  const rewards = earnings ? hasRewards(earnings) : false

  return (
    <div className="mc-page" aria-busy={state.status === 'loading'}>
      <PageHeader
        title="Earnings"
        description={
          rewards || paidByBrand
            ? 'Commission and rewards from all your programs. Each is pending while the program’s hold runs, then approved unless it was refunded or rejected.'
            : 'Commission from all your programs. It is pending while the program’s hold runs, then approved unless the sale was refunded.'
        }
      />

      {state.status === 'loading' && <EarningsSkeleton />}

      {state.status === 'hidden' && (
        <JoinFirst>Join a program in the Marketplace. What you earn from it shows here.</JoinFirst>
      )}

      {state.status === 'error' && (
        <LoadFailed
          title="Earnings did not load"
          message={earningsErrorMessage(state.error)}
          onRetry={state.error?.code === 'not_authenticated' ? undefined : retry}
        />
      )}

      {state.status === 'ready' && (
        <div className="pa-stack">
          {hasEarnings(earnings) ? (
            <Totals earnings={earnings} />
          ) : paidByBrand ? null : (
            <section className="mc-panel pa-join">
              <h2>Nothing earned yet</h2>
              <p className="mc-muted">
                When someone buys or signs up through one of your links, what you earn shows here.
              </p>
              <a className="mc-btn mc-btn-primary" href="#links">
                Get your links
              </a>
            </section>
          )}

          <PaidByBrand direct={direct} />

          {terms && (
            <div className="mc-panel pa-payout-account">
              <PayoutAccountCard
                platformAccountId={terms.platform_account_id}
                waiting={payableNow(terms)}
                client={client}
                gateway={accountGateway}
              />
            </div>
          )}

          {hasEarnings(earnings) && <Breakdown earnings={earnings} />}

          <Panel
            id="pa-records-title"
            title="Notifications, questions and statements"
            description="Ask about a sale you think is missing, read what the brands changed, and download your full statement."
            className="pa-records"
          >
            <ProgramActivity />
            <CommissionInquiries />
            <StatementHistory />
          </Panel>
        </div>
      )}
    </div>
  )
}

function EarningsSkeleton() {
  return (
    <div className="pa-stack" aria-hidden="true">
      <div className="mc-kpis mc-kpis-4">
        {[110, 110, 90, 90].map((width, index) => (
          <div key={index} className="mc-kpi">
            <Skeleton width={70} />
            <Skeleton width={width} height={30} />
          </div>
        ))}
      </div>
      <div className="mc-panel">
        <Skeleton width={160} height={20} />
        <Skeleton width="100%" height={40} />
        <Skeleton width="100%" height={40} />
      </div>
    </div>
  )
}

// Totals ------------------------------------------------------------------------------------

type Bucket = 'pending_minor' | 'approved_minor' | 'paying_minor' | 'paid_minor'

/** One bucket summed over all programs, a sum for each currency: "$41.20" or "$41.20 + €3.00". */
function pooled(rows: readonly ProgramEarningsRow[], bucket: Bucket): string {
  const sums = new Map<string, number>()
  for (const row of rows) sums.set(row.currency, (sums.get(row.currency) ?? 0) + row[bucket])
  if (sums.size === 0) return formatMoney(0, 'USD')
  const shown = [...sums].filter(([, minor]) => minor !== 0)
  const list = shown.length > 0 ? shown : [[...sums][0]]
  return list.map(([currency, minor]) => formatMoney(minor, currency)).join(' + ')
}

function firstHoldEnd(rows: readonly ProgramEarningsRow[], now: Date): string | null {
  const ends = rows
    .filter((row) => row.pending_minor > 0 && row.next_release_at)
    .map((row) => Date.parse(row.next_release_at!))
    .filter((time) => time > now.getTime())
  if (ends.length === 0) return null
  return shortDay(new Date(Math.min(...ends)).toISOString(), now)
}

function Figure({
  label,
  value,
  lead = false,
  children,
}: {
  label: string
  value: string
  lead?: boolean
  children?: ReactNode
}) {
  return (
    <div className={lead ? 'mc-kpi is-lead' : 'mc-kpi'}>
      <dt className="mc-kpi-label">{label}</dt>
      <dd className="mc-kpi-value mc-num">{value}</dd>
      {children && <dd className="mc-kpi-change">{children}</dd>}
    </div>
  )
}

function Totals({ earnings }: { earnings: ProgramEarnings }) {
  const now = new Date()
  const terms = payoutsOn(earnings)
  const rows = earnings.programs
  const holdEnds = firstHoldEnd(rows, now)
  const sent = rows.some((row) => row.paying_minor !== 0 || row.paid_minor !== 0)
  const four = terms !== null || sent
  return (
    <dl className={`mc-kpis ${four ? 'mc-kpis-4' : 'pa-kpis-2'} pa-figures`}>
      <Figure label="Approved" value={pooled(rows, 'approved_minor')} lead>
        {terms ? 'Ready for your next payout' : 'Past the hold and yours'}
      </Figure>
      <Figure label="Pending" value={pooled(rows, 'pending_minor')}>
        {holdEnds ? `First hold ends ${holdEnds}` : 'Inside a program’s hold'}
      </Figure>
      {four && (
        <Figure label="On its way" value={pooled(rows, 'paying_minor')}>
          In a payout being sent
        </Figure>
      )}
      {four && (
        <Figure label="Paid" value={pooled(rows, 'paid_minor')}>
          Sent to your Stripe account
        </Figure>
      )}
    </dl>
  )
}

// Breakdown ---------------------------------------------------------------------------------

function Breakdown({ earnings }: { earnings: ProgramEarnings }) {
  const paying = payoutsOn(earnings) !== null
  const rule = payoutRuleLine(earnings)
  const programs = earnings.programs.filter(programHasEarnings)
  const payoutsToCome =
    !paying &&
    (earnings.payouts?.length ?? 0) === 0 &&
    earnings.programs.every((row) => row.paying_minor === 0 && row.paid_minor === 0)
  return (
    <>
      {programs.length > 0 && (
        <ByProgram
          programs={programs}
          paying={paying}
          foot={
            rule ??
            (payoutsToCome
              ? 'Payouts are not switched on yet. Your approved earnings are recorded here, and that money has already been collected from the brand.'
              : null)
          }
        />
      )}
      {paying && <Payouts payouts={earnings.payouts ?? []} />}
      {earnings.recent.length > 0 && <Recent recent={earnings.recent} />}
    </>
  )
}

function ByProgram({
  programs,
  paying,
  foot,
}: {
  programs: ProgramEarningsRow[]
  paying: boolean
  foot: string | null
}) {
  const sent = paying || programs.some((row) => row.paying_minor !== 0 || row.paid_minor !== 0)
  const money = (row: ProgramEarningsRow, bucket: Bucket) => (
    <td
      className={`is-num mc-num ${row[bucket] === 0 ? 'mc-muted' : ''}`}
      data-label={BUCKET_LABELS[bucket]}
    >
      {formatMoney(row[bucket], row.currency)}
    </td>
  )
  return (
    <Panel id="pa-by-program-title" title="By program" flush>
      <table className="mc-table" aria-labelledby="pa-by-program-title">
        <thead>
          <tr>
            <th scope="col">Program</th>
            <th scope="col" className="is-num">
              Pending
            </th>
            <th scope="col" className="is-num">
              Approved
            </th>
            {sent && (
              <th scope="col" className="is-num">
                On its way
              </th>
            )}
            {sent && (
              <th scope="col" className="is-num">
                Paid
              </th>
            )}
          </tr>
        </thead>
        <tbody>
          {programs.map((row) => (
            <tr key={row.program_id}>
              <th scope="row">
                {row.slug ? (
                  <a className="mc-link pa-strong" href={marketplaceHash(row.slug)}>
                    {row.name}
                  </a>
                ) : (
                  <strong className="pa-strong">{row.name}</strong>
                )}
                <span className="mc-sub">{programActivity(row)}</span>
              </th>
              {money(row, 'pending_minor')}
              {money(row, 'approved_minor')}
              {sent && money(row, 'paying_minor')}
              {sent && money(row, 'paid_minor')}
            </tr>
          ))}
        </tbody>
      </table>
      {foot && <p className="mc-panel-foot is-padded mc-muted">{foot}</p>}
    </Panel>
  )
}

const BUCKET_LABELS: Record<Bucket, string> = {
  pending_minor: 'Pending',
  approved_minor: 'Approved',
  paying_minor: 'On its way',
  paid_minor: 'Paid',
}

const PAYOUT_TONES: Record<ReturnType<typeof payoutTone>, PillTone> = {
  sent: 'info',
  paid: 'positive',
  returned: 'neutral',
}

function Payouts({ payouts }: { payouts: ProgramPayout[] }) {
  const [shown, setShown] = useState(PAYOUTS_SHOWN)
  const now = new Date()
  return (
    <Panel
      id="pa-payouts-title"
      title="Payouts"
      description="Each payout holds your approved money in one currency, from all programs."
      flush
    >
      {payouts.length === 0 ? (
        <p className="mc-empty-line">No payouts yet.</p>
      ) : (
        <>
          <table className="mc-table" aria-labelledby="pa-payouts-title">
            <thead>
              <tr>
                <th scope="col">Date</th>
                <th scope="col" className="is-num">
                  Amount
                </th>
                <th scope="col">Status</th>
              </tr>
            </thead>
            <tbody>
              {payouts.slice(0, shown).map((payout) => {
                const tone = payoutTone(payout.status)
                return (
                  <tr key={payout.id}>
                    <td data-label="Date">
                      {payout.created_at ? shortDay(payout.created_at, now) : '—'}
                    </td>
                    <td
                      className={`is-num mc-num ${tone === 'returned' ? 'pa-struck' : 'pa-strong'}`}
                      data-label="Amount"
                    >
                      {formatMoney(payout.amount_minor, payout.currency)}
                    </td>
                    <td data-label="Status">
                      <Pill tone={PAYOUT_TONES[tone]}>{payoutStatusLine(payout, now)}</Pill>
                    </td>
                  </tr>
                )
              })}
            </tbody>
          </table>
          {payouts.length > shown && (
            <ShowMore
              shown={shown}
              total={payouts.length}
              noun="payouts"
              onMore={() => setShown(payouts.length)}
            />
          )}
        </>
      )}
    </Panel>
  )
}

function commissionTone(commission: RecentCommission): PillTone {
  if (commission.status === 'approved') return 'positive'
  if (commission.status === 'reversed') return 'neutral'
  return 'warning'
}

function Recent({ recent }: { recent: RecentCommission[] }) {
  const [shown, setShown] = useState(RECENT_SHOWN)
  const [open, setOpen] = useState<RecentCommission | null>(null)
  const now = new Date()
  const withRewards = recent.some((commission) => commission.kind === 'reward')
  const withSales = recent.some((commission) => commission.kind !== 'reward')
  return (
    <Panel
      id="pa-recent-title"
      title={withRewards ? 'Recent earnings' : 'Recent commissions'}
      description="Open a row to see how it was worked out."
      flush
    >
      <table className="mc-table pa-recent" aria-labelledby="pa-recent-title">
        <thead>
          <tr>
            <th scope="col">Program</th>
            <th scope="col">{withRewards ? 'Date' : 'Sale date'}</th>
            {withSales && (
              <th scope="col" className="is-num">
                Sale
              </th>
            )}
            <th scope="col" className="is-num">
              You earn
            </th>
            <th scope="col">Status</th>
            <th scope="col">
              <span className="sr-only">Details</span>
            </th>
          </tr>
        </thead>
        <tbody>
          {recent.slice(0, shown).map((commission) => {
            const { amount, was } = commissionAmount(commission)
            const reward = rewardLine(commission)
            return (
              <tr key={commission.id}>
                <th scope="row">
                  <span className="pa-strong">{commission.program_name}</span>
                  {reward && <span className="mc-sub">{reward}</span>}
                  {commission.product_name && (
                    <span className="mc-sub">{commission.product_name}</span>
                  )}
                </th>
                <td data-label={withRewards ? 'Date' : 'Sale date'}>
                  {commission.paid_at ? shortDay(commission.paid_at, now) : '—'}
                </td>
                {withSales && (
                  <td className="is-num mc-num" data-label="Sale">
                    {commission.sale_amount_minor === null
                      ? '—'
                      : formatMoney(commission.sale_amount_minor, commission.currency)}
                  </td>
                )}
                <td
                  className={`is-num mc-num ${commission.status === 'reversed' ? 'pa-struck' : 'pa-strong'}`}
                  data-label="You earn"
                >
                  {amount}
                  {was && <span className="mc-sub">was {was}</span>}
                </td>
                <td data-label="Status">
                  <Pill tone={commissionTone(commission)}>
                    {commissionStatusLine(commission, now)}
                  </Pill>
                </td>
                <td className="pa-row-action">
                  <button
                    type="button"
                    className="mc-btn mc-btn-quiet"
                    aria-label={`Details of the ${commission.program_name} ${reward ? 'reward' : 'sale'}${commission.paid_at ? ` on ${shortDay(commission.paid_at, now)}` : ''}`}
                    onClick={() => setOpen(commission)}
                  >
                    Details
                  </button>
                </td>
              </tr>
            )
          })}
        </tbody>
      </table>
      {recent.length > shown && (
        <ShowMore
          shown={shown}
          total={recent.length}
          noun={withRewards ? 'earnings' : 'commissions'}
          onMore={() => setShown(recent.length)}
        />
      )}
      {open && <CommissionDetails commission={open} onClose={() => setOpen(null)} />}
    </Panel>
  )
}

/** One sale or reward: what it was, what it earned, and each step it went through. */
function CommissionDetails({
  commission,
  onClose,
}: {
  commission: RecentCommission
  onClose: () => void
}) {
  const now = new Date()
  const money = (minor: number) => formatMoney(minor, commission.currency)
  const reward = commission.kind === 'reward'
  const refunded =
    commission.status !== 'reversed' && commission.earned_minor > commission.amount_minor
      ? commission.earned_minor - commission.amount_minor
      : 0
  const holdOver =
    commission.hold_until !== null && Date.parse(commission.hold_until) <= now.getTime()
  const steps: { when: string | null; what: string }[] = [
    { when: commission.paid_at, what: reward ? 'Event recorded' : 'Sale made through your link' },
    commission.hold_until
      ? {
          when: commission.hold_until,
          what:
            holdOver || (commission.status !== 'held' && commission.status !== 'owed')
              ? 'Hold ended'
              : 'Hold ends',
        }
      : null,
    commission.approved_at ? { when: commission.approved_at, what: 'Approved' } : null,
    commission.status === 'reversed'
      ? {
          when: null,
          what: reward ? 'Rejected by the brand' : 'Returned to the brand after a refund',
        }
      : null,
  ].filter((step): step is { when: string | null; what: string } => step !== null)

  return (
    <Dialog
      open
      onOpenChange={(next) => {
        if (!next) onClose()
      }}
      title={reward ? (rewardLine(commission) ?? 'Reward') : `${commission.program_name} sale`}
      description={commissionStatusLine(commission, now)}
    >
      <dl className="pa-maths">
        <div>
          <dt>Program</dt>
          <dd>{commission.program_name}</dd>
        </div>
        {commission.product_name && (
          <div>
            <dt>Product</dt>
            <dd>{commission.product_name}</dd>
          </div>
        )}
        {commission.sale_amount_minor !== null && (
          <div>
            <dt>Sale</dt>
            <dd className="mc-num">{money(commission.sale_amount_minor)}</dd>
          </div>
        )}
        <div>
          <dt>{reward ? 'Reward' : 'Your commission'}</dt>
          <dd className="mc-num">{money(commission.earned_minor)}</dd>
        </div>
        {refunded > 0 && (
          <div>
            <dt>Part refunded</dt>
            <dd className="mc-num is-negative">−{money(refunded)}</dd>
          </div>
        )}
        <div className="pa-maths-total">
          <dt>{commission.status === 'reversed' ? 'Given back' : 'You earn'}</dt>
          <dd className={`mc-num ${commission.status === 'reversed' ? 'pa-struck' : ''}`}>
            {commission.status === 'reversed'
              ? money(commission.earned_minor)
              : money(commission.amount_minor)}
          </dd>
        </div>
      </dl>
      {!reward && (
        <p className="mc-muted pa-small">
          Commission is worked out on what the brand received, after tax and any store fee.
        </p>
      )}
      <ol className="pa-steps" aria-label="What happened">
        {steps.map((step, index) => (
          <li key={index}>
            <span>{step.what}</span>
            {step.when && <time dateTime={step.when}>{shortDay(step.when, now)}</time>}
          </li>
        ))}
      </ol>
      <div className="pa-dialog-actions">
        <button type="button" className="mc-btn mc-btn-secondary" onClick={onClose}>
          Close
        </button>
      </div>
    </Dialog>
  )
}
