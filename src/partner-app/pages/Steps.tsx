import { useEffect, useState } from 'react'
import { ErrorNote, Panel } from '../../merchant/ui/Primitives'
import type { PartnerDataGateway, PartnerDataResult } from '../../features/partner/api'
import type { PerformanceDays } from '../../features/partner/performance/performance'
import { countText } from '../../features/partner/performance/performance'
import { shareOf, windowPhrase } from '../../features/partner/performance/steps'
import type { ProgramSteps, ProgramStepsFunnel } from '../../features/partner/performance/steps'

/**
 * The steps a brand chose to show its creators, under the Performance chart: clicks on the
 * creator's links, then how many of the people they sent reached each step, such as
 * "Account created", then "Trial started", then "Subscribed". Nothing shows while the brand
 * shows no steps, or in a deployment without them.
 */

type Answer = { key: string; result: PartnerDataResult<ProgramSteps | null> }

const unreachable: PartnerDataResult<ProgramSteps | null> = {
  data: null,
  status: 'error',
  error: { code: 'temporarily_unavailable', message: 'Temporarily unavailable.', retryable: true },
}

export function StepsPanel({
  gateway,
  slug,
  days,
  programName,
}: {
  gateway: PartnerDataGateway
  slug: string
  days: PerformanceDays
  programName: string
}) {
  const key = `${slug}:${days}`
  const [answer, setAnswer] = useState<Answer | null>(null)
  // The last answer that had steps, kept on screen while another program or period loads.
  const [shown, setShown] = useState<{ key: string; funnel: ProgramStepsFunnel } | null>(null)
  const [attempt, setAttempt] = useState(0)

  useEffect(() => {
    if (!gateway.getProgramSteps) return
    let current = true
    gateway.getProgramSteps({ slug, days }).then(
      (result) => {
        if (!current) return
        setAnswer({ key, result })
        // A failure keeps what was on screen; an answer replaces it, also with nothing.
        if (!result.error)
          setShown(result.data?.funnel ? { key, funnel: result.data.funnel } : null)
      },
      () => {
        if (current) setAnswer({ key, result: unreachable })
      },
    )
    return () => {
      current = false
    }
  }, [gateway, slug, days, key, attempt])

  if (!gateway.getProgramSteps) return null
  const loading = answer?.key !== key
  const failed = !loading && answer?.result.error ? answer.result.error : null

  // A failure that trying again can mend gets a line in the panel; anything else, such as a
  // database without steps yet, shows nothing.
  if (failed && !shown) {
    if (!failed.retryable) return null
    return (
      <Panel id="pa-journey-title" title="Steps after the click">
        <ErrorNote message="Your steps did not load." onRetry={() => setAttempt((n) => n + 1)} />
      </Panel>
    )
  }
  if (!shown) return null
  const { funnel } = shown
  const stale = loading || shown.key !== key

  return (
    <Panel
      id="pa-journey-title"
      title="Steps after the click"
      className={stale ? 'pa-journey is-stale' : 'pa-journey'}
      description={`What the people your links sent did next, as ${programName} counts it in “${funnel.name}”.`}
    >
      {failed && (
        <ErrorNote
          message="These steps are not up to date."
          onRetry={() => setAttempt((n) => n + 1)}
        />
      )}
      <StepList funnel={funnel} />
      <p className="mc-sub pa-journey-note">
        Each person counts once, for the creator whose link they opened last, and only for the steps
        they reached in order {windowPhrase(funnel.window_seconds)} of the first. You see numbers
        only, never who the people are.
      </p>
    </Panel>
  )
}

function StepList({ funnel }: { funnel: ProgramStepsFunnel }) {
  const rows = [
    { label: 'Clicks on your links', value: funnel.clicks, noun: 'clicks' as const },
    ...funnel.steps.map((step) => ({
      label: step.label,
      value: step.people,
      noun: 'people' as const,
    })),
  ]
  // People can reach step 1 from clicks made before these days, so the widest bar is the
  // largest row, not always the clicks.
  const widest = Math.max(1, ...rows.map((row) => row.value))
  return (
    <ol className="mc-funnel pa-journey-list">
      {rows.map((row, index) => {
        const before = index > 0 ? rows[index - 1] : null
        const share = before ? shareOf(row.value, before.value) : null
        const unit =
          row.noun === 'clicks'
            ? row.value === 1
              ? 'click'
              : 'clicks'
            : row.value === 1
              ? 'person'
              : 'people'
        return (
          <li key={`${index}:${row.label}`} className="mc-funnel-step">
            <div className="mc-funnel-head">
              <span className="mc-funnel-num mc-num" aria-hidden="true">
                {index === 0 ? '' : index}
              </span>
              <span className="mc-funnel-name">
                {index > 0 && <span className="sr-only">Step {index}: </span>}
                {row.label}
                {before && share && (
                  <span className="mc-sub">
                    {share} of {index === 1 ? 'clicks' : `“${before.label}”`}
                  </span>
                )}
              </span>
              <span className="mc-funnel-count">
                <strong className="mc-num">{countText(row.value)}</strong>
                <span className="mc-muted">{unit}</span>
              </span>
            </div>
            <div className="mc-funnel-track" aria-hidden="true">
              {row.value > 0 && (
                <span
                  className="mc-funnel-bar"
                  style={{ width: `${(row.value / widest) * 100}%` }}
                />
              )}
            </div>
          </li>
        )
      })}
    </ol>
  )
}
