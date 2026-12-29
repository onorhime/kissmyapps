import { useCallback, useEffect, useRef, useState } from 'react'
import type { FormEvent } from 'react'
import { CircleCheck, LoaderCircle, TriangleAlert } from 'lucide-react'
import { formatAmount, feePercent } from '../balance'
import {
  amountMinor,
  describeProblem,
  direct,
  formatPaidOn,
  lastDay,
  methodNames,
  minorToTyped,
  NOTE_MAX,
  PAYMENT_METHODS,
  payFieldMessages,
  REFERENCE_MAX,
  standing,
  statusNames,
  statusTones,
  today,
  UNAVAILABLE,
  withdrawable,
} from '../direct'
import type {
  DirectCreator,
  DirectPayment,
  DirectProblem,
  DirectRules,
  DirectState,
  PayField,
  PaymentMethod,
} from '../direct'
import { href } from '../routes'
import { useStore } from '../store'
import { CopyButton, Dialog, Field, PageHeader, Pill, Select, Skeleton } from '../ui/Primitives'

const PROGRAM = href({ name: 'program' })
const BALANCE = href({ name: 'balance' })

type Notice = { tone: 'done'; message: string } | { tone: 'problem'; problem: DirectProblem }

export function PaymentsScreen() {
  const { workspace } = useStore()
  return workspace ? <PaymentsPage workspaceId={workspace.id} /> : null
}

function PaymentsPage({ workspaceId }: { workspaceId: string }) {
  const { signOut } = useStore()
  const [state, setState] = useState<DirectState>()
  const [loadProblem, setLoadProblem] = useState<DirectProblem>()
  const [unavailable, setUnavailable] = useState(false)
  const [paying, setPaying] = useState<DirectCreator | null>(null)
  const [taking, setTaking] = useState<DirectPayment | null>(null)
  const [notice, setNotice] = useState<Notice>()
  const latest = useRef(0)

  const load = useCallback(async () => {
    const run = ++latest.current
    try {
      const next = await direct.get(workspaceId)
      if (run !== latest.current) return
      setState(next)
      setLoadProblem(undefined)
    } catch (problem) {
      if (run !== latest.current) return
      const described = describeProblem(problem, 'load')
      setUnavailable(described.code === UNAVAILABLE)
      setLoadProblem(described.code === UNAVAILABLE ? undefined : described)
    }
  }, [workspaceId])

  useEffect(() => {
    void load()
  }, [load])

  const done = (message: string) => {
    setNotice({ tone: 'done', message })
    void load()
  }

  let body
  if (unavailable)
    body = (
      <section className="mc-panel mc-pay-none">
        <p>Paying creators yourself is not available yet.</p>
      </section>
    )
  else if (loadProblem && !state)
    body = (
      <p className="mc-error-note" role="alert">
        <TriangleAlert size={16} aria-hidden="true" />
        <span>{loadProblem.message}</span>
        {loadProblem.recovery === 'retry' && (
          <button type="button" className="mc-text-btn" onClick={() => void load()}>
            Retry
          </button>
        )}
        {loadProblem.recovery === 'sign-in' && (
          <button type="button" className="mc-text-btn" onClick={() => void signOut()}>
            Sign in again
          </button>
        )}
      </p>
    )
  else if (!state) body = <Loading />
  else if (!state.program)
    body = (
      <section className="mc-panel mc-pay-none">
        <p>
          You have no program yet.{' '}
          <a className="mc-link" href={PROGRAM}>
            Create your program
          </a>
        </p>
      </section>
    )
  else if (state.program.payout_method !== 'merchant_direct')
    body = <ByBalance enabled={state.enabled} published={state.program.status !== 'draft'} />
  else
    body = (
      <>
        <Standing state={state} />
        <Summary state={state} />
        {notice && <NoticeLine notice={notice} onSignIn={() => void signOut()} />}
        <Creators state={state} onPay={setPaying} />
        <Payments state={state} onTakeBack={setTaking} />
      </>
    )

  const currency = state?.program?.currency ?? 'USD'
  return (
    <div className="mc-page mc-pay">
      <PageHeader
        title="Payments"
        description="What you owe the creators you pay yourself, and the payments you made."
      />
      {body}
      {state && (
        <PayDialog
          workspaceId={workspaceId}
          creator={paying}
          rules={state.rules}
          currency={currency}
          onClose={() => setPaying(null)}
          onDone={(message) => {
            setPaying(null)
            done(message)
          }}
          onSignIn={() => void signOut()}
        />
      )}
      <TakeBackDialog
        workspaceId={workspaceId}
        payment={taking}
        onClose={() => setTaking(null)}
        onDone={(message) => {
          setTaking(null)
          done(message)
        }}
        onProblem={(problem) => {
          setTaking(null)
          setNotice({ tone: 'problem', problem })
          if (problem.recovery === 'reload') void load()
        }}
      />
    </div>
  )
}

