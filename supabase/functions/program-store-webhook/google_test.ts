// deno-lint-ignore-file require-await -- Fake adapters keep production async boundaries.
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  forgetGoogleTokens,
  GOOGLE_API_BASE,
  GOOGLE_TOKEN_URL,
  GoogleApiError,
  GooglePlayApi,
  signAssertion,
} from "./google.ts";

// A service account made for this test: the key never leaves it.
const LABEL = "PRIVATE KEY";
async function account() {
  const pair = await crypto.subtle.generateKey(
    {
      name: "RSASSA-PKCS1-v1_5",
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: "SHA-256",
    },
    true,
    ["sign", "verify"],
  );
  const der = new Uint8Array(
    await crypto.subtle.exportKey("pkcs8", pair.privateKey),
  );
  let binary = "";
  for (const byte of der) binary += String.fromCharCode(byte);
  const lines = btoa(binary).match(/.{1,64}/g)!.join("\n");
  return {
    publicKey: pair.publicKey,
    account: {
      client_email: "kma-play@speaksix-play.iam.gserviceaccount.com",
      private_key:
        `-----BEGIN ${LABEL}-----\n${lines}\n-----END ${LABEL}-----\n`,
    },
  };
}

function fromBase64Url(value: string): Uint8Array<ArrayBuffer> {
  const binary = atob(value.replaceAll("-", "+").replaceAll("_", "/"));
  const bytes = new Uint8Array(new ArrayBuffer(binary.length));
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

const NOW = Date.UTC(2026, 11, 5, 12, 0, 0);

Deno.test("the sign-in assertion is a JWT Google's token endpoint accepts, signed with the account's key", async () => {
  const { account: a, publicKey } = await account();
  const jwt = await signAssertion(a, NOW / 1000);
  const [header, claims, signature] = jwt.split(".");
  assertEquals(
    JSON.parse(new TextDecoder().decode(fromBase64Url(header))),
    { alg: "RS256", typ: "JWT" },
  );
  assertEquals(JSON.parse(new TextDecoder().decode(fromBase64Url(claims))), {
    iss: a.client_email,
    scope: "https://www.googleapis.com/auth/androidpublisher",
    aud: "https://oauth2.googleapis.com/token",
    iat: NOW / 1000,
    exp: NOW / 1000 + 3600,
  });
  assert(
    await crypto.subtle.verify(
      "RSASSA-PKCS1-v1_5",
      publicKey,
      fromBase64Url(signature),
      new TextEncoder().encode(`${header}.${claims}`),
    ),
  );
});

Deno.test("a key that is not one is refused before anything is sent", async () => {
  const { account: a } = await account();
  await assertRejects(
    () => signAssertion({ ...a, private_key: "not a key" }, NOW / 1000),
    GoogleApiError,
    "access_denied",
  );
});

type Seen = { url: string; method: string; auth: string | null; body: string };

function google(
  answers: Record<string, () => Response>,
): { fetch: typeof fetch; seen: Seen[] } {
  const seen: Seen[] = [];
  const fake = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input);
    seen.push({
      url,
      method: init?.method ?? "GET",
      auth: new Headers(init?.headers).get("authorization"),
      body: typeof init?.body === "string" ? init.body : "",
    });
    const answer = answers[url.split("?")[0]];
    return answer ? answer() : new Response("{}", { status: 404 });
  }) as typeof fetch;
  return { fetch: fake, seen };
}

const json = (body: unknown, status = 200) => () =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });

const BASE = `${GOOGLE_API_BASE}/applications/com.speaksix.app`;

