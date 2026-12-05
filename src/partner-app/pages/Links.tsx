import { Fragment, useEffect, useRef, useState } from 'react'
import type { FormEvent, RefObject } from 'react'
import { Check, LoaderCircle, Plus } from 'lucide-react'
import { PageHeader, Panel, Pill, Select, Skeleton } from '../../merchant/ui/Primitives'
import type { PartnerDataGateway } from '../../features/partner/api'
import { discountPercent, productRatesLine } from '../../features/marketplace/model'
import {
  COUNT_LABELS,
  conversionOf,
  countKinds,
  countOf,
  creditedFor,
  earnFromOf,
} from '../../features/partner/links/earnFrom'
import {
  LINK_NAME_MAX,
  addedLink,
  conversionRate,
  customLinksLeft,
  customLinksUsed,
  displayAddress,
  formatCount,
  linkEarnings,
  linkErrorMessage,
  linkNameProblem,
  linkStatusLine,
  mainLink,
  otherLinks,
} from '../../features/partner/links/links'
import type { LinkProgram, ProgramLink, ProgramLinks } from '../../features/partner/links/links'
import { promoCodeLine, promoCodeNote } from '../../features/partner/links/promoCode'
import type { PromoCodeShown } from '../../features/partner/links/promoCode'
import { useProgramLinks } from '../../features/partner/links/useProgramLinks'
import { ENROLLMENT_WORDS, nextStartLine } from '../../features/partner/links/enrollment'
import type { ProgramEnrollment } from '../../features/partner/links/enrollment'
import { useProgramEnrollments } from '../../features/partner/links/useProgramEnrollments'
import type { LinkChange } from '../../features/partner/links/useProgramLinks'
import { CopyButton } from '../feedback'
import { copyText, useFeedback } from '../feedback-context'
import { JoinFirst, LoadFailed } from './shared'

/**
 * One link per program, the same link tagged for each place the creator posts, the custom
 * links they added, their promo code, and what each link brought in over the last 30 days.
 */

export function LinksPage({ gateway }: { gateway: PartnerDataGateway }) {
  const { state, retry, addLink, removeLink } = useProgramLinks(gateway)
  const enrollments = useProgramEnrollments(gateway)
  const [chosen, setChosen] = useState<string | null>(null)
  const programs = state.status === 'ready' ? state.links.programs : []
  const program = programs.find((item) => item.program_id === chosen) ?? programs[0] ?? null

  return (
    <div className="mc-page" aria-busy={state.status === 'loading'}>
      <PageHeader
        title="Links"
        description="One link per program. Copy it for each place you post and results are sorted by channel."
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

      {state.status === 'loading' && <LinksSkeleton />}

      {state.status === 'error' && (
        <LoadFailed
          title="Your links did not load"
          message={linkErrorMessage(state.error)}
          onRetry={state.error?.code === 'not_authenticated' ? undefined : retry}
        />
      )}

      {state.status === 'unavailable' && (
        <LoadFailed title="Links are not available" message={linkErrorMessage(state.error)} />
      )}

      {state.status === 'ready' && !program && (
        <JoinFirst>Join a program in the Marketplace to get your link.</JoinFirst>
      )}

      {state.status === 'ready' && program && (
        <ProgramLinksView
          key={program.program_id}
          program={program}
          enrollment={enrollments.get(program.slug) ?? null}
          links={state.links}
          addLink={addLink}
          removeLink={removeLink}
        />
      )}
    </div>
  )
}

/** What the brand says about places in its next start, above the link. */
function Enrollment({ enrollment }: { enrollment: ProgramEnrollment }) {
  const words = ENROLLMENT_WORDS[enrollment.status]
  const start = nextStartLine(enrollment)
  return (
    <div className="pa-enrollment">
      <div className="pa-enrollment-head">
        <Pill tone={words.tone}>{words.label}</Pill>
        {start && <span className="pa-strong">{start}</span>}
      </div>
      <p className="mc-muted">{words.info}</p>
    </div>
  )
}

function LinksSkeleton() {
  return (
    <div className="pa-stack" aria-hidden="true">
      <div className="mc-panel">
        <Skeleton width={190} height={20} />
        <Skeleton width="100%" height={52} />
        <Skeleton width={150} />
      </div>
      <div className="mc-panel">
        <Skeleton width={170} height={20} />
        <Skeleton width="100%" height={40} />
        <Skeleton width="100%" height={40} />
      </div>
    </div>
  )
}

/** A long address wraps after a slash rather than in the middle of a word. */
function Address({ url }: { url: string }) {
  return (
    <>
      {url.split(/(?<=[^/]\/)(?=[^/])/).map((part, index) => (
        <Fragment key={index}>
          {index > 0 && <wbr />}
          {part}
        </Fragment>
      ))}
    </>
  )
}

