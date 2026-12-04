import { oneOf, record, text } from '../../marketplace/model'

/**
 * Enrollment status: a brand whose product starts in groups (a course, a marathon, a
 * cohort) tells its creators whether people can register now, join a waitlist, or neither,
 * and when the next group starts. It is a notice, not a term: links work whatever it says.
 */

export const ENROLLMENT_STATUSES = ['open', 'waitlist', 'closed'] as const
export type EnrollmentStatus = (typeof ENROLLMENT_STATUSES)[number]

export interface ProgramEnrollment {
  program_id: string
  slug: string
  status: EnrollmentStatus
  /** `2027-01-11`. Null when the brand gave none, or when it has passed. */
  next_start_on: string | null
}

export class EnrollmentUnreadable extends Error {
  constructor() {
    super('The enrollment answer could not be read.')
    this.name = 'EnrollmentUnreadable'
  }
}

function calendarDay(value: unknown): string | null | undefined {
  if (value === null || value === undefined) return null
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return undefined
  const time = Date.parse(`${value}T00:00:00Z`)
  return Number.isFinite(time) && new Date(time).toISOString().slice(0, 10) === value
    ? value
    : undefined
}

function readOne(value: unknown): ProgramEnrollment {
  const row = record(value)
  const programId = text(row?.program_id)
  const slug = text(row?.slug)
  const status = oneOf(row?.status, ENROLLMENT_STATUSES)
  const start = calendarDay(row?.next_start_on)
  if (!programId || !slug || !status || start === undefined) throw new EnrollmentUnreadable()
  return { program_id: programId, slug, status, next_start_on: start }
}

/** Every notice the creator can see. */
export function readProgramEnrollments(value: unknown): ProgramEnrollment[] {
  const body = record(value)
  if (!body || !Array.isArray(body.programs)) throw new EnrollmentUnreadable()
  return body.programs.map(readOne)
}

// Words ----------------------------------------------------------------------------------------

export const ENROLLMENT_WORDS: Record<
  EnrollmentStatus,
  { label: string; tone: 'positive' | 'warning' | 'neutral'; copy: string; info: string }
> = {
  open: {
    label: 'Enrollment open',
    tone: 'positive',
    copy: 'Copy enrollment link',
    info: 'People who click can register for the next start.',
  },
  waitlist: {
    label: 'Waitlist open',
    tone: 'warning',
    copy: 'Copy waitlist link',
    info: 'People who click can join the waitlist for a later start.',
  },
  closed: {
    label: 'Enrollment closed',
    tone: 'neutral',
    copy: 'Copy link',
    info: 'Registration and the waitlist are closed right now. Your link still works, so you can share it ahead of the next start.',
  },
}

const longDate = new Intl.DateTimeFormat('en-GB', {
  weekday: 'long',
  day: 'numeric',
  month: 'long',
  year: 'numeric',
  timeZone: 'UTC',
})

/** "Next start: Monday 11 January 2027", or null without a date. */
export function nextStartLine(enrollment: Pick<ProgramEnrollment, 'next_start_on'>): string | null {
  if (!enrollment.next_start_on) return null
  const day = new Date(`${enrollment.next_start_on}T00:00:00Z`)
  const words = longDate
    .formatToParts(day)
    .filter((part) => part.type !== 'literal')
    .map((part) => part.value)
    .join(' ')
  return `Next start: ${words}`
}

/** "Enrollment open · next start Monday 11 January 2027": one line for a card. */
export function enrollmentLine(enrollment: ProgramEnrollment): string {
  const start = nextStartLine(enrollment)
  const label = ENROLLMENT_WORDS[enrollment.status].label
  return start ? `${label} · ${start.replace('Next start:', 'next start')}` : label
}
