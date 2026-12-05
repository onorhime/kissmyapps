import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { emptyPartnerDashboardSummary, emptyPartnerPayoutSummary } from '../features/partner/api'
import type {
  PartnerDataGateway,
  PartnerDataResult,
  PartnerProfile,
  PartnerProfileUpdate,
} from '../features/partner/api'
import { readProgramEarnings } from '../features/partner/earnings/earnings'
import { readProgramLinks } from '../features/partner/links/links'
import { linksSampleFixture } from '../features/partner/links/links.fixture'
import { readPartnerMarketplace } from '../features/partner/marketplace/programs'
import { readProgramPerformance } from '../features/partner/performance/performance'
import { performanceFixture } from '../features/partner/performance/performance.fixture'
import { readProgramSteps } from '../features/partner/performance/steps'
import { stepsBackendFixture } from '../features/partner/performance/steps-backend.fixture'
import { productRatesBackendFixture } from '../features/partner/product-rates-backend.fixture'
import { PartnerApp } from './PartnerApp'
import { currentAddress, parsePartnerRoute } from './routes'

// Answers as the database sends them, read the way the dashboard reads them --------------------

function result<T>(
  data: T,
  status: PartnerDataResult<T>['status'] = 'ready',
): PartnerDataResult<T> {
  return { data, status, error: null }
}

const profile: PartnerProfile = {
  email: 'ana@example.com',
  fullName: 'Ana Silva',
  publicName: 'Ana Creator',
  legalName: 'Ana Silva',
  entityType: 'Individual',
  countryCode: 'PT',
  timezone: 'Europe/Lisbon',
  preferredCurrency: 'USD',
  website: 'https://ana.dev',
  category: null,
  audienceDescription: 'Language learners in Brazil and Portugal.',
  audienceCountries: ['BR', 'PT'],
  channels: ['TikTok', 'YouTube'],
  channelDetails: null,
  role: 'owner',
  status: 'active',
  notifications: {
    statements: true,
    payouts: true,
    verification: true,
    signatures: true,
    adjustments: true,
    inactiveLinks: true,
  },
}

const commission = (overrides: Record<string, unknown> = {}) => ({
  id: 'com-1',
  program_id: 'prog-1',
  program_name: 'SpeakSix',
  status: 'held',
  amount_minor: 1470,
  earned_minor: 1470,
  currency: 'USD',
  sale_amount_minor: 4900,
  paid_at: '2026-11-13T13:52:14+00:00',
  hold_until: '2099-12-14T12:00:00+00:00',
  approved_at: null,
  ...overrides,
})

const earningsAnswer = {
  programs: [
    {
      program_id: 'prog-1',
      slug: 'speaksix',
      name: 'SpeakSix',
      currency: 'USD',
      pending_minor: 4410,
      approved_minor: 1470,
      paying_minor: 0,
      paid_minor: 2500,
      sales: 4,
      next_release_at: '2099-12-14T12:00:00+00:00',
    },
  ],
  recent: [
    commission(),
    commission({
      id: 'com-2',
      status: 'approved',
      amount_minor: 1000,
      earned_minor: 1470,
      hold_until: '2026-11-05T12:00:00+00:00',
      approved_at: '2026-11-05T12:10:00+00:00',
    }),
  ],
  payouts: [
    {
      id: 'pay-1',
      amount_minor: 2500,
      currency: 'USD',
      status: 'paid',
      created_at: '2026-11-01T12:00:00+00:00',
      paid_at: '2026-11-02T12:00:00+00:00',
    },
  ],
  payout: {
    enabled: true,
    min_payout_minor: 2500,
    platform_account_id: 'acct_platform',
    payable: [{ currency: 'USD', amount_minor: 1470 }],
  },
}

const marketplaceAnswer = {
  tracking_ready: true,
  programs: [],
  memberships: [
    {
      id: 'mem-1',
      program_id: 'prog-1',
      program: {
        slug: 'speaksix',
        name: 'SpeakSix',
        category: 'education',
        tagline: 'Speak English with confidence in six weeks.',
        logo_path: null,
        brand_name: 'SpeakSix Ltd',
        commission_type: 'percent',
        commission_rate_bps: 3000,
        commission_fixed_minor: null,
        currency: 'USD',
        commission_duration: 'months',
        commission_months: 12,
        attribution_window_days: 30,
        hold_days: 30,
        minimum_payout_minor: 2000,
        approval_mode: 'automatic',
        terms_version: 2,
      },
      program_status: 'live',
      status: 'active',
      terms_version: 1,
      accepted_at: '2026-11-13T13:52:14+00:00',
      needs_new_terms: true,
      link: null,
      requested_at: '2026-11-13T13:52:14+00:00',
      activated_at: '2026-11-13T13:52:14+00:00',
      ended_at: null,
      decision_note: null,
    },
  ],
}

