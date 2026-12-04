# Enrollment notice

For a product people join in groups (a course, a marathon, a cohort), the merchant can tell
creators whether people can register now, join a waitlist, or neither, and when the next group
starts. It is a notice, not a term: it is not part of the agreement, saving it needs no review,
and creator links keep crediting whatever it says.

## Where it lives

- Merchant console, Program page, "Enrollment" panel: Not shown, Open, Waitlist or Closed, and an
  optional next start date. Owners and admins can change it; other roles see it read-only.
- Partner dashboard, Links: a notice above the main link, and the copy button says "Copy
  enrollment link" or "Copy waitlist link".
- Partner dashboard, Marketplace: one line on the creator's program card, a pill on a program
  they have not joined, and the notice under the title of a program page.

The date stops showing once the creator's own calendar has passed it. The status stays until the
merchant changes it.

## Database

Migration `20261204120000_program_enrollment.sql`, DB suite `99_program_enrollment.sql`.

| Object | Who | What |
| --- | --- | --- |
| `program_enrollment` | service role only | one row per program: `status` open, waitlist or closed; `next_start_on` |
| `workspace_program_enrollment(p_workspace_id)` | any workspace role | `{program, can_manage, enrollment}` |
| `workspace_program_set_enrollment(p_workspace_id, p_input)` | owner, admin | `p_input` `{status, next_start_on}`; a null status removes the notice |
| `partner_program_enrollments()` | signed-in creator | notices of listed programs and of programs the creator belongs to |

A date must be no earlier than yesterday and no later than two years ahead, and needs a status.

Nothing to switch on: the panel and the notices appear once the migration is deployed. A dashboard
running against a database without it reads as before.
