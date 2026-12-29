import { requireSupabaseClient } from '../lib/supabase'
import { formatAmount } from './balance'
import { ProgramError, readFailure } from './programs'
import type { PauseReason, PayoutMethod, ProgramStatus } from './programs'
import type { PillTone } from './ui/Primitives'

/**
 * Paying creators yourself: the creators of a program whose business pays them outside
 * KissMyApps, what each is owed and by when, and the payments the business recorded. The calls to
 * `workspace_program_direct`, `workspace_program_direct_pay` and `workspace_program_direct_withdraw`,
 * what their errors mean, and the words the Payments page is built from. Every backend shape is
 * read in this file only. Money arrives in minor units and is only ever shown in normal units.
 */

/** How a business can say it paid. The same list creators choose from for their details. */
export const PAYMENT_METHODS = ['bank_transfer', 'mobile_money', 'paypal', 'wise', 'other'] as const
export type PaymentMethod = (typeof PAYMENT_METHODS)[number]

export const methodNames: Record<PaymentMethod, string> = {
  bank_transfer: 'Bank transfer',
  mobile_money: 'Mobile money',
  paypal: 'PayPal',
  wise: 'Wise',
  other: 'Other',
}

export const REFERENCE_MAX = 120
export const NOTE_MAX = 300

export type PaymentStatus =
  /** Recorded by the business; the creator has not said yet. Counts as paid. */
  | 'sent'
  /** The creator said it arrived. */
  | 'confirmed'
  /** The creator said it did not arrive. Counts as paid until KissMyApps looks at it. */
  | 'reported'
  /** The business took it back before the creator confirmed it. */
  | 'withdrawn'
  /** KissMyApps found it was not paid. */
  | 'voided'

export interface DirectProgram {
  id: string
  name: string | null
  status: Exclude<ProgramStatus, 'archived'>
  pause_reason: PauseReason | null
  currency: string
  payout_method: PayoutMethod
}

export interface DirectRules {
  /** Rewards approved in a month are due by this day of the next month. */
  deadline_day: number
  /** Under this a creator still in the program is carried to the next month. */
  minimum_payout_minor: number
  fee_bps: number
  hold_days: number
}

export interface DirectTotals {
  owed_minor: number
  due_minor: number
  overdue_minor: number
  /** Earned and still in its hold: not owed yet. */
  pending_minor: number
  paid_minor: number
}

/** Where a creator asked to be paid. Only owners and admins of the business see it. */
export interface PaymentDetails {
  method: PaymentMethod
  details: string
  updated_at: string | null
}

export interface DirectCreator {
  affiliate_id: string
  name: string
  country_code: string | null
  /** active, left, removed, …: whether they are still in the program. */
  member_status: string | null
  approved_minor: number
  pending_minor: number
  paid_minor: number
  owed_minor: number
  due_minor: number
  /** The deadline of what is due, when something is: the start of the day after the last day. */
  due_by: string | null
  overdue_minor: number
  /** The first deadline missed, when something is overdue. */
  overdue_since: string | null
  last_paid_on: string | null
  /** How many of their payments say they did not arrive. */
  reported: number
  payment_details: PaymentDetails | null
}

export interface DirectPayment {
  id: string
  affiliate_id: string
  creator_name: string
  amount_minor: number
  currency: string
  method: PaymentMethod
  reference: string | null
  note: string | null
  /** The day the business says it paid: 2026-12-29. */
  paid_on: string
  status: PaymentStatus
  created_at: string | null
  confirmed_at: string | null
  reported_at: string | null
  report_note: string | null
  reviewed_at: string | null
  review_note: string | null
  withdrawn_at: string | null
}

export interface DirectState {
  /** Whether paying creators yourself is switched on for businesses. */
  enabled: boolean
  can_manage: boolean
  program: DirectProgram | null
  rules: DirectRules | null
  /** When what creators are owed now must be paid by. */
  next_deadline: string | null
  totals: DirectTotals | null
  creators: DirectCreator[]
  payments: DirectPayment[]
}

// Reading answers ---------------------------------------------------------------------------

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null
}

const unreadable = () => new ProgramError('response_unreadable')
const text = (value: unknown) => (typeof value === 'string' && value !== '' ? value : null)
const moment = (value: unknown) =>
  typeof value === 'string' && Number.isFinite(Date.parse(value)) ? value : null
const day = (value: unknown) =>
  typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value) ? value : null
function oneOf<T extends string>(value: unknown, allowed: readonly T[]): T | null {
  return allowed.includes(value as T) ? (value as T) : null
}
/** Money is never guessed: an amount that cannot be read refuses the whole answer. */
function minor(value: unknown): number {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < 0) throw unreadable()
  return value
}

