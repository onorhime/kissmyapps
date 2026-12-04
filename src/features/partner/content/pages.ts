import { formatMoney } from '../../../merchant/programs'
import { record, text } from '../../marketplace/model'

/**
 * The content hub: pages of a brand's own site, such as lessons or articles, that the
 * creator can share. Any of the creator's links opens a page when it carries ?content=<key>;
 * the click is credited exactly as on the link itself.
 */

export interface ContentPage {
  /** What the link carries as ?content=. */
  key: string
  title: string
  description: string | null
  /** The page itself, to look at before sharing. Not tracked. */
  url: string
  /** What the creator's clicks on this page brought in the last 30 days. */
  clicks: number
  sales: number
  earnings_minor: number
}

export interface ProgramContent {
  program_id: string
  slug: string
  pages: ContentPage[]
}

export class PagesUnreadable extends Error {
  constructor() {
    super('The content hub answer could not be read.')
    this.name = 'PagesUnreadable'
  }
}

const KEY = /^[a-z0-9]+(?:-[a-z0-9]+)*$/

function count(value: unknown): number | null {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : null
}

function readPage(value: unknown): ContentPage {
  const row = record(value)
  const key = text(row?.key)
  const title = text(row?.title)
  const url = text(row?.url)
  const description = row?.description === null ? null : text(row?.description)
  const clicks = count(row?.clicks)
  const sales = count(row?.sales)
  const earnings = count(row?.earnings_minor)
  if (
    !key ||
    !KEY.test(key) ||
    !title ||
    !url ||
    !url.startsWith('https://') ||
    description === undefined ||
    (row?.description !== null && description === null) ||
    clicks === null ||
    sales === null ||
    earnings === null
  )
    throw new PagesUnreadable()
  return { key, title, description, url, clicks, sales, earnings_minor: earnings }
}

function readProgram(value: unknown): ProgramContent {
  const row = record(value)
  const programId = text(row?.program_id)
  const slug = text(row?.slug)
  if (!programId || !slug || !Array.isArray(row?.pages)) throw new PagesUnreadable()
  return { program_id: programId, slug, pages: row.pages.map(readPage) }
}

/** The pages of every program the creator is in. */
export function readProgramPages(value: unknown): ProgramContent[] {
  const body = record(value)
  if (!body || !Array.isArray(body.programs)) throw new PagesUnreadable()
  return body.programs.map(readProgram)
}

/** The creator's link that opens the page: any of their links, with ?content=<key>. */
export function pageLink(linkUrl: string, key: string): string {
  const url = new URL(linkUrl)
  url.searchParams.set('content', key)
  return url.toString()
}

/** "12 clicks · 1 sale · $14.70 in the last 30 days", or null before the first click. */
export function pageResultLine(page: ContentPage, currency: string): string | null {
  if (page.clicks === 0 && page.sales === 0 && page.earnings_minor === 0) return null
  const parts = [
    `${page.clicks.toLocaleString('en-US')} ${page.clicks === 1 ? 'click' : 'clicks'}`,
    `${page.sales.toLocaleString('en-US')} ${page.sales === 1 ? 'sale' : 'sales'}`,
  ]
  if (page.earnings_minor > 0) parts.push(formatMoney(page.earnings_minor, currency))
  return `${parts.join(' · ')} in the last 30 days`
}
