import { useState } from 'react'
import type { ReactNode } from 'react'
import { Download } from 'lucide-react'
import { downloadCsv } from '../../merchant/csv'
import { formatCompact } from '../../merchant/format'
import { formatMoney } from '../../merchant/programs'
import { LineChart } from '../../merchant/ui/Charts'
import { seriesColors } from '../../merchant/ui/chart-utils'
import { PageHeader, Panel, Pill, Segmented, Select, Skeleton } from '../../merchant/ui/Primitives'
import type { PartnerDataGateway } from '../../features/partner/api'
import { productRatesLine } from '../../features/marketplace/model'
import { shortDay } from '../../features/partner/earnings/earnings'
import {
  COUNT_LABELS,
  conversionOf,
  countKinds,
  countOf,
  creditedTitle,
  earnFromOf,
} from '../../features/partner/links/earnFrom'
import type { CountKind, EarnFrom } from '../../features/partner/links/earnFrom'
import {
  PERFORMANCE_DAYS,
  axisDay,
  axisMoney,
  changeAgainst,
  changeAmount,
  changeRest,
  channelRows,
  clicksOr,
  conversionText,
  countText,
  dayAsTime,
  earningsPerClickText,
  latestEmpty,
  latestTitle,
  latestWhat,
  performanceErrorMessage,
  periodLine,
  quietLinksLine,
  saleStatus,
  tooltipDay,
} from '../../features/partner/performance/performance'
import type {
  PerformanceDays,
  PerformanceMoney,
  PerformanceProgram,
  ProgramPerformance,
} from '../../features/partner/performance/performance'
import { useProgramPerformance } from '../../features/partner/performance/useProgramPerformance'
import { JoinFirst, LoadFailed } from './shared'
import { StepsPanel } from './Steps'
import { pillTone } from './words'

/**
 * Results for one program over 7, 30 or 90 days: what was earned, the clicks and what they
 * turned into, day by day and link by link, and the program's money to date. A program that
 * pays for events, such as sign-ups, shows events where sales are (beside them when it pays
 * for both) and what each reward brought.
 */

type Metric = 'clicks' | CountKind | 'earnings'

const ONE_AND_MANY: Record<Exclude<Metric, 'earnings'>, [one: string, many: string]> = {
  clicks: ['click', 'clicks'],
  sales: ['sale', 'sales'],
  events: ['event', 'events'],
}

const DAY_OPTIONS = PERFORMANCE_DAYS.map((days) => ({ value: String(days), label: `${days} days` }))

const plural = (value: number, one: string, many: string) =>
  `${countText(value)} ${value === 1 ? one : many}`

export function PerformancePage({ gateway }: { gateway: PartnerDataGateway }) {
  const { state, picked, selectProgram, selectDays, retry } = useProgramPerformance(gateway)
  const answer = state.status === 'ready' ? state.performance : null
  const program = answer?.program ?? null
  const programs = answer && program ? withShown(answer.programs, program) : []

  return (
    <div
      className="mc-page"
      aria-busy={state.status === 'loading' || (state.status === 'ready' && state.loading)}
    >
      <PageHeader
        title="Performance"
        description={
          answer && program
            ? `${program.name} · ${periodLine(answer.starts_on, answer.ends_on)}`
            : 'Clicks, sales and earnings from the programs you joined.'
        }
        actions={
          answer && program ? (
            <>
              {programs.length > 1 && (
                <Select
                  label="Program"
                  hideLabel
                  value={picked.slug ?? program.slug}
                  options={programs.map((item) => ({ value: item.slug, label: item.name }))}
                  onChange={selectProgram}
                />
              )}
              <Segmented
                label="Days"
                options={DAY_OPTIONS}
                value={String(picked.days)}
                onChange={(days) => selectDays(Number(days) as PerformanceDays)}
              />
            </>
          ) : undefined
        }
      />

      {state.status === 'loading' && <PerformanceSkeleton />}

      {(state.status === 'hidden' || (answer && !program)) && (
        <JoinFirst>Join a program to see your clicks, sales and earnings here.</JoinFirst>
      )}

      {state.status === 'error' && (
        <LoadFailed
          title="Performance did not load"
          message={performanceErrorMessage(state.error)}
          onRetry={state.error?.code === 'not_authenticated' ? undefined : retry}
        />
      )}

      {state.status === 'ready' && state.failed && (
        <LoadFailed
          title="That did not load"
          message={performanceErrorMessage(state.failed)}
          onRetry={state.failed.code === 'not_authenticated' ? undefined : retry}
        />
      )}

      {answer && program && (
        <Results
          gateway={gateway}
          answer={answer}
          program={program}
          stale={state.status === 'ready' && state.loading}
        />
      )}

      {state.status === 'ready' && state.loading && (
        <p className="sr-only" role="status">
          Loading your results
        </p>
      )}
    </div>
  )
}

