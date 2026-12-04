import type { ProgramPage } from './api'

/** "learn.speaksix.com/lessons/ordering-coffee": an address without its scheme. */
export function pageAddress(url: string): string {
  return url.replace(/^https:\/\//, '').replace(/\/$/, '')
}

/** "12 clicks · 1 sale in the last 30 days", or null before the first click. */
export function pageResults(page: Pick<ProgramPage, 'clicks' | 'sales'>): string | null {
  if (page.clicks === 0 && page.sales === 0) return null
  const clicks = `${page.clicks.toLocaleString('en-US')} ${page.clicks === 1 ? 'click' : 'clicks'}`
  const sales = `${page.sales.toLocaleString('en-US')} ${page.sales === 1 ? 'sale' : 'sales'}`
  return `${clicks} · ${sales} in the last 30 days`
}
