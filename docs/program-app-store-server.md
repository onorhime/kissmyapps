# App Store, sent by your server

RevenueCat and Adapty tell KissMyApps about App Store purchases. An app that uses neither (SpeakSix
uses StoreKit 2 and its own server) can connect **App Store (your server)** instead: the
merchant's server forwards each transaction Apple signed, and KissMyApps checks Apple's signature
itself. From there a sale is judged exactly like a RevenueCat or Adapty sale: production only, the
first paid payment is the sale, renewals follow their first sale, and a refund takes the commission
back.

RevenueCat and Adapty connections, events and answers are unchanged.

## How the merchant connects it

In the console, Connections, the card **App Store (your server)** asks for:

- the app (analytics project), as for the other tools;
- the app's **bundle ID**, as App Store Connect shows it (`com.speaksix.app`);
- **Apple's commission**: 15% (App Store Small Business Program) or 30%.

Connecting shows the address and an `Authorization` header value once. KissMyApps keeps only the
SHA-256 of the value. "New header value" and "Remove" work as for the other tools.

## What the server sends

```http
POST https://mmyruzjemjecqyivhrgr.supabase.co/functions/v1/program-store-webhook/app_store_server
Authorization: Bearer <the value the console showed>
Content-Type: application/json

{"signed_transaction": "<JWS>", "app_user_id": "<the app's user ID for the buyer>"}
```

- `signed_transaction` is Apple's signed transaction exactly as the server got it: the
  `signedTransactionInfo` of an App Store Server Notification V2 (purchases, renewals and
  `REFUND`), a transaction from the App Store Server API, or the `jwsRepresentation` StoreKit 2
  gives the app. Send it as it is: KissMyApps decodes it.
- `app_user_id` is the user ID the app passes to the KissMyApps SDK `identify` call. If the
  purchase carries an `appAccountToken`, that is tried first and `app_user_id` second.

Send it after every purchase, renewal and refund. Sending the same transaction twice is safe: it
is stored once per transaction ID (a refund once more, as `<transactionId>:refund`).

Answers: `200` with `outcome` (`sale`, `refund`, `ignored_sandbox`, `unmatched_person`, ...) and
`duplicate`; `401
unknown_connection` for a wrong or removed header value; `400 invalid_signature` when Apple's
signature does not check out; `400 invalid_event` for a body that cannot be read or a transaction
of another app than the connection's bundle ID. A `5xx` should be sent again later.

## What KissMyApps checks

`supabase/functions/program-store-webhook/apple.ts`, the same checks as Apple's App Store Server
Library:

1. The JWS header says `ES256` and carries exactly three certificates (`x5c`).
2. The third is Apple Root CA - G3, pinned by its SHA-256 fingerprint.
3. The intermediate carries Apple's marker `1.2.840.113635.100.6.2.1`, the signing certificate
   `1.2.840.113635.100.6.11.1`.
4. Each certificate is signed by the next and valid now.
5. The JWS signature verifies with the signing certificate's P-256 key.

There is no online revocation check (OCSP). Transactions signed by Xcode's local StoreKit testing
are refused; App Store sandbox transactions are accepted and stored, and never become sales.

## How the money is worked out

Apple's transaction gives the price but no tax and no commission figures.

- **Commission basis**: the price minus Apple's commission at the rate set on the connection. No
  tax is taken off.
- **Another currency**: a price in another currency than the program's is converted at the
  reference rate of its day (`attribution_fx_rates`). Without a rate for that day it earns nothing
  and the merchant sees "Paid in another currency" on Sales.
- **Free trials**: a first payment after a free trial counts the program's window back from the
  trial's start (`originalPurchaseDate`), when that is at most 31 days before the payment.
- **Family Sharing**: a transaction someone in the buyer's family group did not pay for earns
  nothing.
- **Rates per product**: the store product ID (`com.speaksix.monthly`) is matched against the
  program's product codes (see `docs/program-product-rates.md`).

Since `20261205100000_program_google_play.sql`, each production payment and refund is also the
project's revenue for attribution ROI, like a RevenueCat or Adapty payment. When RevenueCat or
Adapty also reports the app's App Store purchases (while moving from one to the other), each
transaction is still one sale and one revenue row: the first report makes it, the other is noted
as `ignored_other_sender`. See `docs/program-google-play.md`.

## What ships

| Piece                                                       | Where                                                             |
| ----------------------------------------------------------- | ----------------------------------------------------------------- |
| Connection columns, provider, sale source, trial window, FX | `supabase/migrations/20261204150000_program_app_store_server.sql` |
| Database suite (28 checks)                                  | `supabase/tests/database/102_program_app_store_server.sql`        |
| Apple signature check                                       | `supabase/functions/program-store-webhook/apple.ts`               |
| Route `/app_store_server`                                   | `supabase/functions/program-store-webhook/index.ts`               |
| Console card                                                | `src/merchant/screens/Connections.tsx`, `src/merchant/api.ts`     |
| Captured answers                                            | `src/merchant/store-backend.fixture.ts`                           |

`workspace_store_connection_create` takes two new optional arguments, `p_bundle_id` and
`p_store_fee_bps`, required for `app_store_server` and refused for the others. The list and the
answers carry `bundle_id` and `store_fee_bps` for an App Store connection only.

## Deploy

Only with the owner.

1. Apply the migration (after `20261204140000_program_product_rates.sql`). An old console keeps
   working: its three named arguments still reach the new function.
2. Deploy the `program-store-webhook` edge function. It uses the same switch as RevenueCat and
   Adapty (`PROGRAM_STORE_WEBHOOK_ENABLED`); no new setting.
3. Release the console.

No flag and no cron job.

## SpeakSix setup, once this is live

1. In the console, Connections, SpeakSix connects **App Store (your server)** for its app with
   the bundle ID App Store Connect shows and Apple's commission as in its agreement with Apple.
2. SpeakSix stores the address and header value on its server (SpeakSix pull request), and
   forwards each App Store Server Notification's `signedTransactionInfo` with the user's ID.
3. The SpeakSix app calls the SDK `identify` with the same user ID before a purchase, or sets
   `appAccountToken` to it.
4. One sandbox purchase checks the connection: the card's "Events, 30 days" goes up, and no sale is
   made (`ignored_sandbox`).
