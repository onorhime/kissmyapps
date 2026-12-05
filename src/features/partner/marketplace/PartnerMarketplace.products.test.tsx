import { render, screen, within } from '@testing-library/react'
import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { PartnerDataGateway } from '../api'
import { productRatesBackendFixture as backend } from '../product-rates-backend.fixture'
import { PartnerMarketplace } from './PartnerMarketplace'
import { readPartnerProgramView } from './programs'
import type { PartnerProgramView } from './programs'

// The page of a program that pays each product at its own rate, as partner_program_detail
// answers it (suite 101 of the database tests).

function openProgram(view: unknown) {
  const gateway = {
    getMarketplace: vi.fn(async () => ({ data: null, status: 'empty', error: null })),
    getProgram: vi.fn(async () => ({
      data: readPartnerProgramView(view) as PartnerProgramView,
      status: 'ready',
      error: null,
    })),
    getProgramEarnings: vi.fn(async () => ({ data: null, status: 'empty', error: null })),
  } as unknown as PartnerDataGateway
  return render(<PartnerMarketplace gateway={gateway} slug="speaksix" />)
}

beforeEach(() => {
  localStorage.clear()
})

describe('the page of a program that pays per product', () => {
  it('lists each product with its rate in full, and the rates in one line at the top', async () => {
    openProgram(backend.detail)
    await screen.findByRole('complementary', { name: 'Your membership' })

    const list = screen.getByRole('list', { name: 'What you earn' })
    expect(
      within(list)
        .getAllByRole('listitem')
        .map((item) => item.textContent),
    ).toEqual([
      'English Speaking Marathon: 30% of the first payment',
      'SpeakSix Premium: 20% of the first payment',
      'Coaching: $5.00 on every payment for 3 months',
    ])
    expect(
      screen.getAllByText(
        '30% on English Speaking Marathon, 20% on SpeakSix Premium, $5.00 on Coaching',
      ).length,
    ).toBeGreaterThan(0)
  })
})
