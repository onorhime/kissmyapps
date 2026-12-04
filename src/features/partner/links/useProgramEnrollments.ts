import { useEffect, useState } from 'react'
import type { PartnerDataGateway } from '../api'
import type { ProgramEnrollment } from './enrollment'

/**
 * The enrollment notices the creator can see, by program slug. A page never waits for them
 * or fails with them: until they arrive, and when they cannot, there are none.
 */
export function useProgramEnrollments(
  gateway: PartnerDataGateway,
): ReadonlyMap<string, ProgramEnrollment> {
  const [found, setFound] = useState<ReadonlyMap<string, ProgramEnrollment>>(() => new Map())

  useEffect(() => {
    if (!gateway.getProgramEnrollments) return
    let current = true
    gateway.getProgramEnrollments().then(
      (result) => {
        if (current && result.data)
          setFound(new Map(result.data.map((enrollment) => [enrollment.slug, enrollment])))
      },
      () => undefined,
    )
    return () => {
      current = false
    }
  }, [gateway])

  return found
}
