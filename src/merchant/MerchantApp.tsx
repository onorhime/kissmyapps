import { useEffect, useState } from 'react'
import { LoaderCircle } from 'lucide-react'
import type { Project } from './api'
import { captureStripeReturn, hasStripeReturn } from './connections'
import { href, isAuthRoute, navigate, parseRoute } from './routes'
import type { Route } from './routes'
import { MerchantStoreProvider, useStore } from './store'
import { AttributionScreen } from './screens/Attribution'
import { AuthScreen } from './screens/Auth'
import { BalanceScreen } from './screens/Balance'
import { BotsScreen } from './screens/Bots'
import { ConnectionsScreen } from './screens/Connections'
import { CreatorsScreen } from './screens/Creators'
import { EventDetailScreen, EventsScreen } from './screens/Events'
import { FunnelScreen, FunnelsScreen } from './screens/Funnels'
import { RetentionScreen } from './screens/Retention'
import { PaymentsScreen } from './screens/Payments'
import { RewardsScreen } from './screens/Rewards'
import { SalesScreen } from './screens/Sales'
import { OverviewScreen } from './screens/Overview'
import { ProgramScreen } from './screens/Program'
import { SessionDetailScreen, SessionsScreen } from './screens/Sessions'
import { MembersScreen, ProjectSettingsScreen, ProjectsScreen } from './screens/Settings'
import { PersonScreen, UsersScreen } from './screens/Users'
import { Shell } from './ui/Shell'
import { ErrorNote, PageHeader, Toasts } from './ui/Primitives'
import './merchant.css'

const LAST_PROJECT = 'kma:merchant:project'

const titles: Record<Route['name'], string> = {
  'sign-in': 'Sign in',
  'sign-up': 'Create account',
  recover: 'Reset password',
  'new-password': 'Choose a new password',
  'confirm-email': 'Confirm your email',
  home: 'Home',
  workspace: 'Settings',
  connections: 'Connections',
  program: 'Program',
  creators: 'Creators',
  sales: 'Sales',
  rewards: 'Rewards',
  balance: 'Balance',
  payments: 'Payments',
  overview: 'Overview',
  users: 'Users',
  person: 'User',
  sessions: 'Sessions',
  session: 'Session',
  funnels: 'Funnels',
  funnel: 'Funnel',
  retention: 'Retention',
  events: 'Events',
  live: 'Live events',
  event: 'Event',
  bots: 'Bots',
  attribution: 'Attribution',
  settings: 'Project settings',
}

const attributionTitles = {
  links: 'Links',
  sources: 'Sources',
  roi: 'ROI',
  cohorts: 'Cohorts',
  costs: 'Costs',
  settings: 'Attribution settings',
} as const

function useRoute(): Route {
  const [route, setRoute] = useState(() => parseRoute(window.location.hash))
  useEffect(() => {
    const update = () => setRoute(parseRoute(window.location.hash))
    window.addEventListener('hashchange', update)
    return () => window.removeEventListener('hashchange', update)
  }, [])
  return route
}

function rememberedProject(projects: Project[]): Project | undefined {
  try {
    const id = localStorage.getItem(LAST_PROJECT)
    return projects.find((project) => project.id === id) ?? projects[0]
  } catch {
    return projects[0]
  }
}