function Loading() {
  return (
    <div className="mc-pay-loading" role="status" aria-label="Loading your creator payments">
      <section className="mc-bal-summary">
        <dl>
          {[0, 1, 2, 3].map((key) => (
            <div key={key} className={key === 0 ? 'mc-bal-figure is-lead' : 'mc-bal-figure'}>
              <dt>
                <Skeleton width={90} />
              </dt>
              <dd>
                <Skeleton width={110} height={28} />
              </dd>
            </div>
          ))}
        </dl>
      </section>
      <section className="mc-panel">
        <Skeleton width="40%" />
        <Skeleton width="70%" />
        <Skeleton width="55%" />
      </section>
    </div>
  )
}

/** A program KissMyApps pays: nothing to record here, and where the choice is made. */
function ByBalance({ enabled, published }: { enabled: boolean; published: boolean }) {
  return (
    <section className="mc-panel mc-pay-none">
      <h2>KissMyApps pays your creators</h2>
      <p>
        Creators in your program are paid from your{' '}
        <a className="mc-link" href={BALANCE}>
          program balance
        </a>
        , so there is nothing to record here.
      </p>
      {enabled && !published && (
        <p>
          To pay creators yourself instead, choose it under “Who pays creators” on the{' '}
          <a className="mc-link" href={PROGRAM}>
            Program
          </a>{' '}
          page before you publish.
        </p>
      )}
    </section>
  )
}

/** What needs doing now: a payment that is late, or a fee that is unpaid, and what it did. */
function Standing({ state }: { state: DirectState }) {
  const program = state.program!
  const totals = state.totals
  const currency = program.currency
  const late = state.creators.filter((creator) => creator.overdue_minor > 0)
  const reported = state.payments.filter((payment) => payment.status === 'reported')
  const paused = program.status === 'paused'
  if (!late.length && !reported.length && program.pause_reason !== 'fee_unpaid') return null
  return (
    <div className="mc-bal-alert" role="status">
      <div className="mc-bal-alert-text">
        {late.length > 0 && totals && (
          <p className="mc-num">
            <strong>
              {formatAmount(totals.overdue_minor, currency)} is overdue to{' '}
              {late.length === 1 ? late[0].name : `${late.length} creators`}.
            </strong>{' '}
            {paused && program.pause_reason === 'payment_overdue'
              ? 'Your program is paused, so creators earn nothing new. Pay them, record it below, and it goes live again.'
              : 'Pay them and record it below. While a payment is late, your program is paused.'}
          </p>
        )}
        {program.pause_reason === 'fee_unpaid' && (
          <p>
            <strong>Your program is paused.</strong> The monthly KissMyApps fee could not be charged
            to your card. <a href={BALANCE}>Update your card</a> and it goes live again.
          </p>
        )}
        {reported.length > 0 && (
          <p>
            {reported.length === 1
              ? `${reported[0].creator_name} says a payment did not arrive.`
              : `${reported.length} payments were reported as not received.`}{' '}
            KissMyApps looks at every report. Until then the payment still counts as paid.
          </p>
        )}
      </div>
    </div>
  )
}

