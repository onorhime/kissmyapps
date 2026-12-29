import { requireSupabaseClient } from '../../../lib/supabase'
import { formatMoney } from '../../../merchant/programs'

/**
 * Programs whose brand pays the creator directly, outside KissMyApps: what each brand owes the
 * creator and by when, the payments the brands recorded, which the creator confirms or reports,
 * and where the creator asked to be paid. The calls to `partner_program_direct`,
 * `partner_program_direct_respond` and `partner_save_payment_details`. Every backend shape is
 * read in this file only. Money arrives in minor units.
 */

export const PAYMENT_METHODS = ['bank_transfer', 'mobile_money', 'paypal', 'wise', 'other'] as const
export type PaymentMethod = (typeof PAYMENT_METHODS)[number]

export const methodNames: Record<PaymentMethod, string> = {
  bank_transfer: 'Bank transfer',
  mobile_money: 'Mobile money',
  paypal: 'PayPal',
  wise: 'Wise',
  other: 'Other',
}

/** What each way of being paid needs written down, shown under the box. */
export const methodHints: Record<PaymentMethod, string> = {
  bank_transfer: 'Bank name, account name and account number. Add SWIFT or IBAN for abroad.',
  mobile_money: 'Provider, name on the account and phone number.',
  paypal: 'The email address of your PayPal account.',
  wise: 'The email address of your Wise account, or your Wise account details.',
  other: 'Say how brands should pay you.',
}

export const DETAILS_MAX = 1000
export const REPORT_MAX = 500

export interface PaymentDetails {
  method: PaymentMethod
  details: string
  updated_at: string | null
}

export interface DirectProgram {
  program_id: string
  slug: string | null
  name: string
  brand_name: string | null
  currency: string
  status: string
  pause_reason: string | null
  pending_minor: number
  approved_minor: number
  paid_minor: number
  owed_minor: number
  due_minor: number
  due_by: string | null
  overdue_minor: number
  overdue_since: string | null
  minimum_payout_minor: number
  next_release_at: string | null
}

export type PaymentStatus = 'sent' | 'confirmed' | 'reported' | 'voided'

export interface DirectPayment {
  id: string
  program_id: string
  program_name: string
  amount_minor: number
  currency: string
  method: PaymentMethod
  reference: string | null
  note: string | null
  paid_on: string
  status: PaymentStatus
  can_confirm: boolean
  can_report: boolean
  report_note: string | null
  review_note: string | null
  reviewed_at: string | null
}

export interface CreatorDirect {
  programs: DirectProgram[]
  payments: DirectPayment[]
  details: PaymentDetails | null
}

export class DirectError extends Error {
  readonly code: string
  constructor(code: string, message = '') {
    super(message || code)
    this.name = 'DirectError'
    this.code = code
  }
}

// Reading answers ---------------------------------------------------------------------------

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null
}
const unreadable = () => new DirectError('response_unreadable')
const text = (value: unknown) => (typeof value === 'string' && value !== '' ? value : null)
const moment = (value: unknown) =>
  typeof value === 'string' && Number.isFinite(Date.parse(value)) ? value : null
function minor(value: unknown): number {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < 0) throw unreadable()
  return value
}
function oneOf<T extends string>(value: unknown, allowed: readonly T[]): T | null {
  return allowed.includes(value as T) ? (value as T) : null
}

export function readDetails(value: unknown): PaymentDetails | null {
  if (value === null || value === undefined) return null
  const row = record(value)
  const method = oneOf(row?.method, PAYMENT_METHODS)
  const details = text(row?.details)
  if (!row || !method || !details) throw unreadable()
  return { method, details, updated_at: moment(row.updated_at) }
}

function readProgram(value: unknown): DirectProgram {
  const row = record(value)
  const name = text(row?.name)
  if (!row || typeof row.program_id !== 'string' || !name) throw unreadable()
  return {
    program_id: row.program_id,
    slug: text(row.slug),
    name,
    brand_name: text(row.brand_name),
    currency: text(row.currency) ?? 'USD',
    status: text(row.status) ?? 'live',
    pause_reason: text(row.pause_reason),
    pending_minor: minor(row.pending_minor),
    approved_minor: minor(row.approved_minor),
    paid_minor: minor(row.paid_minor),
    owed_minor: minor(row.owed_minor),
    due_minor: minor(row.due_minor),
    due_by: moment(row.due_by),
    overdue_minor: minor(row.overdue_minor),
    overdue_since: moment(row.overdue_since),
    minimum_payout_minor: minor(row.minimum_payout_minor),
    next_release_at: moment(row.next_release_at),
  }
}

function readPayment(value: unknown): DirectPayment | null {
  const row = record(value)
  const status = oneOf(row?.status, ['sent', 'confirmed', 'reported', 'voided'] as const)
  // A payment the brand took back is not the creator's to see; one this page has no words for
  // is left out rather than shown wrong.
  if (!row || !status) return null
  if (typeof row.id !== 'string' || typeof row.program_id !== 'string') throw unreadable()
  const paidOn = typeof row.paid_on === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(row.paid_on)
  if (!paidOn) throw unreadable()
  return {
    id: row.id,
    program_id: row.program_id,
    program_name: text(row.program_name) ?? 'Program',
    amount_minor: minor(row.amount_minor),
    currency: text(row.currency) ?? 'USD',
    method: oneOf(row.method, PAYMENT_METHODS) ?? 'other',
    reference: text(row.reference),
    note: text(row.note),
    paid_on: row.paid_on as string,
    status,
    can_confirm: row.can_confirm === true,
    can_report: row.can_report === true,
    report_note: text(row.report_note),
    review_note: text(row.review_note),
    reviewed_at: moment(row.reviewed_at),
  }
}

