import { useId, useState } from 'react'
import { api } from '../api'
import type { Funnel, Project } from '../api'
import { creatorStepLabel } from '../creatorSteps'
import { href } from '../routes'
import { useStore } from '../store'
import { useRpc } from '../ui/useRpc'

/**
 * On a saved funnel: one switch that shows it to the creators of the workspace's program as
 * their steps. Each creator then sees, on their Performance page, how many of the people
 * their own links sent reached each step. It is a report, not a term: nothing is reviewed
 * and nobody's earnings change. One funnel at a time; turning another on replaces it.
 */

export function CreatorSteps({
  project,
  funnel,
  canEdit,
}: {
  project: Project
  funnel: Funnel
  canEdit: boolean
}) {
  const { notify } = useStore()
  const id = useId()
  const state = useRpc(`creator-steps:${project.id}`, () => api.creatorSteps(project.id))
  // The change shows at once, and the saved value again once it is saved or refused.
  const [pending, setPending] = useState<boolean | null>(null)
  const [error, setError] = useState<string>()

  // A database without creator steps, or a failure to read them: the funnel reads as before.
  if (!state.data) return null
  const { program, funnel: shownFunnel } = state.data
  const shownHere = shownFunnel?.id === funnel.id
  const on = pending ?? shownHere
  const busy = pending !== null
  const labels = funnel.steps.map(creatorStepLabel)

  const change = async (next: boolean) => {
    setPending(next)
    setError(undefined)
    try {
      await api.showCreatorSteps(funnel.id, next)
      await state.refresh()
      notify(
        next
          ? `Creators now see “${funnel.name}” as their steps`
          : `Creators no longer see “${funnel.name}”`,
      )
    } catch (problem) {
      const message = problem instanceof Error ? problem.message : 'That did not work.'
      setError(message)
      notify(message)
    } finally {
      setPending(null)
    }
  }

  if (!program)
    return (
      <section className="mc-panel mc-creator-steps" aria-labelledby={`${id}-label`}>
        <div className="mc-creator-steps-text">
          <strong id={`${id}-label`}>Show these steps to creators</strong>
          <span className="mc-sub">
            With a creator program, its creators can see how many of the people their links sent
            reached each step of this funnel.{' '}
            <a href={href({ name: 'program' })}>Set up a program</a>
          </span>
        </div>
      </section>
    )

  return (
    <section className="mc-panel mc-creator-steps" aria-labelledby={`${id}-label`}>
      <div className="mc-creator-steps-text">
        <strong id={`${id}-label`}>
          Show these steps to creators in {program.name?.trim() || 'your program'}
        </strong>
        <span className="mc-sub" id={`${id}-hint`}>
          Each creator sees how many of the people their own links sent reached each step, never who
          they are. They read: {labels.join(' → ')}. Give a step a name to change what they read.
        </span>
        {!on && shownFunnel && !shownHere && (
          <span className="mc-sub">
            Creators see “{shownFunnel.name}” now. Turning this on shows this funnel instead.
          </span>
        )}
        {on && program.status !== 'live' && program.status !== 'paused' && (
          <span className="mc-sub">Creators see the steps once the program is live.</span>
        )}
        {error && (
          <span className="mc-field-error" role="alert">
            {error}
          </span>
        )}
        {!canEdit && <span className="mc-sub">Admins and the owner can change it.</span>}
      </div>
      <label className="mc-switch">
        <input
          type="checkbox"
          role="switch"
          checked={on}
          disabled={!canEdit || busy}
          aria-labelledby={`${id}-label`}
          aria-describedby={`${id}-hint`}
          onChange={(event) => void change(event.target.checked)}
        />
        <span aria-hidden="true" className="mc-switch-track" />
      </label>
    </section>
  )
}
