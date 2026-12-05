// deno-lint-ignore-file require-await -- Fake adapters keep production async boundaries.
import { assert, assertEquals } from "@std/assert";
import { bytesToHex } from "../_shared/crypto.ts";
import { DatabaseBoundaryError } from "../_shared/errors.ts";
import { GoogleApiError } from "./google.ts";
import type { GoogleFailure } from "./google.ts";
import { firstOrderOf, moneyMinor } from "./google_play.ts";
import type { GoogleReader } from "./google_play.ts";
import {
  createProgramStoreWebhook,
  type GoogleAccess,
  type ProgramStoreLogEntry,
  type StoreEventCall,
} from "./index.ts";

// Google Play's notifications, pushed by Pub/Sub (POST /program-store-webhook/google_play?token=...).

type Json = Record<string, unknown>;
const URL_BASE = "https://functions.example/functions/v1/program-store-webhook";
// What the console shows once; a fixed placeholder, never a real value.
const TOKEN_VALUE = "A".repeat(43);
const ACCESS: GoogleAccess = {
  package_name: "com.speaksix.app",
  client_email: "kma-play@speaksix-play.iam.gserviceaccount.com",
  private_key: "(the key stays in Vault; Google is faked here)",
};
const ORDER_TIME = "2026-12-04T10:15:30.123Z";
const ORDER_SECONDS = Math.floor(Date.parse(ORDER_TIME) / 1000);
const START_SECONDS = Math.floor(Date.parse("2026-11-27T09:00:00Z") / 1000);

const usd = (units: string, nanos: number) => ({
  currencyCode: "USD",
  units,
  nanos,
});

function order(id: string, fields: Json = {}): Json {
  return {
    orderId: id,
    purchaseToken: "tok-1",
    state: "PROCESSED",
    createTime: ORDER_TIME,
    lastEventTime: ORDER_TIME,
    total: usd("9", 990000000),
    tax: usd("0", 830000000),
    developerRevenueInBuyerCurrency: usd("7", 790000000),
    lineItems: [{
      productId: "com.speaksix.monthly",
      total: usd("9", 990000000),
    }],
    ...fields,
  };
}

function subscription(fields: Json = {}): Json {
  return {
    kind: "androidpublisher#subscriptionPurchaseV2",
    regionCode: "US",
    startTime: "2026-11-27T09:00:00Z",
    subscriptionState: "SUBSCRIPTION_STATE_ACTIVE",
    lineItems: [{
      productId: "com.speaksix.monthly",
      expiryTime: "2027-01-04T10:15:30Z",
      latestSuccessfulOrderId: "GPA.3300-0000-0000-00001",
    }],
    externalAccountIdentifiers: {
      obfuscatedExternalAccountId: "speaksix-user-81",
      obfuscatedExternalProfileId: "profile-81",
    },
    ...fields,
  };
}

/** Google, faked: answers by purchase token and order ID; a failure name throws it. */
function reader(answers: {
  subscriptions?: Record<string, Json | GoogleFailure>;
  products?: Record<string, Json | GoogleFailure>;
  orders?: Record<string, Json | GoogleFailure>;
}): GoogleReader & { reads: string[] } {
  const reads: string[] = [];
  const answer = async (
    kind: string,
    table: Record<string, Json | GoogleFailure> | undefined,
    key: string,
  ): Promise<Json> => {
    reads.push(`${kind}:${key}`);
    const value = table?.[key] ?? "not_found";
    if (typeof value === "string") throw new GoogleApiError(value, 0);
    return value;
  };
  return {
    reads,
    subscription: (token) =>
      answer("subscription", answers.subscriptions, token),
    product: (token) => answer("product", answers.products, token),
    order: (id) => answer("order", answers.orders, id),
  } as GoogleReader & { reads: string[] };
}

function push(notification: Json, messageId = "1001"): Json {
  return {
    message: {
      attributes: {},
      data: btoa(JSON.stringify({
        version: "1.0",
        packageName: "com.speaksix.app",
        eventTimeMillis: String(Date.parse(ORDER_TIME)),
        ...notification,
      })),
      messageId,
      publishTime: ORDER_TIME,
    },
    subscription: "projects/speaksix-play/subscriptions/kissmyapps",
  };
}

const bought = (type = 4, purchaseToken = "tok-1") => ({
  subscriptionNotification: {
    version: "1.0",
    notificationType: type,
    purchaseToken,
  },
});

function request(body: Json, token: string | null = TOKEN_VALUE): Request {
  return new Request(
    `${URL_BASE}/google_play${token === null ? "" : `?token=${token}`}`,
    {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    },
  );
}

