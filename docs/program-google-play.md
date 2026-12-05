# Google Play, straight from Google

RevenueCat and Adapty tell KissMyApps about Google Play purchases. An Android app that uses neither
can connect **Google Play** itself: Google sends each purchase notification to KissMyApps through
Pub/Sub, and KissMyApps reads the purchase and its order from Google's Play Developer API with a
service account the merchant gives it. From there a sale is judged exactly like a RevenueCat or
Adapty sale: production only, the first paid payment is the sale, renewals follow the first sale,
a refund takes the commission back, and the program's window, products and rates apply.

Two more changes ship with it:

- **One purchase, one sale.** An app may have two connections sending the same store's purchases
  (RevenueCat and Google Play, or RevenueCat and the App Store from the merchant's server, while
  moving from one to the other). A store transaction is one sale whichever connection reports it
  first; the other's report is noted as `ignored_other_sender`. A refund finds the sale whichever
  connection made it, and never takes back more than is left of it, so the same refund from two
  connections is taken once. The console says on each app when another connection also sends its
  purchases.
- **Revenue for ROI from every connection.** `attribution_store_revenue` now records payments and
  refunds from the App Store sent by the merchant's server and from Google Play, and Settings >
  Revenue lists both. Revenue already keeps one row per store transaction (`txn:<id>`), whichever
  connection sent it.

## Which connection does an app use?

Each app (analytics project) connects the tools that report its purchases, one per tool:

| The app buys through                             | Connect                 |
| ------------------------------------------------ | ----------------------- |
| RevenueCat (iOS, Android, Flutter, React Native) | RevenueCat: both stores |
| Adapty (iOS, Android, Flutter, React Native)     | Adapty: both stores     |
| StoreKit and its own server                      | App Store (your server) |
| Google Play Billing directly                     | Google Play             |

A cross-platform app (Flutter, React Native) is one project with one of these per store. The
connection never decides who brought the buyer: the app's KissMyApps SDK does, by `identify` with
the app's user ID. Each connection names the buyer by the same user ID: RevenueCat's app user ID,
Adapty's customer user ID, Apple's `appAccountToken` or the server's `app_user_id`, and on Google
Play the obfuscated account ID the app sets on the purchase.

## The buyer on Google Play

Google's purchase carries `externalAccountIdentifiers.obfuscatedExternalAccountId` (subscriptions)
or `obfuscatedExternalAccountId` (one-time products), which the app sets with
`BillingFlowParams.Builder.setObfuscatedAccountId(...)` before it launches the purchase. The app
must set it to the same user ID it gives the KissMyApps SDK's `identify` (a user ID such as a UUID,
never an email). Without it a purchase is recorded as `unmatched_person` and earns nothing.

## What KissMyApps reads

Pub/Sub posts `{message: {data, messageId}, subscription}`; `data` is Google's
DeveloperNotification in base64. Nothing in it is trusted beyond the purchase token and order ID it
names.

| Notification                                           | Read from Google                                                                | Event               |
| ------------------------------------------------------ | ------------------------------------------------------------------------------- | ------------------- |
| Subscription purchased (4), renewed (2), recovered (1) | `purchases.subscriptionsv2.get`, then `orders.get` of `latestSuccessfulOrderId` | purchase or renewal |
| Subscription canceled (3)                              | nothing                                                                         | cancellation        |
| Other subscription changes, refund reviews             | nothing                                                                         | other               |
| One-time product purchased (1)                         | `purchases.productsv2.getproductpurchasev2`, then `orders.get`                  | purchase            |
| Voided purchase                                        | `orders.get`                                                                    | refund              |
| Play Console's test notification                       | nothing                                                                         | other (sandbox)     |

- An order ID ending `..N` is a renewal; the order without the suffix is the subscription's first.
  A free trial's first order is free (`ignored_free`), so the first paid order counts the window
  back from the subscription's `startTime` when that is at most 31 days earlier.
