import { describe, expect, it, vi } from 'vitest'
import { createPartnerDataGateway } from '../api/gateway'
import type { PartnerSupabaseClient } from '../api/gateway'
import { enrollmentBackendFixture as captured } from './enrollment-backend.fixture'
import {
  EnrollmentUnreadable,
  enrollmentLine,
  nextStartLine,
  readProgramEnrollments,
} from './enrollment'

/** The enrollment reader and the gateway, against answers captured from the real function. */

function gatewayAnswering(data: unknown, error: { code?: string; message?: string } | null = null) {
  const rpc = vi.fn((name: string, args?: Record<string, unknown>) => {
    void name
    void args
    return Promise.resolve({ data, error, status: error ? 400 : 200 })
  })
  const client = {
    from: () => {
      throw new Error('Enrollment reads no views.')
    },
    rpc,
  } as unknown as PartnerSupabaseClient
  return { rpc, gateway: createPartnerDataGateway(client) }
}

describe('what a brand says about enrollment', () => {
  it('reads the notices the database returns', () => {
    expect(readProgramEnrollments(captured.partner_program_enrollments)).toEqual([
      {
        program_id: '66c0a60c-58ec-48a6-8da0-66d2ae69a028',
        slug: 'cohort',
        status: 'open',
        next_start_on: '2027-01-11',
      },
    ])
  })

  it('refuses an unknown status or an impossible date', () => {
    const one = (row: Record<string, unknown>) => ({
      programs: [{ program_id: 'p', slug: 's', status: 'open', next_start_on: null, ...row }],
    })
    expect(readProgramEnrollments(one({}))[0].next_start_on).toBeNull()
    expect(() => readProgramEnrollments(one({ status: 'full' }))).toThrow(EnrollmentUnreadable)
    expect(() => readProgramEnrollments(one({ next_start_on: '2027-02-30' }))).toThrow(
      EnrollmentUnreadable,
    )
    expect(() => readProgramEnrollments({})).toThrow(EnrollmentUnreadable)
  })

  it('asks the database with no arguments, and answers empty when there are none', async () => {
    const { gateway, rpc } = gatewayAnswering(captured.partner_program_enrollments)
    const result = await gateway.getProgramEnrollments!()
    expect(rpc).toHaveBeenCalledExactlyOnceWith('partner_program_enrollments')
    expect(result.status).toBe('ready')
    const none = await gatewayAnswering({ programs: [] }).gateway.getProgramEnrollments!()
    expect(none.status).toBe('empty')
    const missing = await gatewayAnswering(null, { code: 'PGRST202', message: 'missing' }).gateway
      .getProgramEnrollments!()
    expect(missing.data).toBeNull()
  })

  it('words the start date', () => {
    const [enrollment] = readProgramEnrollments(captured.partner_program_enrollments)
    expect(nextStartLine(enrollment)).toBe('Next start: Monday 11 January 2027')
    expect(enrollmentLine(enrollment)).toBe('Enrollment open · next start Monday 11 January 2027')
    expect(enrollmentLine({ ...enrollment, status: 'closed', next_start_on: null })).toBe(
      'Enrollment closed',
    )
  })
})