function Summary({ state }: { state: DirectState }) {
  const totals = state.totals
  const rules = state.rules
  const currency = state.program!.currency
  if (!totals) return null
  const fee = feePercent(rules?.fee_bps ?? null)
  const overdue = totals.overdue_minor > 0
  const figures = [
    overdue
      ? { label: 'Overdue', value: totals.overdue_minor, about: 'Past its deadline' }
      : {
          label: 'Due',
          value: totals.due_minor,
          about: state.next_deadline ? `By ${lastDay(state.next_deadline)}` : 'By the 15th',
        },
    { label: 'In their hold', value: totals.pending_minor, about: 'Not owed yet' },
    { label: 'Paid so far', value: totals.paid_minor, about: 'What you recorded' },
  ]
  return (
    <section className="mc-bal-summary" aria-label="What you owe creators">
      <dl>
        <div className="mc-bal-figure is-lead">
          <dt>Owed to creators</dt>
          <dd className="mc-bal-value mc-num">{formatAmount(totals.owed_minor, currency)}</dd>
          <dd className="mc-bal-about">Approved and not paid yet</dd>
        </div>
        {figures.map((figure) => (
          <div className="mc-bal-figure" key={figure.label}>
            <dt>{figure.label}</dt>
            <dd
              className={
                figure.label === 'Overdue'
                  ? 'mc-bal-value mc-num is-negative'
                  : 'mc-bal-value mc-num'
              }
            >
              {formatAmount(figure.value, currency)}
            </dd>
            <dd className="mc-bal-about">{figure.about}</dd>
          </div>
        ))}
      </dl>
      <p className="mc-bal-rule">
        Rewards approved in a month are due by the 15th of the next month.
        {rules && rules.minimum_payout_minor > 0
          ? ` Under ${formatAmount(rules.minimum_payout_minor, currency)}, a creator still in the program is carried to the next month.`
          : ''}{' '}
        You pay creators yourself and record it here.
        {fee ? ` KissMyApps charges ${fee} of approved rewards to your card each month.` : ''}
      </p>
    </section>
  )
}

function NoticeLine({ notice, onSignIn }: { notice: Notice; onSignIn: () => void }) {
  if (notice.tone === 'done')
    return (
      <p className="mc-pay-said" role="status">
        <CircleCheck size={16} aria-hidden="true" />
        <span>{notice.message}</span>
      </p>
    )
  return (
    <p className="mc-error-note" role="alert">
      <TriangleAlert size={16} aria-hidden="true" />
      <span>{notice.problem.message}</span>
      {notice.problem.recovery === 'sign-in' && (
        <button type="button" className="mc-text-btn" onClick={onSignIn}>
          Sign in again
        </button>
      )}
    </p>
  )
}

function Creators({
  state,
  onPay,
}: {
  state: DirectState
  onPay: (creator: DirectCreator) => void
}) {
  const currency = state.program!.currency
  return (
    <section className="mc-panel mc-panel-flush" aria-labelledby="mc-pay-creators">
      <div className="mc-panel-head is-padded">
        <div>
          <h2 id="mc-pay-creators">Creators</h2>
          <p>Pay each creator where they asked, then record it.</p>
        </div>
      </div>
      {state.creators.length === 0 ? (
        <p className="mc-empty-line mc-pay-empty">
          No creator has earned a reward yet. When one does, what you owe them shows here.
        </p>
      ) : (
        <table className="mc-table mc-pay-creators">
          <thead>
            <tr>
              <th scope="col">Creator</th>
              <th scope="col" className="mc-num-col">
                Owed
              </th>
              <th scope="col">Status</th>
              <th scope="col">Pay to</th>
              {state.can_manage && (
                <th scope="col" className="is-action">
                  <span className="sr-only">Record a payment</span>
                </th>
              )}
            </tr>
          </thead>
          <tbody>
            {state.creators.map((creator) => {
              const stands = standing(creator, state.rules, currency)
              return (
                <tr key={creator.affiliate_id}>
                  <td>
                    <strong>{creator.name}</strong>
                    <span className="mc-sub">
                      {[
                        creator.member_status && creator.member_status !== 'active'
                          ? 'Left the program'
                          : null,
                        creator.last_paid_on
                          ? `Last paid ${formatPaidOn(creator.last_paid_on)}`
                          : 'Not paid yet',
                      ]
                        .filter(Boolean)
                        .join(' · ')}
                    </span>
                  </td>
                  <td className="mc-num-col mc-num" data-label="Owed">
                    {formatAmount(creator.owed_minor, currency)}
                    {creator.pending_minor > 0 && (
                      <span className="mc-sub">
                        +{formatAmount(creator.pending_minor, currency)} in hold
                      </span>
                    )}
                  </td>
                  <td data-label="Status">
                    <Pill tone={stands.tone}>{stands.label}</Pill>
                    {creator.reported > 0 && (
                      <span className="mc-sub">
                        {creator.reported === 1
                          ? '1 payment reported'
                          : `${creator.reported} payments reported`}
                      </span>
                    )}
                  </td>
                  <td data-label="Pay to" className="mc-pay-to">
                    <PayTo creator={creator} canManage={state.can_manage} />
                  </td>
                  {state.can_manage && (
                    <td className="is-action">
                      <button
                        type="button"
                        className="mc-btn mc-btn-secondary"
                        aria-label={`Record payment to ${creator.name}`}
                        disabled={creator.owed_minor === 0}
                        onClick={() => onPay(creator)}
                      >
                        Record payment
                      </button>
                    </td>
                  )}
                </tr>
              )
            })}
          </tbody>
        </table>
      )}
    </section>
  )
}

