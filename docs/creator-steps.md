# Creator steps: the funnel a brand shows its creators

A brand can show the creators of its program one of its saved analytics funnels, such as
"Account created", then "Trial started", then "Subscribed". Each creator then sees, on the
Performance page of the partner dashboard, the clicks on their links and how many of the
people their links sent reached each step.

It is a report, not a term. Nothing is reviewed by KissMyApps and nobody's earnings change.
It replaces the old "Share this funnel with creators" button, which sent the funnel to the
KissMyApps team to rebuild by hand for the old partner reports.

## How it counts

- The steps are the brand's own saved funnel, counted the way its Funnels report counts them:
  in order, within the funnel's window from step 1, people who did step 1 in the days shown.
- A person counts for the creator whose program link they opened last before step 1, inside
  the program's counting window. This is the rule the reward engine uses for paid events.
- A creator sees counts and step names only: no person, session, address or property value.
  A step reads as the name the brand gave it, or else its event in plain words
  (`trial_started` and `trialStarted` both read "Trial started"), or "Visited /page".
- One funnel per program. Turning another on replaces it. Deleting the funnel hides it.

## What ships

| Piece                                                     | Where                                                          |
| --------------------------------------------------------- | -------------------------------------------------------------- |
| Table `program_creator_steps`, session index, 3 functions | `supabase/migrations/20261204100000_program_creator_steps.sql` |
| Database suite (21 checks)                                | `supabase/tests/database/97_program_creator_steps.sql`         |
| Merchant console: switch on a saved funnel                | `src/merchant/screens/CreatorSteps.tsx`                        |
| Partner dashboard: "Steps after the click" on Performance | `src/partner-app/pages/Steps.tsx`                              |
| Reader and captured answers                               | `src/features/partner/performance/steps*.ts`                   |

Functions: `workspace_creator_steps(project)` and `workspace_show_creator_steps(funnel, show)`
for the merchant (reading needs any role, changing needs admin or owner), and
`partner_program_steps({slug, days})` for the creator.

## Deploy

Only with the owner.

1. Apply the migration. Nothing changes for anyone until a brand turns a funnel on. The new
   index on `analytics_sessions` is built in the same transaction; the table is small today.
2. Release the dashboard and merchant console builds, in any order. An old build ignores the
   new functions. A new build on an old database shows the funnel page and the Performance
   page as before: the switch and the panel hide themselves when the functions are missing.

No flag, no edge function, no cron job.

## What SpeakSix has to send to KissMyApps

The steps can only count what SpeakSix's KissMyApps analytics receives. For trial steps:

1. **One analytics project for web and app.** A saved funnel reads one project. If the
   SpeakSix site and the iOS app send to two projects, put both platforms in one.
2. **The landing page keeps the creator click.** The program's landing URL must load the
   KissMyApps web SDK. The tracking redirect adds `kma_click` to the address and the SDK
   stores it with the visit. Without it nobody is credited.
3. **The app install is matched.** For people who go from a creator link to the App Store,
   the iOS SDK's install attribution (smart link, optional clipboard handoff) gives the app
   session the creator click.
4. **The same person on web and app.** Call `identify(userId)` with the same SpeakSix user id
   on the site (`kma.identify(...)`) and in the app (`KissMyApps.identify(...)`) as soon as the
   person has an account, so web and app events join one person.
5. **The step events, with fixed names.** For example:
   - `signup_completed` when the account is created
   - `trial_started` when the free trial starts (StoreKit transaction with an introductory
     offer, or the web trial)
   - `subscription_started` when the first paid period starts
     Sent with `kma.track(name)` on the web or `KissMyApps.track(name)` in the app. Send them
     from the moment they happen; a funnel also counts past events.
6. **Then in the merchant console:** Analytics, Funnels, New funnel, the three events in that
   order, name the steps the way creators should read them, save, and turn on "Show these
   steps to creators".

What KissMyApps cannot see today: SpeakSix's App Store purchases reach SpeakSix through
StoreKit 2 and App Store Server Notifications, not KissMyApps. Until the app sends
`trial_started` and `subscription_started` itself (or the planned App Store connection
forwards them), those steps read zero.
