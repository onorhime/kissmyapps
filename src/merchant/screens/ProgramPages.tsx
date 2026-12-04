import { useState } from 'react'
import type { FormEvent } from 'react'
import { ArrowDown, ArrowUp, LoaderCircle, Plus } from 'lucide-react'
import { api } from '../api'
import type { ProgramPage, ProgramPagesState } from '../api'
import { pageAddress, pageResults } from '../programPages'
import { useStore } from '../store'
import { Dialog, Field } from '../ui/Primitives'
import { useRpc } from '../ui/useRpc'

/**
 * On the Program page: pages of the brand's own site that creators can share, such as
 * lessons, articles or a sample class. Every creator link can open each page and is credited
 * the same way. Pages are not part of the agreement, so they save on their own.
 */

const TITLE_MAX = 80
const DESCRIPTION_MAX = 200

type Draft = { id?: string; title: string; url: string; description: string }

const emptyDraft: Draft = { title: '', url: '', description: '' }

export function ProgramPages({ workspaceId }: { workspaceId: string }) {
  const { notify } = useStore()
  const state = useRpc(`program-pages:${workspaceId}`, () => api.programPages(workspaceId))
  const [latest, setLatest] = useState<ProgramPagesState>()
  const [draft, setDraft] = useState<Draft | null>(null)
  const [removing, setRemoving] = useState<ProgramPage | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const [error, setError] = useState<string>()
  const [problem, setProblem] = useState<string>()

  const data = latest ?? state.data
  // A database without pages, or no program yet: the page reads as before.
  if (!data?.program) return null
  const { pages, site } = data
  const canManage = data.can_manage

  const run = async (what: string, action: () => Promise<ProgramPagesState>, done: string) => {
    setBusy(what)
    setProblem(undefined)
    try {
      setLatest(await action())
      notify(done)
      return true
    } catch (failure) {
      setProblem(failure instanceof Error ? failure.message : 'That did not save. Try again.')
      return false
    } finally {
      setBusy(null)
    }
  }

  const removePage = async () => {
    if (!removing) return
    const page = removing
    const ok = await run(
      'remove',
      () => api.removeProgramPage(workspaceId, page.id),
      `${page.title} removed`,
    )
    if (ok) setRemoving(null)
  }

  const save = async (event: FormEvent) => {
    event.preventDefault()
    if (!draft) return
    const title = draft.title.trim()
    const url = draft.url.trim()
    if (!title) return setError('Give the page a title.')
    if (!/^https:\/\//i.test(url))
      return setError('Enter the full page address, starting with https://')
    setError(undefined)
    setBusy('save')
    try {
      setLatest(
        await api.saveProgramPage(workspaceId, {
          ...(draft.id ? { id: draft.id } : {}),
          title,
          url,
          description: draft.description.trim() || null,
        }),
      )
      notify(draft.id ? `${title} saved` : `${title} added. Creators can share it now`)
      setDraft(null)
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : 'That did not save. Try again.')
    } finally {
      setBusy(null)
    }
  }

  return (
    <section className="mc-panel mc-prog-track" aria-labelledby="mc-prog-pages">
      <div className="mc-prog-label">
        <h2 id="mc-prog-pages">Content hub</h2>
        <p>Pages creators can share</p>
      </div>
      <div className="mc-prog-fields">
        <p className="mc-prog-about">
          Add pages from {site ?? 'your site'}, such as lessons, articles or a sample class. Each
          creator gets their own link to every page, and sales from it are credited the same way as
          their main link. Add your KissMyApps snippet to these pages too, as on your landing page.
        </p>

        {!site && (
          <p className="mc-sub">
            Add your landing page above first. Pages must be on the same site.
          </p>
        )}

        {pages.length > 0 ? (
          <ol className="mc-pages" aria-label="Pages creators can share">
            {pages.map((page, index) => {
              const results = pageResults(page)
              return (
                <li key={page.id} className="mc-page-row">
                  <div className="mc-page-text">
                    <h3>{page.title}</h3>
                    <a
                      className="mc-page-url mc-mono"
                      href={page.url}
                      target="_blank"
                      rel="noopener noreferrer"
                    >
                      {pageAddress(page.url)}
                    </a>
                    {page.description && <p>{page.description}</p>}
                    {results && <p className="mc-page-results">{results}</p>}
                  </div>
                  {canManage && (
                    <div className="mc-page-actions">
                      <button
                        type="button"
                        className="mc-icon-btn"
                        aria-label={`Move ${page.title} up`}
                        disabled={index === 0 || Boolean(busy)}
                        onClick={() =>
                          void run(
                            `move:${page.id}`,
                            () => api.moveProgramPage(workspaceId, page.id, 'up'),
                            `${page.title} moved up`,
                          )
                        }
                      >
                        <ArrowUp size={16} aria-hidden="true" />
                      </button>
                      <button
                        type="button"
                        className="mc-icon-btn"
                        aria-label={`Move ${page.title} down`}
                        disabled={index === pages.length - 1 || Boolean(busy)}
                        onClick={() =>
                          void run(
                            `move:${page.id}`,
                            () => api.moveProgramPage(workspaceId, page.id, 'down'),
                            `${page.title} moved down`,
                          )
                        }
                      >
                        <ArrowDown size={16} aria-hidden="true" />
                      </button>
                      <button
                        type="button"
                        className="mc-btn mc-btn-quiet"
                        aria-label={`Edit ${page.title}`}
                        disabled={Boolean(busy)}
                        onClick={() => {
                          setError(undefined)
                          setDraft({
                            id: page.id,
                            title: page.title,
                            url: page.url,
                            description: page.description ?? '',
                          })
                        }}
                      >
                        Edit
                      </button>
                      <button
                        type="button"
                        className="mc-btn mc-btn-danger"
                        aria-label={`Remove ${page.title}`}
                        disabled={Boolean(busy)}
                        onClick={() => {
                          setProblem(undefined)
                          setRemoving(page)
                        }}
                      >
                        Remove
                      </button>
                    </div>
                  )}
                </li>
              )
            })}
          </ol>
        ) : (
          <p className="mc-pages-empty">
            No pages yet. Creators&rsquo; links open your landing page until you add some.
          </p>
        )}

        {problem && !removing && (
          <p className="mc-field-error" role="alert">
            {problem}
          </p>
        )}

        {canManage ? (
          <div className="mc-form-actions is-start">
            <button
              type="button"
              className="mc-btn mc-btn-secondary"
              disabled={!site || pages.length >= 100 || Boolean(busy)}
              onClick={() => {
                setError(undefined)
                setDraft(emptyDraft)
              }}
            >
              <Plus size={16} aria-hidden="true" /> Add a page
            </button>
          </div>
        ) : (
          <p className="mc-sub">Admins and the owner can change it.</p>
        )}
      </div>

      <Dialog
        open={Boolean(draft)}
        onOpenChange={(open) => !open && busy !== 'save' && setDraft(null)}
        title={draft?.id ? 'Edit page' : 'Add a page'}
        description={
          draft?.id
            ? 'Links creators already shared keep opening this page.'
            : `Creators can share it as soon as it is added. It must be on ${site ?? 'your site'}.`
        }
      >
        {draft && (
          <form className="mc-form-stack" noValidate onSubmit={(event) => void save(event)}>
            <Field label="Title" hint="What creators see, such as the lesson name.">
              {(props) => (
                <input
                  {...props}
                  value={draft.title}
                  maxLength={TITLE_MAX}
                  autoComplete="off"
                  onChange={(event) => {
                    setError(undefined)
                    setDraft({ ...draft, title: event.target.value })
                  }}
                />
              )}
            </Field>
            <Field label="Page address">
              {(props) => (
                <input
                  {...props}
                  type="url"
                  inputMode="url"
                  value={draft.url}
                  placeholder={site ? `https://${site}/…` : 'https://'}
                  autoComplete="off"
                  spellCheck={false}
                  onChange={(event) => {
                    setError(undefined)
                    setDraft({ ...draft, url: event.target.value })
                  }}
                />
              )}
            </Field>
            <Field
              label="Short description (optional)"
              hint={`A line creators can use when they share it. ${draft.description.length}/${DESCRIPTION_MAX}`}
            >
              {(props) => (
                <textarea
                  {...props}
                  rows={2}
                  value={draft.description}
                  maxLength={DESCRIPTION_MAX}
                  onChange={(event) => {
                    setError(undefined)
                    setDraft({ ...draft, description: event.target.value })
                  }}
                />
              )}
            </Field>
            {error && (
              <p className="mc-field-error" role="alert">
                {error}
              </p>
            )}
            <div className="mc-form-actions">
              <button
                type="button"
                className="mc-btn mc-btn-secondary"
                disabled={busy === 'save'}
                onClick={() => setDraft(null)}
              >
                Cancel
              </button>
              <button type="submit" className="mc-btn mc-btn-primary" disabled={busy === 'save'}>
                {busy === 'save' ? (
                  <>
                    <LoaderCircle className="mc-spin" size={16} aria-hidden="true" /> Saving
                  </>
                ) : draft.id ? (
                  'Save page'
                ) : (
                  'Add page'
                )}
              </button>
            </div>
          </form>
        )}
      </Dialog>

      <Dialog
        open={Boolean(removing)}
        onOpenChange={(open) => !open && busy !== 'remove' && setRemoving(null)}
        title={removing ? `Remove ${removing.title}?` : ''}
        description="Creators will no longer see it. Links they already shared for it will open your landing page instead."
      >
        {problem && (
          <p className="mc-field-error" role="alert">
            {problem}
          </p>
        )}
        <div className="mc-form-actions">
          <button
            type="button"
            className="mc-btn mc-btn-secondary"
            disabled={busy === 'remove'}
            onClick={() => setRemoving(null)}
          >
            Cancel
          </button>
          <button
            type="button"
            className="mc-btn mc-btn-danger-solid"
            disabled={busy === 'remove'}
            onClick={() => void removePage()}
          >
            {busy === 'remove' ? (
              <>
                <LoaderCircle className="mc-spin" size={16} aria-hidden="true" /> Removing
              </>
            ) : (
              'Remove page'
            )}
          </button>
        </div>
      </Dialog>
    </section>
  )
}
