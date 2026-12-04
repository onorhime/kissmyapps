import { describe, expect, it, vi } from 'vitest'
import { PARTNER_RPCS } from '../api/contract'
import { createPartnerDataGateway } from '../api/gateway'
import type { PartnerSupabaseClient } from '../api/gateway'
import { stepsBackendFixture as captured } from './steps-backend.fixture'
import { readProgramSteps, shareOf, StepsUnreadable, windowPhrase } from './steps'

/** The steps reader and the gateway, against answers captured from the real function. */

function gatewayAnswering(data: unknown, error: { code?: string; message?: string } | null = null) {
  const rpc = vi.fn((name: string, args?: Record<string, unknown>) => {
    void name
    void args
    return Promise.resolve({ data, error, status: error ? 400 : 200 })
  })
  const client: PartnerSupabaseClient = {
    from: () => {
      throw new Error('Steps read no views.')
    },
    rpc,
  } as unknown as PartnerSupabaseClient
  return { rpc, gateway: createPartnerDataGateway(client) }
}

describe('the steps a brand shows its creators', () => {
  it('reads the steps the database returns once the brand shows a funnel', () => {
    expect(readProgramSteps(captured.partner_program_steps_shown)).toEqual({
      program_id: '4e8fd6e2-fc73-4b16-8293-594e38af8a98',
      days: 30,
      starts_on: '2026-11-05',
      ends_on: '2026-12-04',
      funnel: {
        name: 'Trial',
        window_seconds: 604800,
        clicks: 4,
        steps: [
          { label: 'Account created', people: 3 },
          { label: 'Trial started', people: 1 },
          { label: 'Subscription started', people: 0 },
        ],
      },
    })
  })

  it('reads no funnel while the brand shows none', () => {
    expect(readProgramSteps(captured.partner_program_steps_none).funnel).toBeNull()
  })

  it('refuses an answer with a missing count, too few steps or a step larger than the one before', () => {
    const shown = captured.partner_program_steps_shown as {
      funnel: { steps: Array<{ label: string; people: number }> }
    }
    const withSteps = (steps: unknown) => ({ ...shown, funnel: { ...shown.funnel, steps } })
    expect(() => readProgramSteps(withSteps([{ label: 'A', people: 1 }]))).toThrow(StepsUnreadable)
    expect(() =>
      readProgramSteps(
        withSteps([
          { label: 'A', people: 1 },
          { label: 'B', people: 2 },
        ]),
      ),
    ).toThrow(StepsUnreadable)
    expect(() =>
      readProgramSteps(
        withSteps([
          { label: 'A', people: 1 },
          { label: 'B', people: null },
        ]),
      ),
    ).toThrow(StepsUnreadable)
    expect(() => readProgramSteps({ ...shown, days: 14 })).toThrow(StepsUnreadable)
  })

  it('asks the database for one program and its days', async () => {
    const { gateway, rpc } = gatewayAnswering(captured.partner_program_steps_shown)
    const result = await gateway.getProgramSteps!({ slug: 'lingo', days: 30 })
    expect(PARTNER_RPCS.programSteps).toBe('partner_program_steps')
    expect(rpc).toHaveBeenCalledExactlyOnceWith('partner_program_steps', {
      p_input: { slug: 'lingo', days: 30 },
    })
    expect(result.status).toBe('ready')
    expect(result.data?.funnel?.steps).toHaveLength(3)
  })

  it('answers empty while no funnel is shown, and as an error when the function is missing', async () => {
    const none = await gatewayAnswering(captured.partner_program_steps_none).gateway
      .getProgramSteps!({ slug: 'lingo', days: 7 })
    expect(none.status).toBe('empty')
    const missing = await gatewayAnswering(null, {
      code: 'PGRST202',
      message: 'Could not find the function',
    }).gateway.getProgramSteps!({ slug: 'lingo', days: 7 })
    expect(missing.status).toBe('error')
    expect(missing.data).toBeNull()
  })

  it('words the window and each share', () => {
    expect(windowPhrase(604800)).toBe('within 7 days')
    expect(windowPhrase(86400)).toBe('within 1 day')
    expect(windowPhrase(3600)).toBe('within 1 hour')
    expect(windowPhrase(1800)).toBe('within 30 minutes')
    expect(shareOf(1, 4)).toBe('25%')
    expect(shareOf(1, 300)).toBe('<1%')
    expect(shareOf(0, 4)).toBe('0%')
    expect(shareOf(3, 0)).toBeNull()
    expect(shareOf(5, 4)).toBeNull()
  })
})
