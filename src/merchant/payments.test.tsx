import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { Context, Project, Role } from './api'
import { readBalance } from './balance'
import {
  amountMinor,
  describeProblem,
  lastDay,
  readDirect,
  standing,
  today,
  withdrawable,
} from './direct'
import { directBackendFixture as backend } from './direct-backend.fixture'
import { MerchantApp } from './MerchantApp'
import {
  asksPayoutMethod,
  changedInput,
  changesAgreement,
  describeProblem as describeProgramProblem,
  draftFromProgram,
  ProgramError,
  readState,
} from './programs'
import { href, parseRoute } from './routes'

type Args = Record<string, unknown>
type Answer = unknown | ((args: Args) => unknown)

// A stand-in for the Supabase client: auth with listeners, the context rpcs, and the
// workspace_program_* functions answered from a table.
const fake = vi.hoisted(() => {
  type Session = { user: { id: string; email: string } } | null
  type Listener = (event: string, session: Session) => void
  const state = {
    session: null as Session,
    listeners: new Set<Listener>(),
    context: null as unknown,
    table: {} as Record<string, unknown>,
    calls: [] as Array<{ name: string; args: Record<string, unknown> }>,
  }
  const emit = (event: string) =>
    state.listeners.forEach((listener) => listener(event, state.session))
  const auth = {
    onAuthStateChange(listener: Listener) {
      state.listeners.add(listener)
      setTimeout(() => listener('INITIAL_SESSION', state.session), 0)
      return { data: { subscription: { unsubscribe: () => state.listeners.delete(listener) } } }
    },
    async signOut() {
      state.session = null
      emit('SIGNED_OUT')
      return { error: null }
    },
  }
  const rpc = async (name: string, args: Record<string, unknown> = {}) => {
    if (!name.startsWith('workspace_program_')) return { data: state.context, error: null }
    state.calls.push({ name, args })
    const answer = state.table[name]
    const value =
      typeof answer === 'function'
        ? await (answer as (args: Record<string, unknown>) => unknown)(args)
        : answer
    const refusal = value as { refused?: boolean; code?: string; details?: string | null } | null
    if (refusal && refusal.refused)
      return {
        data: null,
        error: { code: refusal.code, details: refusal.details, message: 'From the database.' },
      }
    if (value === undefined)
      return { data: null, error: { code: 'XX000', details: null, message: `No answer: ${name}` } }
    return { data: value, error: null }
  }
  return { state, client: { auth, rpc } }
})

vi.mock('../lib/supabase', () => ({
  supabase: fake.client,
  getSupabaseConfigurationIssue: () => null,
  requireSupabaseClient: () => fake.client,
}))

const project: Project = {
  id: 'proj-1',
  workspace_id: 'ws-1',
  name: 'Lagos Lingo',
  platforms: ['web'],
  timezone: 'Africa/Lagos',
  allowed_origins: [],
  replay_enabled: true,
  created_at: '2026-10-01T09:00:00Z',
}

const context = (role: Role): Context => ({
  user: { id: 'user-1', email: 'owner@example.test', name: 'Sam Owner' },
  workspaces: [{ id: 'ws-1', name: 'Lagos Lingo', role, projects: [project] }],
})

const refused = (details: string, code = 'P0001') => ({ refused: true, code, details })
const sent = (name: string) =>
  fake.state.calls.filter((call) => call.name === name).map((call) => call.args)

async function openPayments(page: Answer = backend.owner) {
  fake.state.session = { user: { id: 'user-1', email: 'owner@example.test' } }
  fake.state.table = { ...fake.state.table, workspace_program_direct: page }
  window.location.hash = '#payments'
  const user = userEvent.setup()
  render(<MerchantApp />)
  await screen.findByRole('heading', { name: 'Payments', level: 1 })
  await waitFor(() =>
    expect(
      screen.queryByRole('status', { name: 'Loading your creator payments' }),
    ).not.toBeInTheDocument(),
  )
  return user
}

