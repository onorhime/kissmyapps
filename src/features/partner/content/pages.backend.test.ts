import { describe, expect, it, vi } from 'vitest'
import { createPartnerDataGateway } from '../api/gateway'
import type { PartnerSupabaseClient } from '../api/gateway'
import { pagesBackendFixture as captured } from './pages-backend.fixture'
import { PagesUnreadable, pageLink, pageResultLine, readProgramPages } from './pages'

/** The content hub reader and the gateway, against answers captured from the real function. */

function gatewayAnswering(data: unknown, error: { code?: string; message?: string } | null = null) {
  const rpc = vi.fn((name: string, args?: Record<string, unknown>) => {
    void name
    void args
    return Promise.resolve({ data, error, status: error ? 400 : 200 })
  })
  const client = {
    from: () => {
      throw new Error('The content hub reads no views.')
    },
    rpc,
  } as unknown as PartnerSupabaseClient
  return { rpc, gateway: createPartnerDataGateway(client) }
}

describe('the content hub', () => {
  it('reads the pages the database returns, in the brand order', () => {
    const [program] = readProgramPages(captured.partner_program_pages)
    expect(program.slug).toBe('cohort')
    expect(program.pages.map((page) => page.key)).toEqual([
      'ordering-coffee',
      'small-talk',
      'ordering-coffee-2',
    ])
    expect(program.pages[0]).toEqual({
      key: 'ordering-coffee',
      title: 'Ordering coffee',
      description: 'Order a latte without freezing.',
      url: 'https://learn.cohort-app.io/lessons/ordering-coffee',
      clicks: 1,
      sales: 1,
      earnings_minor: 1470,
    })
    expect(program.pages[1].description).toBeNull()
  })

  it('refuses a page it cannot trust', () => {
    const one = (row: Record<string, unknown>) => ({
      programs: [
        {
          program_id: 'p',
          slug: 's',
          pages: [
            {
              key: 'lesson-1',
              title: 'Lesson 1',
              description: null,
              url: 'https://brand.io/l1',
              clicks: 0,
              sales: 0,
              earnings_minor: 0,
              ...row,
            },
          ],
        },
      ],
    })
    expect(readProgramPages(one({}))[0].pages[0].key).toBe('lesson-1')
    expect(() => readProgramPages(one({ key: 'Lesson 1' }))).toThrow(PagesUnreadable)
    expect(() => readProgramPages(one({ url: 'http://brand.io/l1' }))).toThrow(PagesUnreadable)
    expect(() => readProgramPages(one({ title: '' }))).toThrow(PagesUnreadable)
    expect(() => readProgramPages(one({ description: 4 }))).toThrow(PagesUnreadable)
    expect(() => readProgramPages(one({ clicks: -1 }))).toThrow(PagesUnreadable)
    expect(() => readProgramPages({})).toThrow(PagesUnreadable)
  })

  it('asks the database with no arguments, and answers empty when no program has pages', async () => {
    const { gateway, rpc } = gatewayAnswering(captured.partner_program_pages)
    const result = await gateway.getProgramPages!()
    expect(rpc).toHaveBeenCalledExactlyOnceWith('partner_program_pages')
    expect(result.status).toBe('ready')
    const none = await gatewayAnswering({
      programs: [{ program_id: 'p', slug: 's', pages: [] }],
    }).gateway.getProgramPages!()
    expect(none.status).toBe('empty')
    expect(none.data).toEqual([{ program_id: 'p', slug: 's', pages: [] }])
    const missing = await gatewayAnswering(null, {
      code: 'PGRST202',
      message: 'missing',
    }).gateway.getProgramPages!()
    expect(missing.error?.code).toBe('contract_unavailable')
    const garbled = await gatewayAnswering({ programs: 'no' }).gateway.getProgramPages!()
    expect(garbled.error?.code).toBe('invalid_response')
  })

  it('builds the creator link to a page from any of their links', () => {
    expect(pageLink('https://go.kissmyapps.dev/speaksix/ada', 'ordering-coffee')).toBe(
      'https://go.kissmyapps.dev/speaksix/ada?content=ordering-coffee',
    )
    expect(pageLink('https://go.kissmyapps.dev/speaksix/ada/tiktok', 'small-talk')).toBe(
      'https://go.kissmyapps.dev/speaksix/ada/tiktok?content=small-talk',
    )
  })

  it('says what a page brought only once it brought something', () => {
    const [program] = readProgramPages(captured.partner_program_pages)
    expect(pageResultLine(program.pages[0], 'USD')).toBe(
      '1 click · 1 sale · $14.70 in the last 30 days',
    )
    expect(pageResultLine(program.pages[1], 'USD')).toBeNull()
    expect(pageResultLine({ ...program.pages[1], clicks: 12 }, 'USD')).toBe(
      '12 clicks · 0 sales in the last 30 days',
    )
  })
})
