// What the enrollment database functions really return, captured from the database suite
// supabase/tests/database/99_program_enrollment.sql (one "capture" line per call). The
// readers are tested against it in enrollment.backend.test.ts, so a change of shape in the
// functions shows up as a failing front-end test instead of a broken page. Do not edit by
// hand: capture again instead.

export const enrollmentBackendFixture: Record<string, unknown> = {
  partner_program_enrollments: {
    programs: [
      {
        slug: 'cohort',
        status: 'open',
        program_id: '66c0a60c-58ec-48a6-8da0-66d2ae69a028',
        next_start_on: '2027-01-11',
      },
    ],
  },
  workspace_program_enrollment: {
    program: true,
    can_manage: true,
    enrollment: {
      status: 'open',
      updated_at: '2026-12-04T21:55:43.826375+00:00',
      next_start_on: '2027-01-11',
    },
  },
}