function Screens() {
  const route = useRoute()
  const { status, error, projects, workspace, refreshContext } = useStore()
  const projectId = 'projectId' in route ? route.projectId : undefined
  const project = projectId ? projects.find((item) => item.id === projectId) : undefined

  useEffect(() => {
    if (status === 'signed-out' && !isAuthRoute(route)) {
      if (route.name !== 'home') {
        try {
          sessionStorage.setItem('kma:merchant:return', window.location.hash)
        } catch {
          /* Storage may be unavailable. */
        }
      }
      navigate({ name: 'sign-in' }, true)
    }
    // Choosing a password and confirming an address finish on their own screens.
    if (
      status === 'ready' &&
      isAuthRoute(route) &&
      route.name !== 'new-password' &&
      route.name !== 'confirm-email'
    ) {
      let destination: Route = { name: 'home' }
      try {
        destination = parseRoute(sessionStorage.getItem('kma:merchant:return') ?? '')
        sessionStorage.removeItem('kma:merchant:return')
      } catch {
        /* The home route is always available. */
      }
      navigate(hasStripeReturn() ? { name: 'connections' } : destination, true)
    }
    if (status === 'ready' && route.name === 'home') {
      const next = rememberedProject(projects)
      if (next) navigate({ name: 'overview', projectId: next.id }, true)
    }
  }, [status, route, projects])

  useEffect(() => {
    if (!project) return
    try {
      localStorage.setItem(LAST_PROJECT, project.id)
    } catch {
      /* Remembering the project is a convenience only. */
    }
  }, [project])

  const missing = route.name !== 'workspace' && Boolean(projectId) && !project
  const pageTitle = missing
    ? 'Project not found'
    : route.name === 'event'
      ? route.eventName
      : route.name === 'attribution' && route.section !== 'setup'
        ? attributionTitles[route.section]
        : titles[route.name]
  useEffect(() => {
    document.title = `${project ? `${pageTitle} · ${project.name}` : pageTitle} · KissMyApps Merchant`
  }, [pageTitle, project])
  useEffect(() => {
    document.querySelector<HTMLElement>('#mc-page-title')?.focus({ preventScroll: true })
    window.scrollTo({ top: 0 })
  }, [route.name, projectId])

  if (status === 'unconfigured') {
    return (
      <div className="mc-boot">
        <ErrorNote message={error ?? 'Sign-in is not configured for this site.'} />
      </div>
    )
  }
  if (isAuthRoute(route) || status === 'signed-out') {
    return status === 'loading' ? (
      <Booting />
    ) : isAuthRoute(route) ? (
      <AuthScreen route={route} />
    ) : null
  }
  if (status === 'loading') return <Booting />
  if (status === 'error') {
    return (
      <div className="mc-boot">
        <ErrorNote
          message={error ?? 'Your workspace could not load.'}
          onRetry={() => void refreshContext()}
        />
      </div>
    )
  }
  if (route.name === 'home') {
    if (projects.length) return <Booting />
    return (
      <Shell route={route} pageTitle="Get started">
        <div className="mc-page">
          <PageHeader title="What would you like to set up?" />
          <a
            className="mc-btn mc-btn-primary"
            href={href({ name: 'workspace', section: 'projects', create: true })}
          >
            Track a website or app
          </a>
          <a className="mc-btn mc-btn-secondary" href={href({ name: 'program' })}>
            Launch an affiliate program
          </a>
        </div>
      </Shell>
    )
  }

  // Workspace pages keep the project the person was in, so its menu stays.
  const shellProject =
    project ??
    (route.name === 'workspace'
      ? (projects.find((item) => item.id === route.projectId) ?? rememberedProject(projects))
      : route.name === 'connections' ||
          route.name === 'program' ||
          route.name === 'creators' ||
          route.name === 'sales' ||
          route.name === 'rewards' ||
          route.name === 'balance' ||
          route.name === 'payments'
        ? rememberedProject(projects)
        : undefined)
  let content
  if (route.name === 'workspace') {
    content =
      route.section === 'members' ? <MembersScreen /> : <ProjectsScreen create={route.create} />
  } else if (route.name === 'connections') {
    content = <ConnectionsScreen key={workspace?.id} />
  } else if (route.name === 'program') {
    content = <ProgramScreen key={workspace?.id} />
  } else if (route.name === 'creators') {
    content = <CreatorsScreen key={workspace?.id} />
  } else if (route.name === 'sales') {
    // Another creator, or none, is another list: it starts again from its first page.
    content = (
      <SalesScreen key={`${workspace?.id}:${route.creator ?? ''}`} creator={route.creator} />
    )
  } else if (route.name === 'rewards') {
    // Another creator, or none, is another list: it starts again from its first page.
    content = (
      <RewardsScreen key={`${workspace?.id}:${route.creator ?? ''}`} creator={route.creator} />
    )
  } else if (route.name === 'balance') {
    content = <BalanceScreen key={workspace?.id} deposit={route.deposit} card={route.card} />
  } else if (route.name === 'payments') {
    content = <PaymentsScreen key={workspace?.id} />
  } else if (!project) {
    content = (
      <div className="mc-page">
        <PageHeader
          title="Project not found"
          description="It may have been deleted, or you may not be a member of its workspace."
        />
        <a className="mc-btn mc-btn-primary mc-self-start" href={href({ name: 'home' })}>
          Go to your projects
        </a>
      </div>
    )
  } else {
    switch (route.name) {
      case 'overview':
        content = <OverviewScreen key={project.id} project={project} />
        break
      case 'users':
        // A link with other filters (from the overview) opens a fresh list.
        content = (
          <UsersScreen
            key={`${project.id}?${window.location.hash.split('?')[1] ?? ''}`}
            project={project}
          />
        )
        break
      case 'person':
        content = <PersonScreen key={route.personId} project={project} personId={route.personId} />
        break
      case 'sessions':
        content = <SessionsScreen key={project.id} project={project} />
        break
      case 'session':
        content = (
          <SessionDetailScreen
            key={route.sessionId}
            project={project}
            sessionId={route.sessionId}
          />
        )
        break
      case 'funnels':
        content = <FunnelsScreen key={project.id} project={project} />
        break
      case 'funnel':
        content = <FunnelScreen key={route.funnelId} project={project} funnelId={route.funnelId} />
        break
      case 'retention':
        content = <RetentionScreen key={project.id} project={project} />
        break
      case 'events':
      case 'live':
        content = <EventsScreen key={project.id} project={project} live={route.name === 'live'} />
        break
      case 'event':
        content = (
          <EventDetailScreen
            key={`${project.id}:${route.eventName}`}
            project={project}
            eventName={route.eventName}
          />
        )
        break
      case 'bots':
        content = <BotsScreen key={project.id} project={project} />
        break
      case 'attribution':
        content = (
          <AttributionScreen
            key={`${project.id}:${route.section}`}
            project={project}
            section={route.section}
          />
        )
        break
      case 'settings':
        content = (
          <ProjectSettingsScreen
            key={`${project.id}:${route.section}`}
            project={project}
            section={route.section}
          />
        )
        break
    }
  }

  return (
    <Shell route={route} project={shellProject} pageTitle={pageTitle}>
      {content}
    </Shell>
  )
}

function Booting() {
  return (
    <div className="mc-boot" role="status">
      <LoaderCircle className="mc-spin" size={20} aria-hidden="true" />
      <span>Opening your workspace</span>
    </div>
  )
}

export function MerchantApp() {
  // Before the first route is read: Stripe's answer leaves the address bar and opens Connections.
  useState(captureStripeReturn)
  return (
    <MerchantStoreProvider>
      <div className="mc-app">
        <Screens />
        <Toasts />
      </div>
    </MerchantStoreProvider>
  )
}
