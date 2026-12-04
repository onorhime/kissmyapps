import { useState } from 'react'
import { api } from '../api'
import type { ProgramEnrollmentState } from '../api'
import { useStore } from '../store'
import { Field, Segmented } from '../ui/Primitives'
import { useRpc } from '../ui/useRpc'

/**
 * On the Program page, for a product people join in groups (a course, a marathon, a
 * cohort): whether they can register now, join a waitlist, or neither, and when the next
 * group starts. Creators see it beside their link and in the marketplace. It is a notice,
 * not a term, so it saves on its own and needs no review.
 */

type Choice = 'none' | 'open' | 'waitlist' | 'closed'

const CHOICES: Array<{ value: Choice; label: string }> = [
  { value: 'none', label: 'Not shown' },
  { value: 'open', label: 'Open' },
  { value: 'waitlist', label: 'Waitlist' },
  { value: 'closed', label: 'Closed' },
]

const SAVED_WORDS: Record<Choice, string> = {
  none: 'Creators no longer see an enrollment notice',
  open: 'Creators now see that enrollment is open',
  waitlist: 'Creators now see that the waitlist is open',
  closed: 'Creators now see that enrollment is closed',
}

type Draft = { status: Choice; date: string }

function savedDraft(state: ProgramEnrollmentState): Draft {
  return {
    status: state.enrollment?.status ?? 'none',
    date: state.enrollment?.next_start_on ?? '',
  }
}

/** Today in the browser's calendar, as a date input writes it. */
function today(): string {
  const now = new Date()
  const local = new Date(now.getTime() - now.getTimezoneOffset() * 60_000)
  return local.toISOString().slice(0, 10)
}

export function ProgramEnrollment({ workspaceId }: { workspaceId: string }) {
  const { notify } = useStore()
  const state = useRpc(`program-enrollment:${workspaceId}`, () =>
    api.programEnrollment(workspaceId),
  )
  const [draft, setDraft] = useState<Draft | null>(null)
  const [saving, setSaving] = useState(false)
  const [error, setError] = useState<string>()

  // A database without enrollment notices, or no program yet: the page reads as before.
  if (!state.data?.program) return null
  const saved = savedDraft(state.data)
  const current = draft ?? saved
  const dirty = current.status !== saved.status || current.date !== saved.date
  const canManage = state.data.can_manage

  const save = async () => {
    setSaving(true)
    setError(undefined)
    try {
      await api.setProgramEnrollment(workspaceId, {
        status: current.status === 'none' ? null : current.status,
        next_start_on: current.status === 'none' || !current.date ? null : current.date,
      })
      await state.refresh()
      setDraft(null)
      notify(SAVED_WORDS[current.status])
    } catch (problem) {
      setError(problem instanceof Error ? problem.message : 'That did not save. Try again.')
    } finally {
      setSaving(false)
    }
  }

  return (
    <section className="mc-panel mc-prog-track" aria-labelledby="mc-prog-enrollment">
      <div className="mc-prog-label">
        <h2 id="mc-prog-enrollment">Enrollment</h2>
        <p>What creators see about your next start</p>
      </div>
      <fieldset className="mc-prog-fields mc-prog-enrollment" disabled={!canManage || saving}>
        <p className="mc-prog-about">
          If people join in groups, such as a course or a cohort, tell creators whether they can
          register now. It shows beside each creator&rsquo;s link and in the marketplace. It is not
          part of the agreement, so changing it needs no review, and links keep working whatever it
          says.
        </p>
        <Segmented
          label="Enrollment"
          options={CHOICES}
          value={current.status}
          onChange={(status) => {
            setError(undefined)
            setDraft({ ...current, status })
          }}
        />
        {current.status !== 'none' && (
          <Field label="Next start date" hint="Optional. Creators see it until the day has passed.">
            {(props) => (
              <input
                {...props}
                type="date"
                min={today()}
                value={current.date}
                onChange={(event) => {
                  setError(undefined)
                  setDraft({ ...current, date: event.target.value })
                }}
              />
            )}
          </Field>
        )}
        {error && (
          <p className="mc-field-error" role="alert">
            {error}
          </p>
        )}
        {canManage ? (
          <div className="mc-form-actions is-start">
            <button
              type="button"
              className="mc-btn mc-btn-primary"
              disabled={!dirty || saving}
              onClick={() => void save()}
            >
              {saving ? 'Saving…' : 'Save enrollment'}
            </button>
            {dirty && !saving && (
              <button
                type="button"
                className="mc-btn mc-btn-quiet"
                onClick={() => {
                  setDraft(null)
                  setError(undefined)
                }}
              >
                Discard
              </button>
            )}
          </div>
        ) : (
          <p className="mc-sub">Admins and the owner can change it.</p>
        )}
      </fieldset>
    </section>
  )
}
