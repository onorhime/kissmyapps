// RevenueCat and Adapty webhooks for in-app subscriptions (affiliate Phase 8),
// App Store purchases sent by the merchant's own server, and Google Play's
// notifications.
//
// POST /functions/v1/program-store-webhook/revenuecat, /adapty,
// /app_store_server and /google_play. The merchant
// pastes the address and an Authorization header value the console showed once
// into the tool's webhook settings. Google's Pub/Sub push cannot add a header,
// so for Google Play the value after "Bearer " comes in the address as
// ?token=<value> and is hashed as "Bearer <value>". This function never sees that value again
// in clear: it hashes the header of each call (SHA-256) and the database looks
// the connection up by the hash. The tool's body is turned into one plain shape
// and handed to record_program_store_event, which stores the call once per
// event ID and turns a purchase into a program sale when it can find the
// creator. Right after that call succeeds, the same body goes to
// attribution_store_revenue (every connection), which records the payment as the project's
// revenue (attribution ROI); its failure is logged and never changes the answer
// the tool gets. Nothing else of the body is kept or logged: no app user ID,
// alias, email, device or attribution data leaves this function except the app
// user ID and aliases passed to those two calls, used for a lookup and dropped.
//
// Fields read, as the tools document them:
//   RevenueCat (https://www.revenuecat.com/docs/integrations/webhooks/event-types-and-fields):
//     event.id, type, app_user_id, original_app_user_id, aliases, environment,
//     store, product_id, transaction_id, original_transaction_id,
//     purchased_at_ms, currency, price, price_in_purchased_currency,
//     tax_percentage, commission_percentage, cancel_reason. Proceeds are
//     price * (1 - tax_percentage - commission_percentage), as RevenueCat's
//     taxes and commissions page says.
//   Adapty (https://adapty.io/docs/webhook-event-types-and-fields):
//     event_type, customer_user_id, profile_id, event_datetime and
//     event_properties.profile_event_id, environment, store, vendor_product_id,
//     transaction_id, original_transaction_id, purchase_date, currency,
//     price_local, price_usd, tax_amount_local, net_revenue_local,
//     net_revenue_usd, proceeds_local, proceeds_usd. Adapty's Save sends a POST
//     with the body {} to check the address: it is answered 200.
//   App Store, sent by the merchant's server (apple.ts): the body is
//     {"signed_transaction": "<JWS>", "app_user_id": "<the app's user ID>"}.
//     The JWS is Apple's signed transaction exactly as the server got it from
//     App Store Server Notifications V2 or the App Store Server API. It is
//     trusted only after its x5c chain checks out to Apple Root CA - G3 (pinned
//     by fingerprint) and its ES256 signature verifies; the merchant's server
//     is never trusted for amounts. Read from the transaction
//     (https://developer.apple.com/documentation/appstoreserverapi/jwstransactiondecodedpayload):
//     transactionId, originalTransactionId, bundleId, productId, purchaseDate,
//     originalPurchaseDate, price (milliunits), currency, environment,
//     transactionReason, inAppOwnershipType, appAccountToken, revocationDate.
//     A transaction with revocationDate is a refund. Apple sends no tax or
//     commission figures, so the database takes off the commission the
//     merchant chose (15% or 30%).
//   Google Play (google_play.ts, google.ts): the body is Pub/Sub's push of a
//     Real-time developer notification. The connection's package name and
//     service account key come from program_store_google_access; the purchase
//     and its order are read from Google's Play Developer API with that key,
//     never from the notification. When Google refuses the key the connection
//     is marked (program_store_google_problem) and the call answered 503, so
//     Pub/Sub sends it again; a purchase token Google does not know is answered
//     200 and ignored, since sending it again cannot help.
import { DatabaseBoundaryError, RequestError } from "../_shared/errors.ts";
import { bytesToHex } from "../_shared/crypto.ts";
import {
  errorResponse,
  jsonResponse,
  readRequestBytes,
  requestId,
  requireJsonContentType,
  requireMethod,
} from "../_shared/http.ts";
import { serviceClient } from "../_shared/supabase.ts";
import { isPlainObject } from "../_shared/validation.ts";
import {
  currencyCode,
  epochSeconds,
  finite,
  text,
  toMinor,
} from "./normalize.ts";
import { AppleSignatureError, verifyAppleJws } from "./apple.ts";
import type { AppleVerifyOptions } from "./apple.ts";
import { GoogleApiError, GooglePlayApi } from "./google.ts";
import type { GoogleOptions, GoogleServiceAccount } from "./google.ts";
import { normalizeGooglePlay, readPubSubPush } from "./google_play.ts";
import type { GoogleReader } from "./google_play.ts";