function gateway(overrides: Partial<PartnerDataGateway> = {}) {
  const updatePartnerProfile = vi.fn(async (update: PartnerProfileUpdate) =>
    result<PartnerProfile | null>({ ...profile, ...update }),
  )
  const base: PartnerDataGateway = {
    getCurrentPartnerProfile: async () => result<PartnerProfile | null>(profile),
    getDashboardSummary: async () => result(emptyPartnerDashboardSummary(), 'empty'),
    getDashboardTrends: async () => result([], 'empty'),
    getProducts: async () => result([], 'empty'),
    getLinkDirectory: async () =>
      result({ products: [], funnels: [], sources: [], campaigns: [] }, 'empty'),
    getPartnerLinks: async () => result([], 'empty'),
    createPartnerLink: async () => result(null, 'empty'),
    updatePartnerLink: async () => result(null, 'empty'),
    setPartnerLinkStatus: async () => result(null, 'empty'),
    getPayoutSummary: async () => result(emptyPartnerPayoutSummary(), 'empty'),
    getPayoutHistory: async () => result([], 'empty'),
    getPayoutDetail: async () => result(null, 'empty'),
    getDocuments: async () => result([], 'empty'),
    getAgreements: async () => result([], 'empty'),
    updatePartnerProfile,
    updatePartnerSettings: async () => result(null, 'empty'),
    getProgramPerformance: async () =>
      result(readProgramPerformance(performanceFixture.speaksix_30)),
    getProgramLinks: async () => result(readProgramLinks(linksSampleFixture.partner_program_links)),
    getProgramEarnings: async () => result(readProgramEarnings(earningsAnswer)),
    getMarketplace: async () => ({
      data: readPartnerMarketplace(marketplaceAnswer),
      status: 'ready' as const,
      error: null,
    }),
    ...overrides,
  }
  return { gateway: base, updatePartnerProfile }
}

const identity = { name: 'Ana Creator', email: 'ana@example.com', initial: 'A' }

/** A payout account that is not set up yet, so the card never reaches Stripe. */
const noConnect = null

function open(hash: string, supplied = gateway().gateway) {
  window.history.replaceState(null, '', `/${hash}`)
  return render(
    <PartnerApp gateway={supplied} client={noConnect} identity={identity} onSignOut={vi.fn()} />,
  )
}

const navigation = () => within(screen.getByRole('navigation', { name: 'Partner navigation' }))

beforeEach(() => {
  window.history.replaceState(null, '', '/')
})

afterEach(() => {
  vi.restoreAllMocks()
})

// Routes ---------------------------------------------------------------------------------------

describe('partner routes', () => {
  it('opens each page at its own address, and Performance for anything else', () => {
    expect(parsePartnerRoute('#links')).toEqual({ page: 'links', program: null })
    expect(parsePartnerRoute('#earnings')).toEqual({ page: 'earnings', program: null })
    expect(parsePartnerRoute('#account')).toEqual({ page: 'account', program: null })
    expect(parsePartnerRoute('#support')).toEqual({ page: 'support', program: null })
    expect(parsePartnerRoute('#marketplace/speaksix')).toEqual({
      page: 'marketplace',
      program: 'speaksix',
    })
    expect(parsePartnerRoute('')).toEqual({ page: 'performance', program: null })
    expect(parsePartnerRoute('#nothing-here')).toEqual({ page: 'performance', program: null })
  })

  it('sends the former Payouts and Profile addresses to Earnings and Account', () => {
    expect(parsePartnerRoute('#payouts').page).toBe('earnings')
    expect(parsePartnerRoute('#profile/documents').page).toBe('account')
    expect(currentAddress('#payouts')).toBe('#earnings')
    expect(currentAddress('#profile/payment')).toBe('#account')
    expect(currentAddress('#earnings')).toBeNull()
  })
})

// The frame ------------------------------------------------------------------------------------