const STATUSES = ['draft', 'in_review', 'changes_requested', 'live', 'paused'] as const
const PAUSES = [
  'merchant',
  'stripe_disconnected',
  'admin',
  'balance_empty',
  'payment_overdue',
  'fee_unpaid',
] as const
const PAYMENT_STATUSES = ['sent', 'confirmed', 'reported', 'withdrawn', 'voided'] as const

function readProgram(value: unknown): DirectProgram | null {
  if (value === null || value === undefined) return null
  const row = record(value)
  const status = oneOf(row?.status, STATUSES)
  if (!row || typeof row.id !== 'string' || !status) throw unreadable()
  return {
    id: row.id,
    name: text(row.name),
    status,
    pause_reason: oneOf(row.pause_reason, PAUSES),
    currency: text(row.currency) ?? 'USD',
    payout_method: row.payout_method === 'merchant_direct' ? 'merchant_direct' : 'kma_balance',
  }
}

export function readDetails(value: unknown): PaymentDetails | null {
  if (value === null || value === undefined) return null
  const row = record(value)
  const method = oneOf(row?.method, PAYMENT_METHODS)
  const details = text(row?.details)
  if (!row || !method || !details) throw unreadable()
  return { method, details, updated_at: moment(row.updated_at) }
}

function readCreator(value: unknown): DirectCreator {
  const row = record(value)
  if (!row || typeof row.affiliate_id !== 'string') throw unreadable()
  return {
    affiliate_id: row.affiliate_id,
    name: text(row.name) ?? 'Creator',
    country_code: text(row.country_code),
    member_status: text(row.member_status),
    approved_minor: minor(row.approved_minor),
    pending_minor: minor(row.pending_minor),
    paid_minor: minor(row.paid_minor),
    owed_minor: minor(row.owed_minor),
    due_minor: minor(row.due_minor),
    due_by: moment(row.due_by),
    overdue_minor: minor(row.overdue_minor),
    overdue_since: moment(row.overdue_since),
    last_paid_on: day(row.last_paid_on),
    reported: typeof row.reported === 'number' ? Math.max(0, Math.round(row.reported)) : 0,
    payment_details: readDetails(row.payment_details),
  }
}

export function readPayment(value: unknown): DirectPayment {
  const row = record(value)
  const status = oneOf(row?.status, PAYMENT_STATUSES)
  const paidOn = day(row?.paid_on)
  if (
    !row ||
    typeof row.id !== 'string' ||
    typeof row.affiliate_id !== 'string' ||
    !status ||
    !paidOn
  )
    throw unreadable()
  return {
    id: row.id,
    affiliate_id: row.affiliate_id,
    creator_name: text(row.creator_name) ?? 'Creator',
    amount_minor: minor(row.amount_minor),
    currency: text(row.currency) ?? 'USD',
    method: oneOf(row.method, PAYMENT_METHODS) ?? 'other',
    reference: text(row.reference),
    note: text(row.note),
    paid_on: paidOn,
    status,
    created_at: moment(row.created_at),
    confirmed_at: moment(row.confirmed_at),
    reported_at: moment(row.reported_at),
    report_note: text(row.report_note),
    reviewed_at: moment(row.reviewed_at),
    review_note: text(row.review_note),
    withdrawn_at: moment(row.withdrawn_at),
  }
}

function readRules(value: unknown): DirectRules | null {
  const row = record(value)
  if (!row) return null
  return {
    deadline_day: typeof row.deadline_day === 'number' ? row.deadline_day : 15,
    minimum_payout_minor: minor(row.minimum_payout_minor),
    fee_bps: minor(row.fee_bps),
    hold_days: minor(row.hold_days),
  }
}

function readTotals(value: unknown): DirectTotals | null {
  const row = record(value)
  if (!row) return null
  return {
    owed_minor: minor(row.owed_minor),
    due_minor: minor(row.due_minor),
    overdue_minor: minor(row.overdue_minor),
    pending_minor: minor(row.pending_minor),
    paid_minor: minor(row.paid_minor),
  }
}

/** Reads the Payments page, refusing an answer that cannot be trusted to draw it. */
export function readDirect(value: unknown): DirectState {
  const body = record(value)
  if (!body || typeof body.can_manage !== 'boolean') throw unreadable()
  if (!Array.isArray(body.creators ?? []) || !Array.isArray(body.payments ?? [])) throw unreadable()
  return {
    enabled: body.enabled === true,
    can_manage: body.can_manage,
    program: readProgram(body.program),
    rules: readRules(body.rules),
    next_deadline: moment(body.next_deadline),
    totals: readTotals(body.totals),
    creators: ((body.creators as unknown[] | undefined) ?? []).map(readCreator),
    payments: ((body.payments as unknown[] | undefined) ?? []).map(readPayment),
  }
}