function fixture(google: GoogleReader, overrides: {
  access?: (hash: string) => Promise<GoogleAccess>;
} = {}) {
  const calls: StoreEventCall[] = [];
  const revenueCalls: StoreEventCall[] = [];
  const problems: Array<[string, string]> = [];
  const logs: ProgramStoreLogEntry[] = [];
  const accessed: string[] = [];
  const handler = createProgramStoreWebhook({
    enabled: () => true,
    log: (entry) => logs.push(entry),
    record: async (call) => {
      calls.push(call);
      return { received: true, duplicate: false, outcome: "sale" };
    },
    revenue: async (call) => {
      revenueCalls.push(call);
      return { outcome: "recorded" };
    },
    googleAccess: overrides.access ?? (async (hash) => {
      accessed.push(hash);
      return ACCESS;
    }),
    googleProblem: async (hash, problem) => {
      problems.push([hash, problem]);
    },
    googleReader: (access) => {
      assertEquals(access, ACCESS);
      return google;
    },
  });
  return { handler, calls, revenueCalls, problems, logs, accessed };
}

const sha256 = async (value: string) =>
  bytesToHex(
    new Uint8Array(
      await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
    ),
  );

Deno.test("a Google Play subscription purchase becomes one plain call, read from Google's subscription and order", async () => {
  const google = reader({
    subscriptions: { "tok-1": subscription() },
    orders: { "GPA.3300-0000-0000-00001": order("GPA.3300-0000-0000-00001") },
  });
  const f = fixture(google);
  const response = await f.handler(request(push(bought())));
  assertEquals(response.status, 200);
  assertEquals((await response.json()).outcome, "sale");
  const hash = await sha256(`Bearer ${TOKEN_VALUE}`);
  assertEquals(f.accessed, [hash]);
  assertEquals(google.reads, [
    "subscription:tok-1",
    "order:GPA.3300-0000-0000-00001",
  ]);
  assertEquals(f.calls, [{
    event_id: "GPA.3300-0000-0000-00001",
    type: "initial_purchase",
    environment: "production",
    app_user_id: "speaksix-user-81",
    aliases: ["profile-81"],
    store: "play_store",
    product_id: "com.speaksix.monthly",
    transaction_id: "GPA.3300-0000-0000-00001",
    original_transaction_id: "GPA.3300-0000-0000-00001",
    purchased_at: ORDER_SECONDS,
    currency: "USD",
    amount_minor: 999,
    tax_minor: 83,
    store_fee_minor: 137,
    usd: null,
    refunded_minor: null,
    package_name: "com.speaksix.app",
    started_at: START_SECONDS,
    header_sha256: hash,
    provider: "google_play",
  }]);
  assertEquals(f.revenueCalls, f.calls);
  assertEquals(f.logs, [{
    level: "info",
    worker: "program-store-webhook",
    outcome: "sale",
    request_id: f.logs[0].request_id,
    provider: "google_play",
    event_type: "initial_purchase",
    revenue: "recorded",
  }]);
  const written = JSON.stringify(f.logs);
  for (const item of [TOKEN_VALUE, "speaksix-user-81", "tok-1"]) {
    assert(!written.includes(item), item);
  }
});

Deno.test("a renewal is the order after the first, and a free trial's first order is free", async () => {
  const renewal = fixture(reader({
    subscriptions: {
      "tok-1": subscription({
        lineItems: [{
          productId: "com.speaksix.monthly",
          latestSuccessfulOrderId: "GPA.3300-0000-0000-00001..2",
        }],
      }),
    },
    orders: {
      "GPA.3300-0000-0000-00001..2": order("GPA.3300-0000-0000-00001..2"),
    },
  }));
  assertEquals((await renewal.handler(request(push(bought(2))))).status, 200);
  assertEquals(
    [
      renewal.calls[0].type,
      renewal.calls[0].event_id,
      renewal.calls[0].transaction_id,
      renewal.calls[0].original_transaction_id,
    ],
    [
      "renewal",
      "GPA.3300-0000-0000-00001..2",
      "GPA.3300-0000-0000-00001..2",
      "GPA.3300-0000-0000-00001",
    ],
  );
  const trial = fixture(reader({
    subscriptions: { "tok-1": subscription() },
    orders: {
      "GPA.3300-0000-0000-00001": order("GPA.3300-0000-0000-00001", {
        total: usd("0", 0),
        tax: usd("0", 0),
        developerRevenueInBuyerCurrency: usd("0", 0),
      }),
    },
  }));
  await trial.handler(request(push(bought())));
  assertEquals(
    [
      trial.calls[0].type,
      trial.calls[0].amount_minor,
      trial.calls[0].store_fee_minor,
    ],
    ["initial_purchase", 0, 0],
  );
  assertEquals(
    firstOrderOf("GPA.1234-5678-9012-34567..10"),
    "GPA.1234-5678-9012-34567",
  );
  assertEquals(
    firstOrderOf("GPA.1234-5678-9012-34567"),
    "GPA.1234-5678-9012-34567",
  );
});

