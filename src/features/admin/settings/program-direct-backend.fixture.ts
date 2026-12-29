// What get_admin_program_direct really returns, captured from
// supabase/tests/database/104_program_direct_payouts.sql (one "capture" line per call): with a
// payment a creator reported as not received, and after it was reviewed. IDs are placeholders.
// To refresh: KMA_DB_TEST_OUTPUT=/tmp/out.txt PG_RUN_AS=postgres node --test
// scripts/merchant-analytics-db.test.mjs, then copy the JSON after each "capture <name>".
export const adminDirectBackendFixture: Record<string, unknown> = {
  reports: {
    enabled: true,
    fee_bps: 1000,
    reports: [
      {
        id: '00000000-0000-4000-8000-000000000001',
        note: null,
        method: 'bank_transfer',
        status: 'reported',
        paid_on: '2026-12-29',
        currency: 'USD',
        reference: 'GTB 0012',
        created_at: '2026-12-29T08:41:26.286409+00:00',
        program_id: '00000000-0000-4000-8000-000000000002',
        report_note: 'Nothing arrived at GTBank.',
        reported_at: '2026-12-29T08:41:26.306616+00:00',
        review_note: null,
        reviewed_at: null,
        affiliate_id: 'd5000000-0000-4000-8000-000000000001',
        amount_minor: 500,
        confirmed_at: null,
        creator_name: 'Ada Okafor',
        program_name: 'Lagos Lingo',
        withdrawn_at: null,
        workspace_name: 'Lagos Lingo',
      },
    ],
    programs: 1,
    paused_fee: 0,
    updated_at: '2026-12-29T08:41:25.951665+00:00',
    money_enabled: true,
    paused_overdue: 0,
    fees_due_minor_by_currency: {
      USD: 110,
    },
  },
  now: {
    enabled: true,
    fee_bps: 1000,
    reports: [],
    programs: 1,
    paused_fee: 0,
    updated_at: '2026-12-29T08:41:25.951665+00:00',
    money_enabled: true,
    paused_overdue: 0,
    fees_due_minor_by_currency: {},
  },
}