describe('the partner dashboard frame', () => {
  it('has six destinations, with no product to pick, and Support beside the account', async () => {
    open('#performance')

    expect(
      navigation()
        .getAllByRole('link')
        .map((link) => link.textContent),
    ).toEqual(['Performance', 'Links', 'Content hub', 'Earnings', 'Marketplace', 'Account'])
    expect(navigation().getByRole('link', { name: 'Performance' })).toHaveAttribute(
      'aria-current',
      'page',
    )
    expect(screen.getAllByRole('link', { name: /Support/ })[0]).toHaveAttribute('href', '#support')
    expect(screen.getByText('ana@example.com')).toBeInTheDocument()
    expect(
      await screen.findByRole('heading', { level: 1, name: 'Performance' }),
    ).toBeInTheDocument()
    expect(screen.queryByText(/Product/)).not.toBeInTheDocument()
    expect(document.title).toBe('Performance · KissMyApps Partners')
  })

  it('moves an old bookmark to its new address', async () => {
    open('#payouts')

    expect(await screen.findByRole('heading', { level: 1, name: 'Earnings' })).toBeInTheDocument()
    expect(window.location.hash).toBe('#earnings')
    expect(document.title).toBe('Earnings · KissMyApps Partners')
  })

  it('goes to another page from the navigation', async () => {
    const user = userEvent.setup()
    open('#performance')

    await user.click(navigation().getByRole('link', { name: 'Links' }))

    expect(await screen.findByRole('heading', { level: 1, name: 'Links' })).toBeInTheDocument()
    expect(window.location.hash).toBe('#links')
    expect(navigation().getByRole('link', { name: 'Links' })).toHaveAttribute(
      'aria-current',
      'page',
    )
  })
})

// Pages ----------------------------------------------------------------------------------------

