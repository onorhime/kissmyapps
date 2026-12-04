import * as Dialog from '@radix-ui/react-dialog'
import { useContext, useState } from 'react'
import type { MouseEvent, ReactNode } from 'react'
import {
  BookOpen,
  ChartNoAxesCombined,
  CircleUserRound,
  Link2,
  LifeBuoy,
  LoaderCircle,
  LogOut,
  Menu,
  Store,
  WalletCards,
  X,
} from 'lucide-react'
import type { LucideIcon } from 'lucide-react'
import { NavigationGuardContext } from '../components/useFormNavigationGuard'
import { pageTitles, partnerHash } from './routes'
import type { PartnerPage } from './routes'

/**
 * The partner dashboard's frame: the same sidebar, phone bar and menu sheet as the merchant
 * console, so both sides of KissMyApps read as one product. Six destinations, no product to
 * choose: everything is about the creator's programs.
 */

export interface PartnerIdentity {
  name: string
  email: string
  initial: string
}

const destinations: { page: PartnerPage; icon: LucideIcon }[] = [
  { page: 'performance', icon: ChartNoAxesCombined },
  { page: 'links', icon: Link2 },
  { page: 'content', icon: BookOpen },
  { page: 'earnings', icon: WalletCards },
  { page: 'marketplace', icon: Store },
  { page: 'account', icon: CircleUserRound },
]

/**
 * A click on one of the frame's links asks first when a form on the page has unsaved changes.
 * A click that opens a new tab is left to the browser.
 */
function useGuardedLink(onNavigate?: () => void) {
  const guard = useContext(NavigationGuardContext)
  return (target: PartnerPage) => (event: MouseEvent<HTMLAnchorElement>) => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)
      return
    event.preventDefault()
    guard(() => {
      onNavigate?.()
      window.location.hash = partnerHash(target)
    })
  }
}

function BrandLockup({ onNavigate }: { onNavigate?: () => void }) {
  const go = useGuardedLink(onNavigate)
  return (
    <a
      className="mc-brand"
      href={partnerHash('performance')}
      aria-label="KissMyApps Partners, home"
      onClick={go('performance')}
    >
      <img src="/favicon.svg" alt="" width={32} height={32} />
      <span className="mc-brand-text">
        <span className="mc-brand-word">
          Kissmyapps<span>.dev</span>
        </span>
        <span className="mc-brand-context">Partners</span>
      </span>
    </a>
  )
}

function NavLinks({ page, onNavigate }: { page: PartnerPage; onNavigate?: () => void }) {
  const go = useGuardedLink(onNavigate)
  return (
    <nav className="mc-nav pa-nav" aria-label="Partner navigation">
      <ul>
        {destinations.map(({ page: target, icon: Icon }) => (
          <li key={target}>
            <a
              href={partnerHash(target)}
              aria-current={page === target ? 'page' : undefined}
              onClick={go(target)}
            >
              <Icon size={16} aria-hidden="true" />
              <span>{pageTitles[target]}</span>
            </a>
          </li>
        ))}
      </ul>
    </nav>
  )
}

function AccountBlock({
  identity,
  page,
  signingOut,
  onSignOut,
  onNavigate,
}: {
  identity: PartnerIdentity
  page: PartnerPage
  signingOut: boolean
  onSignOut: () => void
  onNavigate?: () => void
}) {
  const go = useGuardedLink(onNavigate)
  return (
    <div className="pa-sidebar-foot">
      <a
        className="pa-support-link"
        href={partnerHash('support')}
        aria-current={page === 'support' ? 'page' : undefined}
        onClick={go('support')}
      >
        <LifeBuoy size={16} aria-hidden="true" />
        <span>Support</span>
      </a>
      <div className="mc-account">
        <span className="mc-avatar" aria-hidden="true">
          {identity.initial}
        </span>
        <span className="mc-account-text">
          <strong>{identity.name}</strong>
          <span>{identity.email}</span>
        </span>
        <button
          type="button"
          className="mc-icon-btn"
          aria-label={signingOut ? 'Signing out' : 'Sign out'}
          disabled={signingOut}
          onClick={onSignOut}
        >
          {signingOut ? (
            <LoaderCircle className="mc-spin" size={16} aria-hidden="true" />
          ) : (
            <LogOut size={16} aria-hidden="true" />
          )}
        </button>
      </div>
    </div>
  )
}

export function Shell({
  page,
  identity,
  signingOut,
  onSignOut,
  children,
}: {
  page: PartnerPage
  identity: PartnerIdentity
  signingOut: boolean
  onSignOut: () => void
  children: ReactNode
}) {
  const [menuOpen, setMenuOpen] = useState(false)
  const close = () => setMenuOpen(false)
  return (
    <Dialog.Root open={menuOpen} onOpenChange={setMenuOpen}>
      <div className="mc-shell">
        <a className="mc-skip" href="#mc-main">
          Skip to content
        </a>
        <aside className="mc-sidebar" aria-label="Partner workspace">
          <BrandLockup />
          <NavLinks page={page} />
          <AccountBlock
            identity={identity}
            page={page}
            signingOut={signingOut}
            onSignOut={onSignOut}
          />
        </aside>

        <header className="mc-topbar">
          <Dialog.Trigger asChild>
            <button
              type="button"
              className="mc-icon-btn"
              aria-label="Open menu"
              aria-expanded={menuOpen}
            >
              <Menu size={20} aria-hidden="true" />
            </button>
          </Dialog.Trigger>
          <span className="mc-topbar-title">{pageTitles[page]}</span>
          <img src="/favicon.svg" alt="" width={28} height={28} />
        </header>

        <Dialog.Content className="mc-sheet" aria-describedby={undefined}>
          <Dialog.Title className="sr-only">Menu</Dialog.Title>
          <div className="mc-sheet-head">
            <BrandLockup onNavigate={close} />
            <button type="button" className="mc-icon-btn" aria-label="Close menu" onClick={close}>
              <X size={20} aria-hidden="true" />
            </button>
          </div>
          <NavLinks page={page} onNavigate={close} />
          <AccountBlock
            identity={identity}
            page={page}
            signingOut={signingOut}
            onSignOut={onSignOut}
            onNavigate={close}
          />
        </Dialog.Content>

        <main id="mc-main" className="mc-main" tabIndex={-1}>
          {children}
          <footer className="mc-footer pa-footer">
            <span>© 2026 KissMyApps</span>
            <a href={partnerHash('support')}>Partner support</a>
          </footer>
        </main>
      </div>
    </Dialog.Root>
  )
}
