import type { ReactNode } from 'react'
import { TriangleAlert } from 'lucide-react'

/** Shown where a page needs a program and the creator has not joined one yet. */
export function JoinFirst({ children }: { children: ReactNode }) {
  return (
    <section className="mc-panel pa-join">
      <h2>No programs yet</h2>
      <p className="mc-muted">{children}</p>
      <a className="mc-btn mc-btn-primary" href="#marketplace">
        Find a program
      </a>
    </section>
  )
}

/** A page that did not load: what went wrong and, where it helps, a way to try again. */
export function LoadFailed({
  title,
  message,
  onRetry,
}: {
  title: string
  message: string
  onRetry?: () => void
}) {
  return (
    <div className="mc-panel pa-failed" role="alert">
      <TriangleAlert size={18} aria-hidden="true" />
      <div>
        <h2>{title}</h2>
        <p className="mc-muted">{message}</p>
      </div>
      {onRetry && (
        <button type="button" className="mc-btn mc-btn-secondary" onClick={onRetry}>
          Try again
        </button>
      )}
    </div>
  )
}
