import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, expect, it, vi } from 'vitest'
import { programTermsLine, readProgramList } from '../features/marketplace/model'
import {
  creatorDirectApi,
  DirectError,
  lastDay,
  owedLine,
  readCreatorDirect,
  readDetails,
} from '../features/partner/direct/direct'
import type { CreatorDirectApi } from '../features/partner/direct/direct'
import { creatorDirectBackendFixture as backend } from '../features/partner/direct/direct-backend.fixture'
import { linkStatusLine } from '../features/partner/links/links'
import { PaidByBrand, PaymentDetailsPanel, useCreatorDirect } from './pages/PaidByBrand'

function Both({ api }: { api: CreatorDirectApi }) {
  const direct = useCreatorDirect(api)
  return (
    <>
      <PaidByBrand direct={direct} />
      <PaymentDetailsPanel direct={direct} />
    </>
  )
}

/** A stand-in for the three calls, answering from the captured database answers. */
function fakeApi(over: Partial<CreatorDirectApi> = {}) {
  const api = {
    get: vi.fn(async () => readCreatorDirect(backend.ada)),
    respond: vi.fn(async () => readCreatorDirect(backend.ada)),
    saveDetails: vi.fn(async () => readDetails((backend.saved as { details: unknown }).details)),
    ...over,
  }
  return api
}

describe('the creator readers and the real backend answers', () => {
  it('reads what a brand owes and the payments it recorded', () => {
    const state = readCreatorDirect(backend.ada)
    expect(state.programs).toHaveLength(1)
    expect(state.programs[0]).toMatchObject({
      name: 'Lagos Lingo',
      owed_minor: 200,
      paid_minor: 900,
      minimum_payout_minor: 500,
    })
    expect(state.payments.map((payment) => payment.status)).toEqual(['sent', 'confirmed', 'voided'])
    expect(state.payments[0]).toMatchObject({ can_confirm: true, can_report: true })
    expect(state.details?.method).toBe('bank_transfer')
    expect(owedLine(state.programs[0])).toBe(
      '$2.00 is carried to next month until it reaches the $5.00 minimum.',
    )
  })

  it('reads a creator no brand pays directly as nothing to show', () => {
    const state = readCreatorDirect(backend.empty)
    expect(state).toEqual({ programs: [], payments: [], details: null })
  })

  it('marks a program paid by the brand on its marketplace card', () => {
    const [card] = readProgramList({ programs: [backend.marketplace_card] })
    expect(card?.payout_method).toBe('merchant_direct')
    expect(card && programTermsLine(card)).toBe(
      '30-day attribution · 7-day hold · Paid by the brand',
    )
  })

  it('says why links of a late brand are paused', () => {
    expect(
      linkStatusLine({
        working: false,
        paused_reason: 'payment_overdue',
        earn_from: 'events',
        funding_needed: false,
      }),
    ).toMatch(/late paying its creators/)
  })

  it('names the last day to pay in UTC', () => {
    expect(lastDay('2027-01-16T00:00:00+00:00')).toBe('15 Jan')
  })
})

