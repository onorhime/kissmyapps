// Google's Play Developer API, read with the merchant's service account.
//
// A Google Play notification says only that a purchase changed; the purchase,
// its buyer and its money are read here from Google with the service account
// key the merchant gave the console (kept in Vault, handed to this function by
// program_store_google_access). Nothing here trusts the notification beyond the
// purchase token and order ID it names.
//
// Signing in is Google's OAuth 2.0 for service accounts
// (https://developers.google.com/identity/protocols/oauth2/service-account):
// a JWT signed RS256 with the account's private key (PKCS #8), exchanged at
// https://oauth2.googleapis.com/token for an access token of the
// androidpublisher scope. Access tokens are kept per service account in this
// instance until a minute before they expire.
//
// Calls (https://developers.google.com/android-publisher/api-ref/rest):
//   purchases.subscriptionsv2.get     applications/{package}/purchases/subscriptionsv2/tokens/{token}
//   purchases.productsv2.getproductpurchasev2
//                                     applications/{package}/purchases/productsv2/tokens/{token}
//   orders.get                        applications/{package}/orders/{orderId}
// An answer 401 or 403 means Google refused the key or its Play Console
// permissions; 400, 404 and 410 that the purchase or order is not Google's (or
// no longer); anything else, a timeout included, that Google can be asked again.

export const GOOGLE_TOKEN_URL = "https://oauth2.googleapis.com/token";
export const GOOGLE_API_BASE =
  "https://androidpublisher.googleapis.com/androidpublisher/v3";
const SCOPE = "https://www.googleapis.com/auth/androidpublisher";
const TIMEOUT_MS = 8000;
const MAXIMUM_ANSWER_BYTES = 256 * 1024;

export interface GoogleServiceAccount {
  client_email: string;
  private_key: string;
}

export type GoogleFailure = "access_denied" | "not_found" | "unavailable";

export class GoogleApiError extends Error {
  constructor(readonly failure: GoogleFailure, readonly status: number) {
    super(`Google Play Developer API: ${failure} (${status})`);
    this.name = "GoogleApiError";
  }
}

export interface GoogleOptions {
  /** Google's servers unless a test says otherwise. */
  fetch?: typeof fetch;
  /** Milliseconds since the epoch. */
  now?: () => number;
}

type Json = Record<string, unknown>;

function base64Url(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(
    /=+$/u,
    "",
  );
}

function base64UrlText(value: string): string {
  return base64Url(new TextEncoder().encode(value));
}

/** The DER of a PEM private key (PKCS #8), or an error naming no part of it. */
function pkcs8(pem: string): Uint8Array<ArrayBuffer> {
  const body = pem.replace(/-----(BEGIN|END) PRIVATE KEY-----/g, "").replace(
    /\s+/g,
    "",
  );
  if (!/^[A-Za-z0-9+/]+={0,2}$/.test(body)) {
    throw new GoogleApiError("access_denied", 0);
  }
  const binary = atob(body);
  const der = new Uint8Array(new ArrayBuffer(binary.length));
  for (let i = 0; i < binary.length; i++) der[i] = binary.charCodeAt(i);
  return der;
}

/** The signed assertion Google exchanges for an access token. */
export async function signAssertion(
  account: GoogleServiceAccount,
  nowSeconds: number,
): Promise<string> {
  let key: CryptoKey;
  try {
    key = await crypto.subtle.importKey(
      "pkcs8",
      pkcs8(account.private_key),
      { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
      false,
      ["sign"],
    );
  } catch {
    // A key that is not an RSA private key cannot sign in: Google would refuse it too.
    throw new GoogleApiError("access_denied", 0);
  }
  const header = base64UrlText(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = base64UrlText(JSON.stringify({
    iss: account.client_email,
    scope: SCOPE,
    aud: GOOGLE_TOKEN_URL,
    iat: nowSeconds,
    exp: nowSeconds + 3600,
  }));
  const input = `${header}.${claims}`;
  const signature = new Uint8Array(
    await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      key,
      new TextEncoder().encode(input),
    ),
  );
  return `${input}.${base64Url(signature)}`;
}

function failureOf(status: number): GoogleFailure {
  if (status === 401 || status === 403) return "access_denied";
  if (status === 400 || status === 404 || status === 410) return "not_found";
  return "unavailable";
}

async function readAnswer(response: Response): Promise<Json> {
  const text = await response.text();
  if (text.length > MAXIMUM_ANSWER_BYTES) {
    throw new GoogleApiError("unavailable", response.status);
  }
  try {
    const parsed: unknown = JSON.parse(text);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Json;
    }
  } catch {
    // Not JSON: treated as Google being unavailable.
  }
  throw new GoogleApiError("unavailable", response.status);
}

