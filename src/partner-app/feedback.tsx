import { useCallback, useMemo, useRef, useState } from 'react'
import type { ReactNode } from 'react'
import { Check, Copy, X } from 'lucide-react'
import { FeedbackContext, copyText, useFeedback } from './feedback-context'

/**
 * Short notes after an action ("Link copied"), shown at the bottom of the screen and read out
 * by screen readers. The partner dashboard's own, so it needs nothing from the merchant console.
 */

interface Toast {
  id: number
  message: string
}

export function FeedbackProvider({ children }: { children: ReactNode }) {
  const [toasts, setToasts] = useState<Toast[]>([])
  const next = useRef(1)
  const dismiss = useCallback((id: number) => {
    setToasts((current) => current.filter((toast) => toast.id !== id))
  }, [])
  const notify = useCallback(
    (message: string) => {
      const id = next.current++
      setToasts((current) => [...current.slice(-2), { id, message }])
      window.setTimeout(() => dismiss(id), 4_000)
    },
    [dismiss],
  )
  const value = useMemo(() => ({ notify }), [notify])
  return (
    <FeedbackContext.Provider value={value}>
      {children}
      <div className="mc-toasts" role="status" aria-live="polite">
        {toasts.map((toast) => (
          <div key={toast.id} className="mc-toast">
            <span>{toast.message}</span>
            <button
              type="button"
              className="mc-icon-btn"
              aria-label="Dismiss"
              onClick={() => dismiss(toast.id)}
            >
              <X size={16} aria-hidden="true" />
            </button>
          </div>
        ))}
      </div>
    </FeedbackContext.Provider>
  )
}

/**
 * A copy button that says "Copied" for a moment. When copying is refused, `onRefused` gets the
 * value so the page can show it to be selected by hand.
 */
export function CopyButton({
  value,
  what,
  text = 'Copy',
  tone = 'quiet',
  onRefused,
}: {
  value: string
  /** What is copied, for the note and the screen reader: "TikTok link". */
  what: string
  text?: string
  tone?: 'primary' | 'quiet' | 'secondary'
  onRefused?: (value: string) => void
}) {
  const { notify } = useFeedback()
  const [copied, setCopied] = useState(false)
  return (
    <button
      type="button"
      className={`mc-btn mc-btn-${tone}`}
      onClick={async () => {
        const ok = await copyText(value)
        if (!ok) {
          onRefused?.(value)
          notify('Copying did not work here. Select the text and copy it yourself.')
          return
        }
        notify(`${what[0].toUpperCase()}${what.slice(1)} copied`)
        setCopied(true)
        window.setTimeout(() => setCopied(false), 1_600)
      }}
    >
      {copied ? <Check size={16} aria-hidden="true" /> : <Copy size={16} aria-hidden="true" />}
      <span>{copied ? 'Copied' : text}</span>
    </button>
  )
}