Deno.test("a test purchase is sandbox and its order is not read", async () => {
  const google = reader({
    subscriptions: { "tok-1": subscription({ testPurchase: {} }) },
  });
  const f = fixture(google);
  assertEquals((await f.handler(request(push(bought())))).status, 200);
  assertEquals(google.reads, ["subscription:tok-1"]);
  assertEquals(
    [
      f.calls[0].environment,
      f.calls[0].amount_minor,
      f.calls[0].transaction_id,
    ],
    ["sandbox", null, "GPA.3300-0000-0000-00001"],
  );
});

Deno.test("a one-time product is read from its purchase and order", async () => {
  const google = reader({
    products: {
      "tok-7": {
        kind: "androidpublisher#productPurchaseV2",
        orderId: "GPA.3300-0000-0000-00007",
        obfuscatedExternalAccountId: "speaksix-user-81",
        purchaseCompletionTime: ORDER_TIME,
        purchaseStateContext: { purchaseState: "PURCHASED" },
        productLineItem: [{
          productId: "com.speaksix.lessons10",
          productOfferDetails: { quantity: 1 },
        }],
      },
    },
    orders: {
      "GPA.3300-0000-0000-00007": order("GPA.3300-0000-0000-00007", {
        total: { currencyCode: "JPY", units: "800" },
        tax: { currencyCode: "JPY", units: "73" },
        developerRevenueInBuyerCurrency: { currencyCode: "JPY", units: "618" },
      }),
    },
  });
  const f = fixture(google);
  await f.handler(request(push({
    oneTimeProductNotification: {
      version: "1.0",
      notificationType: 1,
      purchaseToken: "tok-7",
      sku: "com.speaksix.lessons10",
    },
  })));
  const call = f.calls[0];
  assertEquals(
    [
      call.type,
      call.product_id,
      call.transaction_id,
      call.original_transaction_id,
      call.currency,
      call.amount_minor,
      call.tax_minor,
      call.store_fee_minor,
      call.started_at,
    ],
    [
      "initial_purchase",
      "com.speaksix.lessons10",
      "GPA.3300-0000-0000-00007",
      "GPA.3300-0000-0000-00007",
      "JPY",
      800,
      73,
      109,
      null,
    ],
  );
});

Deno.test("a voided purchase is a refund of what Google refunded", async () => {
  const refunded = (refundType: number, messageId: string) =>
    push({
      voidedPurchaseNotification: {
        purchaseToken: "tok-1",
        orderId: "GPA.3300-0000-0000-00001",
        productType: 1,
        refundType,
      },
    }, messageId);
  const full = fixture(reader({
    orders: {
      "GPA.3300-0000-0000-00001": order("GPA.3300-0000-0000-00001", {
        state: "REFUNDED",
        orderHistory: {
          refundEvent: {
            eventTime: ORDER_TIME,
            refundDetails: {
              total: usd("9", 990000000),
              tax: usd("0", 830000000),
            },
            refundReason: "OTHER",
          },
        },
      }),
    },
  }));
  await full.handler(request(refunded(1, "2001")));
  assertEquals(
    [
      full.calls[0].type,
      full.calls[0].event_id,
      full.calls[0].transaction_id,
      full.calls[0].currency,
      full.calls[0].refunded_minor,
      full.calls[0].amount_minor,
    ],
    [
      "refund",
      "GPA.3300-0000-0000-00001:refund",
      "GPA.3300-0000-0000-00001",
      "USD",
      999,
      null,
    ],
  );
  const partial = fixture(reader({
    orders: {
      "GPA.3300-0000-0000-00001": order("GPA.3300-0000-0000-00001", {
        state: "PARTIALLY_REFUNDED",
        orderHistory: {
          partialRefundEvents: [
            {
              createTime: "2026-12-04T11:00:00Z",
              refundDetails: { total: usd("3", 330000000) },
            },
            {
              createTime: "2026-12-04T12:00:00Z",
              refundDetails: { total: usd("2", 0) },
            },
          ],
        },
      }),
    },
  }));
  await partial.handler(request(refunded(2, "2002")));
  assertEquals(
    [partial.calls[0].event_id, partial.calls[0].refunded_minor],
    ["GPA.3300-0000-0000-00001:refund:2002", 200],
  );
  // An order Google no longer has: a full refund takes the whole sale.
  const gone = fixture(reader({}));
  await gone.handler(request(refunded(1, "2003")));
  assertEquals([gone.calls[0].type, gone.calls[0].refunded_minor], [
    "refund",
    null,
  ]);
});

