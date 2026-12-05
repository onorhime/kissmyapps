import { describe, expect, it } from 'vitest'
import {
  productRatesLine,
  programHeadline,
  programProductLines,
  readProgramList,
} from '../marketplace/model'
import { readProgramEarnings } from './earnings/earnings'
import { LinksUnreadable, readProgramLinks } from './links/links'
import { readPartnerProgramView } from './marketplace/programs'
import { PerformanceUnreadable, readProgramPerformance } from './performance/performance'
import { productRatesBackendFixture as backend } from './product-rates-backend.fixture'

// The creator's readers against what the database returns for a program that pays each product
// at its own rate (suite 101 of the database tests): SpeakSix pays 30% on the Marathon, 20% on
// Premium and $5.00 on Coaching for 3 months; Rival Reader pays one commission.

const HEADLINE = '30% on English Speaking Marathon, 20% on SpeakSix Premium, $5.00 on Coaching'
const copy = <T>(value: T): T => structuredClone(value)

describe('the rates of a program that pays per product, as a creator reads them', () => {
  it('reads each product’s rate on the program page, in the agreement’s words', () => {
    const { program } = readPartnerProgramView(backend.detail)
    expect(program.products?.map((product) => product.name)).toEqual([
      'English Speaking Marathon',
      'SpeakSix Premium',
      'Coaching',
    ])
    expect(programHeadline(program)).toBe(HEADLINE)
    expect(program.agreement.summary.find((row) => row.label === 'Commission')?.value).toBe(
      HEADLINE,
    )
    expect(programProductLines(program)).toEqual([
      'English Speaking Marathon: 30% of the first payment',
      'SpeakSix Premium: 20% of the first payment',
      'Coaching: $5.00 on every payment for 3 months',
    ])
  })

  it('never shows the codes that recognise a product, and leaves out a card with a broken rate', () => {
    const detail = copy(backend.detail) as { program: { products: Record<string, unknown>[] } }
    expect(detail.program.products.some((product) => 'codes' in product)).toBe(false)

    const good = detail.program
    const broken = copy(good)
    broken.products[1].commission_rate_bps = 0
    const list = readProgramList({ programs: [good, { ...broken, slug: 'broken-rates' }] })
    expect(list.map((program) => program.slug)).toEqual(['speaksix'])
  })

  it('names the rates on Links for SpeakSix only', () => {
    const links = readProgramLinks(backend.links)
    const lines = Object.fromEntries(
      links.programs.map((program) => [program.name, productRatesLine(program)]),
    )
    expect(lines).toEqual({ 'Rival Reader': null, SpeakSix: `You earn ${HEADLINE}.` })
    expect(links.programs.find((program) => program.name === 'Rival Reader')).not.toHaveProperty(
      'products',
    )
  })

  it('refuses a Links answer whose rates cannot be read, since money depends on them', () => {
    const links = copy(backend.links) as { programs: { products?: unknown[] }[] }
    const speaksix = links.programs.find((program) => program.products)!
    speaksix.products = [{ name: 'Marathon', commission_type: 'share' }]
    expect(() => readProgramLinks(links)).toThrow(LinksUnreadable)
  })

  it('names the rates on Performance, for the program shown and in the program list', () => {
    const performance = readProgramPerformance(backend.performance)
    expect(performance.program && productRatesLine(performance.program)).toBe(
      `You earn ${HEADLINE}.`,
    )
    expect(
      performance.programs.map((program) => [program.name, program.products?.length ?? 0]),
    ).toEqual([
      ['Rival Reader', 0],
      ['SpeakSix', 3],
    ])

    const broken = copy(backend.performance) as { program: { products: unknown } }
    broken.program.products = 'Marathon'
    expect(() => readProgramPerformance(broken)).toThrow(PerformanceUnreadable)
  })

  it('names the product of each SpeakSix sale on Earnings, and none for a program with one rate', () => {
    const earnings = readProgramEarnings(backend.earnings)
    const named = earnings.recent.filter((row) => row.product_name)
    expect(named.length).toBeGreaterThan(0)
    expect(named.every((row) => row.program_name === 'SpeakSix')).toBe(true)
    expect(new Set(named.map((row) => row.product_name))).toEqual(
      new Set(['English Speaking Marathon', 'SpeakSix Premium', 'Coaching']),
    )
    expect(
      earnings.recent
        .filter((row) => row.program_name === 'Rival Reader')
        .every((row) => !('product_name' in row)),
    ).toBe(true)
  })
})
