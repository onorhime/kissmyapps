import type { FunnelStep } from './api'

/** What a creator reads for a step, the same rule as the database's. */
export function creatorStepLabel(step: FunnelStep): string {
  if (step.label?.trim()) return step.label.trim()
  if (step.kind === 'screen') return `Visited ${step.value}`
  const words = step.event
    .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
    .replace(/[_.:-]+/g, ' ')
    .toLowerCase()
    .trim()
  return words.charAt(0).toUpperCase() + words.slice(1)
}