Deno.test("Play Console's test notification and the events that are not payments read nothing from Google", async () => {
  const google = reader({});
  const f = fixture(google);
  await f.handler(
    request(push({ testNotification: { version: "1.0" } }, "3001")),
  );
  await f.handler(request(push(bought(3), "3002")));
  await f.handler(request(push(bought(13), "3003")));
  await f.handler(request(push({
    oneTimeProductNotification: {
      version: "1.0",
      notificationType: 2,
      purchaseToken: "tok-7",
      sku: "x",
    },
  }, "3004")));
  assertEquals(google.reads, []);
  assertEquals(
    f.calls.map((c) => [c.event_id, c.type, c.environment, c.transaction_id]),
    [
      ["test:3001", "other", "sandbox", null],
      ["message:3002", "cancellation", "production", null],
      ["message:3003", "other", "production", null],
      ["message:3004", "other", "production", null],
    ],
  );
});

Deno.test("another app's notification and a purchase Google does not know are answered and ignored", async () => {
  const google = reader({});
  const f = fixture(google);
  const other = push(bought());
  (other.message as Json).data = btoa(JSON.stringify({
    version: "1.0",
    packageName: "com.other.app",
    subscriptionNotification: {
      version: "1.0",
      notificationType: 4,
      purchaseToken: "tok-1",
    },
  }));
  const wrong = await f.handler(request(other));
  assertEquals([wrong.status, (await wrong.json()).reason], [200, "wrong_app"]);
  const unknown = await f.handler(request(push(bought())));
  assertEquals([unknown.status, (await unknown.json()).reason], [
    200,
    "not_found",
  ]);
  assertEquals(google.reads, ["subscription:tok-1"]);
  assertEquals(f.calls, []);
});

Deno.test("when Google refuses the key the connection says so and Pub/Sub sends the notification again", async () => {
  const f = fixture(reader({ subscriptions: { "tok-1": "access_denied" } }));
  const response = await f.handler(request(push(bought())));
  assertEquals(response.status, 503);
  assertEquals((await response.json()).error, "google_access_denied");
  assertEquals(f.problems, [[
    await sha256(`Bearer ${TOKEN_VALUE}`),
    "access_denied",
  ]]);
  assertEquals(f.calls, []);
  const down = fixture(reader({
    subscriptions: { "tok-1": subscription() },
    orders: { "GPA.3300-0000-0000-00001": "unavailable" },
  }));
  const later = await down.handler(request(push(bought())));
  assertEquals([later.status, (await later.json()).error], [
    503,
    "google_unavailable",
  ]);
  assertEquals(down.problems, []);
  // An order Google has not written yet, or one still pending, is asked for again.
  for (
    const answer of [
      "not_found" as const,
      order("GPA.3300-0000-0000-00001", { state: "PENDING" }),
    ]
  ) {
    const early = fixture(reader({
      subscriptions: { "tok-1": subscription() },
      orders: { "GPA.3300-0000-0000-00001": answer },
    }));
    assertEquals((await early.handler(request(push(bought())))).status, 503);
  }
});

Deno.test("the token in the address names the connection", async () => {
  const f = fixture(reader({}));
  const missing = await f.handler(request(push(bought()), null));
  assertEquals([missing.status, (await missing.json()).error], [
    401,
    "missing_authorization",
  ]);
  const odd = await f.handler(request(push(bought()), "not%20a%20token"));
  assertEquals([odd.status, (await odd.json()).error], [
    401,
    "unknown_connection",
  ]);
  const removed = fixture(reader({}), {
    access: async () => {
      throw new DatabaseBoundaryError("28000");
    },
  });
  const gone = await removed.handler(request(push(bought())));
  assertEquals([gone.status, (await gone.json()).error], [
    401,
    "unknown_connection",
  ]);
  const malformed = await f.handler(
    request({ message: { data: "@@", messageId: "1" } }),
  );
  assertEquals([malformed.status, (await malformed.json()).error], [
    400,
    "invalid_event",
  ]);
  assertEquals(f.calls, []);
});

Deno.test("Google's money is read in the minor unit of its currency", () => {
  assertEquals(moneyMinor(usd("9", 990000000)), {
    currency: "USD",
    minor: 999,
  });
  assertEquals(moneyMinor({ currencyCode: "JPY", units: "1200" }), {
    currency: "JPY",
    minor: 1200,
  });
  assertEquals(
    moneyMinor({ currencyCode: "KWD", units: "3", nanos: 500000000 }),
    {
      currency: "KWD",
      minor: 3500,
    },
  );
  assertEquals(moneyMinor({ currencyCode: "USD", nanos: 500000000 }), {
    currency: "USD",
    minor: 50,
  });
  assertEquals(moneyMinor({ currencyCode: "US", units: "1" }), null);
  assertEquals(moneyMinor({ currencyCode: "USD", units: "1.5" }), null);
  assertEquals(
    moneyMinor({ currencyCode: "USD", units: "1", nanos: 1e9 }),
    null,
  );
  assertEquals(moneyMinor(null), null);
});
