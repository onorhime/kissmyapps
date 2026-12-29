import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import type { FormEvent } from 'react'
import { CircleCheck, LoaderCircle, TriangleAlert } from 'lucide-react'
import {
  creatorDirectApi,
  DETAILS_MAX,
  formatPaidOn,
  methodHints,
  methodNames,
  owedLine,
  PAYMENT_METHODS,
  payer,
  problemMessage,
  REPORT_MAX,
  statusNames,
  UNAVAILABLE,
  DirectError,
} from '../../features/partner/direct/direct'
import type {
  CreatorDirect,
  CreatorDirectApi,
  DirectPayment,
  PaymentDetails,
  PaymentMethod,
} from '../../features/partner/direct/direct'
import { formatMoney } from '../../merchant/programs'
import { Dialog, Field, Panel, Pill, Select } from '../../merchant/ui/Primitives'
import type { PillTone } from '../../merchant/ui/Primitives'

/**
 * Brands that pay the creator themselves, outside KissMyApps: on Earnings, what each owes and the
 * payments to confirm or report; on Account, where the creator asked to be paid.
 */

type Load =
  | { status: 'loading' }
  /** Nothing to show: no such program, or a database from before brands could pay directly. */
  | { status: 'none' }
  | { status: 'failed'; message: string }
  | { status: 'ready'; data: CreatorDirect }

export function useCreatorDirect(api?: CreatorDirectApi) {
  const calls = useMemo(() => api ?? creatorDirectApi(), [api])
  const [load, setLoad] = useState<Load>({ status: 'loading' })
  const latest = useRef(0)
  const read = useCallback(async () => {
    const run = ++latest.current
    try {
      const data = await calls.get()
      if (run === latest.current) setLoad({ status: 'ready', data })
    } catch (problem) {
      if (run !== latest.current) return
      // The page around it still works without this part, so a missing function or a client
      // with no connection shows nothing rather than an error.
      if (
        problem instanceof DirectError &&
        (problem.code === UNAVAILABLE || problem.code === 'unreachable')
      )
        setLoad({ status: 'none' })
      else
        setLoad({
          status: 'failed',
          message: problemMessage(problem, 'What brands owe you could not be loaded.'),
        })
    }
  }, [calls])
  useEffect(() => {
    void read()
  }, [read])
  return {
    load,
    retry: read,
    api: calls,
    adopt: (data: CreatorDirect) => setLoad({ status: 'ready', data }),
  }
}

const tones: Record<DirectPayment['status'], PillTone> = {
  sent: 'info',
  confirmed: 'positive',
  reported: 'warning',
  voided: 'negative',
}