function PayTo({ creator, canManage }: { creator: DirectCreator; canManage: boolean }) {
  if (!canManage) return <span className="mc-muted">Owners and admins see this</span>
  const details = creator.payment_details
  if (!details) return <span className="mc-muted">Not added yet. Ask the creator.</span>
  return (
    <span className="mc-pay-details">
      <span className="mc-sub">{methodNames[details.method]}</span>
      <span className="mc-pay-details-text">{details.details}</span>
    </span>
  )
}

function Payments({
  state,
  onTakeBack,
}: {
  state: DirectState
  onTakeBack: (payment: DirectPayment) => void
}) {
  return (
    <section className="mc-panel mc-panel-flush" aria-labelledby="mc-pay-history">
      <div className="mc-panel-head is-padded">
        <div>
          <h2 id="mc-pay-history">Payments you recorded</h2>
          <p>Each creator is asked to confirm a payment once it arrives.</p>
        </div>
      </div>
      {state.payments.length === 0 ? (
        <p className="mc-empty-line mc-pay-empty">No payments recorded yet.</p>
      ) : (
        <table className="mc-table mc-pay-history">
          <thead>
            <tr>
              <th scope="col">Creator</th>
              <th scope="col" className="mc-num-col">
                Amount
              </th>
              <th scope="col">How</th>
              <th scope="col">Status</th>
              {state.can_manage && (
                <th scope="col" className="is-action">
                  <span className="sr-only">Take back</span>
                </th>
              )}
            </tr>
          </thead>
          <tbody>
            {state.payments.map((payment) => (
              <tr
                key={payment.id}
                className={payment.status === 'withdrawn' ? 'is-gone' : undefined}
              >
                <td>
                  <strong>{payment.creator_name}</strong>
                  <span className="mc-sub mc-num">Paid {formatPaidOn(payment.paid_on)}</span>
                </td>
                <td className="mc-num-col mc-num" data-label="Amount">
                  {formatAmount(payment.amount_minor, payment.currency)}
                </td>
                <td data-label="How">
                  {methodNames[payment.method]}
                  {payment.reference && <span className="mc-sub">{payment.reference}</span>}
                </td>
                <td data-label="Status" className="mc-pay-state">
                  <Pill tone={statusTones[payment.status]}>{statusNames[payment.status]}</Pill>
                  {payment.status === 'reported' && payment.report_note && (
                    <span className="mc-sub">“{payment.report_note}”</span>
                  )}
                  {payment.status === 'voided' && (
                    <span className="mc-sub">
                      KissMyApps found it was not paid
                      {payment.review_note ? `: ${payment.review_note}` : ''}. It is owed again.
                    </span>
                  )}
                  {payment.status === 'sent' && payment.reviewed_at && (
                    <span className="mc-sub">KissMyApps kept it as paid</span>
                  )}
                </td>
                {state.can_manage && (
                  <td className="is-action">
                    {withdrawable(payment) && (
                      <button
                        type="button"
                        className="mc-btn mc-btn-quiet"
                        aria-label={`Take back ${formatAmount(payment.amount_minor, payment.currency)} to ${payment.creator_name}`}
                        onClick={() => onTakeBack(payment)}
                      >
                        Take back
                      </button>
                    )}
                  </td>
                )}
              </tr>
            ))}
          </tbody>
        </table>
      )}
    </section>
  )
}

interface PayForm {
  amount: string
  paidOn: string
  method: PaymentMethod
  reference: string
  note: string
}