function ProgramLinksView({
  program,
  enrollment,
  links,
  addLink,
  removeLink,
}: {
  program: LinkProgram
  enrollment: ProgramEnrollment | null
  links: ProgramLinks
  addLink: (slug: string, name: string) => Promise<LinkChange>
  removeLink: (linkId: string) => Promise<LinkChange>
}) {
  const { notify } = useFeedback()
  const main = mainLink(program)
  const others = otherLinks(program)
  const left = customLinksLeft(program, links.max_custom_links)
  const earnFrom = earnFromOf(program)
  /** A link the browser would not copy, shown so it can be selected by hand. */
  const [byHand, setByHand] = useState<ProgramLink | null>(null)
  const [copiedId, setCopiedId] = useState<string | null>(null)
  const [adding, setAdding] = useState(false)
  const chips = useRef(new Map<string, HTMLButtonElement>())
  const focusNext = useRef<string | null>(null)
  const addChip = useRef<HTMLButtonElement>(null)
  const resultsTitle = useRef<HTMLHeadingElement>(null)

  useEffect(() => {
    if (!copiedId) return
    const timeout = window.setTimeout(() => setCopiedId(null), 1_600)
    return () => window.clearTimeout(timeout)
  }, [copiedId])

  // A link that was just added is the next thing to copy.
  useEffect(() => {
    const chip = focusNext.current && chips.current.get(focusNext.current)
    if (!chip) return
    chip.focus()
    focusNext.current = null
  })

  async function copy(link: ProgramLink) {
    if (await copyText(link.url)) {
      setByHand(null)
      setCopiedId(link.link_id)
      notify(`${link.name} link copied`)
    } else setByHand(link)
  }

  function added(after: LinkProgram) {
    const link = addedLink(program, after)
    setAdding(false)
    if (!link) return
    notify(`${link.name} link added`)
    focusNext.current = link.link_id
  }

  return (
    <div className="pa-stack">
      <Panel
        id="pa-main-link-title"
        title={`Your ${program.name} link`}
        description={productRatesLine(program)}
        actions={
          program.working ? <Pill tone="positive">Live</Pill> : <Pill tone="warning">Paused</Pill>
        }
      >
        {(!program.working || program.funding_needed) && (
          <p className="pa-notice">{linkStatusLine(program)}</p>
        )}
        {enrollment && <Enrollment enrollment={enrollment} />}
        <div className="pa-link-main">
          <p className="pa-link-url mc-mono">
            <span className="sr-only">Main link: </span>
            <Address url={displayAddress(main.url)} />
          </p>
          <CopyButton
            value={main.url}
            what="Main link"
            text={enrollment ? ENROLLMENT_WORDS[enrollment.status].copy : 'Copy link'}
            tone="primary"
            onRefused={() => setByHand(main)}
          />
        </div>

        <div className="pa-channels">
          <h3 id="pa-channels-heading">Copy for a channel</h3>
          <p className="mc-muted">
            The same link, tagged so you can see where your {creditedFor(earnFrom)} come from.
          </p>
          <ul className="pa-chips" aria-labelledby="pa-channels-heading">
            {others.map((link) => (
              <li key={link.link_id}>
                <button
                  type="button"
                  className={copiedId === link.link_id ? 'pa-chip is-copied' : 'pa-chip'}
                  title={displayAddress(link.url)}
                  ref={(node) => {
                    if (node) chips.current.set(link.link_id, node)
                    else chips.current.delete(link.link_id)
                  }}
                  onClick={() => void copy(link)}
                >
                  {copiedId === link.link_id && <Check size={14} aria-hidden="true" />}
                  <span>{link.name}</span>
                </button>
              </li>
            ))}
            {left > 0 && (
              <li>
                <button
                  type="button"
                  className="pa-chip is-add"
                  ref={addChip}
                  aria-expanded={adding}
                  aria-controls={adding ? 'pa-add-link' : undefined}
                  onClick={() => setAdding((open) => !open)}
                >
                  <Plus size={14} aria-hidden="true" />
                  <span>Add a custom link</span>
                </button>
              </li>
            )}
          </ul>
          {left <= 0 && (
            <p className="mc-muted pa-small">
              {customLinksUsed(program, links.max_custom_links)}. That is the most a program can
              have.
            </p>
          )}

          {byHand && (
            <p className="pa-by-hand" role="status">
              Copying did not work here. Select the {byHand.name} link and copy it:{' '}
              <span className="mc-mono">{byHand.url}</span>
            </p>
          )}

          {adding && left > 0 && (
            <AddLinkForm
              program={program}
              used={customLinksUsed(program, links.max_custom_links)}
              onAdd={(name) => addLink(program.slug, name)}
              onAdded={added}
              onClose={() => {
                setAdding(false)
                addChip.current?.focus()
              }}
            />
          )}
        </div>
      </Panel>

      {program.promo_code && <PromoCode promo={program.promo_code} />}

      <Results
        program={program}
        days={links.stats_days}
        titleRef={resultsTitle}
        removeLink={removeLink}
        onRemoved={(link) => {
          notify(`${link.name} link removed`)
          resultsTitle.current?.focus()
        }}
      />
    </div>
  )
}

