import type { CreatorDirectApi } from '../../features/partner/direct/direct'
import { PaymentDetailsPanel, useCreatorDirect } from './PaidByBrand'
import { useEffect, useRef, useState } from 'react'
import type { FormEvent } from 'react'
import { ArrowRight, LoaderCircle } from 'lucide-react'
import { markFormSaved } from '../../components/useFormNavigationGuard'
import { formatDay } from '../../merchant/programs'
import {
  Field,
  PageHeader,
  Panel,
  Pill,
  Segmented,
  Select,
  Skeleton,
} from '../../merchant/ui/Primitives'
import type { PartnerDataGateway } from '../../features/partner/api'
import type {
  PartnerDataError,
  PartnerProfile,
  PartnerProfileUpdate,
} from '../../features/partner/api/types'
import { marketplaceHash } from '../../features/marketplace/routing'
import {
  membershipStanding,
  programErrorMessage,
} from '../../features/partner/marketplace/programs'
import type {
  PartnerMarketplace,
  PartnerProgramError,
  ProgramMembership,
} from '../../features/partner/marketplace/programs'
import { useFeedback } from '../feedback-context'
import type { PartnerIdentity } from '../Shell'
import { LoadFailed } from './shared'
import { pillTone } from './words'

/**
 * Who the creator is to the brands they promote, the programs they joined and the agreement
 * each was accepted under, and where the payout account lives.
 */

export function AccountPage({
  gateway,
  identity,
  directApi,
}: {
  gateway: PartnerDataGateway
  identity: PartnerIdentity
  /** Test seam for the brands that pay the creator themselves. */
  directApi?: CreatorDirectApi
}) {
  const direct = useCreatorDirect(directApi)
  return (
    <div className="mc-page">
      <PageHeader
        title="Account"
        description="Your details, the programs you joined and the agreements you accepted."
      />
      <div className="mc-grid">
        <div className="mc-span-8 pa-stack">
          <Profile gateway={gateway} />
          <Agreements gateway={gateway} />
        </div>
        <div className="mc-span-4 pa-stack">
          <Panel id="pa-signin-title" title="Sign-in">
            <dl className="pa-facts">
              <div>
                <dt>Email</dt>
                <dd>{identity.email || '—'}</dd>
              </div>
            </dl>
          </Panel>
          <PaymentDetailsPanel direct={direct} />
          <Panel
            id="pa-payout-pointer-title"
            title="Payout account"
            description="Where KissMyApps sends your money. Set it up or check it on the Earnings page."
          >
            <a className="mc-btn mc-btn-secondary pa-self-start" href="#earnings">
              <span>Open Earnings</span>
              <ArrowRight size={16} aria-hidden="true" />
            </a>
          </Panel>
        </div>
      </div>
    </div>
  )
}

// Profile -----------------------------------------------------------------------------------

type ProfileState =
  | { status: 'loading' }
  | { status: 'ready'; profile: PartnerProfile }
  | { status: 'error'; error: PartnerDataError | null }

function profileErrorMessage(error: PartnerDataError | null): string {
  switch (error?.code) {
    case 'not_authenticated':
      return 'Your session has expired. Sign in again to see your details.'
    case 'not_authorized':
      return 'Only the owner of this partner account can change these details.'
    case 'conflict':
      return 'Something changed while you were editing. Reload the page and try again.'
    case 'temporarily_unavailable':
      return 'That did not go through. Check your connection and try again.'
    default:
      return 'Your details could not be loaded or saved. Try again.'
  }
}

const COUNTRY_CODES = (
  'AD AE AF AG AI AL AM AO AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS ' +
  'BT BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE ' +
  'EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GT GU GW GY HK HN ' +
  'HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC ' +
  'LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ ' +
  'NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS ' +
  'RU RW SA SB SC SD SE SG SH SI SK SL SM SN SO SR SS ST SV SX SY SZ TC TD TG TH TJ TK TL TM TN ' +
  'TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS XK YE YT ZA ZM ZW'
).split(' ')

const regionNames = new Intl.DisplayNames(['en'], { type: 'region' })

