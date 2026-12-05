// deno-lint-ignore-file require-await -- Fake adapters keep production async boundaries.
import { assert, assertEquals } from "@std/assert";
import { bytesToHex } from "../_shared/crypto.ts";
import { chain, signJws } from "./apple_chain_test_helper.ts";
import type { Chain } from "./apple_chain_test_helper.ts";
import {
  createProgramStoreWebhook,
  normalizeAppStore,
  type ProgramStoreLogEntry,
  type StoreEventCall,
} from "./index.ts";

// App Store transactions forwarded by the merchant's own server
// (POST /program-store-webhook/app_store_server).

type Json = Record<string, unknown>;
const URL_BASE = "https://functions.example/functions/v1/program-store-webhook";
// What the console shows once; a fixed placeholder, never a real value.
const HEADER_VALUE = "Bearer " + "A".repeat(43);
const PURCHASED_MS = Date.parse("2026-11-13T11:30:00.123Z");
const STARTED_MS = Date.parse("2026-11-06T09:00:00.000Z");
const TOKEN = "aaaaaaaa-0000-4000-8000-000000000081";

/** A JWSTransactionDecodedPayload shaped like Apple's documented sample. */
function transaction(fields: Json = {}): Json {
  return {
    transactionId: "2000000812345678",
    originalTransactionId: "2000000800000001",
    webOrderLineItemId: "2000000055555555",
    bundleId: "com.speaksix.app",
    productId: "com.speaksix.monthly",
    subscriptionGroupIdentifier: "21345678",
    purchaseDate: PURCHASED_MS,
    originalPurchaseDate: STARTED_MS,
    expiresDate: PURCHASED_MS + 30 * 86_400_000,
    quantity: 1,
    type: "Auto-Renewable Subscription",
    appAccountToken: TOKEN,
    inAppOwnershipType: "PURCHASED",
    signedDate: PURCHASED_MS + 1000,
    environment: "Production",
    transactionReason: "RENEWAL",
    storefront: "USA",
    storefrontId: "143441",
    price: 9990,
    currency: "USD",
    ...fields,
  };
}

let shared: Chain | null = null;
const testChain = async () => (shared ??= await chain());

async function forwarded(fields: Json = {}, extra: Json = {}): Promise<Json> {
  return {
    signed_transaction: await signJws(await testChain(), transaction(fields)),
    app_user_id: "speaksix-user-81",
    ...extra,
  };
}

