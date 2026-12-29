import { useCallback, useEffect, useState, type FormEvent } from 'react'
import { CircleAlert, LoaderCircle, LockKeyhole, RefreshCw, Save } from 'lucide-react'
import { StatusNotice } from '../../../components/ActionNotice'
import { supabase } from '../../../lib/supabase'
import type { AdminContext } from '../api'
import { feeField, feeLabel, feePercentToBps, moneyByCurrency } from '../api/programMoney'
import { formatMoney } from '../../../merchant/programs'
import './ProgramMoney.css'

/**
 * Paying creators directly, on the Settings page: the switch that lets merchants pay their
 * creators themselves (no deposit, rewards for events and installs only), the fee charged to their card each
 * month, what is late, and the payments creators reported as not received, to keep or void.
 * The Owner changes the switch and the fee; the Owner and Operations review reports.
 */

type Client = {
  rpc(
    name: string,
    args?: Record<string, unknown>,
  ): PromiseLike<{
    data: unknown
    error: { message?: string; details?: string | null; code?: string } | null
  }>
}

export type AdminDirectReport = Readonly<{
  id: string
  workspaceName: string
  programName: string
  creatorName: string
  amountMinor: number
  currency: string
  method: string
  reference: string | null
  paidOn: string
  reportNote: string | null
  reportedAt: string | null
}>

export type AdminProgramDirect = Readonly<{
  enabled: boolean
  moneyEnabled: boolean
  feeBps: number
  updatedAt: string | null
  programs: number
  pausedOverdue: number
  pausedFee: number
  feesDueMinorByCurrency: Readonly<Record<string, number>>
  reports: readonly AdminDirectReport[]
}>

function record(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null
}
const count = (value: unknown) =>
  typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : 0
const text = (value: unknown) => (typeof value === 'string' && value !== '' ? value : null)

/** A calendar day (YYYY-MM-DD) as "Dec 29, 2026", like the other dates in Settings. */
function dayLabel(value: string | null): string {
  if (!value) return 'an unknown day'
  const date = new Date(`${value.slice(0, 10)}T00:00:00Z`)
  if (Number.isNaN(date.getTime())) return value
  return new Intl.DateTimeFormat('en-US', { dateStyle: 'medium', timeZone: 'UTC' }).format(date)
}

/** Reads `get_admin_program_direct`, refusing an answer it cannot trust. */
export function readAdminProgramDirect(value: unknown): AdminProgramDirect {
  const row = record(value)
  if (!row || typeof row.enabled !== 'boolean' || typeof row.fee_bps !== 'number')
    throw new Error('Invalid program direct response.')
  const fees: Record<string, number> = {}
  for (const [currency, amount] of Object.entries(record(row.fees_due_minor_by_currency) ?? {}))
    if (/^[A-Z]{3}$/.test(currency) && typeof amount === 'number') fees[currency] = amount
  return {
    enabled: row.enabled,
    moneyEnabled: row.money_enabled === true,
    feeBps: row.fee_bps,
    updatedAt: text(row.updated_at),
    programs: count(row.programs),
    pausedOverdue: count(row.paused_overdue),
    pausedFee: count(row.paused_fee),
    feesDueMinorByCurrency: fees,
    reports: (Array.isArray(row.reports) ? row.reports : []).flatMap((item) => {
      const report = record(item)
      if (!report || typeof report.id !== 'string' || typeof report.amount_minor !== 'number')
        return []
      return [
        {
          id: report.id,
          workspaceName: text(report.workspace_name) ?? 'Workspace',
          programName: text(report.program_name) ?? 'Program',
          creatorName: text(report.creator_name) ?? 'Creator',
          amountMinor: report.amount_minor,
          currency: text(report.currency) ?? 'USD',
          method: (text(report.method) ?? 'other').replace(/_/g, ' '),
          reference: text(report.reference),
          paidOn: dayLabel(text(report.paid_on)),
          reportNote: text(report.report_note),
          reportedAt: text(report.reported_at),
        },
      ]
    }),
  }
}

type Failure = { code: string; message: string }