export { epochSeconds, toMinor };

const WORKER = "program-store-webhook";
const MAXIMUM_BODY_BYTES = 256 * 1024;
const MAXIMUM_AUTHORIZATION_LENGTH = 1024;
const MAXIMUM_ALIASES = 20;

type Json = Record<string, unknown>;

export type StoreProvider =
  | "revenuecat"
  | "adapty"
  | "app_store_server"
  | "google_play";
export type StoreEventType =
  | "initial_purchase"
  | "renewal"
  | "refund"
  | "cancellation"
  | "other";
export type StoreName =
  | "app_store"
  | "play_store"
  | "stripe"
  | "amazon"
  | "other";

/** What record_program_store_event receives, besides the header hash and the tool. */
export interface NormalizedStoreEvent {
  event_id: string;
  type: StoreEventType;
  environment: "production" | "sandbox";
  app_user_id: string | null;
  aliases: string[];
  store: StoreName | null;
  product_id: string | null;
  transaction_id: string | null;
  original_transaction_id: string | null;
  /** Epoch seconds. */
  purchased_at: number | null;
  currency: string | null;
  amount_minor: number | null;
  tax_minor: number | null;
  store_fee_minor: number | null;
  usd: { amount_minor: number | null; proceeds_minor: number | null } | null;
  refunded_minor: number | null;
}

export interface StoreEventCall extends NormalizedStoreEvent {
  header_sha256: string;
  provider: StoreProvider;
  /** App Store sent by the merchant's server: the app the transaction is for. */
  bundle_id?: string;
  /** App Store sent by the merchant's server, Google Play: when the subscription started, epoch seconds. */
  started_at?: number | null;
  /** Google Play: the app the order is for. */
  package_name?: string;
}

/** A Google Play connection's app and service account, from program_store_google_access. */
export interface GoogleAccess extends GoogleServiceAccount {
  package_name: string;
}

export interface ProgramStoreLogEntry {
  level: "info" | "warning" | "error";
  worker: typeof WORKER;
  outcome: string;
  request_id: string;
  provider?: StoreProvider;
  event_type?: StoreEventType;
  database_code?: string;
  /** What attribution_store_revenue did with the call, or "failed". */
  revenue?: StoreRevenueOutcome | "failed";
}

/** attribution_store_revenue's answer. */
export type StoreRevenueOutcome =
  | "recorded"
  | "duplicate"
  | "skipped"
  | "ignored";
const REVENUE_OUTCOMES: ReadonlySet<string> = new Set([
  "recorded",
  "duplicate",
  "skipped",
  "ignored",
]);

export interface ProgramStoreWebhookDependencies {
  enabled: () => boolean;
  /** Checks Apple's signature on a forwarded transaction; Apple's root unless a test says otherwise. */
  apple: AppleVerifyOptions;
  record: (call: StoreEventCall) => Promise<unknown>;
  /** The same call for the project's revenue, after record succeeded. */
  revenue: (call: StoreEventCall) => Promise<unknown>;
  /** Google Play: the connection's app and key, by the hash of "Bearer <token>". */
  googleAccess: (headerSha256: string) => Promise<GoogleAccess>;
  /** Google Play: says on the connection that Google refused its key. */
  googleProblem: (
    headerSha256: string,
    problem: "access_denied",
  ) => Promise<void>;
  /** Google's API for one connection; Google's servers unless a test says otherwise. */
  googleReader: (access: GoogleAccess) => GoogleReader;
  log: (entry: ProgramStoreLogEntry) => void;
}

function invalidEvent(): never {
  throw new RequestError(400, "invalid_event", "Invalid provider event.");
}

