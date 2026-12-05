import { describe, expect, it } from 'vitest'
import { programProductsBackendFixture as fixture } from './program-products-backend.fixture'
import { programBackendFixture as before } from './program-backend.fixture'
import {
  blankProduct,
  changedInput,
  changesAgreement,
  draftEarning,
  draftFromProgram,
  draftProgress,
  earnHeadline,
  fieldMessages,
  inputFromDraft,
  productField,
  productMessages,
  productRateLine,
  productsHeadline,
  readState,
  splitCodes,
  validateDraft,
  validateProducts,
} from './programs'
import type { ProductRow, ProgramDraft } from './programs'
import { readSales, saleStatus } from './sales'

type Answer = { program: Record<string, unknown> } & Record<string, unknown>
const answer = () => structuredClone(fixture.program) as Answer
const saved = () => readState(answer()).program!
const row = (changes: Partial<ProductRow> = {}): ProductRow => ({
  ...blankProduct(),
  name: 'Lessons',
  codes: 'lessons',
  percent: '10',
  ...changes,
})

// The program form against what the database really returns for a program that pays each
// product at its own rate (suite 101_program_product_rates.sql).
describe('rates per product and the real backend answers', () => {
  it('reads the product list with its codes, and opens the form with it', () => {
    const program = saved()
    expect(program.products).toEqual([
      {
        name: 'English Speaking Marathon',
        codes: ['marathon', 'price_Marathon2027'],
        commission_type: 'percent',
        commission_rate_bps: 3000,
        commission_fixed_minor: null,
        commission_duration: 'first_payment',
        commission_months: null,
      },
      {
        name: 'SpeakSix Premium',
        codes: [
          'premium',
          'price_PremiumMonthly',
          'com.speaksix.weekly',
          'com.speaksix.monthly',
          'com.speaksix.annual',
        ],
        commission_type: 'percent',
        commission_rate_bps: 2000,
        commission_fixed_minor: null,
        commission_duration: 'first_payment',
        commission_months: null,
      },
      {
        name: 'Coaching',
        codes: ['coaching', 'prod_Coaching'],
        commission_type: 'fixed',
        commission_rate_bps: null,
        commission_fixed_minor: 500,
        commission_duration: 'months',
        commission_months: 3,
      },
    ])
    const draft = draftFromProgram(program)
    expect(draft.perProduct).toBe(true)
    expect(draft.products).toEqual([
      {
        name: 'English Speaking Marathon',
        codes: 'marathon, price_Marathon2027',
        commissionType: 'percent',
        percent: '30',
        fixed: '',
        duration: 'first_payment',
        months: '12',
      },
      expect.objectContaining({ name: 'SpeakSix Premium', percent: '20' }),
      expect.objectContaining({
        name: 'Coaching',
        commissionType: 'fixed',
        fixed: '5.00',
        months: '3',
      }),
    ])
    expect(validateDraft(draft, true)).toEqual({})
    expect(draftProgress(draft).commission).toBe(true)
    // Read back unchanged, nothing is sent but the revision: not the program-wide commission
    // the database made from the first product, not the list.
    expect(changedInput(draft, program)).toEqual({ revision: program.revision })
    expect(changesAgreement(draft, program)).toBe(false)
    expect(inputFromDraft(draft).products).toEqual(program.products)
  })

  it('words the rates the way the database words them for the card and the agreement', () => {
    const draft = draftFromProgram(saved())
    expect(earnHeadline(draftEarning(draft))).toBe(
      '30% on English Speaking Marathon, 20% on SpeakSix Premium, $5.00 on Coaching',
    )
    const products = draftEarning(draft).products!
    expect(products.map((product) => productRateLine(product, 'USD'))).toEqual([
      '30% of the first payment',
      '20% of the first payment',
      '$5.00 on every payment for 3 months',
    ])
    expect(productsHeadline([], 'USD')).toBeNull()
    // Creators never see the codes.
    expect(products.every((product) => !('codes' in product))).toBe(true)
  })

  it('sends a changed code as the whole list, and that is something creators agree to', () => {
    const program = saved()
    const draft = draftFromProgram(program)
    const edited: ProgramDraft = {
      ...draft,
      products: draft.products!.map((item, index) =>
        index === 1 ? { ...item, codes: `${item.codes}, price_PremiumYearly` } : item,
      ),
    }
    const changed = changedInput(edited, program)
    expect(Object.keys(changed).sort()).toEqual(['products', 'revision'])
    expect(changed.products![1].codes).toContain('price_PremiumYearly')
    expect(changesAgreement(edited, program)).toBe(true)
  })

  it('switching back to one rate sends an empty list and the commission as typed', () => {
    const program = saved()
    const draft: ProgramDraft = { ...draftFromProgram(program), perProduct: false, percent: '25' }
    const changed = changedInput(draft, program)
    expect(changed.products).toEqual([])
    expect(changed).toMatchObject({
      commission_type: 'percent',
      commission_rate_bps: 2500,
      commission_fixed_minor: null,
    })
  })

  it('an older answer, and a program without a list, never send a list', () => {
    const old = readState(structuredClone(before.state_live)).program!
    expect(old.products).toBeUndefined()
    const draft = draftFromProgram(old)
    expect(draft.perProduct).toBeUndefined()
    expect('products' in inputFromDraft(draft)).toBe(false)
    expect(changedInput(draft, old)).toEqual({ revision: old.revision })
    const none = answer()
    delete none.program.products
    expect(readState(none).program!.products).toBeUndefined()
  })

  it('refuses an answer whose list cannot be read', () => {
    for (const bad of [
      'marathon',
      [
        {
          name: 'X',
          codes: [],
          commission_type: 'percent',
          commission_rate_bps: 100,
          commission_duration: 'lifetime',
        },
      ],
      [
        {
          name: 'X',
          codes: ['has space'],
          commission_type: 'percent',
          commission_rate_bps: 100,
          commission_duration: 'lifetime',
        },
      ],
      [
        {
          name: 'X',
          codes: ['x'],
          commission_type: 'percent',
          commission_rate_bps: null,
          commission_duration: 'lifetime',
        },
      ],
      [
        {
          name: 'X',
          codes: ['x'],
          commission_type: 'fixed',
          commission_fixed_minor: 100,
          commission_duration: 'months',
        },
      ],
    ]) {
      const changed = answer()
      changed.program.products = bad
      expect(() => readState(changed)).toThrow()
    }
  })

  it('reads which product each sale was, and why a sale of something else earned nothing', () => {
    const state = readSales(structuredClone(fixture.sales))
    const named = state.sales.filter((sale) => sale.product_name)
    expect(named.length).toBeGreaterThan(0)
    for (const sale of named)
      expect(['English Speaking Marathon', 'SpeakSix Premium', 'Coaching']).toContain(
        sale.product_name,
      )
    const other = {
      ...state.sales[0],
      status: 'not_earned' as const,
      reason: 'product_not_in_program',
    }
    delete other.product_name
    expect(saleStatus(other).detail).toBe('Not a product in your program')
  })
})