async function call(client: Client, name: string, args?: Record<string, unknown>) {
  let response
  try {
    response = await client.rpc(name, args)
  } catch {
    throw { code: 'unreachable', message: '' } satisfies Failure
  }
  if (response.error) {
    const code = response.error.code ?? ''
    const detail = typeof response.error.details === 'string' ? response.error.details.trim() : ''
    throw {
      code:
        code === 'PGRST202' || code === '42883'
          ? 'unavailable'
          : code === '42501' || code === '28000' || code === 'PGRST301'
            ? 'not_authorized'
            : detail || 'unknown',
      message: response.error.message ?? '',
    } satisfies Failure
  }
  return response.data
}

function failureMessage(failure: unknown): string {
  const code = (failure as Failure | null)?.code
  if (code === 'not_authorized') return 'This change was not authorized. Sign in again and retry.'
  if (code === 'settings_changed' || code === 'settings_missing')
    return 'The settings changed in another session. Reload this page and try again.'
  if (code === 'invalid_fee_bps') return 'Enter a fee from 0 to 50, for example 10.'
  if (code === 'not_reported')
    return 'That payment was already reviewed. Reload this page to see the latest.'
  return 'That change did not go through. Nothing was saved. Try again.'
}

type Load =
  | { status: 'loading' }
  | { status: 'ready'; direct: AdminProgramDirect }
  | { status: 'unavailable' }
  | { status: 'unauthorized' }
  | { status: 'error' }