/** The Earnings part: one row per brand, then the payments they recorded. */
export function PaidByBrand({ direct }: { direct: ReturnType<typeof useCreatorDirect> }) {
  const { load, retry, api, adopt } = direct
  const [reporting, setReporting] = useState<DirectPayment | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const [said, setSaid] = useState<{ tone: 'done' | 'problem'; text: string }>()

  if (load.status === 'loading' || load.status === 'none') return null
  if (load.status === 'failed')
    return (
      <div className="mc-panel pa-failed" role="alert">
        <TriangleAlert size={18} aria-hidden="true" />
        <div>
          <h2>Payments from brands did not load</h2>
          <p className="mc-muted">{load.message}</p>
        </div>
        <button type="button" className="mc-btn mc-btn-secondary" onClick={() => void retry()}>
          Try again
        </button>
      </div>
    )
  const { programs, payments, details } = load.data
  if (programs.length === 0 && payments.length === 0) return null

  const confirm = async (payment: DirectPayment) => {
    if (busy) return
    setBusy(payment.id)
    setSaid(undefined)
    try {
      adopt(await api.respond(payment.id, 'confirm'))
      setSaid({
        tone: 'done',
        text: `Thanks. ${formatMoney(payment.amount_minor, payment.currency)} from ${payment.program_name} is marked as received.`,
      })
    } catch (problem) {
      setSaid({ tone: 'problem', text: problemMessage(problem, 'That was not saved. Try again.') })
      if (problem instanceof DirectError && problem.code === 'not_answerable') void retry()
    } finally {
      setBusy(null)
    }
  }

  return (
    <Panel
      id="pa-direct-title"
      title="Paid by the brand"
      description="These brands pay you themselves, not KissMyApps. What you earn in a month is due by the 15th of the next month."
      className="pa-direct"
    >
      {!details && (
        <p className="pa-direct-ask">
          <strong>Add your payment details</strong> so these brands know where to pay you.{' '}
          <a className="mc-link" href="#account">
            Add them in Account
          </a>
        </p>
      )}
      <ul className="pa-direct-programs">
        {programs.map((program) => (
          <li
            key={program.program_id}
            className={program.overdue_minor > 0 ? 'is-late' : undefined}
          >
            <div className="pa-direct-who">
              <strong>{payer(program)}</strong>
              <span className="mc-sub">{owedLine(program)}</span>
            </div>
            <dl className="pa-direct-figures mc-num">
              <div>
                <dt>Owed to you</dt>
                <dd>{formatMoney(program.owed_minor, program.currency)}</dd>
              </div>
              <div>
                <dt>Paid</dt>
                <dd>{formatMoney(program.paid_minor, program.currency)}</dd>
              </div>
              {program.pending_minor > 0 && (
                <div>
                  <dt>In hold</dt>
                  <dd>{formatMoney(program.pending_minor, program.currency)}</dd>
                </div>
              )}
            </dl>
          </li>
        ))}
      </ul>

      {said && (
        <p className={said.tone === 'done' ? 'pa-direct-said' : 'mc-error-note'} role="status">
          {said.tone === 'done' ? (
            <CircleCheck size={16} aria-hidden="true" />
          ) : (
            <TriangleAlert size={16} aria-hidden="true" />
          )}
          <span>{said.text}</span>
        </p>
      )}

      {payments.length > 0 && (
        <table className="mc-table pa-direct-payments">
          <caption className="sr-only">Payments brands recorded</caption>
          <thead>
            <tr>
              <th scope="col">Payment</th>
              <th scope="col" className="mc-num-col">
                Amount
              </th>
              <th scope="col">Status</th>
              <th scope="col" className="is-action">
                <span className="sr-only">Answer</span>
              </th>
            </tr>
          </thead>
          <tbody>
            {payments.map((payment) => (
              <tr key={payment.id}>
                <td>
                  <strong>{payment.program_name}</strong>
                  <span className="mc-sub">
                    {[
                      methodNames[payment.method],
                      payment.reference,
                      `sent ${formatPaidOn(payment.paid_on)}`,
                    ]
                      .filter(Boolean)
                      .join(' · ')}
                  </span>
                  {payment.note && <span className="mc-sub">“{payment.note}”</span>}
                </td>
                <td className="mc-num-col mc-num" data-label="Amount">
                  {formatMoney(payment.amount_minor, payment.currency)}
                </td>
                <td data-label="Status">
                  <Pill tone={tones[payment.status]}>{statusNames[payment.status]}</Pill>
                  {payment.status === 'reported' && (
                    <span className="mc-sub">KissMyApps is looking into it</span>
                  )}
                  {payment.status === 'voided' && (
                    <span className="mc-sub">It is owed to you again</span>
                  )}
                  {payment.status === 'sent' && payment.reviewed_at && (
                    <span className="mc-sub">
                      KissMyApps checked it{payment.review_note ? `: ${payment.review_note}` : ''}
                    </span>
                  )}
                </td>
                <td className="is-action">
                  <div className="pa-direct-answer">
                    {payment.can_confirm && (
                      <button
                        type="button"
                        className="mc-btn mc-btn-secondary"
                        aria-label={`It arrived: ${formatMoney(payment.amount_minor, payment.currency)} from ${payment.program_name}`}
                        disabled={busy !== null}
                        onClick={() => void confirm(payment)}
                      >
                        {busy === payment.id ? (
                          <LoaderCircle size={16} className="mc-spin" aria-hidden="true" />
                        ) : null}
                        It arrived
                      </button>
                    )}
                    {payment.can_report && (
                      <button
                        type="button"
                        className="mc-btn mc-btn-quiet"
                        aria-label={`It did not arrive: ${formatMoney(payment.amount_minor, payment.currency)} from ${payment.program_name}`}
                        disabled={busy !== null}
                        onClick={() => setReporting(payment)}
                      >
                        It did not arrive
                      </button>
                    )}
                  </div>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      )}

      <ReportDialog
        payment={reporting}
        api={api}
        onClose={() => setReporting(null)}
        onDone={(data) => {
          adopt(data)
          setReporting(null)
          setSaid({
            tone: 'done',
            text: 'Thanks. KissMyApps will look into it and tell you what it finds.',
          })
        }}
      />
    </Panel>
  )
}

function ReportDialog({
  payment,
  api,
  onClose,
  onDone,
}: {
  payment: DirectPayment | null
  api: CreatorDirectApi
  onClose: () => void
  onDone: (data: CreatorDirect) => void
}) {
  const [note, setNote] = useState('')
  const [error, setError] = useState<string>()
  const [busy, setBusy] = useState(false)
  useEffect(() => {
    setNote('')
    setError(undefined)
  }, [payment])

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (!payment || busy) return
    if (!note.trim()) {
      setError('Say what happened, like the account you checked.')
      return
    }
    setBusy(true)
    try {
      onDone(await api.respond(payment.id, 'report', note))
    } catch (problem) {
      setError(problemMessage(problem, 'That was not sent. Try again.'))
    } finally {
      setBusy(false)
    }
  }

  return (
    <Dialog
      open={Boolean(payment)}
      onOpenChange={(open) => !open && !busy && onClose()}
      title="The payment did not arrive"
      description={
        payment
          ? `${payment.program_name} says it sent you ${formatMoney(payment.amount_minor, payment.currency)} on ${formatPaidOn(payment.paid_on)}. KissMyApps looks into every report and tells you both what it finds.`
          : ''
      }
    >
      <form className="mc-form-stack" onSubmit={(event) => void submit(event)} noValidate>
        <Field label="What happened" error={error}>
          {(props) => (
            <textarea
              {...props}
              rows={3}
              maxLength={REPORT_MAX}
              value={note}
              onChange={(event) => {
                setNote(event.target.value)
                setError(undefined)
              }}
            />
          )}
        </Field>
        <div className="mc-form-actions">
          <button type="button" className="mc-btn mc-btn-quiet" disabled={busy} onClick={onClose}>
            Cancel
          </button>
          <button type="submit" className="mc-btn mc-btn-primary" disabled={busy}>
            {busy ? (
              <>
                <LoaderCircle size={16} className="mc-spin" aria-hidden="true" />
                Sending
              </>
            ) : (
              'Send report'
            )}
          </button>
        </div>
      </form>
    </Dialog>
  )
}

/** The Account part: where brands that pay the creator themselves should send the money. */
export function PaymentDetailsPanel({ direct }: { direct: ReturnType<typeof useCreatorDirect> }) {
  const { load, api, adopt } = direct
  const saved = load.status === 'ready' ? load.data.details : null
  const [method, setMethod] = useState<PaymentMethod>('bank_transfer')
  const [details, setDetails] = useState('')
  const [error, setError] = useState<string>()
  const [said, setSaid] = useState<string>()
  const [busy, setBusy] = useState(false)

  // The form starts from what is saved, each time that changes.
  useEffect(() => {
    setMethod(saved?.method ?? 'bank_transfer')
    setDetails(saved?.details ?? '')
  }, [saved])

  if (load.status !== 'ready') return null
  const { programs } = load.data
  const dirty =
    method !== (saved?.method ?? 'bank_transfer') || details.trim() !== (saved?.details ?? '')

  const store = async (next: PaymentDetails | null) => {
    setBusy(true)
    setError(undefined)
    setSaid(undefined)
    try {
      const stored = await api.saveDetails(next && { method: next.method, details: next.details })
      adopt({ ...load.data, details: stored })
      setSaid(stored ? 'Payment details saved.' : 'Payment details removed.')
    } catch (problem) {
      setError(problemMessage(problem, 'Your payment details were not saved. Try again.'))
    } finally {
      setBusy(false)
    }
  }

  const submit = (event: FormEvent) => {
    event.preventDefault()
    if (busy) return
    if (!details.trim()) {
      setError('Enter where brands should pay you.')
      return
    }
    void store({ method, details: details.trim(), updated_at: null })
  }

  return (
    <Panel
      id="pa-paydetails-title"
      title="Payment details"
      description={
        programs.length
          ? 'Where brands that pay you themselves send your money. Only those brands see this.'
          : 'Some brands pay creators themselves instead of through KissMyApps. If you join one, it sends your money here. Only those brands see this.'
      }
    >
      <form className="mc-form-stack pa-paydetails" onSubmit={submit} noValidate>
        <Select
          label="How to pay you"
          value={method}
          options={PAYMENT_METHODS.map((value) => ({ value, label: methodNames[value] }))}
          onChange={(value) => {
            setMethod(value)
            setSaid(undefined)
          }}
        />
        <Field label="Details" hint={methodHints[method]} error={error}>
          {(props) => (
            <textarea
              {...props}
              rows={3}
              maxLength={DETAILS_MAX}
              value={details}
              onChange={(event) => {
                setDetails(event.target.value)
                setError(undefined)
                setSaid(undefined)
              }}
            />
          )}
        </Field>
        {said && (
          <p className="pa-direct-said" role="status">
            <CircleCheck size={16} aria-hidden="true" />
            <span>{said}</span>
          </p>
        )}
        <div className="mc-form-actions">
          {saved && (
            <button
              type="button"
              className="mc-btn mc-btn-quiet"
              disabled={busy}
              onClick={() => void store(null)}
            >
              Remove
            </button>
          )}
          <button type="submit" className="mc-btn mc-btn-primary" disabled={busy || !dirty}>
            {busy ? (
              <>
                <LoaderCircle size={16} className="mc-spin" aria-hidden="true" />
                Saving
              </>
            ) : (
              'Save'
            )}
          </button>
        </div>
      </form>
    </Panel>
  )
}