/** A share of the price from 0 to 1, else null. */
function share(value: unknown): number | null {
  const number = finite(value);
  return number !== null && number >= 0 && number <= 1 ? number : null;
}

function aliasList(appUserId: string | null, values: unknown[]): string[] {
  const seen = new Set<string>(appUserId === null ? [] : [appUserId]);
  const list: string[] = [];
  for (const value of values) {
    const alias = text(value);
    if (alias === null || seen.has(alias)) continue;
    seen.add(alias);
    list.push(alias);
    if (list.length >= MAXIMUM_ALIASES) break;
  }
  return list;
}

const REVENUECAT_STORES: Readonly<Record<string, StoreName>> = {
  APP_STORE: "app_store",
  MAC_APP_STORE: "app_store",
  PLAY_STORE: "play_store",
  AMAZON: "amazon",
  STRIPE: "stripe",
};

/** Tax and the store's cut of an amount, never more than the amount together. */
function cut(
  amount: number | null,
  taxShare: number | null,
  feeShare: number | null,
): { tax: number | null; fee: number | null } {
  if (amount === null) return { tax: null, fee: null };
  const tax = taxShare === null
    ? null
    : Math.min(Math.round(amount * taxShare), amount);
  const fee = feeShare === null
    ? null
    : Math.min(Math.round(amount * feeShare), amount - (tax ?? 0));
  return { tax, fee };
}

/** A RevenueCat webhook body: {api_version, event}. */
export function normalizeRevenueCat(body: Json): NormalizedStoreEvent {
  const e = body.event;
  if (!isPlainObject(e)) invalidEvent();
  const eventId = text(e.id);
  if (eventId === null) invalidEvent();
  const local = finite(e.price_in_purchased_currency);
  const usdPrice = finite(e.price);
  let type: StoreEventType;
  switch (e.type) {
    case "INITIAL_PURCHASE":
    case "NON_RENEWING_PURCHASE":
      type = "initial_purchase";
      break;
    case "RENEWAL":
      type = "renewal";
      break;
    case "CANCELLATION":
      // A refund is a CANCELLATION with the reason CUSTOMER_SUPPORT and a
      // negative price.
      type = e.cancel_reason === "CUSTOMER_SUPPORT" || (local ?? 0) < 0 ||
          (usdPrice ?? 0) < 0
        ? "refund"
        : "cancellation";
      break;
    default:
      type = "other";
  }
  const rawStore = typeof e.store === "string" ? e.store : null;
  const store: StoreName | null = rawStore === null
    ? null
    : REVENUECAT_STORES[rawStore] ?? "other";
  const currency = currencyCode(e.currency);
  const appUserId = text(e.app_user_id);
  const purchasedMs = finite(e.purchased_at_ms);
  const event: NormalizedStoreEvent = {
    event_id: eventId,
    type,
    // The test store is never real money, whatever environment it names.
    environment: e.environment === "PRODUCTION" && rawStore !== "TEST_STORE"
      ? "production"
      : "sandbox",
    app_user_id: appUserId,
    aliases: aliasList(appUserId, [
      e.original_app_user_id,
      ...(Array.isArray(e.aliases) ? e.aliases : []),
    ]),
    store,
    product_id: text(e.product_id),
    transaction_id: text(e.transaction_id),
    original_transaction_id: text(e.original_transaction_id),
    purchased_at: purchasedMs !== null && purchasedMs > 0
      ? Math.floor(purchasedMs / 1000)
      : null,
    currency,
    amount_minor: null,
    tax_minor: null,
    store_fee_minor: null,
    usd: null,
    refunded_minor: null,
  };
  const taxShare = share(e.tax_percentage);
  const feeShare = share(e.commission_percentage);
  if (type === "initial_purchase" || type === "renewal") {
    event.amount_minor = toMinor(local, currency);
    const localCut = cut(event.amount_minor, taxShare, feeShare);
    event.tax_minor = localCut.tax;
    event.store_fee_minor = localCut.fee;
    if (usdPrice !== null) {
      event.usd = {
        amount_minor: toMinor(usdPrice, "USD"),
        proceeds_minor: taxShare !== null && feeShare !== null
          ? Math.max(
            Math.round(Math.abs(usdPrice) * (1 - taxShare - feeShare) * 100),
            0,
          )
          : null,
      };
    }
  } else if (type === "refund") {
    event.refunded_minor = toMinor(local, currency);
    if (usdPrice !== null) {
      event.usd = {
        amount_minor: toMinor(usdPrice, "USD"),
        proceeds_minor: null,
      };
    }
  }
  return event;
}