function countryName(code: string | null): string {
  if (!code) return '—'
  try {
    return regionNames.of(code) ?? code
  } catch {
    return code
  }
}

function countryOptions(current: string | null) {
  const codes =
    current && !COUNTRY_CODES.includes(current) ? [current, ...COUNTRY_CODES] : COUNTRY_CODES
  return [
    { value: '', label: 'Choose a country' },
    ...codes
      .map((code) => ({ value: code, label: countryName(code) }))
      .sort((a, b) => a.label.localeCompare(b.label)),
  ]
}

const CHANNELS = [
  'YouTube',
  'Instagram',
  'TikTok',
  'X',
  'Facebook',
  'LinkedIn',
  'Newsletter',
  'Podcast',
  'Website / blog',
  'Paid ads',
  'Other',
]

function Profile({ gateway }: { gateway: PartnerDataGateway }) {
  const [state, setState] = useState<ProfileState>({ status: 'loading' })
  const [attempt, setAttempt] = useState(0)
  const [editing, setEditing] = useState(false)
  const editButton = useRef<HTMLButtonElement>(null)

  useEffect(() => {
    let current = true
    gateway
      .getCurrentPartnerProfile()
      .catch(() => ({ data: null, status: 'error' as const, error: null }))
      .then((result) => {
        if (!current) return
        setState(
          result.data
            ? { status: 'ready', profile: result.data }
            : { status: 'error', error: result.error },
        )
      })
    return () => {
      current = false
    }
  }, [gateway, attempt])

  if (state.status === 'loading')
    return (
      <div className="mc-panel" aria-hidden="true">
        <Skeleton width={140} height={20} />
        <Skeleton width="80%" />
        <Skeleton width="60%" />
        <Skeleton width="70%" />
      </div>
    )

  if (state.status === 'error')
    return (
      <LoadFailed
        title="Your details did not load"
        message={profileErrorMessage(state.error)}
        onRetry={
          state.error?.code === 'not_authenticated'
            ? undefined
            : () => {
                setState({ status: 'loading' })
                setAttempt((value) => value + 1)
              }
        }
      />
    )

  const { profile } = state
  const owner = profile.role === 'owner'

  if (editing)
    return (
      <ProfileForm
        gateway={gateway}
        profile={profile}
        onSaved={(saved) => {
          setState({ status: 'ready', profile: saved })
          setEditing(false)
          window.setTimeout(() => editButton.current?.focus(), 0)
        }}
        onCancel={() => {
          setEditing(false)
          window.setTimeout(() => editButton.current?.focus(), 0)
        }}
      />
    )

  return (
    <Panel
      id="pa-profile-title"
      title="Your details"
      description={
        owner
          ? 'Brands see your public name when you ask to join their program.'
          : 'Only the owner of this partner account can change these details.'
      }
      actions={
        owner ? (
          <button
            type="button"
            ref={editButton}
            className="mc-btn mc-btn-secondary"
            onClick={() => setEditing(true)}
          >
            Edit
          </button>
        ) : undefined
      }
    >
      <dl className="pa-facts">
        <div>
          <dt>Public name</dt>
          <dd>{profile.publicName}</dd>
        </div>
        <div>
          <dt>Your name</dt>
          <dd>{profile.fullName || '—'}</dd>
        </div>
        <div>
          <dt>Legal name</dt>
          <dd>
            {profile.legalName || '—'}
            {profile.entityType && <span className="mc-sub">{profile.entityType}</span>}
          </dd>
        </div>
        <div>
          <dt>Country</dt>
          <dd>{countryName(profile.countryCode)}</dd>
        </div>
        <div>
          <dt>Website</dt>
          <dd>
            {profile.website ? (
              <a className="mc-link" href={profile.website} target="_blank" rel="noreferrer">
                {profile.website.replace(/^https?:\/\//, '').replace(/\/$/, '')}
              </a>
            ) : (
              '—'
            )}
          </dd>
        </div>
        <div>
          <dt>Where you post</dt>
          <dd>{profile.channels.length > 0 ? profile.channels.join(', ') : '—'}</dd>
        </div>
        <div className="pa-facts-wide">
          <dt>Your audience</dt>
          <dd>{profile.audienceDescription || '—'}</dd>
        </div>
        <div>
          <dt>Reporting time zone</dt>
          <dd>{profile.timezone}</dd>
        </div>
      </dl>
    </Panel>
  )
}

interface Draft {
  publicName: string
  fullName: string
  legalName: string
  entityType: 'Individual' | 'Company'
  countryCode: string
  website: string
  channels: string[]
  audienceDescription: string
}

type DraftErrors = Partial<Record<keyof Draft, string>>

function draftOf(profile: PartnerProfile): Draft {
  return {
    publicName: profile.publicName,
    fullName: profile.fullName,
    legalName: profile.legalName,
    entityType: profile.entityType ?? 'Individual',
    countryCode: profile.countryCode ?? '',
    website: profile.website ?? '',
    channels: [...profile.channels],
    audienceDescription: profile.audienceDescription ?? '',
  }
}

/** A website as typed ("anna.dev") made into an address ("https://anna.dev"). Null if none. */
function websiteOf(value: string): string | null {
  const trimmed = value.trim()
  if (!trimmed) return null
  return /^https?:\/\//i.test(trimmed) ? trimmed : `https://${trimmed}`
}

function checkDraft(draft: Draft): DraftErrors {
  const errors: DraftErrors = {}
  if (!draft.publicName.trim()) errors.publicName = 'Enter the name brands should see.'
  if (!draft.fullName.trim()) errors.fullName = 'Enter your name.'
  if (!draft.legalName.trim()) errors.legalName = 'Enter the name your agreements are made with.'
  const website = websiteOf(draft.website)
  if (website) {
    try {
      const url = new URL(website)
      if (!url.hostname.includes('.')) throw new Error('No domain')
    } catch {
      errors.website = 'Enter a web address, such as anna.dev.'
    }
  }
  return errors
}

function ProfileForm({
  gateway,
  profile,
  onSaved,
  onCancel,
}: {
  gateway: PartnerDataGateway
  profile: PartnerProfile
  onSaved: (profile: PartnerProfile) => void
  onCancel: () => void
}) {
  const { notify } = useFeedback()
  const [draft, setDraft] = useState(() => draftOf(profile))
  const [errors, setErrors] = useState<DraftErrors>({})
  const [problem, setProblem] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const form = useRef<HTMLFormElement>(null)
  const first = useRef<HTMLInputElement>(null)

  useEffect(() => {
    first.current?.focus()
  }, [])

  const set = <K extends keyof Draft>(key: K, value: Draft[K]) =>
    setDraft((current) => ({ ...current, [key]: value }))

  async function submit(event: FormEvent) {
    event.preventDefault()
    if (busy) return
    const found = checkDraft(draft)
    setErrors(found)
    const wrong = Object.keys(found)[0]
    if (wrong) {
      form.current?.querySelector<HTMLElement>(`[name="${wrong}"]`)?.focus()
      return
    }
    setBusy(true)
    setProblem(null)
    const update: PartnerProfileUpdate = {
      fullName: draft.fullName.trim(),
      publicName: draft.publicName.trim(),
      legalName: draft.legalName.trim(),
      entityType: draft.entityType,
      countryCode: draft.countryCode,
      // Kept as they are: the reporting time zone cannot move once there are reports.
      timezone: profile.timezone,
      preferredCurrency: profile.preferredCurrency,
      website: websiteOf(draft.website),
      category: profile.category,
      audienceDescription: draft.audienceDescription.trim() || null,
      audienceCountries: profile.audienceCountries,
      channels: draft.channels,
      channelDetails: profile.channelDetails,
    }
    const result = await gateway
      .updatePartnerProfile(update)
      .catch(() => ({ data: null, status: 'error' as const, error: null }))
    setBusy(false)
    if (!result.data) {
      setProblem(profileErrorMessage(result.error))
      return
    }
    markFormSaved(form.current)
    notify('Your details are saved')
    onSaved(result.data)
  }

  return (
    <form
      ref={form}
      className="mc-panel pa-form"
      aria-labelledby="pa-profile-form-title"
      aria-busy={busy}
      noValidate
      onSubmit={(event) => void submit(event)}
    >
      <div className="mc-panel-head">
        <div>
          <h2 id="pa-profile-form-title">Edit your details</h2>
          <p>Brands see your public name when you ask to join their program.</p>
        </div>
      </div>

      <div className="pa-form-grid">
        <Field label="Public name" hint="Shown to brands." error={errors.publicName}>
          {(props) => (
            <input
              {...props}
              ref={first}
              name="publicName"
              type="text"
              maxLength={120}
              autoComplete="nickname"
              value={draft.publicName}
              onChange={(event) => set('publicName', event.target.value)}
            />
          )}
        </Field>
        <Field label="Your name" error={errors.fullName}>
          {(props) => (
            <input
              {...props}
              name="fullName"
              type="text"
              maxLength={120}
              autoComplete="name"
              value={draft.fullName}
              onChange={(event) => set('fullName', event.target.value)}
            />
          )}
        </Field>
        <Field
          label="Legal name"
          hint="The name your agreements and payouts are made with."
          error={errors.legalName}
        >
          {(props) => (
            <input
              {...props}
              name="legalName"
              type="text"
              maxLength={160}
              autoComplete="off"
              value={draft.legalName}
              onChange={(event) => set('legalName', event.target.value)}
            />
          )}
        </Field>
        <div className="mc-control pa-control">
          <span className="mc-control-label" aria-hidden="true">
            You are
          </span>
          <Segmented
            label="You are"
            options={[
              { value: 'Individual', label: 'A person' },
              { value: 'Company', label: 'A company' },
            ]}
            value={draft.entityType}
            onChange={(value) => set('entityType', value)}
          />
        </div>
        <div className="mc-control pa-control">
          <Select
            label="Country"
            value={draft.countryCode}
            options={countryOptions(profile.countryCode)}
            onChange={(value) => set('countryCode', value)}
          />
        </div>
        <Field label="Website" hint="Optional." error={errors.website}>
          {(props) => (
            <input
              {...props}
              name="website"
              type="text"
              inputMode="url"
              maxLength={300}
              autoComplete="url"
              placeholder="anna.dev"
              value={draft.website}
              onChange={(event) => set('website', event.target.value)}
            />
          )}
        </Field>
      </div>

      <fieldset className="mc-choices pa-channel-choices">
        <legend>Where you post</legend>
        <div className="pa-chips">
          {CHANNELS.map((channel) => {
            const on = draft.channels.includes(channel)
            return (
              <label key={channel} className={on ? 'pa-chip is-on' : 'pa-chip'}>
                <input
                  type="checkbox"
                  checked={on}
                  onChange={() =>
                    set(
                      'channels',
                      on
                        ? draft.channels.filter((item) => item !== channel)
                        : [...draft.channels, channel],
                    )
                  }
                />
                <span>{channel}</span>
              </label>
            )
          })}
        </div>
      </fieldset>

      <div className="mc-field">
        <label htmlFor="pa-audience">Your audience</label>
        <textarea
          id="pa-audience"
          name="audienceDescription"
          rows={3}
          maxLength={1000}
          aria-describedby="pa-audience-hint"
          placeholder="Who follows you, and what they come to you for."
          value={draft.audienceDescription}
          onChange={(event) => set('audienceDescription', event.target.value)}
        />
        <p id="pa-audience-hint" className="mc-field-hint">
          Optional. Brands read this when you ask to join.
        </p>
      </div>

      {problem && (
        <p className="mc-error-note" role="alert">
          {problem}
        </p>
      )}

      <div className="pa-form-actions">
        <button type="submit" className="mc-btn mc-btn-primary" disabled={busy}>
          {busy ? (
            <>
              <LoaderCircle className="mc-spin" size={16} aria-hidden="true" />
              <span>Saving</span>
            </>
          ) : (
            <span>Save details</span>
          )}
        </button>
        <button type="button" className="mc-btn mc-btn-quiet" disabled={busy} onClick={onCancel}>
          Cancel
        </button>
      </div>
    </form>
  )
}

// Agreements --------------------------------------------------------------------------------

type AgreementsState =
  | { status: 'loading' }
  | { status: 'ready'; memberships: ProgramMembership[] }
  | { status: 'error'; error: PartnerProgramError | null }

function Agreements({ gateway }: { gateway: PartnerDataGateway }) {
  const [state, setState] = useState<AgreementsState>(() =>
    gateway.getMarketplace ? { status: 'loading' } : { status: 'ready', memberships: [] },
  )
  const [attempt, setAttempt] = useState(0)

  useEffect(() => {
    let current = true
    if (!gateway.getMarketplace) return
    gateway
      .getMarketplace()
      .catch(() => ({
        data: null as PartnerMarketplace | null,
        status: 'error' as const,
        error: null,
      }))
      .then((result) => {
        if (!current) return
        setState(
          result.data
            ? { status: 'ready', memberships: result.data.memberships }
            : { status: 'error', error: result.error },
        )
      })
    return () => {
      current = false
    }
  }, [gateway, attempt])

  return (
    <Panel
      id="pa-agreements-title"
      title="Programs and agreements"
      description="Each program’s agreement is the one you accepted when you joined, or its newer terms once you accept them."
      flush
    >
      {state.status === 'loading' && (
        <div className="pa-inset" aria-hidden="true">
          <Skeleton width="100%" height={40} />
        </div>
      )}
      {state.status === 'error' && (
        <p className="mc-error-note" role="alert">
          <span>{programErrorMessage(state.error)}</span>
          {state.error?.code !== 'not_authenticated' && (
            <button
              type="button"
              className="mc-text-btn"
              onClick={() => {
                setState({ status: 'loading' })
                setAttempt((value) => value + 1)
              }}
            >
              Retry
            </button>
          )}
        </p>
      )}
      {state.status === 'ready' && state.memberships.length === 0 && (
        <p className="mc-empty-line">
          You have not joined a program yet.{' '}
          <a className="mc-link" href="#marketplace">
            Find one in the Marketplace
          </a>
          .
        </p>
      )}
      {state.status === 'ready' && state.memberships.length > 0 && (
        <table className="mc-table" aria-labelledby="pa-agreements-title">
          <thead>
            <tr>
              <th scope="col">Program</th>
              <th scope="col">Status</th>
              <th scope="col">Agreement</th>
              <th scope="col">
                <span className="sr-only">Open</span>
              </th>
            </tr>
          </thead>
          <tbody>
            {state.memberships.map((membership) => {
              const standing = membershipStanding(
                membership.status,
                membership.program_status,
                membership.needs_new_terms,
              )
              return (
                <tr key={membership.id}>
                  <th scope="row">
                    <strong className="pa-strong">{membership.program.name}</strong>
                    {membership.program.brand_name && (
                      <span className="mc-sub">{membership.program.brand_name}</span>
                    )}
                  </th>
                  <td data-label="Status">
                    <Pill tone={pillTone(standing.tone)}>{standing.label}</Pill>
                  </td>
                  <td data-label="Agreement">
                    {membership.accepted_at ? (
                      <>
                        Accepted {formatDay(membership.accepted_at)}
                        {membership.terms_version !== null && (
                          <span className="mc-sub">Version {membership.terms_version}</span>
                        )}
                      </>
                    ) : (
                      <span className="mc-muted">Not accepted</span>
                    )}
                  </td>
                  <td className="pa-row-action">
                    <a
                      className={
                        membership.needs_new_terms ? 'mc-btn mc-btn-primary' : 'mc-btn mc-btn-quiet'
                      }
                      href={marketplaceHash(membership.program.slug)}
                    >
                      {membership.needs_new_terms ? 'Read new terms' : 'Open'}
                    </a>
                  </td>
                </tr>
              )
            })}
          </tbody>
        </table>
      )}
    </Panel>
  )
}