beforeEach(() => {
  fake.state.session = null
  fake.state.listeners.clear()
  fake.state.calls = []
  fake.state.table = {}
  fake.state.context = context('owner')
  localStorage.clear()
  window.history.replaceState(null, '', '/?app=merchant')
})

describe('the readers and the real backend answers', () => {
  it('reads what a program paid directly owes, creator by creator', () => {
    const state = readDirect(backend.owner)
    expect(state.program).toMatchObject({ payout_method: 'merchant_direct', status: 'live' })
    expect(state.totals).toEqual({
      owed_minor: 200,
      due_minor: 0,
      overdue_minor: 0,
      pending_minor: 0,
      paid_minor: 1100,
    })
    expect(state.rules).toMatchObject({ deadline_day: 15, minimum_payout_minor: 500 })
    const [ada, ben] = state.creators
    expect(ada).toMatchObject({ name: 'Ada Okafor', owed_minor: 200, due_minor: 0 })
    expect(ada.payment_details).toMatchObject({ method: 'bank_transfer' })
    expect(ben.member_status).toBe('left')
    expect(state.payments.map((payment) => payment.status)).toEqual([
      'sent',
      'sent',
      'confirmed',
      'voided',
      'withdrawn',
    ])
    expect(state.payments.filter(withdrawable)).toHaveLength(2)
  })

  it('shows payment details to owners and admins only', () => {
    const state = readDirect(backend.analyst)
    expect(state.creators.every((creator) => creator.payment_details === null)).toBe(true)
  })

  it('reads a late program with its first missed deadline', () => {
    const state = readDirect(backend.late)
    expect(state.program).toMatchObject({ status: 'paused', pause_reason: 'payment_overdue' })
    const ada = state.creators[0]
    expect(ada.overdue_minor).toBe(900)
    expect(standing(ada, state.rules, 'USD')).toEqual({
      tone: 'negative',
      label: 'Overdue since 15 Oct',
    })
    // Under the minimum while still in the program: carried over, not due.
    expect(standing(state.creators[1], state.rules, 'USD')).toEqual({
      tone: 'neutral',
      label: 'Under the $5.00 minimum',
    })
    expect(state.next_deadline && lastDay(state.next_deadline)).toBe('15 Jan')
  })

  it('reads a program KissMyApps pays as nothing to record', () => {
    const state = readDirect(backend.balance_program)
    expect(state.program?.payout_method).toBe('kma_balance')
    expect(state.creators).toEqual([])
  })

  it('reads the Balance page of a program paid directly as its fee and card', () => {
    const state = readBalance(backend.balance)
    expect(state.account).toBeNull()
    expect(state.direct).toMatchObject({
      fee_bps: 1000,
      card_needed: true,
      card: { brand: 'visa', last4: '4444' },
      unbilled_fee_minor: 20,
      pending_fee_minor: 0,
    })
    expect(state.direct?.statements[0]).toMatchObject({
      month: '2026-11',
      status: 'paid',
      amount_minor: 110,
      rewards_minor: 1100,
    })
  })

  it('reads who pays creators, the fee and the card step of the program', () => {
    const live = readState(backend.program_live)
    expect(live.program).toMatchObject({
      payout_method: 'merchant_direct',
      direct: { fee_bps: 1000, card_saved: true, card_needed: true },
    })
    expect(live.checklist.card_saved).toBe(true)
    expect(live).toMatchObject({ direct_available: true, direct_fee_bps: 1000 })
    expect(asksPayoutMethod(live)).toBe(true)
    const draft = readState(backend.program_draft)
    expect(draft.checklist.card_saved).toBe(false)
    expect(draft.can_submit).toBe(false)
  })
})