const ADAPTY_TYPES: Readonly<Record<string, StoreEventType>> = {
  subscription_started: "initial_purchase",
  trial_converted: "initial_purchase",
  non_subscription_purchase: "initial_purchase",
  subscription_renewed: "renewal",
  subscription_refunded: "refund",
  non_subscription_purchase_refunded: "refund",
  subscription_renewal_cancelled: "cancellation",
  trial_renewal_cancelled: "cancellation",
};

const ADAPTY_STORES: Readonly<Record<string, StoreName>> = {
  app_store: "app_store",
  play_store: "play_store",
  stripe: "stripe",
  amazon: "amazon",
};

/** An Adapty webhook body: the profile, event_type and event_properties. */
export function normalizeAdapty(body: Json): NormalizedStoreEvent {
  const p = body.event_properties;
  if (!isPlainObject(p)) invalidEvent();
  const eventId = text(p.profile_event_id);
  if (eventId === null) invalidEvent();
  const type: StoreEventType = typeof body.event_type === "string" &&
      Object.hasOwn(ADAPTY_TYPES, body.event_type)
    ? ADAPTY_TYPES[body.event_type]
    : "other";
  const rawStore = typeof p.store === "string" ? p.store : null;
  const currency = currencyCode(p.currency);
  const appUserId = text(body.customer_user_id);
  const event: NormalizedStoreEvent = {
    event_id: eventId,
    type,
    environment: p.environment === "Production" ? "production" : "sandbox",
    app_user_id: appUserId,
    aliases: aliasList(appUserId, [body.profile_id]),
    store: rawStore === null ? null : ADAPTY_STORES[rawStore] ?? "other",
    product_id: text(p.vendor_product_id),
    transaction_id: text(p.transaction_id),
    original_transaction_id: text(p.original_transaction_id),
    purchased_at: epochSeconds(p.purchase_date) ??
      epochSeconds(body.event_datetime),
    currency,
    amount_minor: null,
    tax_minor: null,
    store_fee_minor: null,
    usd: null,
    refunded_minor: null,
  };
  if (type === "initial_purchase" || type === "renewal") {
    const amount = toMinor(p.price_local, currency);
    // The tax is included in the price. Net revenue is the price after the
    // store's cut and the tax; the store's cut is what lies between them.
    const tax = amount === null ? null : (() => {
      const value = toMinor(p.tax_amount_local, currency);
      return value === null ? null : Math.min(value, amount);
    })();
    // Without net revenue, proceeds (after the cut, tax still inside) lose
    // the tax share the way Adapty computes net revenue from them.
    const untaxed = amount !== null && amount > 0 && tax !== null
      ? (amount - tax) / amount
      : 1;
    const netOf = (net: unknown, proceeds: unknown, code: string | null) => {
      const value = toMinor(net, code);
      if (value !== null) return value;
      const gross = toMinor(proceeds, code);
      return gross === null ? null : Math.round(gross * untaxed);
    };
    const net = netOf(p.net_revenue_local, p.proceeds_local, currency);
    event.amount_minor = amount;
    event.tax_minor = tax;
    event.store_fee_minor = amount === null || net === null
      ? null
      : Math.max(amount - (tax ?? 0) - Math.min(net, amount), 0);
    if (finite(p.price_usd) !== null) {
      event.usd = {
        amount_minor: toMinor(p.price_usd, "USD"),
        proceeds_minor: netOf(p.net_revenue_usd, p.proceeds_usd, "USD"),
      };
    }
  } else if (type === "refund") {
    event.refunded_minor = toMinor(p.price_local, currency);
    if (finite(p.price_usd) !== null) {
      event.usd = {
        amount_minor: toMinor(p.price_usd, "USD"),
        proceeds_minor: null,
      };
    }
  }
  return event;
}