// The calls ---------------------------------------------------------------------------------

type Client = {
  rpc(
    name: string,
    args: Record<string, unknown>,
  ): PromiseLike<{
    data: unknown
    error: { message?: string; details?: string | null; code?: string } | null
  }>
}

/** What PostgREST and Postgres answer when a function is not in the database yet. */
const MISSING_FUNCTION = ['PGRST202', '42883']
export const UNAVAILABLE = 'direct_unavailable_here'

async function call(name: string, args: Record<string, unknown>): Promise<unknown> {
  let response
  try {
    response = await (requireSupabaseClient() as unknown as Client).rpc(name, args)
  } catch {
    throw new ProgramError(
      typeof navigator !== 'undefined' && navigator.onLine === false ? 'offline' : 'unreachable',
    )
  }
  if (response.error) {
    // A database from before creators could be paid directly: there is nothing to show yet.
    if (MISSING_FUNCTION.includes(response.error.code ?? '')) throw new ProgramError(UNAVAILABLE)
    throw readFailure(response.error)
  }
  return response.data
}

export interface PayInput {
  affiliateId: string
  amountMinor: number
  /** 2026-12-29 */
  paidOn: string
  method: PaymentMethod
  reference?: string
  note?: string
}

export const direct = {
  get: async (workspaceId: string) =>
    readDirect(
      await call('workspace_program_direct', { p_workspace_id: workspaceId, p_input: {} }),
    ),
  /**
   * Records a payment. The answer is the page again, with only that creator's payments listed,
   * so the page reads itself again after it.
   */
  pay: async (workspaceId: string, input: PayInput) =>
    readDirect(
      await call('workspace_program_direct_pay', {
        p_workspace_id: workspaceId,
        p_input: {
          affiliate_id: input.affiliateId,
          amount_minor: input.amountMinor,
          paid_on: input.paidOn,
          method: input.method,
          reference: input.reference?.trim() || null,
          note: input.note?.trim() || null,
        },
      }),
    ),
  /** Takes back a payment the creator has not confirmed. Answers like `pay`. */
  withdraw: async (workspaceId: string, paymentId: string) =>
    readDirect(
      await call('workspace_program_direct_withdraw', {
        p_workspace_id: workspaceId,
        p_input: { payment_id: paymentId },
      }),
    ),
}

// What the page says ------------------------------------------------------------------------

const utcDay = new Intl.DateTimeFormat('en-GB', { day: 'numeric', month: 'short', timeZone: 'UTC' })
const utcDayYear = new Intl.DateTimeFormat('en-GB', {
  day: 'numeric',
  month: 'short',
  year: 'numeric',
  timeZone: 'UTC',
})

/**
 * The last day to pay: a deadline is the start of the next day in UTC, so 2027-01-16T00:00Z is
 * "15 Jan". Said as the UTC day everywhere, so it never moves with the reader's time zone.
 */
export function lastDay(deadline: string, withYear = false): string {
  const time = Date.parse(deadline) - 1
  return (withYear ? utcDayYear : utcDay).format(time)
}

/** 2026-12-29 as "29 Dec 2026". */
export function formatPaidOn(paidOn: string): string {
  return utcDayYear.format(Date.parse(`${paidOn}T00:00:00Z`))
}

/** Today in the reader's time zone, as the date input takes it. */
export function today(now = new Date()): string {
  const local = new Date(now.getTime() - now.getTimezoneOffset() * 60_000)
  return local.toISOString().slice(0, 10)
}

/** What a creator's row says about what is owed: overdue, due, carried over, or nothing. */
export interface Standing {
  tone: PillTone
  label: string
}

export function standing(
  creator: DirectCreator,
  rules: DirectRules | null,
  currency: string,
): Standing {
  if (creator.overdue_minor > 0 && creator.overdue_since)
    return { tone: 'negative', label: `Overdue since ${lastDay(creator.overdue_since)}` }
  if (creator.due_minor > 0 && creator.due_by)
    return { tone: 'warning', label: `Due by ${lastDay(creator.due_by)}` }
  if (creator.owed_minor > 0 && rules)
    return {
      tone: 'neutral',
      label: `Under the ${formatAmount(rules.minimum_payout_minor, currency)} minimum`,
    }
  if (creator.pending_minor > 0) return { tone: 'neutral', label: 'In its hold' }
  return { tone: 'positive', label: 'Paid up' }
}

