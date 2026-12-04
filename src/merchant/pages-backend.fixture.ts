// Captured from supabase/tests/database/100_program_content_pages.sql (one "capture" line per
// call), after a creator's click on a page link brought one sale.
export const merchantPagesBackendFixture = {
  workspace_program_pages: {
    site: 'cohort-app.io',
    pages: [
      {
        id: 'aa1305b9-0e72-44e5-9089-89cea88a2a4c',
        key: 'ordering-coffee',
        url: 'https://learn.cohort-app.io/lessons/ordering-coffee',
        sales: 1,
        title: 'Ordering coffee',
        clicks: 1,
        description: 'Order a latte without freezing.',
      },
      {
        id: '6fab0bc1-f211-4d20-a50e-0714469cd0de',
        key: 'small-talk',
        url: 'https://cohort-app.io/lessons/small-talk',
        sales: 0,
        title: '¡Small talk!',
        clicks: 0,
        description: null,
      },
      {
        id: '358154ec-0a33-4410-81a6-4b21874ccbaa',
        key: 'ordering-coffee-2',
        url: 'https://cohort-app.io/lessons/coffee-2',
        sales: 0,
        title: 'Coffee, part two',
        clicks: 0,
        description: null,
      },
    ],
    program: true,
    can_manage: true,
  },
} as const