/**
 * A transaction the merchant's own server forwards: {signed_transaction, app_user_id}.
 * Everything is read from Apple's signed payload (JWSTransactionDecodedPayload,
 * https://developer.apple.com/documentation/appstoreserverapi/jwstransactiondecodedpayload):
 * transactionId, originalTransactionId, bundleId, productId, purchaseDate,
 * originalPurchaseDate, price (milliunits), currency, environment,
 * transactionReason, inAppOwnershipType, revocationDate and appAccountToken.
 * The merchant's word is only the app user ID, which is tried after the
 * appAccountToken the app set on the purchase.
 */
export function normalizeAppStore(
  payload: Json,
  forwardedUserId: unknown,
): NormalizedStoreEvent & { bundle_id: string; started_at: number | null } {
  const transactionId = text(payload.transactionId);
  const bundleId = text(payload.bundleId);
  if (transactionId === null || bundleId === null) invalidEvent();
  const seconds = (value: unknown) => {
    const ms = finite(value);
    return ms !== null && ms > 0 ? Math.floor(ms / 1000) : null;
  };
  const currency = currencyCode(payload.currency);
  const milliunits = finite(payload.price);
  const amount = milliunits === null
    ? null
    : toMinor(milliunits / 1000, currency);
  const refunded = finite(payload.revocationDate) !== null;
  // A UUID, so its letter case carries no meaning; SDKs identify people in lower case.
  const token = text(payload.appAccountToken)?.toLowerCase() ?? null;
  const appUserId = token ?? text(forwardedUserId);
  // Someone in the buyer's Family Sharing group did not pay for it.
  const shared = payload.inAppOwnershipType === "FAMILY_SHARED";
  const type: StoreEventType = refunded
    ? "refund"
    : shared
    ? "other"
    : payload.transactionReason === "RENEWAL"
    ? "renewal"
    : "initial_purchase";
  return {
    event_id: refunded ? `${transactionId}:refund` : transactionId,
    type,
    environment: payload.environment === "Production"
      ? "production"
      : "sandbox",
    app_user_id: appUserId,
    aliases: aliasList(appUserId, [forwardedUserId]),
    store: "app_store",
    product_id: text(payload.productId),
    transaction_id: transactionId,
    original_transaction_id: text(payload.originalTransactionId),
    purchased_at: seconds(payload.purchaseDate),
    currency,
    amount_minor: refunded ? null : amount,
    // Apple's payload says neither: the database takes off the store's cut at
    // the rate set on the connection.
    tax_minor: null,
    store_fee_minor: null,
    usd: null,
    refunded_minor: refunded ? amount : null,
    bundle_id: bundleId,
    started_at: seconds(payload.originalPurchaseDate),
  };
}

async function sha256Hex(value: string): Promise<string> {
  return bytesToHex(
    new Uint8Array(
      await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)),
    ),
  );
}

function providerOf(url: string): StoreProvider | null {
  const last = new URL(url).pathname.split("/").filter(Boolean).pop();
  return last === "revenuecat" || last === "adapty" ||
      last === "app_store_server" || last === "google_play"
    ? last
    : null;
}

/** The access program_store_google_access answers, or a boundary error. */
function readGoogleAccess(value: unknown): GoogleAccess {
  if (
    !isPlainObject(value) || typeof value.package_name !== "string" ||
    typeof value.client_email !== "string" ||
    typeof value.private_key !== "string"
  ) throw new DatabaseBoundaryError();
  return {
    package_name: value.package_name,
    client_email: value.client_email,
    private_key: value.private_key,
  };
}