describe('paid by the brand', () => {
  it('shows what the brand owes and lets the creator confirm a payment', async () => {
    const api = fakeApi()
    const user = userEvent.setup()
    render(<Both api={api} />)
    const panel = await screen.findByRole('region', { name: 'Paid by the brand' })
    const brands = within(panel).getByRole('list')
    expect(within(brands).getByText('Lagos Lingo')).toBeInTheDocument()
    expect(within(brands).getByText('$2.00', { selector: 'dd' })).toBeInTheDocument()
    expect(within(panel).getByText('Not paid')).toBeInTheDocument()
    await user.click(
      within(panel).getByRole('button', { name: 'It arrived: $4.00 from Lagos Lingo' }),
    )
    await waitFor(() =>
      expect(api.respond).toHaveBeenCalledWith('00000000-0000-4000-8000-000000000007', 'confirm'),
    )
    expect(await within(panel).findByText(/is marked as received/)).toBeInTheDocument()
  })

  it('asks what happened before it reports a payment that did not arrive', async () => {
    const api = fakeApi()
    const user = userEvent.setup()
    render(<Both api={api} />)
    const panel = await screen.findByRole('region', { name: 'Paid by the brand' })
    await user.click(
      within(panel).getByRole('button', { name: 'It did not arrive: $4.00 from Lagos Lingo' }),
    )
    const dialog = await screen.findByRole('dialog', { name: 'The payment did not arrive' })
    await user.click(within(dialog).getByRole('button', { name: 'Send report' }))
    expect(within(dialog).getByText(/Say what happened/)).toBeInTheDocument()
    expect(api.respond).not.toHaveBeenCalled()
    await user.type(within(dialog).getByLabelText('What happened'), 'Nothing at GTBank.')
    await user.click(within(dialog).getByRole('button', { name: 'Send report' }))
    await waitFor(() =>
      expect(api.respond).toHaveBeenCalledWith(
        '00000000-0000-4000-8000-000000000007',
        'report',
        'Nothing at GTBank.',
      ),
    )
    expect(await screen.findByText(/KissMyApps will look into it/)).toBeInTheDocument()
  })

  it('asks for payment details while there are none', async () => {
    const empty = { ...readCreatorDirect(backend.ada), details: null }
    const api = fakeApi({ get: vi.fn(async () => empty) })
    render(<Both api={api} />)
    const panel = await screen.findByRole('region', { name: 'Paid by the brand' })
    expect(within(panel).getByRole('link', { name: 'Add them in Account' })).toHaveAttribute(
      'href',
      '#account',
    )
  })

  it('shows nothing for a creator no brand pays directly, or before the database has it', async () => {
    const none = fakeApi({ get: vi.fn(async () => readCreatorDirect(backend.empty)) })
    const { unmount } = render(<Both api={none} />)
    await screen.findByRole('region', { name: 'Payment details' })
    expect(screen.queryByRole('region', { name: 'Paid by the brand' })).not.toBeInTheDocument()
    unmount()
    const old = fakeApi({
      get: vi.fn(async () => {
        throw new DirectError('unavailable')
      }),
    })
    render(<Both api={old} />)
    await waitFor(() => expect(old.get).toHaveBeenCalled())
    expect(screen.queryByRole('region')).not.toBeInTheDocument()
  })

  it('saves and removes where brands should pay', async () => {
    const empty = { ...readCreatorDirect(backend.ada), details: null }
    const api = fakeApi({ get: vi.fn(async () => empty) })
    const user = userEvent.setup()
    render(<Both api={api} />)
    const panel = await screen.findByRole('region', { name: 'Payment details' })
    await user.selectOptions(within(panel).getByLabelText('How to pay you'), 'mobile_money')
    await user.type(within(panel).getByLabelText('Details'), 'OPay, Ada Okafor, 0803 000 0000')
    await user.click(within(panel).getByRole('button', { name: 'Save' }))
    await waitFor(() =>
      expect(api.saveDetails).toHaveBeenCalledWith({
        method: 'mobile_money',
        details: 'OPay, Ada Okafor, 0803 000 0000',
      }),
    )
    expect(await within(panel).findByText('Payment details saved.')).toBeInTheDocument()
    vi.mocked(api.saveDetails).mockResolvedValueOnce(null)
    await user.click(within(panel).getByRole('button', { name: 'Remove' }))
    await waitFor(() => expect(api.saveDetails).toHaveBeenLastCalledWith(null))
    expect(await within(panel).findByText('Payment details removed.')).toBeInTheDocument()
  })

  it('sends the creator’s answer in the shape the database takes', async () => {
    const rpc = vi.fn(async () => ({ data: backend.ada, error: null }))
    const api = creatorDirectApi({ rpc })
    await api.respond('pay-1', 'report', '  Nothing arrived. ')
    expect(rpc).toHaveBeenCalledWith('partner_program_direct_respond', {
      p_input: { payment_id: 'pay-1', response: 'report', note: 'Nothing arrived.' },
    })
    rpc.mockResolvedValueOnce({ data: backend.saved, error: null })
    await api.saveDetails(null)
    expect(rpc).toHaveBeenLastCalledWith('partner_save_payment_details', { p_input: {} })
    rpc.mockResolvedValueOnce({
      data: null,
      error: { code: 'P0001', details: 'not_answerable', message: 'x' },
    } as never)
    await expect(api.respond('pay-1', 'confirm')).rejects.toMatchObject({ code: 'not_answerable' })
  })
})
