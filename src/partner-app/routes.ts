import { programSlugFromHash } from '../features/marketplace/routing'

/**
 * The partner dashboard's pages. Every page is about the creator's programs: there is no
 * product to pick first, and money is shown for all programs together.
 */
export type PartnerPage =
  'performance' | 'links' | 'content' | 'earnings' | 'marketplace' | 'account' | 'support'

export interface PartnerRoute {
  page: PartnerPage
  /** The program open on the Marketplace page (`#marketplace/<slug>`), if any. */
  program: string | null
}

export const PARTNER_PAGES: readonly PartnerPage[] = [
  'performance',
  'links',
  'content',
  'earnings',
  'marketplace',
  'account',
  'support',
]

/** Addresses from before the rebuild, still in emails and bookmarks. */
const FORMER: Record<string, PartnerPage> = { payouts: 'earnings', profile: 'account' }

export const pageTitles: Record<PartnerPage, string> = {
  performance: 'Performance',
  links: 'Links',
  content: 'Content hub',
  earnings: 'Earnings',
  marketplace: 'Marketplace',
  account: 'Account',
  support: 'Support',
}

export function parsePartnerRoute(hash: string): PartnerRoute {
  const root = hash.replace(/^#/, '').split('/')[0]?.toLowerCase() ?? ''
  const page = (PARTNER_PAGES as readonly string[]).includes(root)
    ? (root as PartnerPage)
    : (FORMER[root] ?? 'performance')
  return { page, program: page === 'marketplace' ? programSlugFromHash(hash) : null }
}

/** The address a former page should be shown at, or null when it is already current. */
export function currentAddress(hash: string): string | null {
  const root = hash.replace(/^#/, '').split('/')[0]?.toLowerCase() ?? ''
  return FORMER[root] ? `#${FORMER[root]}` : null
}

export function partnerHash(page: PartnerPage): string {
  return `#${page}`
}
