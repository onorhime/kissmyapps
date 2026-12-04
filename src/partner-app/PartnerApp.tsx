import { useEffect, useMemo, useState } from 'react'
import { createPartnerDataGateway } from '../features/partner/api'
import type { PartnerDataGateway } from '../features/partner/api'
import type { ConnectClient } from '../features/creator-settlements/connect'
import '../merchant/merchant.css'
import './partner-app.css'
import { FeedbackProvider } from './feedback'
import { AccountPage } from './pages/Account'
import { ContentHubPage } from './pages/Content'
import { EarningsPage } from './pages/Earnings'
import { LinksPage } from './pages/Links'
import { MarketplacePage } from './pages/Marketplace'
import { PerformancePage } from './pages/Performance'
import { SupportPage } from './pages/Support'
import { currentAddress, pageTitles, parsePartnerRoute } from './routes'
import type { PartnerRoute } from './routes'
import { Shell } from './Shell'
import type { PartnerIdentity } from './Shell'

export type { PartnerIdentity } from './Shell'

/**
 * The partner (creator) dashboard. It is built on programs alone: the programs a creator
 * joined in the Marketplace, their links, their results, and their money for all programs
 * together. Sign-in, invitations and the guard for unsaved changes stay with the app around it.
 */

function useRoute(): PartnerRoute {
  const [route, setRoute] = useState(() => parsePartnerRoute(window.location.hash))
  useEffect(() => {
    const update = () => {
      const moved = currentAddress(window.location.hash)
      if (moved) window.history.replaceState(null, '', moved)
      setRoute(parsePartnerRoute(window.location.hash))
    }
    update()
    window.addEventListener('hashchange', update)
    return () => window.removeEventListener('hashchange', update)
  }, [])
  return route
}

export function PartnerApp({
  gateway: supplied,
  client,
  identity,
  signingOut = false,
  onSignOut,
}: {
  /** The partner data functions. Left out: the app's own connection. */
  gateway?: PartnerDataGateway
  /** The connection the payout account is set up through. Left out: the app's own. */
  client?: ConnectClient | null
  identity: PartnerIdentity
  signingOut?: boolean
  onSignOut: () => void
}) {
  const route = useRoute()
  const gateway = useMemo(() => supplied ?? createPartnerDataGateway(), [supplied])
  const view =
    route.page === 'marketplace' && route.program ? `marketplace/${route.program}` : route.page

  useEffect(() => {
    // The Marketplace names the open program in the title once it has loaded.
    if (route.page !== 'marketplace' || !route.program)
      document.title = `${pageTitles[route.page]} · KissMyApps Partners`
  }, [route.page, route.program])

  useEffect(() => {
    document.querySelector<HTMLElement>('#mc-page-title')?.focus({ preventScroll: true })
    window.scrollTo({ top: 0 })
  }, [view])

  let content
  switch (route.page) {
    case 'links':
      content = <LinksPage gateway={gateway} />
      break
    case 'content':
      content = <ContentHubPage gateway={gateway} />
      break
    case 'earnings':
      content = <EarningsPage gateway={gateway} client={client} />
      break
    case 'marketplace':
      content = <MarketplacePage gateway={gateway} slug={route.program} />
      break
    case 'account':
      content = <AccountPage gateway={gateway} identity={identity} />
      break
    case 'support':
      content = <SupportPage />
      break
    default:
      content = <PerformancePage gateway={gateway} />
  }

  return (
    <div className="mc-app pa-app">
      <FeedbackProvider>
        <Shell page={route.page} identity={identity} signingOut={signingOut} onSignOut={onSignOut}>
          {content}
        </Shell>
      </FeedbackProvider>
    </div>
  )
}
