import { useState } from 'react'
import { ExternalLink } from 'lucide-react'
import { PageHeader, Panel, Select, Skeleton } from '../../merchant/ui/Primitives'
import type { PartnerDataGateway } from '../../features/partner/api'
import { pageLink, pageResultLine } from '../../features/partner/content/pages'
import type { ContentPage, ProgramContent } from '../../features/partner/content/pages'
import { usePartnerPages } from '../../features/partner/content/usePartnerPages'
import {
  displayAddress,
  linkErrorMessage,
  linkStatusLine,
  mainLink,
} from '../../features/partner/links/links'
import type { LinkProgram, ProgramLink } from '../../features/partner/links/links'
import { useProgramLinks } from '../../features/partner/links/useProgramLinks'
import { CopyButton } from '../feedback'
import { JoinFirst, LoadFailed } from './shared'

/**
 * The content hub: pages the brands a creator promotes added from their own sites, such as
 * lessons or articles, each with the creator's link to it. A page link is the creator's own
 * link with the page added, so it is credited the same way and sorted by the same channel.
 */

export function ContentHubPage({ gateway }: { gateway: PartnerDataGateway }) {
  const { state: linkState, retry: retryLinks } = useProgramLinks(gateway)
  const { state: pageState, retry: retryPages } = usePartnerPages(gateway)
  const [chosen, setChosen] = useState<string | null>(null)
  const programs = linkState.status === 'ready' ? linkState.links.programs : []
  const program = programs.find((item) => item.program_id === chosen) ?? programs[0] ?? null
  const loading = linkState.status === 'loading' || pageState.status === 'loading'

  return (
    <div className="mc-page" aria-busy={loading}>
      <PageHeader
        title="Content hub"
        description="Pages the brands you promote want shared, such as lessons and articles. Each one comes with your own link."
        actions={
          program && programs.length > 1 ? (
            <Select
              label="Program"
              hideLabel
              value={program.program_id}
              options={programs.map((item) => ({ value: item.program_id, label: item.name }))}
              onChange={setChosen}
            />
          ) : undefined
        }
      />

      {loading && <ContentSkeleton />}

      {linkState.status === 'error' && (
        <LoadFailed
          title="Your links did not load"
          message={linkErrorMessage(linkState.error)}
          onRetry={linkState.error?.code === 'not_authenticated' ? undefined : retryLinks}
        />
      )}

      {linkState.status === 'unavailable' && (
        <LoadFailed title="Links are not available" message={linkErrorMessage(linkState.error)} />
      )}

      {linkState.status === 'ready' && !program && (
        <JoinFirst>Join a program in the Marketplace to share its pages.</JoinFirst>
      )}

      {linkState.status === 'ready' && program && pageState.status === 'error' && (
        <LoadFailed
          title="The pages did not load"
          message="Check your connection and try again."
          onRetry={retryPages}
        />
      )}

      {linkState.status === 'ready' && program && pageState.status === 'unavailable' && (
        <NoPages program={program} />
      )}

      {linkState.status === 'ready' && program && pageState.status === 'ready' && (
        <ProgramContentView
          key={program.program_id}
          program={program}
          content={pageState.programs.get(program.slug) ?? null}
        />
      )}
    </div>
  )
}

function ContentSkeleton() {
  return (
    <div className="pa-stack" aria-hidden="true">
      <div className="mc-panel">
        <Skeleton width={200} height={20} />
        <Skeleton width="100%" height={64} />
        <Skeleton width="100%" height={64} />
      </div>
    </div>
  )
}

function NoPages({ program }: { program: LinkProgram }) {
  return (
    <section className="mc-panel pa-join">
      <h2>No pages from {program.name} yet</h2>
      <p className="mc-muted">
        When {program.name} adds pages, such as lessons or articles, they show here with your link
        to each one. Until then, your links open their landing page.
      </p>
      <a className="mc-btn mc-btn-secondary" href="#links">
        Go to your links
      </a>
    </section>
  )
}

function ProgramContentView({
  program,
  content,
}: {
  program: LinkProgram
  content: ProgramContent | null
}) {
  const [linkId, setLinkId] = useState(() => mainLink(program).link_id)
  const base: ProgramLink =
    program.links.find((link) => link.link_id === linkId) ?? mainLink(program)
  const pages = content?.pages ?? []

  if (pages.length === 0) return <NoPages program={program} />

  return (
    <div className="pa-stack">
      {(!program.working || program.funding_needed) && (
        <p className="pa-notice">{linkStatusLine(program)}</p>
      )}
      <Panel
        id="pa-content-title"
        title={`${program.name} pages`}
        description="Copy the link for the place you post, so your results stay sorted by channel."
        actions={
          program.links.length > 1 ? (
            <Select
              label="Link for"
              value={base.link_id}
              options={program.links.map((link) => ({ value: link.link_id, label: link.name }))}
              onChange={setLinkId}
            />
          ) : undefined
        }
      >
        <ol className="pa-pages" aria-label={`${program.name} pages`}>
          {pages.map((page) => (
            <PageRow
              key={page.key}
              page={page}
              link={pageLink(base.url, page.key)}
              linkName={base.kind === 'main' ? null : base.name}
              currency={program.currency}
            />
          ))}
        </ol>
      </Panel>
    </div>
  )
}

function PageRow({
  page,
  link,
  linkName,
  currency,
}: {
  page: ContentPage
  link: string
  linkName: string | null
  currency: string
}) {
  const results = pageResultLine(page, currency)
  return (
    <li className="pa-page">
      <div className="pa-page-text">
        <h3>{page.title}</h3>
        {page.description && <p className="mc-muted">{page.description}</p>}
        <p className="pa-page-link mc-mono">
          <span className="sr-only">Your link: </span>
          {displayAddress(link)}
        </p>
        {results && <p className="pa-page-results">{results}</p>}
      </div>
      <div className="pa-page-actions">
        <CopyButton
          value={link}
          what={linkName ? `${page.title} link for ${linkName}` : `${page.title} link`}
          text="Copy link"
          tone="primary"
        />
        <a
          className="mc-btn mc-btn-quiet"
          href={page.url}
          target="_blank"
          rel="noopener noreferrer"
          aria-label={`Preview ${page.title} at ${displayAddress(page.url)} (opens in a new tab)`}
        >
          Preview <ExternalLink size={14} aria-hidden="true" />
        </a>
      </div>
    </li>
  )
}