describe('the partner pages', () => {
  it('shows a program’s results on Performance', async () => {
    open('#performance')

    expect(await screen.findByRole('table', { name: 'By channel' })).toBeInTheDocument()
    expect(screen.getByRole('heading', { name: 'Your money' })).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'See all earnings' })).toHaveAttribute(
      'href',
      '#earnings',
    )
  })

  it('shows the steps the brand chose, counted for the creator’s own visitors', async () => {
    const getProgramSteps = vi.fn(async () =>
      result(readProgramSteps(stepsBackendFixture.partner_program_steps_shown)),
    )
    open('#performance', gateway({ getProgramSteps }).gateway)

    const panel = (await screen.findByRole('heading', { name: 'Steps after the click' })).closest(
      'section',
    )!
    expect(getProgramSteps).toHaveBeenCalledWith({ slug: 'speaksix', days: 30 })
    const rows = within(panel).getAllByRole('listitem')
    expect(rows.map((row) => row.textContent)).toEqual([
      'Clicks on your links4clicks',
      '1Step 1: Account created75% of clicks3people',
      '2Step 2: Trial started33% of “Account created”1person',
      '3Step 3: Subscription started0% of “Trial started”0people',
    ])
    expect(within(panel).getByText(/within 7 days of the first/)).toBeInTheDocument()
    expect(within(panel).getByText(/never who the people are/)).toBeInTheDocument()
  })

  it('shows no steps while the brand shows none', async () => {
    open(
      '#performance',
      gateway({
        getProgramSteps: async () =>
          result(readProgramSteps(stepsBackendFixture.partner_program_steps_none), 'empty'),
      }).gateway,
    )

    expect(await screen.findByRole('table', { name: 'By channel' })).toBeInTheDocument()
    expect(screen.queryByRole('heading', { name: 'Steps after the click' })).toBeNull()
  })

  it('asks a creator with no program to join one', async () => {
    open(
      '#performance',
      gateway({
        getProgramPerformance: async () =>
          result(readProgramPerformance(performanceFixture.none_30)),
      }).gateway,
    )

    expect(await screen.findByText('No programs yet')).toBeInTheDocument()
    expect(screen.getByRole('link', { name: 'Find a program' })).toHaveAttribute(
      'href',
      '#marketplace',
    )
  })

  it('copies a channel link on Links and says so', async () => {
    const user = userEvent.setup()
    const writeText = vi.fn().mockResolvedValue(undefined)
    Object.defineProperty(navigator, 'clipboard', { value: { writeText }, configurable: true })
    open('#links')

    expect(await screen.findByRole('table', { name: 'Results by link' })).toBeInTheDocument()
    const chips = within(screen.getByRole('list', { name: 'Copy for a channel' }))
    await user.click(chips.getByRole('button', { name: 'TikTok' }))

    expect(writeText).toHaveBeenCalledWith(expect.stringMatching(/^https:\/\//))
    expect(await screen.findByText('TikTok link copied')).toBeInTheDocument()
  })

  it('shows what the brand says about enrollment beside the link and in the marketplace', async () => {
    const supplied = gateway({
      getProgramEnrollments: async () =>
        result([
          {
            program_id: 'prog-1',
            slug: 'speaksix',
            status: 'waitlist' as const,
            next_start_on: '2027-01-11',
          },
        ]),
    }).gateway
    const user = userEvent.setup()
    const view = open('#links', supplied)

    await screen.findByRole('heading', { name: 'Your DramaPal link' })
    await user.selectOptions(screen.getByRole('combobox', { name: 'Program' }), 'SpeakSix')
    const panel = (await screen.findByRole('heading', { name: 'Your SpeakSix link' })).closest(
      'section',
    )!
    expect(await within(panel).findByText('Waitlist open')).toBeInTheDocument()
    expect(within(panel).getByText('Next start: Monday 11 January 2027')).toBeInTheDocument()
    expect(
      within(panel).getByText('People who click can join the waitlist for a later start.'),
    ).toBeInTheDocument()
    expect(within(panel).getByRole('button', { name: /Copy waitlist link/ })).toBeInTheDocument()
    view.unmount()

    open('#marketplace', supplied)
    expect(
      await screen.findByText('Waitlist open · next start Monday 11 January 2027'),
    ).toBeInTheDocument()
  })

  it("lists a brand's pages in the Content hub, each with the creator's link for a channel", async () => {
    const user = userEvent.setup()
    const lessons = (slug: string) => ({
      program_id: `prog-${slug}`,
      slug,
      pages: [
        {
          key: 'ordering-coffee',
          title: 'Ordering coffee',
          description: 'Order a latte without freezing.',
          url: 'https://learn.speaksix.com/lessons/ordering-coffee',
          clicks: 12,
          sales: 1,
          earnings_minor: 1470,
        },
        {
          key: 'small-talk',
          title: 'Small talk',
          description: null,
          url: 'https://speaksix.com/lessons/small-talk',
          clicks: 0,
          sales: 0,
          earnings_minor: 0,
        },
      ],
    })
    const supplied = gateway({
      getProgramPages: async () =>
        result([lessons('speaksix'), { program_id: 'prog-dramapal', slug: 'dramapal', pages: [] }]),
    }).gateway
    open('#content', supplied)

    expect(
      await screen.findByRole('heading', { level: 1, name: 'Content hub' }),
    ).toBeInTheDocument()
    expect(await screen.findByRole('heading', { name: 'No pages from DramaPal yet' })).toBeVisible()

    await user.selectOptions(screen.getByRole('combobox', { name: 'Program' }), 'SpeakSix')
    const list = await screen.findByRole('list', { name: 'SpeakSix pages' })
    const rows = within(list).getAllByRole('listitem')
    expect(rows.map((row) => within(row).getByRole('heading').textContent)).toEqual([
      'Ordering coffee',
      'Small talk',
    ])
    expect(rows[0]).toHaveTextContent('Order a latte without freezing.')
    expect(rows[0]).toHaveTextContent('go.kissmyapps.dev/speaksix/ada?content=ordering-coffee')
    expect(rows[0]).toHaveTextContent('12 clicks · 1 sale · $14.70 in the last 30 days')
    expect(rows[1]).not.toHaveTextContent('in the last 30 days')
    expect(within(rows[0]).getByRole('link', { name: /Preview Ordering coffee/ })).toHaveAttribute(
      'href',
      'https://learn.speaksix.com/lessons/ordering-coffee',
    )

    await user.selectOptions(screen.getByRole('combobox', { name: 'Link for' }), 'TikTok')
    expect(rows[1]).toHaveTextContent('go.kissmyapps.dev/speaksix/ada/tiktok?content=small-talk')
    await user.click(within(rows[1]).getByRole('button', { name: /Copy link/ }))
    expect(await screen.findByText('Small talk link for TikTok copied')).toBeInTheDocument()
  })

  it('says the content hub is empty for a deployment without it', async () => {
    open('#content')
    expect(await screen.findByRole('heading', { name: 'No pages from DramaPal yet' })).toBeVisible()
  })

  it('pools money from all programs on Earnings and explains a sale', async () => {
    const user = userEvent.setup()
    open('#earnings')

    const recent = await screen.findByRole('table', { name: 'Recent commissions' })
    const approved = screen.getAllByText('Approved').find((label) => label.tagName === 'DT')!
    expect(approved.closest('.mc-kpi')).toHaveTextContent('$14.70')
    expect(screen.getByRole('table', { name: 'By program' })).toHaveTextContent('SpeakSix')
    expect(screen.getByRole('table', { name: 'Payouts' })).toHaveTextContent('$25.00')
    expect(
      screen.getByText('KissMyApps pays out approved earnings of $25.00 or more.'),
    ).toBeVisible()

    const rows = within(recent).getAllByRole('button', { name: /^Details of the SpeakSix sale/ })
    await user.click(rows[1])

    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText('Part refunded')).toBeInTheDocument()
    expect(within(dialog).getByText('−$4.70')).toBeInTheDocument()
    expect(within(dialog).getByText('$10.00')).toBeInTheDocument()
  })

  it('names each product’s rate on Links and Performance, and the product of a sale on Earnings', async () => {
    const user = userEvent.setup()
    const rates =
      'You earn 30% on English Speaking Marathon, 20% on SpeakSix Premium, $5.00 on Coaching.'
    const supplied = gateway({
      getProgramLinks: async () => result(readProgramLinks(productRatesBackendFixture.links)),
      getProgramPerformance: async () =>
        result(readProgramPerformance(productRatesBackendFixture.performance)),
      getProgramEarnings: async () =>
        result(readProgramEarnings(productRatesBackendFixture.earnings)),
    }).gateway

    const view = open('#links', supplied)
    expect(await screen.findByRole('heading', { name: 'Your Rival Reader link' })).toBeVisible()
    expect(screen.queryByText(rates)).not.toBeInTheDocument()
    await user.selectOptions(screen.getByRole('combobox', { name: 'Program' }), 'SpeakSix')
    expect(screen.getByRole('heading', { name: 'Your SpeakSix link' })).toBeVisible()
    expect(screen.getByText(rates)).toBeVisible()
    view.unmount()

    const performance = open('#performance', supplied)
    const money = await screen.findByRole('region', { name: 'Your money' })
    expect(within(money).getByText(rates)).toBeVisible()
    performance.unmount()

    open('#earnings', supplied)
    const recent = await screen.findByRole('table', { name: 'Recent commissions' })
    expect(within(recent).getAllByText('English Speaking Marathon').length).toBeGreaterThan(0)
    expect(within(recent).getAllByText('Coaching').length).toBeGreaterThan(0)
    const premium = within(recent).getAllByText('SpeakSix Premium')[0].closest('tr')!
    await user.click(within(premium).getByRole('button', { name: /^Details of the SpeakSix sale/ }))
    const dialog = await screen.findByRole('dialog')
    expect(within(dialog).getByText('Product').nextElementSibling).toHaveTextContent(
      'SpeakSix Premium',
    )
  })

  it('shows the details and the agreements on Account, and saves a change', async () => {
    const user = userEvent.setup()
    const { gateway: supplied, updatePartnerProfile } = gateway()
    open('#account', supplied)

    expect(await screen.findByText('Ana Creator')).toBeInTheDocument()
    expect(screen.getByText('Portugal')).toBeInTheDocument()
    const agreements = await screen.findByRole('table', { name: 'Programs and agreements' })
    expect(within(agreements).getByText('New terms')).toBeInTheDocument()
    expect(within(agreements).getByRole('link', { name: 'Read new terms' })).toHaveAttribute(
      'href',
      '#marketplace/speaksix',
    )

    await user.click(screen.getByRole('button', { name: 'Edit' }))
    const name = screen.getByLabelText('Public name')
    await user.clear(name)
    await user.click(screen.getByRole('button', { name: 'Save details' }))
    expect(await screen.findByText('Enter the name brands should see.')).toBeInTheDocument()
    expect(updatePartnerProfile).not.toHaveBeenCalled()

    await user.type(name, 'Ana Speaks')
    await user.click(screen.getByRole('button', { name: 'Save details' }))

    await waitFor(() => expect(updatePartnerProfile).toHaveBeenCalledOnce())
    expect(updatePartnerProfile.mock.calls[0][0]).toMatchObject({
      publicName: 'Ana Speaks',
      timezone: 'Europe/Lisbon',
      countryCode: 'PT',
      website: 'https://ana.dev',
    })
    expect(await screen.findByText('Ana Speaks')).toBeInTheDocument()
    expect(screen.getByText('Your details are saved')).toBeInTheDocument()
  })

  it('answers common questions on Support', async () => {
    const user = userEvent.setup()
    open('#support')

    await user.click(await screen.findByText('How do I get credit for a sale?'))
    expect(screen.getByText(/the last one they clicked before buying gets the sale/)).toBeVisible()
    expect(screen.getByRole('link', { name: 'Ask about a sale' })).toHaveAttribute(
      'href',
      '#earnings',
    )
  })
})