/** The program on screen is always offered, even if the list somehow leaves it out. */
function withShown(programs: readonly PerformanceProgram[], shown: PerformanceProgram) {
  return programs.some((item) => item.slug === shown.slug) ? [...programs] : [shown, ...programs]
}

function Results({
  gateway,
  answer,
  program,
  stale,
}: {
  gateway: PartnerDataGateway
  answer: ProgramPerformance
  program: PerformanceProgram
  stale: boolean
}) {
  const earnFrom = earnFromOf(program)
  // A program that pays for sales has no rewards, whatever the answer holds.
  const rewards =
    earnFrom !== 'sales' && ((answer.rewards?.length ?? 0) > 0 || answer.budget_reached === true)
  return (
    <div className={stale ? 'pa-stack is-stale' : 'pa-stack'}>
      {answer.budget_reached && earnFrom !== 'sales' && (
        <p className="pa-notice" role="status">
          This program’s reward budget is used up for this month. New events earn nothing until it
          resets{earnFrom === 'both' ? '; sales still earn commission' : ''}.
        </p>
      )}
      <Figures answer={answer} currency={program.currency} earnFrom={earnFrom} />
      <DailyChart key={earnFrom} answer={answer} program={program} earnFrom={earnFrom} />
      <StepsPanel
        gateway={gateway}
        slug={program.slug}
        days={answer.days}
        programName={program.name}
      />
      <div className="mc-grid">
        <div className="mc-span-8 pa-stack">
          <Channels answer={answer} currency={program.currency} earnFrom={earnFrom} />
          {rewards && <Rewards answer={answer} currency={program.currency} />}
        </div>
        <div className="mc-span-4">
          <Money answer={answer} program={program} />
        </div>
      </div>
    </div>
  )
}

