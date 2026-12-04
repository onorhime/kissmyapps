import { useCallback, useEffect, useState } from 'react'
import type { PartnerDataGateway } from '../api'
import type { ProgramContent } from './pages'

export type PartnerPagesState =
  | { status: 'loading' }
  | { status: 'ready'; programs: ReadonlyMap<string, ProgramContent> }
  | { status: 'error' }
  | { status: 'unavailable' }

/** The content hub of every program the creator is in, by program slug. */
export function usePartnerPages(gateway: PartnerDataGateway): {
  state: PartnerPagesState
  retry: () => void
} {
  const [state, setState] = useState<PartnerPagesState>(() =>
    gateway.getProgramPages ? { status: 'loading' } : { status: 'unavailable' },
  )
  const [attempt, setAttempt] = useState(0)

  useEffect(() => {
    if (!gateway.getProgramPages) return
    let current = true
    gateway.getProgramPages().then(
      (result) => {
        if (!current) return
        if (result.data)
          setState({
            status: 'ready',
            programs: new Map(result.data.map((program) => [program.slug, program])),
          })
        else if (
          result.error?.code === 'not_configured' ||
          result.error?.code === 'contract_unavailable'
        )
          setState({ status: 'unavailable' })
        else setState({ status: 'error' })
      },
      () => current && setState({ status: 'error' }),
    )
    return () => {
      current = false
    }
  }, [gateway, attempt])

  const retry = useCallback(() => {
    setState({ status: 'loading' })
    setAttempt((value) => value + 1)
  }, [])

  return { state, retry }
}