- Money comes from the order: `total` (what the buyer paid, tax included), `tax`, and
  `developerRevenueInBuyerCurrency` (after tax and Google's cut). Google's cut is what lies between,
  so no rate is chosen in the console. A price in another currency than the program's is converted
  at the reference rate of its day, with its tax and cut.
- A test purchase (`testPurchase`, `testPurchaseContext`) is sandbox; its order is not read.
- A refund is the order's `refundEvent` total, or the latest `partialRefundEvents` total for a
  quantity refund.

### Answers to Pub/Sub

Pub/Sub sends a message again until it gets a 2xx answer (for 7 days by default).

| Case                                                              | Answer          | Why                               |
| ----------------------------------------------------------------- | --------------- | --------------------------------- |
| Recorded, duplicate, ignored by rule                              | 200             |                                   |
| Another app's notification, a purchase token Google does not know | 200 (`ignored`) | sending it again cannot help      |
| Google refused the service account                                | 503             | marked on the connection; retried |
| Google unreachable, an order not written yet or pending           | 503             | retried                           |
| No or an unknown token                                            | 401             |                                   |
| Not a Pub/Sub push                                                | 400             |                                   |

## The token in the address

Pub/Sub's push cannot add a header, so the console shows the push endpoint once:
`.../program-store-webhook/google_play?token=<value>`. The database keeps only the SHA-256 of
`Bearer <value>`, the way it keeps every other connection's header value, so "New endpoint" works
like "New header value". The token names the connection; it never vouches for money, which is
always read from Google with the merchant's key.

## The service account key

The console reads the JSON key file in the browser and sends only `type`, `client_email` and
`private_key`. The database keeps the email on the connection's key row and the email and private
key in Vault (`kma_internal.program_store_google_keys`); no API role can read them. Only the
webhook gets the key back (`program_store_google_access`, service role). Removing the connection
overwrites the key in Vault.

When Google refuses the key (401 or 403, or `invalid_grant` when signing in), the webhook marks the
connection (`program_store_google_problem`) and the card says which permissions the service
account needs. The next payment Google answers for clears it.

## What ships

| Piece                                                                    | Where                                                         |
| ------------------------------------------------------------------------ | ------------------------------------------------------------- |
| Provider, package name, key in Vault, one purchase one sale, ROI for all | `supabase/migrations/20261205100000_program_google_play.sql`  |
| Database suite (33 checks)                                               | `supabase/tests/database/103_program_google_play.sql`         |
| Google sign-in and API reads                                             | `supabase/functions/program-store-webhook/google.ts`          |
| Notifications to events                                                  | `supabase/functions/program-store-webhook/google_play.ts`     |
| Route `/google_play`                                                     | `supabase/functions/program-store-webhook/index.ts`           |
| Console card, reader                                                     | `src/merchant/screens/Connections.tsx`, `src/merchant/api.ts` |
| Captured answers                                                         | `src/merchant/store-backend.fixture.ts`                       |

New functions: `workspace_store_connection_create_google_play(workspace, project, package_name,
service_account)` (owners and admins), `program_store_google_access(header_sha256)` and
`program_store_google_problem(header_sha256, problem)` (service role). The list and answers carry
`package_name`, `client_email`, `problem` and `problem_at` for a Google Play connection only.
`workspace_store_connection_create` is unchanged and refuses `google_play`.

## Deploy

Only with the owner.

1. Apply the migration (after `20261204150000_program_app_store_server.sql`).
2. Deploy the `program-store-webhook` edge function. Same switch as before
   (`PROGRAM_STORE_WEBHOOK_ENABLED`); no new setting.
3. Release the console.

No flag and no cron job.

## Merchant setup

1. In Google Cloud, create a service account (no roles needed) and add a key of type JSON. Enable
   the Google Play Android Developer API in that project.
2. In Play Console, Users and permissions, invite the service account's email with, for the app:
   View app information (read-only), View financial data, and Manage orders and subscriptions.
   New permissions can take up to a day to work.
3. In the KissMyApps console, Connections, **Google Play**: choose the app, enter the package name
   and choose the JSON key file. Copy the push endpoint shown once.
4. In Google Cloud, create a Pub/Sub topic, grant
   `google-play-developer-notifications@system.gserviceaccount.com` the Pub/Sub Publisher role on
   it, and add a push subscription with the endpoint.
5. In Play Console, Monetization setup, enter the topic under Real-time developer notifications,
   choose to get all notifications (one-time products too), and send a test notification: the
   card's "Last event" moves.
6. The app sets the obfuscated account ID on each purchase to the user ID it gives `identify`.