describe('the program form', () => {
  it('asks who pays creators only when the business can choose', () => {
    expect(asksPayoutMethod({ direct_available: false, program: null })).toBe(false)
    expect(asksPayoutMethod({ direct_available: true, program: null })).toBe(true)
    expect(asksPayoutMethod(undefined)).toBe(false)
  })

  it('sends who pays creators when it changes, and it changes the agreement', () => {
    const state = readState(backend.program_draft)
    const program = { ...state.program!, payout_method: undefined, direct: undefined }
    const draft = draftFromProgram(program, true, true, 500, true)
    expect(draft.payoutMethod).toBe('kma_balance')
    expect(changedInput(draft, program)).not.toHaveProperty('payout_method')
    const chosen = { ...draft, payoutMethod: 'merchant_direct' as const }
    expect(changedInput(chosen, program)).toMatchObject({ payout_method: 'merchant_direct' })
    expect(changesAgreement(chosen, program)).toBe(true)
    // A form that does not ask leaves the program as it is.
    expect(draftFromProgram(program, true, true, 500)).not.toHaveProperty('payoutMethod')
  })

  it('says what to do when publishing needs a card', () => {
    const problem = new ProgramError('card_required')
    expect(describeProgramProblem(problem, 'publish')).toMatchObject({ recovery: 'card' })
    expect(describeProgramProblem(problem, 'status').message).toMatch(/before you resume/)
    expect(describeProgramProblem(new ProgramError('payment_overdue'), 'status')).toMatchObject({
      recovery: 'payments',
    })
    expect(describeProgramProblem(new ProgramError('payout_method_locked'), 'save')).toMatchObject({
      recovery: 'reload',
    })
  })
})