function PayDialog({
  workspaceId,
  creator,
  rules,
  currency,
  onClose,
  onDone,
  onSignIn,
}: {
  workspaceId: string
  creator: DirectCreator | null
  rules: DirectRules | null
  currency: string
  onClose: () => void
  onDone: (message: string) => void
  onSignIn: () => void
}) {
  const [form, setForm] = useState<PayForm>()
  const [errors, setErrors] = useState<Partial<Record<PayField, string>>>({})
  const [problem, setProblem] = useState<DirectProblem>()
  const [busy, setBusy] = useState(false)
  const sending = useRef(false)

  // Each creator opens a new form, filled with what they are owed and how they asked to be paid.
  useEffect(() => {
    if (!creator) return
    setForm({
      amount: minorToTyped(creator.due_minor || creator.owed_minor),
      paidOn: today(),
      method: creator.payment_details?.method ?? 'bank_transfer',
      reference: '',
      note: '',
    })
    setErrors({})
    setProblem(undefined)
  }, [creator])

  const set = <K extends keyof PayForm>(key: K, value: PayForm[K], field?: PayField) => {
    setForm((current) => current && { ...current, [key]: value })
    if (field) setErrors(({ [field]: _gone, ...rest }) => rest)
  }

  const submit = async (event: FormEvent) => {
    event.preventDefault()
    if (!creator || !form || sending.current) return
    const amount = amountMinor(form.amount)
    const next: Partial<Record<PayField, string>> = {}
    if (amount === null) next.amount = payFieldMessages.amount
    else if (amount > creator.owed_minor)
      next.amount = `You owe ${creator.name} ${formatAmount(creator.owed_minor, currency)}. Enter up to that.`
    if (!/^\d{4}-\d{2}-\d{2}$/.test(form.paidOn) || form.paidOn > today())
      next.paidOn = payFieldMessages.paidOn
    if (form.reference.trim().length > REFERENCE_MAX) next.reference = payFieldMessages.reference
    if (form.note.trim().length > NOTE_MAX) next.note = payFieldMessages.note
    setErrors(next)
    if (Object.keys(next).length || amount === null) return
    sending.current = true
    setBusy(true)
    setProblem(undefined)
    try {
      await direct.pay(workspaceId, {
        affiliateId: creator.affiliate_id,
        amountMinor: amount,
        paidOn: form.paidOn,
        method: form.method,
        reference: form.reference,
        note: form.note,
      })
      onDone(
        `Payment of ${formatAmount(amount, currency)} to ${creator.name} recorded. ${creator.name} is asked to confirm it arrived.`,
      )
    } catch (failure) {
      const described = describeProblem(failure, 'pay')
      if (described.field) setErrors({ [described.field]: described.message })
      else setProblem(described)
    } finally {
      sending.current = false
      setBusy(false)
    }
  }

  const details = creator?.payment_details
  return (
    <Dialog
      open={Boolean(creator)}
      onOpenChange={(open) => !open && !busy && onClose()}
      title={creator ? `Record a payment to ${creator.name}` : 'Record a payment'}
      description="Pay the creator first, outside KissMyApps. Then record what you sent."
    >
      {creator && form && (
        <form
          className="mc-form-stack mc-pay-form"
          onSubmit={(event) => void submit(event)}
          noValidate
        >
          <div className="mc-pay-owed mc-num">
            <span>
              Owed <strong>{formatAmount(creator.owed_minor, currency)}</strong>
            </span>
            {creator.due_minor > 0 && creator.due_by && (
              <span>
                {formatAmount(creator.due_minor, currency)} due by {lastDay(creator.due_by)}
              </span>
            )}
            {creator.due_minor === 0 && rules && creator.owed_minor > 0 && (
              <span>Under the minimum, so not due yet</span>
            )}
          </div>
          {details ? (
            <div className="mc-pay-where">
              <div>
                <span className="mc-sub">{methodNames[details.method]}</span>
                <p className="mc-pay-details-text">{details.details}</p>
              </div>
              <CopyButton value={details.details} label="payment details" compact />
            </div>
          ) : (
            <p className="mc-pay-where is-missing">
              {creator.name} has not added payment details yet. Ask them where to send it.
            </p>
          )}
          <Field label="Amount paid" error={errors.amount}>
            {(props) => (
              <span
                className={[
                  'mc-bal-money',
                  currency === 'USD' ? 'is-prefix' : '',
                  errors.amount ? 'has-error' : '',
                ].join(' ')}
              >
                {currency === 'USD' && <span aria-hidden="true">$</span>}
                <input
                  {...props}
                  inputMode="decimal"
                  autoComplete="off"
                  value={form.amount}
                  onChange={(event) => set('amount', event.target.value, 'amount')}
                />
              </span>
            )}
          </Field>
          <div className="mc-pay-pair">
            <Field label="Day you paid" error={errors.paidOn}>
              {(props) => (
                <input
                  {...props}
                  type="date"
                  max={today()}
                  value={form.paidOn}
                  onChange={(event) => set('paidOn', event.target.value, 'paidOn')}
                />
              )}
            </Field>
            <div className={errors.method ? 'mc-field has-error' : 'mc-field'}>
              <Select
                label="How you paid"
                value={form.method}
                options={PAYMENT_METHODS.map((value) => ({ value, label: methodNames[value] }))}
                onChange={(value) => set('method', value, 'method')}
              />
              {errors.method && <p className="mc-field-error">{errors.method}</p>}
            </div>
          </div>
          <Field
            label="Reference (optional)"
            hint="The transfer number, so the creator can find it."
            error={errors.reference}
          >
            {(props) => (
              <input
                {...props}
                autoComplete="off"
                maxLength={REFERENCE_MAX}
                value={form.reference}
                onChange={(event) => set('reference', event.target.value, 'reference')}
              />
            )}
          </Field>
          <Field label="Note to the creator (optional)" error={errors.note}>
            {(props) => (
              <textarea
                {...props}
                rows={2}
                maxLength={NOTE_MAX}
                value={form.note}
                onChange={(event) => set('note', event.target.value, 'note')}
              />
            )}
          </Field>
          {problem && (
            <p className="mc-error-note" role="alert">
              <TriangleAlert size={16} aria-hidden="true" />
              <span>{problem.message}</span>
              {problem.recovery === 'sign-in' && (
                <button type="button" className="mc-text-btn" onClick={onSignIn}>
                  Sign in again
                </button>
              )}
            </p>
          )}
          <div className="mc-form-actions">
            <button type="button" className="mc-btn mc-btn-quiet" disabled={busy} onClick={onClose}>
              Cancel
            </button>
            <button type="submit" className="mc-btn mc-btn-primary" disabled={busy}>
              {busy ? (
                <>
                  <LoaderCircle size={16} className="mc-spin" aria-hidden="true" />
                  Recording
                </>
              ) : (
                'Record payment'
              )}
            </button>
          </div>
        </form>
      )}
    </Dialog>
  )
}