function PromoCode({ promo }: { promo: PromoCodeShown }) {
  const note = promoCodeNote(promo)
  return (
    <Panel
      id="pa-promo-title"
      title="Promo code"
      description={
        promo.status === 'active'
          ? `Buyers who type it get ${discountPercent(promo.discount_bps)} off.`
          : undefined
      }
    >
      {promo.status === 'active' ? (
        <div className="pa-link-main">
          <p className="pa-code mc-mono">{promo.code}</p>
          <CopyButton value={promo.code} what="Promo code" text="Copy code" tone="secondary" />
        </div>
      ) : (
        <p className={promo.status === 'failed' ? 'pa-notice' : 'mc-muted'}>
          {promoCodeLine(promo)}
        </p>
      )}
      {note && <p className="mc-muted pa-small">{note}</p>}
    </Panel>
  )
}

function AddLinkForm({
  program,
  used,
  onAdd,
  onAdded,
  onClose,
}: {
  program: LinkProgram
  used: string
  onAdd: (name: string) => Promise<LinkChange>
  onAdded: (program: LinkProgram) => void
  onClose: () => void
}) {
  const [name, setName] = useState('')
  const [problem, setProblem] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const field = useRef<HTMLInputElement>(null)

  useEffect(() => {
    field.current?.focus()
  }, [])

  async function submit(event: FormEvent) {
    event.preventDefault()
    if (busy) return
    const wrong = linkNameProblem(name, program)
    if (wrong) {
      setProblem(wrong)
      field.current?.focus()
      return
    }
    setBusy(true)
    setProblem(null)
    const change = await onAdd(name.trim())
    if (change.error) {
      setBusy(false)
      setProblem(linkErrorMessage(change.error, 'change'))
      field.current?.focus()
      return
    }
    onAdded(change.program)
  }

  return (
    <form
      id="pa-add-link"
      className="pa-add-link"
      noValidate
      onSubmit={(event) => void submit(event)}
      onKeyDown={(event) => {
        if (event.key === 'Escape' && !busy) onClose()
      }}
    >
      <div className={problem ? 'mc-field has-error' : 'mc-field'}>
        <label htmlFor="pa-add-link-name">Name of the link</label>
        <div className="pa-add-row">
          <input
            id="pa-add-link-name"
            ref={field}
            type="text"
            value={name}
            maxLength={LINK_NAME_MAX}
            autoComplete="off"
            placeholder="Podcast"
            readOnly={busy}
            aria-invalid={problem ? true : undefined}
            aria-describedby="pa-add-link-hint"
            onChange={(event) => setName(event.target.value)}
          />
          <button type="submit" className="mc-btn mc-btn-primary" disabled={busy}>
            {busy ? (
              <>
                <LoaderCircle className="mc-spin" size={16} aria-hidden="true" />
                <span>Adding</span>
              </>
            ) : (
              <span>Add link</span>
            )}
          </button>
          <button type="button" className="mc-btn mc-btn-quiet" disabled={busy} onClick={onClose}>
            Cancel
          </button>
        </div>
        <div id="pa-add-link-hint">
          {problem && (
            <p className="mc-field-error" role="alert">
              {problem}
            </p>
          )}
          <p className="mc-field-hint">
            It gets its own address and its own row of results. {used}.
          </p>
        </div>
      </div>
    </form>
  )
}

