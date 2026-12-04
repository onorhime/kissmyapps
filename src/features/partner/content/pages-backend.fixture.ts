// Captured from supabase/tests/database/100_program_content_pages.sql (one "capture" line per
// call), after a creator's click on a page link brought one sale. The readers are checked
// against these answers so they read what the database really sends.
export const pagesBackendFixture = {
  partner_program_pages: {
    programs: [
      {
        slug: 'cohort',
        pages: [
          {
            key: 'ordering-coffee',
            url: 'https://learn.cohort-app.io/lessons/ordering-coffee',
            sales: 1,
            title: 'Ordering coffee',
            clicks: 1,
            description: 'Order a latte without freezing.',
            earnings_minor: 1470,
          },
          {
            key: 'small-talk',
            url: 'https://cohort-app.io/lessons/small-talk',
            sales: 0,
            title: '¡Small talk!',
            clicks: 0,
            description: null,
            earnings_minor: 0,
          },
          {
            key: 'ordering-coffee-2',
            url: 'https://cohort-app.io/lessons/coffee-2',
            sales: 0,
            title: 'Coffee, part two',
            clicks: 0,
            description: null,
            earnings_minor: 0,
          },
        ],
        program_id: 'befa5b05-d054-467e-843a-ba88b7050f13',
      },
    ],
  },
} as const
