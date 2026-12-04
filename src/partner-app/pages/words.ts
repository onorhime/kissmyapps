import type { PillTone } from '../../merchant/ui/Primitives'

/** The address partners write to when something is wrong. */
export const SUPPORT_EMAIL = 'hello@kissmyapps.dev'

/** The three tones the partner status helpers use, as merchant pill colours. */
export function pillTone(tone: 'good' | 'waiting' | 'quiet'): PillTone {
  if (tone === 'good') return 'positive'
  if (tone === 'waiting') return 'warning'
  return 'neutral'
}