describe('payments route', () => {
  it('lives at #payments', () => {
    expect(parseRoute('#payments')).toEqual({ name: 'payments' })
    expect(href({ name: 'payments' })).toBe('#payments')
  })

  it('shows what is owed, to whom, and where to pay them', async () => {
    await openPayments()
    const summary = screen.getByRole('region', { name: 'What you owe creators' })
    expect(within(summary).getByText('$2.00')).toBeInTheDocument()
    expect(within(summary).getByText('$11.00')).toBeInTheDocument()
    const creators = screen.getByRole('region', { name: 'Creators' })
    const ada = within(creators).getByText('Ada Okafor').closest('tr') as HTMLElement
    expect(within(ada).getByText('GTBank, Ada N. Okafor, account 0123456789')).toBeInTheDocument()
    expect(within(ada).getByText('Under the $5.00 minimum')).toBeInTheDocument()
    const ben = within(creators).getByText('Ben Eze').closest('tr') as HTMLElement
    expect(within(ben).getByText(/Left the program/)).toBeInTheDocument()
    expect(within(ben).getByRole('button', { name: /Record payment/ })).toBeDisabled()
    const history = screen.getByRole('region', { name: 'Payments you recorded' })
    expect(within(history).getAllByText('Waiting for the creator')).toHaveLength(2)
    expect(within(history).getAllByRole('button', { name: /^Take back/ })).toHaveLength(2)
  })

  it('records a payment with what the business typed, then reads the page again', async () => {
    const user = await openPayments()
    fake.state.table.workspace_program_direct_pay = backend.owner
    const creators = screen.getByRole('region', { name: 'Creators' })
    await user.click(within(creators).getByRole('button', { name: 'Record payment to Ada Okafor' }))
    const dialog = await screen.findByRole('dialog', { name: 'Record a payment to Ada Okafor' })
    const amount = within(dialog).getByLabelText('Amount paid')
    expect(amount).toHaveValue('2.00')
    // More than is owed is stopped before anything is sent.
    await user.clear(amount)
    await user.type(amount, '3')
    await user.click(within(dialog).getByRole('button', { name: 'Record payment' }))
    expect(within(dialog).getByText(/You owe Ada Okafor \$2.00/)).toBeInTheDocument()
    expect(sent('workspace_program_direct_pay')).toHaveLength(0)
    await user.clear(amount)
    await user.type(amount, '2')
    await user.type(within(dialog).getByLabelText('Reference (optional)'), 'GTB 0099')
    await user.click(within(dialog).getByRole('button', { name: 'Record payment' }))
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
    expect(sent('workspace_program_direct_pay')[0]).toEqual({
      p_workspace_id: 'ws-1',
      p_input: {
        affiliate_id: 'd5000000-0000-4000-8000-000000000001',
        amount_minor: 200,
        paid_on: today(),
        method: 'bank_transfer',
        reference: 'GTB 0099',
        note: null,
      },
    })
    expect(await screen.findByText(/Payment of \$2.00 to Ada Okafor recorded/)).toBeInTheDocument()
    await waitFor(() => expect(sent('workspace_program_direct')).toHaveLength(2))
  })

  it('shows a refusal at the field it belongs to', async () => {
    const user = await openPayments()
    fake.state.table.workspace_program_direct_pay = refused('invalid_paid_on')
    await user.click(screen.getByRole('button', { name: 'Record payment to Ada Okafor' }))
    const dialog = await screen.findByRole('dialog')
    await user.click(within(dialog).getByRole('button', { name: 'Record payment' }))
    expect(
      await within(dialog).findByText('Enter the day you paid, within the last year.'),
    ).toBeInTheDocument()
    expect(within(dialog).getByLabelText('Day you paid')).toHaveAttribute('aria-invalid', 'true')
  })

  it('takes back a payment the creator has not confirmed', async () => {
    const user = await openPayments()
    fake.state.table.workspace_program_direct_withdraw = backend.owner
    await user.click(screen.getByRole('button', { name: 'Take back $2.00 to Ben Eze' }))
    const dialog = await screen.findByRole('dialog', { name: 'Take back this payment?' })
    await user.click(within(dialog).getByRole('button', { name: 'Take back payment' }))
    await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument())
    expect(sent('workspace_program_direct_withdraw')[0].p_input).toEqual({
      payment_id: '00000000-0000-4000-8000-000000000002',
    })
    expect(await screen.findByText(/was taken back. It is owed again/)).toBeInTheDocument()
  })

  it('lets an analyst look without recording or seeing payment details', async () => {
    fake.state.context = context('analyst')
    await openPayments(backend.analyst)
    expect(screen.queryByRole('button', { name: /Record payment/ })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Take back/ })).not.toBeInTheDocument()
    expect(screen.getAllByText('Owners and admins see this')).toHaveLength(2)
  })

  it('says what is overdue and that the program is paused for it', async () => {
    await openPayments(backend.late)
    const alert = screen
      .getAllByRole('status')
      .find((node) => node.classList.contains('mc-bal-alert')) as HTMLElement
    expect(alert).toHaveTextContent('$9.00 is overdue to Ada Okafor.')
    expect(alert).toHaveTextContent('Your program is paused')
    expect(screen.getByText('Overdue since 15 Oct')).toBeInTheDocument()
  })

  it('says there is nothing to record when KissMyApps pays the creators', async () => {
    await openPayments(backend.balance_program)
    expect(
      screen.getByRole('heading', { name: 'KissMyApps pays your creators' }),
    ).toBeInTheDocument()
    expect(screen.getByText(/before you publish/)).toBeInTheDocument()
  })
})

describe('what the page says', () => {
  it('reads typed amounts as money above zero', () => {
    expect(amountMinor('25')).toBe(2500)
    expect(amountMinor('1,250.5')).toBe(125050)
    expect(amountMinor('0')).toBeNull()
    expect(amountMinor('2.555')).toBeNull()
  })

  it('names the last day to pay in UTC, whatever the reader’s time zone', () => {
    expect(lastDay('2027-01-16T00:00:00+00:00')).toBe('15 Jan')
    expect(lastDay('2027-01-16T00:00:00+00:00', true)).toBe('15 Jan 2027')
  })

  it('says a refused payment in the words of its field', () => {
    expect(describeProblem(new ProgramError('more_than_owed'), 'pay')).toMatchObject({
      field: 'amount',
    })
    expect(describeProblem(new ProgramError('invalid_method'), 'pay').field).toBe('method')
    expect(describeProblem(new ProgramError('boom'), 'withdraw')).toMatchObject({
      recovery: 'retry',
      message: 'The payment was not taken back. Try again.',
    })
  })
})