Deno.test("each read signs in once, then asks Google with the access token, until it is about to expire", async () => {
  forgetGoogleTokens();
  const { account: a } = await account();
  let now = NOW;
  const g = google({
    [GOOGLE_TOKEN_URL]: json({
      access_token: "test-access-aaaa",
      expires_in: 3599,
      token_type: "Bearer",
    }),
    [`${BASE}/purchases/subscriptionsv2/tokens/tok%2Fen.1`]: json({
      kind: "androidpublisher#subscriptionPurchaseV2",
    }),
    [`${BASE}/orders/GPA.3300-0000-0000-00001..0`]: json({
      orderId: "GPA.3300-0000-0000-00001..0",
    }),
    [`${BASE}/purchases/productsv2/tokens/one-time`]: json({
      orderId: "GPA.3300-0000-0000-00007",
    }),
  });
  const api = new GooglePlayApi("com.speaksix.app", a, {
    fetch: g.fetch,
    now: () => now,
  });
  assertEquals(
    (await api.subscription("tok/en.1")).kind,
    "androidpublisher#subscriptionPurchaseV2",
  );
  assertEquals(
    (await api.order("GPA.3300-0000-0000-00001..0")).orderId,
    "GPA.3300-0000-0000-00001..0",
  );
  assertEquals(
    (await api.product("one-time")).orderId,
    "GPA.3300-0000-0000-00007",
  );
  assertEquals(g.seen.map((s) => [s.method, s.url.replace(BASE, "")]), [
    ["POST", GOOGLE_TOKEN_URL],
    ["GET", "/purchases/subscriptionsv2/tokens/tok%2Fen.1"],
    ["GET", "/orders/GPA.3300-0000-0000-00001..0"],
    ["GET", "/purchases/productsv2/tokens/one-time"],
  ]);
  const form = new URLSearchParams(g.seen[0].body);
  assertEquals(
    form.get("grant_type"),
    "urn:ietf:params:oauth:grant-type:jwt-bearer",
  );
  assertEquals(form.get("assertion")!.split(".").length, 3);
  assert(g.seen.slice(1).every((s) => s.auth === "Bearer test-access-aaaa"));
  // Kept until a minute before Google said it expires.
  now = NOW + 3500_000;
  await api.order("GPA.3300-0000-0000-00001..0");
  assertEquals(g.seen.filter((s) => s.url === GOOGLE_TOKEN_URL).length, 1);
  now = NOW + 3540_000;
  await api.order("GPA.3300-0000-0000-00001..0");
  assertEquals(g.seen.filter((s) => s.url === GOOGLE_TOKEN_URL).length, 2);
});

Deno.test("Google's refusals become access_denied, not_found or unavailable", async () => {
  const { account: a } = await account();
  const cases: Array<[() => Response, () => Response, string]> = [
    [json({ error: "invalid_grant" }, 400), json({}), "access_denied"],
    [json({ error: "unauthorized_client" }, 401), json({}), "access_denied"],
    [json({}, 503), json({}), "unavailable"],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      json({}, 403),
      "access_denied",
    ],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      json({}, 401),
      "access_denied",
    ],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      json({}, 404),
      "not_found",
    ],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      json({}, 410),
      "not_found",
    ],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      json({}, 400),
      "not_found",
    ],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      json({}, 429),
      "unavailable",
    ],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      json({}, 500),
      "unavailable",
    ],
    [
      json({ access_token: "aaaa-access", expires_in: 3600 }),
      () => new Response("<html>", { status: 200 }),
      "unavailable",
    ],
  ];
  for (const [token, order, failure] of cases) {
    forgetGoogleTokens();
    const g = google({
      [GOOGLE_TOKEN_URL]: token,
      [`${BASE}/orders/GPA.1`]: order,
    });
    const api = new GooglePlayApi("com.speaksix.app", a, { fetch: g.fetch });
    const error = await assertRejects(() => api.order("GPA.1"), GoogleApiError);
    assertEquals(error.failure, failure);
  }
  forgetGoogleTokens();
  const offline = new GooglePlayApi("com.speaksix.app", a, {
    fetch: (() => Promise.reject(new TypeError("network"))) as typeof fetch,
  });
  const error = await assertRejects(
    () => offline.order("GPA.1"),
    GoogleApiError,
  );
  assertEquals(error.failure, "unavailable");
});
