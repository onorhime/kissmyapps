import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { describe, expect, it, vi } from 'vitest'
import type { AdminContext } from '../api'
import { adminDirectBackendFixture as backend } from './program-direct-backend.fixture'
import { ProgramDirectSection, readAdminProgramDirect } from './ProgramDirectSection'

const context = (role: AdminContext['role']): AdminContext => ({
  userId: 'admin-1',
  email: 'owner@example.test',
  fullName: 'Sam Owner',
  role,
  active: true,
})

function fakeClient(answers: Record<string, unknown>) {
  const rpc = vi.fn(async (name: string) => {
    const answer = answers[name]
    if (answer && typeof answer === 'object' && 'refused' in answer)
      return {
        data: null,
        error: answer as unknown as { code: string; details: string; message: string },
      }
    return { data: answer ?? null, error: null }
  })
  return { rpc }
}

describe('paying creators directly in admin settings', () => {
  it('reads the real answer', () => {
    const direct = readAdminProgramDirect(backend.reports)
    expect(direct).toMatchObject({
      enabled: true,
      moneyEnabled: true,
      feeBps: 1000,
      programs: 1,
      feesDueMinorByCurrency: { USD: 110 },
    })
    expect(direct.reports[0]).toMatchObject({
      creatorName: 'Ada Okafor',
      amountMinor: 500,
      reportNote: 'Nothing arrived at GTBank.',
    })
    expect(readAdminProgramDirect(backend.now).reports).toEqual([])
  })

  it('lets the Owner change the fee against the version it read', async () => {
    const client = fakeClient({
      get_admin_program_direct: backend.now,
      configure_admin_program_direct: { ...(backend.now as object), fee_bps: 500 },
    })
    const user = userEvent.setup()
    render(<ProgramDirectSection context={context('owner')} client={client} />)
    const fee = await screen.findByLabelText('Monthly fee (%)')
    expect(fee).toHaveValue('10')
    await user.clear(fee)
    await user.type(fee, '5')
    await user.click(screen.getByRole('button', { name: 'Save fee' }))
    await waitFor(() =>
      expect(client.rpc).toHaveBeenCalledWith('configure_admin_program_direct', {
        p_input: { fee_bps: 500, expected_updated_at: '2026-12-29T08:41:25.951665+00:00' },
      }),
    )
    expect(await screen.findByText(/is now 5%/)).toBeInTheDocument()
  })

  it('lets Operations review a report but not change the fee', async () => {
    const client = fakeClient({
      get_admin_program_direct: backend.reports,
      review_admin_program_direct_payment: backend.now,
    })
    const user = userEvent.setup()
    render(<ProgramDirectSection context={context('operations')} client={client} />)
    const reports = await screen.findByRole('heading', {
      name: 'Payments reported as not received',
    })
    expect(screen.queryByLabelText('Monthly fee (%)')).not.toBeInTheDocument()
    const item = reports.parentElement as HTMLElement
    expect(within(item).getByText(/Ada Okafor says \$5.00 from Lagos Lingo/)).toBeInTheDocument()
    await user.type(
      within(item).getByLabelText(/Note to both sides/),
      'No transfer on the statement',
    )
    await user.click(within(item).getByRole('button', { name: 'Void: not paid' }))
    await waitFor(() =>
      expect(client.rpc).toHaveBeenCalledWith('review_admin_program_direct_payment', {
        p_input: {
          payment_id: '00000000-0000-4000-8000-000000000001',
          decision: 'void',
          note: 'No transfer on the statement',
        },
      }),
    )
    expect(
      await screen.findByText(/Voided. The creator is owed the amount again/),
    ).toBeInTheDocument()
  })

  it('stays quiet on a deployment without it', async () => {
    const client = fakeClient({
      get_admin_program_direct: { refused: true, code: 'PGRST202', details: '', message: 'x' },
    })
    render(<ProgramDirectSection context={context('owner')} client={client} />)
    expect(
      await screen.findByText('This is not available in this deployment yet.'),
    ).toBeInTheDocument()
  })
})
