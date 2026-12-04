// What the creator steps database functions really return, captured from the database suite
// supabase/tests/database/97_program_creator_steps.sql (one "capture" line per call). The
// readers are tested against it in steps.backend.test.ts, so a change of shape in the
// functions shows up as a failing front-end test instead of a broken page. Do not edit by
// hand: capture again instead.

export const stepsBackendFixture: Record<string, unknown> = {
  partner_program_steps_none: {
    days: 30,
    funnel: null,
    ends_on: '2026-12-04',
    starts_on: '2026-11-05',
    program_id: '4e8fd6e2-fc73-4b16-8293-594e38af8a98',
  },
  partner_program_steps_shown: {
    days: 30,
    funnel: {
      name: 'Trial',
      steps: [
        { label: 'Account created', people: 3 },
        { label: 'Trial started', people: 1 },
        { label: 'Subscription started', people: 0 },
      ],
      clicks: 4,
      window_seconds: 604800,
    },
    ends_on: '2026-12-04',
    starts_on: '2026-11-05',
    program_id: '4e8fd6e2-fc73-4b16-8293-594e38af8a98',
  },
  workspace_creator_steps_none: { funnel: null, program: { name: 'Lingo', status: 'live' } },
  workspace_creator_steps_shown: {
    funnel: {
      id: '1373ba02-940d-4c01-bf35-523f60c7fb1f',
      name: 'Trial',
      project_id: 'c40a307f-f4e9-4950-9de8-2b03b60a9d57',
    },
    program: { name: 'Lingo', status: 'live' },
  },
}
