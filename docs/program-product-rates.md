# Rates per product: one program, a rate for each product

A program can pay each product it sells at its own rate. SpeakSix, for example, publishes one
program that pays 30% on the English Speaking Marathon and 20% of the first payment on
SpeakSix Premium. Creators keep one link, one agreement and one Earnings page.

A program without a product list keeps one commission for every sale. Its terms, its agreement
(words and hash) and every answer the database gives about it stay exactly as they were.

## How the merchant sets it up

In the console, Programs, the form has a **Rates** choice: "One rate for every sale" or "A rate
per product". With a rate per product the merchant lists up to 10 products. Each has:

- a name creators read, up to 60 characters;
- 1 to 10 codes that recognise its sales (see below), never shown to creators;
- a percent or a fixed amount;
- first payment, a number of months (1 to 36), or every payment.

The list is part of the terms. Publishing a changed list makes a new terms version, and each
creator keeps being paid at the rate they accepted until they accept the new one, as with any
rate change. A code change alone changes no word of the agreement but still counts as a change
to publish. A program on a KissMyApps checkout link sells one product and keeps one commission.

## How a sale finds its product

A code is compared without regard to letter case, in this order:

1. The sale's own `kma_offer`: Stripe metadata the merchant puts on the Checkout Session or
   the PaymentIntent, next to `kma_click`. The PaymentIntent's value wins over the session's.
2. The store product ID, for a sale from an app store.
3. The Stripe prices and products of the payment: the Checkout Session's line items, or the
   invoice lines of a subscription payment.
4. For a renewal that names nothing: its first sale's product, in the same order.

If two products match, the one higher in the list wins. A sale that names none of the listed
products is recorded with the reason "Not a product in your program" and earns nothing; the
merchant sees it on Sales. When Stripe says what was bought after the payment itself (the
Checkout Session arrives after its PaymentIntent), the sale is judged again.

Codes are 1 to 200 characters: letters, digits and `_ . : -`, starting with a letter or digit.

### Tagging a Stripe payment

```js
await stripe.checkout.sessions.create({
  // ...
  metadata: { kma_click: clickId, kma_offer: 'marathon' },
  payment_intent_data: { metadata: { kma_click: clickId, kma_offer: 'marathon' } },
})
```

The sale worker also reads the session's line items in the same request (`expand[]=line_items`),
so a catalog price works without `kma_offer`. A merchant who builds prices inline (new product
IDs on every checkout, as SpeakSix does) should use `kma_offer`.

## What creators see

- Marketplace card and program page: "30% on English Speaking Marathon, 20% on SpeakSix
  Premium". The program page lists each product with its rate in full under "What you earn".
- Agreement, section 3: an introduction, then one line per product ("For SpeakSix Premium,
  you earn 20% of the first payment..."). Payments for anything else do not earn commission.
- Links (under the program's link) and Performance (in "Your money"): "You earn 30% on ...".
- Earnings: the product of each sale under the program's name, and in the sale's details.

## What ships

| Piece                                                       | Where                                                                                                       |
| ----------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| Product list, sale codes, product on each commission        | `supabase/migrations/20261204140000_program_product_rates.sql`                                              |
| Database suite (66 checks)                                  | `supabase/tests/database/101_program_product_rates.sql`                                                     |
| Sale worker: `kma_offer` and the Stripe prices and products | `supabase/functions/program-sales-worker/stripe.ts`                                                         |
| Merchant form, preview and Sales list                       | `src/merchant/screens/ProgramProducts.tsx`, `Program.tsx`                                                   |
| Creator readers and pages                                   | `src/features/marketplace/model.ts`, `src/partner-app/pages/`                                               |
| Captured answers                                            | `src/merchant/program-products-backend.fixture.ts`, `src/features/partner/product-rates-backend.fixture.ts` |

`record_program_sale` accepts two new optional keys, `kma_offer` (text) and `product_refs`
(a list of up to 20 codes); values that are not valid codes are ignored.

## Deploy

Only with the owner.

1. Apply the migration. Nothing changes until a merchant publishes a product list.
2. Deploy the `program-sales-worker` edge function. Until then sales carry no `kma_offer` or
   line items, so a program with a list would record its sales as "Not a product in your
   program": deploy the worker before any merchant publishes a list.
3. Release the console and the partner dashboard after the migration. An old build ignores
   the new keys. On an old database a new console refuses to save a product list.

No flag and no cron job.

## SpeakSix setup, once this and the App Store connection are live

1. SpeakSix tags each Marathon payment with `kma_offer = marathon` (SpeakSix pull request).
2. In the console, SpeakSix lists two products: "English Speaking Marathon" with code
   `marathon`, 30%, first payment; "SpeakSix Premium" with codes `com.speaksix.weekly`,
   `com.speaksix.monthly`, `com.speaksix.annual`, 20%, first payment.
3. It publishes, and its creators accept the new version.