describe('checking the product rows', () => {
  it('a list that is switched on needs a product; blank rows are not products', () => {
    expect(validateProducts([blankProduct()], true)).toEqual({ products: productMessages.none })
    expect(validateProducts([blankProduct()])).toEqual({})
    expect(validateProducts([row(), blankProduct()], true)).toEqual({})
  })

  it('says what is wrong with each row, at its field', () => {
    expect(
      validateProducts([
        row({ name: '' }),
        // The first row has no name, so only the code clashes.
        row({ name: 'LESSONS', codes: 'Lessons' }),
        row({ name: 'x'.repeat(61), codes: 'has-space?' }),
        row({ name: 'Fixed', codes: 'fixed', commissionType: 'fixed', fixed: '' }),
        row({ name: 'Months', codes: 'months', duration: 'months', months: '37' }),
        row({ name: 'Codes', codes: Array.from({ length: 11 }, (_, n) => `c${n}`).join(',') }),
        row({ name: 'Twice', codes: 'a, A' }),
        row({ name: 'Rate', codes: 'rate', percent: '101' }),
      ]),
    ).toEqual({
      [productField(0, 'name')]: productMessages.nameMissing,
      [productField(1, 'codes')]: productMessages.codeRepeated,
      [productField(2, 'name')]: productMessages.nameLong,
      [productField(2, 'codes')]: productMessages.codeInvalid,
      [productField(3, 'amount')]: 'Enter an amount like 20.00.',
      [productField(4, 'months')]: fieldMessages.months,
      [productField(5, 'codes')]: productMessages.codesTooMany,
      [productField(6, 'codes')]: productMessages.codeRepeated,
      [productField(7, 'amount')]: fieldMessages.amount,
    })
    expect(
      validateProducts(
        Array.from({ length: 11 }, (_, n) => row({ name: `P${n}`, codes: `p${n}` })),
      ),
    ).toEqual({ products: productMessages.tooMany })
  })

  it('codes are split on commas, spaces and new lines', () => {
    expect(splitCodes(' marathon,price_1Abc \n com.speaksix.weekly ,, ')).toEqual([
      'marathon',
      'price_1Abc',
      'com.speaksix.weekly',
    ])
  })

  it('a checkout link has one rate', () => {
    const draft: ProgramDraft = {
      ...draftFromProgram(saved(), false, true),
      paymentMode: 'kma_checkout',
    }
    expect(validateDraft(draft).products).toBe(productMessages.checkout)
    expect(draftProgress(draft).commission).toBe(false)
  })
})