/** Access tokens per service account and key, until a minute before they expire. */
const tokens = new Map<string, { value: string; until: number }>();

/** Forgets every access token kept in this instance (tests). */
export function forgetGoogleTokens(): void {
  tokens.clear();
}

async function sha256(value: string): Promise<string> {
  const digest = new Uint8Array(
    await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
  );
  return base64Url(digest);
}

/** Reads the Play Developer API for one app with one service account. */
export class GooglePlayApi {
  readonly #fetch: typeof fetch;
  readonly #now: () => number;

  constructor(
    readonly packageName: string,
    readonly account: GoogleServiceAccount,
    options: GoogleOptions = {},
  ) {
    this.#fetch = options.fetch ?? fetch;
    this.#now = options.now ?? Date.now;
  }

  async #send(url: string, init: RequestInit): Promise<Response> {
    try {
      return await this.#fetch(url, {
        ...init,
        redirect: "error",
        signal: AbortSignal.timeout(TIMEOUT_MS),
      });
    } catch {
      throw new GoogleApiError("unavailable", 0);
    }
  }

  async #accessToken(): Promise<string> {
    const cacheKey = `${this.account.client_email}:${await sha256(
      this.account.private_key,
    )}`;
    const now = this.#now();
    const kept = tokens.get(cacheKey);
    if (kept && kept.until > now) return kept.value;
    const assertion = await signAssertion(
      this.account,
      Math.floor(now / 1000),
    );
    const response = await this.#send(GOOGLE_TOKEN_URL, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
        assertion,
      }).toString(),
    });
    // Google answers a key it does not know, or a removed one, with 400 invalid_grant.
    if (response.status === 400 || response.status === 401) {
      await response.body?.cancel();
      throw new GoogleApiError("access_denied", response.status);
    }
    if (!response.ok) {
      await response.body?.cancel();
      throw new GoogleApiError(failureOf(response.status), response.status);
    }
    const answer = await readAnswer(response);
    const value = answer.access_token;
    const seconds = typeof answer.expires_in === "number"
      ? answer.expires_in
      : 3600;
    if (typeof value !== "string" || value.length < 1) {
      throw new GoogleApiError("unavailable", response.status);
    }
    tokens.set(cacheKey, {
      value,
      until: now + Math.max(seconds - 60, 0) * 1000,
    });
    return value;
  }

  async #get(path: string): Promise<Json> {
    const token = await this.#accessToken();
    const response = await this.#send(
      `${GOOGLE_API_BASE}/applications/${
        encodeURIComponent(this.packageName)
      }/${path}`,
      { method: "GET", headers: { Authorization: `Bearer ${token}` } },
    );
    if (!response.ok) {
      await response.body?.cancel();
      throw new GoogleApiError(failureOf(response.status), response.status);
    }
    return await readAnswer(response);
  }

  /** A subscription purchase (SubscriptionPurchaseV2). */
  subscription(purchaseToken: string): Promise<Json> {
    return this.#get(
      `purchases/subscriptionsv2/tokens/${encodeURIComponent(purchaseToken)}`,
    );
  }

  /** A one-time product purchase (ProductPurchaseV2). */
  product(purchaseToken: string): Promise<Json> {
    return this.#get(
      `purchases/productsv2/tokens/${encodeURIComponent(purchaseToken)}`,
    );
  }

  /** An order (Order): what the buyer paid, the tax and the merchant's revenue. */
  order(orderId: string): Promise<Json> {
    return this.#get(`orders/${encodeURIComponent(orderId)}`);
  }
}