export function ProgramDirectSection({
  context,
  client = supabase as unknown as Client | null,
  reloadKey = 0,
}: {
  context: AdminContext
  /** Test seam; left out, the app's own connection. */
  client?: Client | null
  reloadKey?: number
}) {
  const canEdit = context.role === 'owner'
  const canReview = context.role === 'owner' || context.role === 'operations'
  const [load, setLoad] = useState<Load>({ status: 'loading' })
  const [attempt, setAttempt] = useState(0)
  const [fee, setFee] = useState<string | null>(null)
  const [feeError, setFeeError] = useState<string>()
  const [pending, setPending] = useState<string | null>(null)
  const [success, setSuccess] = useState<string | null>(null)
  const [failure, setFailure] = useState<string | null>(null)
  const [notes, setNotes] = useState<Record<string, string>>({})

  useEffect(() => {
    if (!client) return
    let current = true
    call(client, 'get_admin_program_direct')
      .then(
        (value) => current && setLoad({ status: 'ready', direct: readAdminProgramDirect(value) }),
      )
      .catch((problem: Failure) => {
        if (!current) return
        if (problem?.code === 'unavailable') setLoad({ status: 'unavailable' })
        else if (problem?.code === 'not_authorized') setLoad({ status: 'unauthorized' })
        else setLoad({ status: 'error' })
      })
    return () => {
      current = false
    }
  }, [client, attempt, reloadKey])

  const retry = useCallback(() => {
    setLoad({ status: 'loading' })
    setAttempt((value) => value + 1)
  }, [])

  if (!client) return null
  const direct = load.status === 'ready' ? load.direct : null
  const typed = fee ?? (direct ? feeField(direct.feeBps) : '')

  async function configure(change: { enabled?: boolean; fee_bps?: number }, done: string) {
    if (!client || !direct || pending) return
    setPending(change.enabled === undefined ? 'fee' : 'switch')
    setSuccess(null)
    setFailure(null)
    try {
      const value = await call(client, 'configure_admin_program_direct', {
        p_input: { ...change, expected_updated_at: direct.updatedAt },
      })
      setLoad({ status: 'ready', direct: readAdminProgramDirect(value) })
      setFee(null)
      setSuccess(done)
    } catch (problem) {
      setFailure(failureMessage(problem))
    } finally {
      setPending(null)
    }
  }

  function saveFee(event: FormEvent) {
    event.preventDefault()
    const bps = feePercentToBps(typed)
    if (bps === null) {
      setFeeError('Enter a fee from 0 to 50, for example 10.')
      return
    }
    void configure(
      { fee_bps: bps },
      `The fee for paying creators directly is now ${feeLabel(bps)}.`,
    )
  }

  async function review(id: string, decision: 'keep' | 'void') {
    if (!client || pending) return
    setPending(id)
    setSuccess(null)
    setFailure(null)
    try {
      await call(client, 'review_admin_program_direct_payment', {
        p_input: { payment_id: id, decision, note: notes[id]?.trim() || null },
      })
      setSuccess(
        decision === 'keep'
          ? 'Kept as paid. Both sides were told.'
          : 'Voided. The creator is owed the amount again, and both sides were told.',
      )
      retry()
    } catch (problem) {
      setFailure(failureMessage(problem))
    } finally {
      setPending(null)
    }
  }

  const fees = direct ? moneyByCurrency(direct.feesDueMinorByCurrency) : []

  return (
    <section
      className="admin-panel admin-money"
      aria-labelledby="admin-program-direct"
      aria-busy={load.status === 'loading'}
    >
      <div className="admin-settings-panel-heading">
        <div>
          <h2 id="admin-program-direct">Merchants paying creators directly</h2>
          <p>
            For creators Stripe cannot pay out to. A merchant who chooses this makes no deposit and
            pays its creators itself, for event and app install rewards only, never a share of
            sales. KissMyApps charges its fee to the merchant’s card each month.
          </p>
        </div>
        {direct && (
          <span
            className={`admin-settings-status admin-settings-status-${direct.enabled ? 'enabled' : 'disabled'}`}
          >
            <span aria-hidden="true" />
            {direct.enabled ? 'On' : 'Off'}
          </span>
        )}
      </div>

      {load.status === 'loading' && (
        <p className="admin-money-line" role="status">
          <LoaderCircle className="admin-spin" size={16} aria-hidden="true" />
          Loading
        </p>
      )}
      {load.status === 'unavailable' && (
        <p className="admin-money-line">This is not available in this deployment yet.</p>
      )}
      {load.status === 'unauthorized' && (
        <div className="admin-inline-notice" role="note">
          <LockKeyhole size={18} aria-hidden="true" />
          <p>Your admin role cannot see this. Ask the Owner.</p>
        </div>
      )}
      {load.status === 'error' && (
        <div className="admin-money-problem" role="alert">
          <p>
            <strong>This did not load.</strong> The rest of this page is not affected.
          </p>
          <button className="admin-secondary-button" type="button" onClick={retry}>
            <RefreshCw size={16} aria-hidden="true" /> Try again
          </button>
        </div>
      )}

      {direct && (
        <>
          {!direct.moneyEnabled && (
            <div className="admin-settings-blocked admin-money-warning" role="note">
              <CircleAlert size={18} aria-hidden="true" />
              <p>Program money is off, so no program can pay for events yet.</p>
            </div>
          )}

          {canEdit ? (
            <form className="admin-money-form" onSubmit={saveFee} noValidate>
              <div className="admin-money-fields">
                <div className="admin-field">
                  <label htmlFor="admin-direct-fee">Monthly fee (%)</label>
                  <input
                    id="admin-direct-fee"
                    type="text"
                    inputMode="decimal"
                    autoComplete="off"
                    maxLength={8}
                    value={typed}
                    onChange={(event) => {
                      setFee(event.target.value)
                      setFeeError(undefined)
                      setSuccess(null)
                    }}
                    aria-invalid={Boolean(feeError)}
                    aria-describedby={feeError ? 'admin-direct-fee-error' : 'admin-direct-fee-hint'}
                  />
                  {feeError ? (
                    <p className="admin-field-error" id="admin-direct-fee-error">
                      {feeError}
                    </p>
                  ) : (
                    <p className="admin-field-hint" id="admin-direct-fee-hint">
                      Of the rewards approved each month, charged to the merchant’s card on the 1st.
                      0 makes it free, and no card is needed.
                    </p>
                  )}
                </div>
              </div>
              <div className="admin-settings-actions">
                <button
                  className="admin-primary-button"
                  type="submit"
                  disabled={Boolean(pending) || feePercentToBps(typed) === direct.feeBps}
                >
                  {pending === 'fee' ? (
                    <LoaderCircle className="admin-spin" size={17} aria-hidden="true" />
                  ) : (
                    <Save size={17} aria-hidden="true" />
                  )}
                  {pending === 'fee' ? 'Saving…' : 'Save fee'}
                </button>
                <button
                  className={`admin-secondary-button${direct.enabled ? ' admin-settings-disable' : ''}`}
                  type="button"
                  disabled={Boolean(pending)}
                  onClick={() =>
                    void configure(
                      { enabled: !direct.enabled },
                      direct.enabled
                        ? 'Merchants can no longer choose to pay creators directly. Programs that already do keep working.'
                        : 'Merchants can now choose to pay creators directly.',
                    )
                  }
                >
                  {pending === 'switch' && (
                    <LoaderCircle className="admin-spin" size={17} aria-hidden="true" />
                  )}
                  {direct.enabled ? 'Switch off for new programs' : 'Switch on'}
                </button>
              </div>
            </form>
          ) : (
            <>
              <dl className="admin-settings-current admin-money-current">
                <div>
                  <dt>Monthly fee</dt>
                  <dd>{feeLabel(direct.feeBps)} of approved rewards</dd>
                </div>
              </dl>
              <div className="admin-inline-notice" role="note">
                <LockKeyhole size={18} aria-hidden="true" />
                <p>Only an Owner can change this.</p>
              </div>
            </>
          )}

          <dl className="admin-money-totals" aria-label="Programs paying creators directly">
            <div>
              <dt>Programs</dt>
              <dd>{direct.programs.toLocaleString('en-US')}</dd>
              <dd className="admin-money-total-note">Paying their creators directly.</dd>
            </div>
            <div>
              <dt>Paused for a late payment</dt>
              <dd>{direct.pausedOverdue.toLocaleString('en-US')}</dd>
              <dd className="admin-money-total-note">Overdue to a creator.</dd>
            </div>
            <div>
              <dt>Paused for an unpaid fee</dt>
              <dd>{direct.pausedFee.toLocaleString('en-US')}</dd>
              <dd className="admin-money-total-note">The card was declined for 7 days.</dd>
            </div>
            <div>
              <dt>Fees not yet paid</dt>
              {fees.length ? (
                fees.map((line) => <dd key={line}>{line}</dd>)
              ) : (
                <dd className="admin-money-none">None</dd>
              )}
              <dd className="admin-money-total-note">Charged and still due.</dd>
            </div>
          </dl>

          <div className="admin-direct-reports">
            <h3>Payments reported as not received</h3>
            {direct.reports.length === 0 ? (
              <p className="admin-money-line">No reports to review.</p>
            ) : (
              <ul>
                {direct.reports.map((report) => (
                  <li key={report.id}>
                    <p>
                      <strong>
                        {report.creatorName} says {formatMoney(report.amountMinor, report.currency)}{' '}
                        from {report.programName} did not arrive.
                      </strong>{' '}
                      {report.workspaceName} recorded it as paid on {report.paidOn} by{' '}
                      {report.method}
                      {report.reference ? `, reference ${report.reference}` : ''}.
                    </p>
                    {report.reportNote && <blockquote>“{report.reportNote}”</blockquote>}
                    {canReview && (
                      <div className="admin-direct-review">
                        <div className="admin-field">
                          <label htmlFor={`admin-direct-note-${report.id}`}>
                            Note to both sides (optional)
                          </label>
                          <input
                            id={`admin-direct-note-${report.id}`}
                            type="text"
                            maxLength={500}
                            value={notes[report.id] ?? ''}
                            onChange={(event) =>
                              setNotes((current) => ({
                                ...current,
                                [report.id]: event.target.value,
                              }))
                            }
                          />
                        </div>
                        <div className="admin-settings-actions">
                          <button
                            className="admin-secondary-button"
                            type="button"
                            disabled={Boolean(pending)}
                            onClick={() => void review(report.id, 'keep')}
                          >
                            Keep as paid
                          </button>
                          <button
                            className="admin-secondary-button admin-settings-disable"
                            type="button"
                            disabled={Boolean(pending)}
                            onClick={() => void review(report.id, 'void')}
                          >
                            Void: not paid
                          </button>
                        </div>
                      </div>
                    )}
                  </li>
                ))}
              </ul>
            )}
          </div>
        </>
      )}

      <StatusNotice success={success} error={failure} />
    </section>
  )
}