function defaults(google: GoogleOptions = {}): ProgramStoreWebhookDependencies {
  return {
    enabled: () => Deno.env.get("PROGRAM_STORE_WEBHOOK_ENABLED") === "true",
    apple: {},
    googleAccess: async (headerSha256) => {
      const { data, error } = await serviceClient().rpc(
        "program_store_google_access",
        { p_header_sha256: headerSha256 },
      );
      if (error) throw new DatabaseBoundaryError(error.code);
      return readGoogleAccess(data);
    },
    googleProblem: async (headerSha256, problem) => {
      const { error } = await serviceClient().rpc(
        "program_store_google_problem",
        { p_header_sha256: headerSha256, p_problem: problem },
      );
      if (error) throw new DatabaseBoundaryError(error.code);
    },
    googleReader: (access) =>
      new GooglePlayApi(access.package_name, access, google),
    log: (entry) => console.log(JSON.stringify(entry)),
    record: async (call) => {
      const { data, error } = await serviceClient().rpc(
        "record_program_store_event",
        { p: call },
      );
      if (error) throw new DatabaseBoundaryError(error.code);
      return data;
    },
    revenue: async (call) => {
      const { data, error } = await serviceClient().rpc(
        "attribution_store_revenue",
        { p: call },
      );
      if (error) throw new DatabaseBoundaryError(error.code);
      return data;
    },
  };
}

/** The database code of a refusal, when it is one. */
function databaseCode(error: unknown): string | undefined {
  const code = error instanceof DatabaseBoundaryError
    ? error.databaseCode
    : undefined;
  return code && /^[0-9A-Z]{5}$/.test(code) ? code : undefined;
}

/**
 * Google Play's connection value: Pub/Sub cannot send a header, so the token is
 * in the address, hashed as the header value "Bearer <token>" would be.
 */
function googleAuthorization(url: string): string {
  const token = new URL(url).searchParams.get("token") ?? "";
  if (token === "") return "";
  if (!/^[A-Za-z0-9_-]{16,128}$/.test(token)) {
    throw new RequestError(
      401,
      "unknown_connection",
      "Provider authentication failed.",
    );
  }
  return `Bearer ${token}`;
}

