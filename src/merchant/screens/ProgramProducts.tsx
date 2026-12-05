import { useEffect, useId, useRef } from 'react'
import { Plus, X } from 'lucide-react'
import { MAX_PRODUCTS, productField, productRateLine, productsFromRows } from '../programs'
import type { DraftErrors, ProductPart, ProductRow } from '../programs'
import { Segmented } from '../ui/Primitives'

const parts: ProductPart[] = ['name', 'codes', 'amount', 'months']

/**
 * The products of a program that pays each product at its own rate: up to 10 rows of a name,
 * the codes that recognise its sales, and its commission. The captions show on every row: a
 * product's fields are not a table, and a merchant reads one product at a time.
 */
export function ProductFields({
  rows,
  currency,
  errors,
  editable,
  onRow,
  onAdd,
  onRemove,
}: {
  rows: ProductRow[]
  currency: string
  errors: DraftErrors
  editable: boolean
  onRow: (index: number, patch: Partial<ProductRow>) => void
  onAdd: () => void
  onRemove: (index: number) => void
}) {
  const id = useId()
  const list = useRef<HTMLDivElement>(null)
  const add = useRef<HTMLButtonElement>(null)
  const moved = useRef<'added' | 'removed' | null>(null)
  const dollars = currency === 'USD'
  const listErrorId = `${id}-list-error`

  // The control that was pressed is gone or has moved, so focus goes where the work continues.
  useEffect(() => {
    if (moved.current === 'added')
      list.current?.querySelector<HTMLElement>('.mc-pgp-item:last-child input')?.focus()
    else if (moved.current === 'removed') add.current?.focus()
    moved.current = null
  }, [rows.length])

  return (
    <>
      <p className="mc-prog-about">
        A sale earns the rate of the product it names. Tag your Stripe payments with{' '}
        <code className="mc-mono">kma_offer</code> next to{' '}
        <code className="mc-mono">kma_click</code>, or list the Stripe price or product IDs, or the
        App Store product IDs. Sales of anything else earn nothing.
      </p>
      <div className="mc-pgp-list" ref={list}>
        {rows.map((row, index) => {
          const number = index + 1
          const found = parts.flatMap((part) => {
            const message = errors[productField(index, part)]
            return message ? [{ part, message, id: `${id}-${index}-${part}-error` }] : []
          })
          const errorId = (part: ProductPart) => found.find((error) => error.part === part)?.id
          const listError = index === 0 && errors.products && found.length === 0
          const fieldClass = (part: ProductPart, name: string) =>
            errorId(part) ? `mc-field ${name} has-error` : `mc-field ${name}`
          const rate = productsFromRows([row])[0]
          const line = rate ? productRateLine(rate, currency) : null
          const empty = !row.name.trim() && !row.codes.trim()
          return (
            <div
              key={index}
              className={found.length || listError ? 'mc-pgp-item has-error' : 'mc-pgp-item'}
              role="group"
              aria-label={`Product ${number}`}
            >
              <div className={fieldClass('name', 'mc-pgp-name')}>
                <label htmlFor={`${id}-${index}-name`}>Product</label>
                <input
                  id={`${id}-${index}-name`}
                  value={row.name}
                  placeholder="English Speaking Marathon"
                  maxLength={60}
                  autoComplete="off"
                  aria-invalid={errorId('name') || listError ? true : undefined}
                  aria-describedby={errorId('name') ?? (listError ? listErrorId : undefined)}
                  onChange={(event) => onRow(index, { name: event.target.value })}
                />
              </div>
              <button
                type="button"
                className="mc-icon-btn mc-pgp-remove"
                aria-label={`Remove product ${number}`}
                disabled={rows.length === 1 && empty}
                onClick={() => {
                  moved.current = 'removed'
                  onRemove(index)
                }}
              >
                <X size={16} aria-hidden="true" />
              </button>
              <div className={fieldClass('codes', 'mc-pgp-codes')}>
                <label htmlFor={`${id}-${index}-codes`}>Codes</label>
                <input
                  id={`${id}-${index}-codes`}
                  className="mc-mono"
                  value={row.codes}
                  placeholder="marathon, price_1Abc"
                  autoComplete="off"
                  autoCapitalize="off"
                  spellCheck={false}
                  aria-invalid={errorId('codes') ? true : undefined}
                  aria-describedby={[`${id}-${index}-codes-hint`, errorId('codes')]
                    .filter(Boolean)
                    .join(' ')}
                  onChange={(event) => onRow(index, { codes: event.target.value })}
                />
                <p id={`${id}-${index}-codes-hint`} className="mc-field-hint">
                  Separate codes with commas.
                </p>
              </div>
              <div className="mc-pgp-rate">
                <Segmented
                  label={`Commission type for product ${number}`}
                  value={row.commissionType}
                  options={[
                    { value: 'percent', label: 'Percent' },
                    { value: 'fixed', label: 'Fixed' },
                  ]}
                  onChange={(value) => onRow(index, { commissionType: value })}
                />
                <div className={fieldClass('amount', 'mc-pgp-amount')}>
                  <label htmlFor={`${id}-${index}-amount`} className="sr-only">
                    {row.commissionType === 'percent'
                      ? `Commission percent for product ${number}`
                      : `Commission amount for product ${number}`}
                  </label>
                  {row.commissionType === 'percent' ? (
                    <div className="mc-affix">
                      <input
                        id={`${id}-${index}-amount`}
                        inputMode="decimal"
                        value={row.percent}
                        placeholder="30"
                        autoComplete="off"
                        aria-invalid={errorId('amount') ? true : undefined}
                        aria-describedby={errorId('amount')}
                        onChange={(event) => onRow(index, { percent: event.target.value })}
                      />
                      <span aria-hidden="true">%</span>
                    </div>
                  ) : (
                    <div className={dollars ? 'mc-affix is-prefix' : 'mc-affix'}>
                      {dollars && <span aria-hidden="true">$</span>}
                      <input
                        id={`${id}-${index}-amount`}
                        inputMode="decimal"
                        value={row.fixed}
                        placeholder="20.00"
                        autoComplete="off"
                        aria-invalid={errorId('amount') ? true : undefined}
                        aria-describedby={errorId('amount')}
                        onChange={(event) => onRow(index, { fixed: event.target.value })}
                      />
                      {!dollars && <span aria-hidden="true">{currency}</span>}
                    </div>
                  )}
                </div>
              </div>
              <div className="mc-pgp-lasts">
                <Segmented
                  label={`Commission lasts for product ${number}`}
                  value={row.duration}
                  options={[
                    { value: 'first_payment', label: 'First payment' },
                    { value: 'months', label: 'Months' },
                    { value: 'lifetime', label: 'Every payment' },
                  ]}
                  onChange={(value) => onRow(index, { duration: value })}
                />
                {row.duration === 'months' && (
                  <div className={fieldClass('months', 'mc-pgp-months')}>
                    <label htmlFor={`${id}-${index}-months`} className="sr-only">
                      {`Months of commission for product ${number}`}
                    </label>
                    <div className="mc-affix">
                      <input
                        id={`${id}-${index}-months`}
                        inputMode="numeric"
                        value={row.months}
                        placeholder="12"
                        autoComplete="off"
                        aria-invalid={errorId('months') ? true : undefined}
                        aria-describedby={errorId('months')}
                        onChange={(event) => onRow(index, { months: event.target.value })}
                      />
                      <span aria-hidden="true">months</span>
                    </div>
                  </div>
                )}
              </div>
              {line && !found.length && <p className="mc-pgp-line mc-num">{line}</p>}
              {found.length > 0 && (
                <div className="mc-pgp-errors">
                  {found.map((error) => (
                    <p key={error.part} id={error.id} className="mc-field-error">
                      {error.message}
                    </p>
                  ))}
                </div>
              )}
            </div>
          )
        })}
      </div>
      {errors.products && (
        <p id={listErrorId} className="mc-field-error" role="alert">
          {errors.products}
        </p>
      )}
      {!editable ? null : rows.length < MAX_PRODUCTS ? (
        <button
          ref={add}
          type="button"
          className="mc-btn mc-btn-quiet mc-pgp-add"
          onClick={() => {
            moved.current = 'added'
            onAdd()
          }}
        >
          <Plus size={16} aria-hidden="true" /> Add product
        </button>
      ) : (
        <p className="mc-field-hint">A program can have up to 10 products.</p>
      )}
    </>
  )
}