function request(body: Json | string, path = "app_store_server"): Request {
  return new Request(`${URL_BASE}/${path}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: HEADER_VALUE,
    },
    body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

async function fixture(
  result: unknown = {
    received: true,
    duplicate: false,
    outcome: "sale",
    sale_id: "sale-1",
    subscription_sequence: 1,
  },
) {
  const calls: StoreEventCall[] = [], logs: ProgramStoreLogEntry[] = [];
  const revenueCalls: StoreEventCall[] = [];
  const handler = createProgramStoreWebhook({
    enabled: () => true,
    apple: { rootSha256: (await testChain()).rootSha256 },
    log: (entry) => logs.push(entry),
    record: async (call) => {
      calls.push(call);
      return result;
    },
    revenue: async (call) => {
      revenueCalls.push(call);
      return { outcome: "recorded" };
    },
  });
  return { handler, calls, revenueCalls, logs };
}

const sha256 = async (value: string) =>
  bytesToHex(
    new Uint8Array(
      await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
    ),
  );

Deno.test("a forwarded App Store payment becomes one plain call, read from Apple's signed payload", async () => {
  const f = await fixture();
  const response = await f.handler(request(await forwarded()));
  assertEquals(response.status, 200);
  const body = await response.json();
  assertEquals([body.received, body.outcome, body.duplicate], [
    true,
    "sale",
    false,
  ]);
  assertEquals(f.calls, [{
    event_id: "2000000812345678",
    type: "renewal",
    environment: "production",
    app_user_id: TOKEN,
    aliases: ["speaksix-user-81"],
    store: "app_store",
    product_id: "com.speaksix.monthly",
    transaction_id: "2000000812345678",
    original_transaction_id: "2000000800000001",
    purchased_at: Math.floor(PURCHASED_MS / 1000),
    currency: "USD",
    amount_minor: 999,
    tax_minor: null,
    store_fee_minor: null,
    usd: null,
    refunded_minor: null,
    bundle_id: "com.speaksix.app",
    started_at: Math.floor(STARTED_MS / 1000),
    header_sha256: await sha256(HEADER_VALUE),
    provider: "app_store_server",
  }]);
  // The same call is the project's revenue (attribution ROI).
  assertEquals(f.revenueCalls, f.calls);
  assertEquals(f.logs, [{
    level: "info",
    worker: "program-store-webhook",
    outcome: "sale",
    request_id: f.logs[0].request_id,
    provider: "app_store_server",
    event_type: "renewal",
    revenue: "recorded",
  }]);
  const written = JSON.stringify(f.logs);
  for (const item of [TOKEN, "speaksix-user-81", "A".repeat(43)]) {
    assert(!written.includes(item), item);
  }
});

Deno.test("purchases, refunds, family sharing and sandbox map the way Apple documents them", () => {
  const read = (fields: Json, user: unknown = "u-81") =>
    normalizeAppStore(transaction(fields), user);
  assertEquals(
    read({ transactionReason: "PURCHASE" }).type,
    "initial_purchase",
  );
  assertEquals(read({ transactionReason: undefined }).type, "initial_purchase");
  const refund = read({
    revocationDate: PURCHASED_MS + 86_400_000,
    revocationReason: 0,
  });
  assertEquals(
    [refund.type, refund.event_id, refund.amount_minor, refund.refunded_minor],
    ["refund", "2000000812345678:refund", null, 999],
  );
  assertEquals(read({ inAppOwnershipType: "FAMILY_SHARED" }).type, "other");
  for (const environment of ["Sandbox", "Xcode", "LocalTesting", undefined]) {
    assertEquals(read({ environment }).environment, "sandbox");
  }
  // Prices are in milliunits of the currency, whatever its minor unit.
  assertEquals(read({ price: 1200000, currency: "JPY" }).amount_minor, 1200);
  assertEquals(read({ price: 4990, currency: "eur" }).amount_minor, 499);
  assertEquals(read({ price: 2500, currency: "KWD" }).amount_minor, 2500);
  // A free trial is a zero payment; the database ignores it.
  assertEquals(
    read({ price: 0, offerDiscountType: "FREE_TRIAL" }).amount_minor,
    0,
  );
  // Without the app's token, the forwarded user ID is the one tried.
  const untagged = read({ appAccountToken: undefined }, "u-81");
  assertEquals([untagged.app_user_id, untagged.aliases], ["u-81", []]);
  assertEquals(read({ appAccountToken: undefined }, 42).app_user_id, null);
  // The token is a UUID: its letter case does not matter, so it is read in lower case.
  assertEquals(
    read({ appAccountToken: TOKEN.toUpperCase() }).app_user_id,
    TOKEN,
  );
});

Deno.test("a forwarded body Apple did not sign is refused before the database", async () => {
  const f = await fixture();
  const other = await chain();
  const cases: Json[] = [
    {},
    { signed_transaction: 42 },
    { signed_transaction: "not.a.jws" },
    { signed_transaction: await signJws(other, transaction()) },
  ];
  for (const body of cases) {
    const response = await f.handler(request(body));
    assertEquals(response.status, 400);
    assertEquals((await response.json()).error, "invalid_signature");
  }
  assertEquals(f.calls, []);
  assert(f.logs.every((entry) => entry.outcome === "invalid_signature"));
});

Deno.test("a signed payload without a transaction or an app is refused", async () => {
  const f = await fixture();
  for (const fields of [{ transactionId: undefined }, { bundleId: "" }]) {
    const response = await f.handler(request(await forwarded(fields)));
    assertEquals(response.status, 400);
    assertEquals((await response.json()).error, "invalid_event");
  }
  assertEquals(f.calls, []);
});

Deno.test("the database's refusals for this connection map like the other tools'", async () => {
  for (
    const [code, status] of [["28000", 401], ["22023", 400]] as const
  ) {
    const calls: StoreEventCall[] = [];
    const handler = createProgramStoreWebhook({
      enabled: () => true,
      apple: { rootSha256: (await testChain()).rootSha256 },
      log: () => {},
      record: async (call) => {
        calls.push(call);
        const { DatabaseBoundaryError } = await import("../_shared/errors.ts");
        throw new DatabaseBoundaryError(code);
      },
      revenue: async () => ({ outcome: "recorded" }),
    });
    const response = await handler(request(await forwarded()));
    assertEquals(response.status, status);
    assertEquals(calls.length, 1);
  }
});
