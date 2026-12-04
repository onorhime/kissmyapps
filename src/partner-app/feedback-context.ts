import { createContext, useContext } from 'react'

/** What the partner pages use to say that something happened ("Link copied"). */
export interface Feedback {
  notify: (message: string) => void
}

export const FeedbackContext = createContext<Feedback>({ notify: () => undefined })

export function useFeedback(): Feedback {
  return useContext(FeedbackContext)
}

/** Copies to the clipboard. False when the browser would not, so the text can be shown instead. */
export async function copyText(value: string): Promise<boolean> {
  try {
    if (!navigator.clipboard?.writeText) throw new Error('Clipboard unavailable')
    await navigator.clipboard.writeText(value)
    return true
  } catch {
    return false
  }
}
