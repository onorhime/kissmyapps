import { record, text } from '../../marketplace/model'
import { PERFORMANCE_DAYS } from './performance'
import type { PerformanceDays } from './performance'

/**
 * The steps a brand shows its creators: one of its saved funnels, such as "Account created",
 * then "Trial started", then "Subscribed". For one program and the days of the Performance
 * page, a creator reads the clicks on their links and how many of the people they sent
 * reached each step, in order. `funnel` is null while the brand shows no steps.
 */

export interface ProgramStep {
  label: string
  people: number
}

export interface ProgramStepsFunnel {
  name: string
  /** How long after the first step a person has to reach the last one. */
  window_seconds: number
  clicks: number
  steps: ProgramStep[]
}

export interface ProgramSteps {
  program_id: string
  days: PerformanceDays
  starts_on: string
  ends_on: string
  funnel: ProgramStepsFunnel | null
}

export interface ProgramStepsQuery {
  slug: string
  days: PerformanceDays
}

export class StepsUnreadable extends Error {
  constructor() {
    super('The steps answer could not be read.')
    this.name = 'StepsUnreadable'
  }
}

const day = (value: unknown) =>
  typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value) ? value : null

/** A count of people or clicks: whole and never negative. A sum may arrive as digits. */
function count(value: unknown): number | null {
  const number =
    typeof value === 'string' && /^\d{1,15}$/.test(value)
      ? Number(value)
      : typeof value === 'number'
        ? value
        : null
  return number !== null && Number.isSafeInteger(number) && number >= 0 ? number : null
}

function readStep(value: unknown): ProgramStep {
  const row = record(value)
  const label = text(row?.label)
  const people = count(row?.people)
  if (!label || people === null) throw new StepsUnreadable()
  return { label, people }
}

function readFunnel(value: unknown): ProgramStepsFunnel | null {
  if (value === null || value === undefined) return null
  const row = record(value)
  const name = text(row?.name)
  const windowSeconds = count(row?.window_seconds)
  const clicks = count(row?.clicks)
  if (!row || !name || !windowSeconds || clicks === null || !Array.isArray(row.steps))
    throw new StepsUnreadable()
  const steps = row.steps.map(readStep)
  // A funnel has 2 to 10 steps, and nobody reaches a step without the one before it.
  if (steps.length < 2 || steps.length > 10) throw new StepsUnreadable()
  if (steps.some((step, index) => index > 0 && step.people > steps[index - 1].people))
    throw new StepsUnreadable()
  return { name, window_seconds: windowSeconds, clicks, steps }
}

export function readProgramSteps(value: unknown): ProgramSteps {
  const body = record(value)
  const programId = text(body?.program_id)
  const days = PERFORMANCE_DAYS.find((option) => option === body?.days)
  const startsOn = day(body?.starts_on)
  const endsOn = day(body?.ends_on)
  if (!body || !programId || !days || !startsOn || !endsOn) throw new StepsUnreadable()
  return {
    program_id: programId,
    days,
    starts_on: startsOn,
    ends_on: endsOn,
    funnel: readFunnel(body.funnel),
  }
}

/** "within 7 days", "within 30 minutes": the funnel windows a brand can choose. */
export function windowPhrase(seconds: number): string {
  if (seconds % 86400 === 0) {
    const days = seconds / 86400
    return `within ${days} ${days === 1 ? 'day' : 'days'}`
  }
  if (seconds % 3600 === 0) {
    const hours = seconds / 3600
    return `within ${hours} ${hours === 1 ? 'hour' : 'hours'}`
  }
  const minutes = Math.max(1, Math.round(seconds / 60))
  return `within ${minutes} ${minutes === 1 ? 'minute' : 'minutes'}`
}

/**
 * One step's share of the one before: "25%". Null when there was nothing before, and when
 * the part is larger: people can reach step 1 from clicks made before the days shown.
 */
export function shareOf(part: number, whole: number): string | null {
  if (whole <= 0 || part > whole) return null
  const share = (part / whole) * 100
  if (share > 0 && share < 1) return '<1%'
  return `${Math.round(share)}%`
}