export function readCreatorDirect(value: unknown): CreatorDirect {
  const body = record(value)
  if (!body || !Array.isArray(body.programs) || !Array.isArray(body.payments)) throw unreadable()
  return {
    programs: body.programs.map(readProgram),
    payments: body.payments.flatMap((item) => readPayment(item) ?? []),
    details: readDetails(body.details),
  }
}

// The calls ---------------------------------------------------------------------------------

type Client = {
  rpc(
    name: string,
    args?: Record<string, unknown>,
  ): PromiseLike<{
    data: unknown
    error: { message?: string; details?: string | null; code?: string } | null
  }>
}

/** What PostgREST and Postgres answer when a function is not in the database yet. */
const MISSING_FUNCTION = ['PGRST202', '42883']
export const UNAVAILABLE = 'unavailable'

async function call(client: Client | null, name: string, args?: Record<string, unknown>) {
  let response
  try {
    response = await (client ?? (requireSupabaseClient() as unknown as Client)).rpc(name, args)
  } catch {
    throw new DirectError(
      typeof navigator !== 'undefined' && navigator.onLine === false ? 'offline' : 'unreachable',
    )
  }
  const failure = response.error
  if (failure) {
    if (MISSING_FUNCTION.includes(failure.code ?? '')) throw new DirectError(UNAVAILABLE)
    const detail = typeof failure.details === 'string' ? failure.details.trim() : ''
    if (/^[a-z][a-z0-9_]{2,63}$/.test(detail)) throw new DirectError(detail, failure.message)
    if (failure.code === '28000' || failure.code === 'PGRST301')
      throw new DirectError('unauthorized', failure.message)
    throw new DirectError('unknown', failure.message)
  }
  return response.data
}

export function creatorDirectApi(client: Client | null = null) {
  return {
    get: async () => readCreatorDirect(await call(client, 'partner_program_direct')),
    respond: async (paymentId: string, response: 'confirm' | 'report', note?: string) =>
      readCreatorDirect(
        await call(client, 'partner_program_direct_respond', {
          p_input: {
            payment_id: paymentId,
            response,
            ...(note?.trim() ? { note: note.trim() } : {}),
          },
        }),
      ),
    saveDetails: async (details: { method: PaymentMethod; details: string } | null) =>
      readDetails(
        record(
          await call(client, 'partner_save_payment_details', {
            p_input: details ? { method: details.method, details: details.details.trim() } : {},
          }),
        )?.details,
      ),
  }
}

export type CreatorDirectApi = ReturnType<typeof creatorDirectApi>

// What the page says ------------------------------------------------------------------------

const utcDay = new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'short', timeZone: 'UTC' })
const utcDayYear = new Intl.DateTimeFormat('en-GB', {
  day: 'numeric',
  month: 'short',
  year: 'numeric',
  timeZone: 'UTC',
})

/** A deadline is the start of the next day in UTC, so 2027-01-16T00:00Z is "15 Jan". */
export const lastDay = (deadline: string) => utcDay.format(Date.parse(deadline) - 1)

/** 2026-12-29 as "29 Dec 2026". */
export const formatPaidOn = (paidOn: string) => utcDayYear.format(Date.parse(`${paidOn}T00:00:00Z`))

/** Who pays: the brand's name, or the program's. */
export const payer = (program: Pick<DirectProgram, 'brand_name' | 'name'>) =>
  program.brand_name ?? program.name

/** One line on what a brand owes the creator now. */
export function owedLine(program: DirectProgram): string {
  const owed = formatMoney(program.owed_minor, program.currency)
  if (program.overdue_minor > 0 && program.overdue_since)
    return `${formatMoney(program.overdue_minor, program.currency)} is late. It was due by ${lastDay(program.overdue_since)}. KissMyApps paused the program until ${payer(program)} pays.`
  if (program.due_minor > 0 && program.due_by)
    return `${formatMoney(program.due_minor, program.currency)} is due to you by ${lastDay(program.due_by)}.`
  if (program.owed_minor > 0)
    return `${owed} is carried to next month until it reaches the ${formatMoney(program.minimum_payout_minor, program.currency)} minimum.`
  if (program.pending_minor > 0) return 'What you earned is still in its hold.'
  return 'You are paid up.'
}

export const statusNames: Record<PaymentStatus, string> = {
  sent: 'Sent to you',
  confirmed: 'Received',
  reported: 'Reported not received',
  voided: 'Not paid',
}

export const problemMessages: Record<string, string> = {
  not_answerable: 'This payment can no longer be answered. You are now seeing the latest list.',
  invalid_note: 'Say what happened, in up to 500 characters.',
  invalid_method: 'Choose how brands should pay you.',
  invalid_details: 'Enter your payment details, up to 1,000 characters.',
  payment_not_found: 'That payment could not be found. You are now seeing the latest list.',
  unauthorized: 'Your session has expired. Sign in again to continue.',
  offline: 'You are offline. Reconnect to the internet and try again.',
  unreachable: 'KissMyApps could not be reached. Check your connection and try again.',
}

export function problemMessage(problem: unknown, fallback: string): string {
  return (problem instanceof DirectError && problemMessages[problem.code]) || fallback
}