function Results({
  program,
  days,
  titleRef,
  removeLink,
  onRemoved,
}: {
  program: LinkProgram
  days: number
  titleRef: RefObject<HTMLHeadingElement | null>
  removeLink: (linkId: string) => Promise<LinkChange>
  onRemoved: (link: ProgramLink) => void
}) {
  const [asking, setAsking] = useState<string | null>(null)
  const [removing, setRemoving] = useState<string | null>(null)
  const [problem, setProblem] = useState<string | null>(null)
  const confirm = useRef<HTMLButtonElement>(null)
  const removeButtons = useRef(new Map<string, HTMLButtonElement>())
  const focusBack = useRef<string | null>(null)
  const counts = countKinds(earnFromOf(program))
  const turnsInto = conversionOf(earnFromOf(program))
  const anyRemovable = program.links.some((link) => link.removable)

  useEffect(() => {
    if (asking) confirm.current?.focus()
  }, [asking])

  useEffect(() => {
    const button = focusBack.current && removeButtons.current.get(focusBack.current)
    if (!button) return
    button.focus()
    focusBack.current = null
  })

  async function remove(link: ProgramLink) {
    setRemoving(link.link_id)
    setProblem(null)
    const change = await removeLink(link.link_id)
    setRemoving(null)
    setAsking(null)
    if (change.error) {
      setProblem(`${link.name}: ${linkErrorMessage(change.error, 'change')}`)
      focusBack.current = link.link_id
      return
    }
    onRemoved(link)
  }

  function keep(link: ProgramLink) {
    focusBack.current = link.link_id
    setAsking(null)
  }

  return (
    <section className="mc-panel mc-panel-flush" aria-labelledby="pa-results-title">
      <div className="mc-panel-head">
        <div>
          <h2 id="pa-results-title" ref={titleRef} tabIndex={-1}>
            Results by link
          </h2>
          <p>Last {days} days</p>
        </div>
      </div>
      <table className="mc-table" aria-labelledby="pa-results-title">
        <thead>
          <tr>
            <th scope="col">Link</th>
            <th scope="col" className="is-num">
              Clicks
            </th>
            {counts.map((kind) => (
              <th key={kind} scope="col" className="is-num">
                {COUNT_LABELS[kind]}
              </th>
            ))}
            <th scope="col" className="is-num">
              Conversion
            </th>
            <th scope="col" className="is-num">
              Earnings
            </th>
            {anyRemovable && (
              <th scope="col">
                <span className="sr-only">Actions</span>
              </th>
            )}
          </tr>
        </thead>
        <tbody>
          {program.links.map((link) => (
            <tr key={link.link_id}>
              <th scope="row">
                <strong className="pa-strong">{link.name}</strong>
                <span className="mc-sub mc-mono pa-address">
                  <Address url={displayAddress(link.url)} />
                </span>
              </th>
              <td className={quiet('is-num mc-num', link.clicks === 0)} data-label="Clicks">
                {formatCount(link.clicks)}
              </td>
              {counts.map((kind) => (
                <td
                  key={kind}
                  className={quiet('is-num mc-num', countOf(link, kind) === 0)}
                  data-label={COUNT_LABELS[kind]}
                >
                  {formatCount(countOf(link, kind))}
                </td>
              ))}
              <td
                className={quiet('is-num mc-num', countOf(link, turnsInto) === 0)}
                data-label="Conversion"
              >
                {conversionRate(link.clicks, countOf(link, turnsInto))}
              </td>
              <td
                className={quiet('is-num mc-num pa-strong', link.earnings_minor === 0)}
                data-label="Earnings"
              >
                {linkEarnings(link, program.currency)}
              </td>
              {anyRemovable && (
                <td className="pa-row-action">
                  {link.removable &&
                    (asking === link.link_id ? (
                      <span
                        className="pa-confirm"
                        role="group"
                        aria-label={`Remove ${link.name}?`}
                        onKeyDown={(event) => {
                          if (event.key === 'Escape' && removing === null) keep(link)
                        }}
                      >
                        <button
                          type="button"
                          className="mc-btn mc-btn-danger"
                          ref={confirm}
                          disabled={removing !== null}
                          onClick={() => void remove(link)}
                        >
                          {removing === link.link_id ? 'Removing' : 'Yes, remove'}
                        </button>
                        <button
                          type="button"
                          className="mc-btn mc-btn-quiet"
                          disabled={removing !== null}
                          onClick={() => keep(link)}
                        >
                          Keep
                        </button>
                      </span>
                    ) : (
                      <button
                        type="button"
                        className="mc-btn mc-btn-quiet"
                        aria-label={`Remove ${link.name}`}
                        ref={(node) => {
                          if (node) removeButtons.current.set(link.link_id, node)
                          else removeButtons.current.delete(link.link_id)
                        }}
                        disabled={removing !== null}
                        onClick={() => {
                          setProblem(null)
                          setAsking(link.link_id)
                        }}
                      >
                        Remove
                      </button>
                    ))}
                </td>
              )}
            </tr>
          ))}
        </tbody>
      </table>
      {problem && (
        <p className="mc-error-note pa-inset" role="alert">
          {problem}
        </p>
      )}
      {anyRemovable && (
        <p className="mc-panel-foot is-padded mc-muted">
          A custom link can be removed until someone clicks it.
        </p>
      )}
    </section>
  )
}

/** A count that is nothing yet is printed in grey, so the rows with results stand out. */
function quiet(className: string, nothing: boolean): string {
  return nothing ? `${className} mc-muted` : className
}