export const statusNames: Record<PaymentStatus, string> = {
  sent: 'Waiting for the creator',
  confirmed: 'Received',
  reported: 'Not received',
  withdrawn: 'Taken back',
  voided: 'Not paid',
}

export const statusTones: Record<PaymentStatus, PillTone> = {
  sent: 'neutral',
  confirmed: 'positive',
  reported: 'negative',
  withdrawn: 'neutral',
  voided: 'negative',
}

/** Whether a payment still counts as paid. */
export const counts = (payment: DirectPayment) =>
  payment.status === 'sent' || payment.status === 'confirmed' || payment.status === 'reported'

/** Whether the business can still take a payment back. */
export const withdrawable = (payment: DirectPayment) =>
  payment.status === 'sent' || payment.status === 'reported'

export type DirectStep = 'load' | 'pay' | 'withdraw'

export type DirectRecovery = 'retry' | 'reload' | 'sign-in' | 'none'

export interface DirectProblem {
  code: string
  message: string
  recovery: DirectRecovery
  /** Set when the problem belongs to one field of the payment form. */
  field?: PayField
}

export type PayField = 'amount' | 'paidOn' | 'method' | 'reference' | 'note'

export const payFieldMessages: Record<PayField, string> = {
  amount: 'Enter the amount you paid, like 25.00.',
  paidOn: 'Enter the day you paid, within the last year.',
  method: 'Choose how you paid.',
  reference: `Keep the reference to ${REFERENCE_MAX} characters.`,
  note: `Keep the note to ${NOTE_MAX} characters.`,
}

const payFields: Record<string, PayField> = {
  invalid_amount_minor: 'amount',
  invalid_paid_on: 'paidOn',
  invalid_method: 'method',
  invalid_reference: 'reference',
  invalid_note: 'note',
}

export const problemMessages: Record<string, Omit<DirectProblem, 'code'>> = {
  more_than_owed: {
    message:
      'That is more than you owe this creator. Enter what you paid, up to what they are owed.',
    recovery: 'none',
    field: 'amount',
  },
  not_owed: {
    message: 'This creator is not owed anything right now. You are now seeing the latest figures.',
    recovery: 'reload',
  },
  not_direct: {
    message:
      'KissMyApps pays this program’s creators from your balance, so there is nothing to record.',
    recovery: 'reload',
  },
  not_withdrawable: {
    message:
      'The creator already confirmed this payment, so it cannot be taken back. You are now seeing the latest list.',
    recovery: 'reload',
  },
  payment_not_found: {
    message: 'That payment could not be found. You are now seeing the latest list.',
    recovery: 'reload',
  },
  not_allowed: {
    message: 'Only an owner or admin can record payments. Ask one of them to do this.',
    recovery: 'none',
  },
  not_found: {
    message: 'You are no longer a member of this workspace. Ask its owner to add you again.',
    recovery: 'none',
  },
  unauthorized: {
    message: 'Your session has expired. Sign in again to continue.',
    recovery: 'sign-in',
  },
  offline: {
    message: 'You are offline. Reconnect to the internet and try again.',
    recovery: 'retry',
  },
  unreachable: {
    message: 'KissMyApps could not be reached. Check your connection and try again.',
    recovery: 'retry',
  },
}

export const fallbackMessages: Record<DirectStep, string> = {
  load: 'Your creator payments could not be loaded. Try again.',
  pay: 'The payment was not recorded. Try again.',
  withdraw: 'The payment was not taken back. Try again.',
}

export function describeProblem(problem: unknown, step: DirectStep): DirectProblem {
  const code = problem instanceof ProgramError ? problem.code : 'unknown'
  const field = step === 'pay' ? payFields[code] : undefined
  if (field) return { code, message: payFieldMessages[field], recovery: 'none', field }
  const known = problemMessages[code]
  if (known) return { code, ...known }
  return { code, message: fallbackMessages[step], recovery: 'retry' }
}

/** "25.00" as 2500; null when it is not an amount of money above zero. */
export function amountMinor(typed: string): number | null {
  const clean = typed.trim().replace(/,/g, '')
  if (!/^\d{1,9}(\.\d{1,2})?$/.test(clean)) return null
  const value = Math.round(Number(clean) * 100)
  return value > 0 ? value : null
}

/** 2500 as "25.00", for the amount field to start from. */
export const minorToTyped = (value: number) => (value / 100).toFixed(2)