function TakeBackDialog({
  workspaceId,
  payment,
  onClose,
  onDone,
  onProblem,
}: {
  workspaceId: string
  payment: DirectPayment | null
  onClose: () => void
  onDone: (message: string) => void
  onProblem: (problem: DirectProblem) => void
}) {
  const [busy, setBusy] = useState(false)
  const take = async () => {
    if (!payment || busy) return
    setBusy(true)
    try {
      await direct.withdraw(workspaceId, payment.id)
      onDone(
        `The payment of ${formatAmount(payment.amount_minor, payment.currency)} to ${payment.creator_name} was taken back. It is owed again.`,
      )
    } catch (failure) {
      onProblem(describeProblem(failure, 'withdraw'))
    } finally {
      setBusy(false)
    }
  }
  return (
    <Dialog
      open={Boolean(payment)}
      onOpenChange={(open) => !open && !busy && onClose()}
      title="Take back this payment?"
      description={
        payment
          ? `${formatAmount(payment.amount_minor, payment.currency)} to ${payment.creator_name} on ${formatPaidOn(payment.paid_on)} will no longer count as paid, and ${payment.creator_name} is told.`
          : ''
      }
    >
      <div className="mc-form-actions">
        <button type="button" className="mc-btn mc-btn-quiet" disabled={busy} onClick={onClose}>
          Keep it
        </button>
        <button
          type="button"
          className="mc-btn mc-btn-primary"
          disabled={busy}
          onClick={() => void take()}
        >
          {busy ? (
            <>
              <LoaderCircle size={16} className="mc-spin" aria-hidden="true" />
              Taking back
            </>
          ) : (
            'Take back payment'
          )}
        </button>
      </div>
    </Dialog>
  )
}