function changeLine(
  current: number,
  previous: number,
  days: PerformanceDays,
  amount: (value: number) => string,
): ReactNode {
  const change = changeAgainst(current, previous)
  if (!change) return null
  const moved = changeAmount(change, amount)
  const tone =
    change.direction === 'up' ? 'is-positive' : change.direction === 'down' ? 'is-negative' : ''
  return (
    <>
      {moved && <span className={tone}>{moved}</span>}
      {moved && ' '}
      {changeRest(change, days)}
    </>
  )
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

function Figures({
  answer,
  currency,
  earnFrom,
}: {
  answer: ProgramPerformance
  currency: string
  earnFrom: EarnFrom
}) {
  const { totals, previous, days } = answer
  const money = (minor: number) => formatMoney(minor, currency)
  const counts = countKinds(earnFrom)
  const turnsInto = conversionOf(earnFrom)
  return (
    <dl className={`mc-kpis ${counts.length > 1 ? 'mc-kpis-5' : 'mc-kpis-4'} pa-figures`}>
      <Figure label="Earnings" value={money(totals.earnings_minor)} lead>
        {changeLine(totals.earnings_minor, previous.earnings_minor, days, money)}
      </Figure>
      <Figure label="Clicks" value={countText(totals.clicks)}>
        {changeLine(totals.clicks, previous.clicks, days, countText)}
      </Figure>
      {counts.map((kind) => (
        <Figure key={kind} label={COUNT_LABELS[kind]} value={countText(countOf(totals, kind))}>
          {changeLine(countOf(totals, kind), countOf(previous, kind), days, countText)}
        </Figure>
      ))}
      <Figure label="Conversion" value={conversionText(countOf(totals, turnsInto), totals.clicks)}>
        {COUNT_LABELS[turnsInto]} ÷ clicks
      </Figure>
    </dl>
  )
}

function metricsOf(earnFrom: EarnFrom): { value: Metric; label: string }[] {
  return [
    { value: 'clicks', label: 'Clicks' },
    ...countKinds(earnFrom).map((kind) => ({ value: kind, label: COUNT_LABELS[kind] })),
    { value: 'earnings', label: 'Earnings' },
  ]
}

/** The daily rows as a spreadsheet: the same numbers the chart and its table show. */
function downloadDaily(
  answer: ProgramPerformance,
  program: PerformanceProgram,
  earnFrom: EarnFrom,
) {
  const counts = countKinds(earnFrom)
  const header = [
    'Day',
    'Clicks',
    ...counts.map((kind) => COUNT_LABELS[kind]),
    `Earnings (${program.currency})`,
  ]
  const rows = answer.daily.map((row) => [
    row.day,
    row.clicks,
    ...counts.map((kind) => countOf(row, kind)),
    (row.earnings_minor / 100).toFixed(2),
  ])
  downloadCsv(`${program.slug}-${answer.starts_on}-to-${answer.ends_on}.csv`, [header, ...rows])
}

function DailyChart({
  answer,
  program,
  earnFrom,
}: {
  answer: ProgramPerformance
  program: PerformanceProgram
  earnFrom: EarnFrom
}) {
  const [metric, setMetric] = useState<Metric>('clicks')
  const { daily, days } = answer
  const currency = program.currency
  const metrics = metricsOf(earnFrom)
  const counts = countKinds(earnFrom)
  const title = `${metrics.find((option) => option.value === metric)!.label} per day`
  const value = (row: ProgramPerformance['daily'][number]) =>
    metric === 'earnings'
      ? row.earnings_minor
      : metric === 'clicks'
        ? row.clicks
        : countOf(row, metric)
  const last = daily.length - 1

  return (
    <Panel
      id="pa-chart-title"
      title={title}
      actions={
        <div className="pa-panel-tools">
          <Segmented label="Chart shows" options={metrics} value={metric} onChange={setMetric} />
          <button
            type="button"
            className="mc-btn mc-btn-quiet"
            onClick={() => downloadDaily(answer, program, earnFrom)}
          >
            <Download size={16} aria-hidden="true" />
            <span>CSV</span>
          </button>
        </div>
      }
    >
      <LineChart
        label={`${title}, ${periodLine(answer.starts_on, answer.ends_on)}`}
        height={240}
        series={[
          {
            key: metric,
            label: title,
            color: seriesColors[0],
            // The last day is today, which is not over yet.
            points: daily.map((row, index) => ({
              time: dayAsTime(row.day),
              value: value(row),
              partial: index === last,
            })),
          },
        ]}
        formatX={axisDay}
        formatTooltip={tooltipDay}
        formatValue={(amount) =>
          metric === 'earnings'
            ? formatMoney(amount, currency)
            : plural(amount, ...ONE_AND_MANY[metric])
        }
        formatTick={metric === 'earnings' ? (amount) => axisMoney(amount, currency) : formatCompact}
        empty={`No ${metric} in these ${days} days`}
      />
      {/* The same days for a screen reader. */}
      <div className="sr-only">
        <table>
          <caption>
            {earnFrom === 'sales'
              ? 'Clicks, sales and earnings per day'
              : `Clicks, ${counts.join(', ')} and earnings per day`}
          </caption>
          <thead>
            <tr>
              <th scope="col">Day</th>
              <th scope="col">Clicks</th>
              {counts.map((kind) => (
                <th key={kind} scope="col">
                  {COUNT_LABELS[kind]}
                </th>
              ))}
              <th scope="col">Earnings</th>
            </tr>
          </thead>
          <tbody>
            {daily.map((row) => (
              <tr key={row.day}>
                <th scope="row">{tooltipDay(row.day)}</th>
                <td>{countText(row.clicks)}</td>
                {counts.map((kind) => (
                  <td key={kind}>{countText(countOf(row, kind))}</td>
                ))}
                <td>{formatMoney(row.earnings_minor, currency)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </Panel>
  )
}

function Channels({
  answer,
  currency,
  earnFrom,
}: {
  answer: ProgramPerformance
  currency: string
  earnFrom: EarnFrom
}) {
  const { rows, quiet } = channelRows(answer.channels)
  const quietLine = quietLinksLine(quiet, rows.length, answer.days, earnFrom)
  const counts = countKinds(earnFrom)
  const turnsInto = conversionOf(earnFrom)
  return (
    <Panel id="pa-channels-title" title="By channel" flush>
      {rows.length > 0 ? (
        <table className="mc-table" aria-labelledby="pa-channels-title">
          <thead>
            <tr>
              <th scope="col">Channel</th>
              <th scope="col" className="is-num">
                Clicks
              </th>
              {counts.map((kind) => (
                <th key={kind} scope="col" className="is-num">
                  {COUNT_LABELS[kind]}
                </th>
              ))}
              <th scope="col" className="is-num">
                Conversion
              </th>
              <th scope="col" className="is-num">
                Earnings
              </th>
              <th scope="col" className="is-num">
                Per click
              </th>
            </tr>
          </thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.link_id ?? 'none'}>
                <td>
                  <strong className="pa-strong">{row.name}</strong>
                  {row.kind === 'none' && (
                    <span className="mc-sub">
                      {creditedTitle(earnFrom)} we could not tie to a link
                    </span>
                  )}
                </td>
                <td className="is-num mc-num" data-label="Clicks">
                  {countText(row.clicks)}
                </td>
                {counts.map((kind) => (
                  <td key={kind} className="is-num mc-num" data-label={COUNT_LABELS[kind]}>
                    {countText(countOf(row, kind))}
                  </td>
                ))}
                <td className="is-num mc-num" data-label="Conversion">
                  {conversionText(countOf(row, turnsInto), row.clicks)}
                </td>
                <td className="is-num mc-num pa-strong" data-label="Earnings">
                  {formatMoney(row.earnings_minor, currency)}
                </td>
                <td className="is-num mc-num" data-label="Per click">
                  {earningsPerClickText(row.earnings_minor, row.clicks, currency)}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      ) : (
        <p className="mc-empty-line pa-inset">
          {quietLine ?? `No ${clicksOr(earnFrom)} in these ${answer.days} days.`}{' '}
          <a className="mc-link" href="#links">
            Share one of your links
          </a>{' '}
          to get your first clicks.
        </p>
      )}
      {rows.length > 0 && quietLine && (
        <p className="mc-panel-foot is-padded mc-muted">{quietLine}</p>
      )}
    </Panel>
  )
}

function Rewards({ answer, currency }: { answer: ProgramPerformance; currency: string }) {
  const rewards = answer.rewards ?? []
  return (
    <Panel
      id="pa-rewards-title"
      title="Rewards"
      description={
        answer.budget_reached
          ? 'Budget reached for this month'
          : 'What each event pays and what it brought.'
      }
      flush
    >
      {rewards.length > 0 && (
        <table className="mc-table" aria-labelledby="pa-rewards-title">
          <thead>
            <tr>
              <th scope="col">Reward</th>
              <th scope="col" className="is-num">
                Each
              </th>
              <th scope="col" className="is-num">
                Events
              </th>
              <th scope="col" className="is-num">
                Earnings
              </th>
            </tr>
          </thead>
          <tbody>
            {rewards.map((reward) => (
              <tr key={reward.key}>
                <td>
                  <strong className="pa-strong">{reward.label}</strong>
                </td>
                <td className="is-num mc-num" data-label="Each">
                  {formatMoney(reward.amount_minor, currency)}
                </td>
                <td
                  className={`is-num mc-num ${reward.count === 0 ? 'mc-muted' : ''}`}
                  data-label="Events"
                >
                  {countText(reward.count)}
                </td>
                <td
                  className={`is-num mc-num ${reward.earnings_minor === 0 ? 'mc-muted' : 'pa-strong'}`}
                  data-label="Earnings"
                >
                  {formatMoney(reward.earnings_minor, currency)}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
    </Panel>
  )
}

const NO_MONEY: PerformanceMoney = {
  pending_minor: 0,
  approved_minor: 0,
  paying_minor: 0,
  paid_minor: 0,
  next_release_at: null,
}

function Money({ answer, program }: { answer: ProgramPerformance; program: PerformanceProgram }) {
  const now = new Date()
  const money = answer.money ?? NO_MONEY
  const amount = (minor: number) => formatMoney(minor, program.currency)
  const holdEnds =
    money.pending_minor > 0 &&
    money.next_release_at &&
    Date.parse(money.next_release_at) > now.getTime()
      ? shortDay(money.next_release_at, now)
      : null
  const notes = [
    holdEnds && `First hold ends ${holdEnds}`,
    money.paying_minor > 0 && `${amount(money.paying_minor)} is on its way to you`,
  ].filter((note): note is string => Boolean(note))
  const earnFrom = earnFromOf(program)
  const rates = productRatesLine(program)
  return (
    <Panel
      id="pa-money-title"
      title="Your money"
      description={`All ${program.name} earnings to date.`}
      className="pa-money"
    >
      <dl className="pa-money-figures">
        <div>
          <dt>Pending</dt>
          <dd className="mc-num">{amount(money.pending_minor)}</dd>
        </div>
        <div>
          <dt>Approved</dt>
          <dd className="mc-num">{amount(money.approved_minor)}</dd>
        </div>
        <div>
          <dt>Paid</dt>
          <dd className="mc-num">{amount(money.paid_minor)}</dd>
        </div>
      </dl>
      {rates && <p className="mc-panel-note mc-muted">{rates}</p>}
      {notes.length > 0 && <p className="mc-panel-note mc-muted">{notes.join(' · ')}</p>}
      <div className="pa-latest">
        <h3 id="pa-latest-title">{latestTitle(earnFrom)}</h3>
        {answer.latest.length > 0 ? (
          <ul aria-labelledby="pa-latest-title">
            {answer.latest.map((sale, index) => {
              const status = saleStatus(sale.status, sale.kind)
              return (
                <li key={index} className={sale.status === 'reversed' ? 'is-returned' : undefined}>
                  <span className="pa-latest-what">
                    {sale.paid_at && <>{shortDay(sale.paid_at, now)} · </>}
                    {latestWhat(sale)}
                  </span>
                  <span className="pa-latest-amount mc-num">{amount(sale.amount_minor)}</span>
                  <Pill tone={pillTone(status.tone)}>{status.label}</Pill>
                </li>
              )
            })}
          </ul>
        ) : (
          <p className="mc-muted">{latestEmpty(earnFrom)}</p>
        )}
      </div>
      <a className="mc-link" href="#earnings">
        See all earnings
      </a>
    </Panel>
  )
}

function PerformanceSkeleton() {
  return (
    <div className="pa-stack" aria-hidden="true">
      <div className="mc-kpis mc-kpis-4">
        {[150, 90, 70, 80].map((width, index) => (
          <div key={index} className="mc-kpi">
            <Skeleton width={84} />
            <Skeleton width={width} height={index === 0 ? 34 : 26} />
          </div>
        ))}
      </div>
      <div className="mc-panel">
        <Skeleton width={150} height={20} />
        <Skeleton width="100%" height={240} />
      </div>
    </div>
  )
}