export function createProgramStoreWebhook(
  overrides: Partial<ProgramStoreWebhookDependencies> = {},
  google: GoogleOptions = {},
) {
  const deps: ProgramStoreWebhookDependencies = {
    ...defaults(google),
    ...overrides,
  };
  return async (request: Request): Promise<Response> => {
    const rid = requestId(request);
    // Only values that passed their checks are ever logged.
    const seen: { provider?: StoreProvider; event_type?: StoreEventType } = {};
    const answer = (
      outcome: string,
      body: Json,
      revenue?: StoreRevenueOutcome | "failed",
    ): Response => {
      deps.log({
        level: "info",
        worker: WORKER,
        outcome,
        request_id: rid,
        ...seen,
        ...(revenue ? { revenue } : {}),
      });
      return jsonResponse(200, { received: true, ...body, request_id: rid }, {
        "X-Request-ID": rid,
      });
    };
    // The project's revenue: whatever happens here, the tool's answer stays.
    const recordRevenue = async (
      call: StoreEventCall,
    ): Promise<StoreRevenueOutcome | "failed"> => {
      try {
        const result: unknown = await deps.revenue(call);
        if (
          !isPlainObject(result) || typeof result.outcome !== "string" ||
          !REVENUE_OUTCOMES.has(result.outcome)
        ) throw new DatabaseBoundaryError();
        return result.outcome as StoreRevenueOutcome;
      } catch (caught) {
        const code = databaseCode(caught);
        deps.log({
          level: "warning",
          worker: WORKER,
          outcome: "revenue_failed",
          request_id: rid,
          ...seen,
          ...(code ? { database_code: code } : {}),
        });
        return "failed";
      }
    };
    try {
      requireMethod(request, ["POST"]);
      requireJsonContentType(request);
      if (request.headers.has("origin")) {
        throw new RequestError(
          403,
          "browser_request_rejected",
          "Provider authentication is required.",
        );
      }
      if (!deps.enabled()) {
        throw new RequestError(
          503,
          "program_store_webhook_disabled",
          "This provider endpoint is not enabled.",
        );
      }
      const provider = providerOf(request.url);
      if (provider === null) {
        throw new RequestError(404, "unknown_provider", "Unknown provider.");
      }
      seen.provider = provider;
      const authorization = provider === "google_play"
        ? googleAuthorization(request.url)
        : request.headers.get("authorization")?.trim() ?? "";
      if (authorization === "") {
        throw new RequestError(
          401,
          "missing_authorization",
          "Provider authentication is required.",
        );
      }
      if (authorization.length > MAXIMUM_AUTHORIZATION_LENGTH) {
        throw new RequestError(
          401,
          "unknown_connection",
          "Provider authentication failed.",
        );
      }

      const raw = await readRequestBytes(request, MAXIMUM_BODY_BYTES);
      let body: Json;
      try {
        const parsed: unknown = JSON.parse(
          new TextDecoder("utf-8", { fatal: true }).decode(raw),
        );
        if (!isPlainObject(parsed)) throw new Error("not an object");
        body = parsed;
      } catch {
        invalidEvent();
      }
      // Adapty checks a new address with an empty object when the merchant saves.
      if (provider === "adapty" && Object.keys(body).length === 0) {
        return answer("verification", { verified: true });
      }
      const headerSha256 = await sha256Hex(authorization);
      let event: NormalizedStoreEvent;
      if (provider === "google_play") {
        const push = readPubSubPush(body);
        const access = await deps.googleAccess(headerSha256);
        // Another app's notification on this subscription: sending it again cannot help.
        if (push.package_name !== access.package_name) {
          return answer("ignored_wrong_app", {
            outcome: "ignored",
            reason: "wrong_app",
          });
        }
        try {
          event = await normalizeGooglePlay(push, deps.googleReader(access));
        } catch (caught) {
          if (!(caught instanceof GoogleApiError)) throw caught;
          if (caught.failure === "not_found") {
            return answer("ignored_not_found", {
              outcome: "ignored",
              reason: "not_found",
            });
          }
          if (caught.failure === "access_denied") {
            try {
              await deps.googleProblem(headerSha256, "access_denied");
            } catch {
              // The console misses the note this time; the answer stays the same.
            }
            throw new RequestError(
              503,
              "google_access_denied",
              "Google refused the service account.",
            );
          }
          throw new RequestError(
            503,
            "google_unavailable",
            "Google could not be reached.",
          );
        }
      } else if (provider === "app_store_server") {
        let signed: Json;
        try {
          signed = await verifyAppleJws(body.signed_transaction, deps.apple);
        } catch (caught) {
          if (!(caught instanceof AppleSignatureError)) throw caught;
          throw new RequestError(
            400,
            "invalid_signature",
            "The App Store signature could not be verified.",
          );
        }
        event = normalizeAppStore(signed, body.app_user_id);
      } else {
        event = provider === "revenuecat"
          ? normalizeRevenueCat(body)
          : normalizeAdapty(body);
      }
      seen.event_type = event.type;
      const call: StoreEventCall = {
        ...event,
        header_sha256: headerSha256,
        provider,
      };
      const outcome: unknown = await deps.record(call);
      if (
        !isPlainObject(outcome) || typeof outcome.outcome !== "string" ||
        typeof outcome.duplicate !== "boolean"
      ) throw new DatabaseBoundaryError();
      const revenue = await recordRevenue(call);
      return answer(outcome.duplicate ? "duplicate" : outcome.outcome, {
        outcome: outcome.outcome,
        duplicate: outcome.duplicate,
      }, revenue);
    } catch (caught) {
      const code = databaseCode(caught);
      // An unknown or removed connection, and a body the database refused.
      const error = code === "28000"
        ? new RequestError(
          401,
          "unknown_connection",
          "Provider authentication failed.",
        )
        : code === "22023"
        ? new RequestError(400, "invalid_event", "Invalid provider event.")
        : caught;
      const response = errorResponse(error, rid, { "X-Request-ID": rid });
      deps.log({
        level: response.status >= 500 ? "error" : "warning",
        worker: WORKER,
        outcome: error instanceof RequestError
          ? error.code
          : error instanceof DatabaseBoundaryError
          ? error.code
          : response.status === 503
          ? "configuration_error"
          : "internal_error",
        request_id: rid,
        ...seen,
        ...(code ? { database_code: code } : {}),
      });
      return response;
    }
  };
}

export const handleProgramStoreWebhook = createProgramStoreWebhook();
if (import.meta.main) Deno.serve(handleProgramStoreWebhook);
