// Google Play's Real-time developer notifications, turned into store events.
//
// Google publishes each notification to the merchant's Pub/Sub topic, and a
// push subscription posts it here as {message: {data, messageId}, subscription}
// (https://developer.android.com/google/play/billing/rtdn-reference). The data
// is a DeveloperNotification in base64: packageName, eventTimeMillis and one of
// subscriptionNotification, oneTimeProductNotification,
// voidedPurchaseNotification, testNotification. It names a purchase token or
// an order and nothing else, so each payment and refund is read from Google:
//
//   A subscription purchase, renewal or recovery (types 4, 2, 1): the
//     subscription (startTime, lineItems[].productId and
//     latestSuccessfulOrderId, externalAccountIdentifiers, testPurchase), then
//     that order. An order ID ending "..N" is a renewal of the order before
//     it; the order without the suffix is the subscription's first, and a free
//     trial's first order is free.
//   A one-time product purchase (type 1): the purchase (orderId,
//     productLineItem[].productId, obfuscatedExternalAccountId,
//     purchaseStateContext, testPurchaseContext), then that order.
//   A voided purchase: the order, for what was refunded (refundEvent, or the
//     latest partialRefundEvents for a quantity refund).
//   From the order (https://developers.google.com/android-publisher/api-ref/rest/v3/orders):
//     total (what the buyer paid, tax included), tax,
//     developerRevenueInBuyerCurrency (after tax and Google's cut) and
//     createTime. Google's cut is what lies between them.
// Everything else (cancellations, holds, pauses, price changes, Play Console's
// test notification) is kept as an event and earns nothing. A test purchase is
// sandbox and its order is not read. The buyer is the obfuscated account ID
// the app set on the purchase, which must be the user ID the app gives the
// KissMyApps SDK.
import { RequestError } from "../_shared/errors.ts";
import { isPlainObject } from "../_shared/validation.ts";
import { GoogleApiError } from "./google.ts";
import type { GooglePlayApi } from "./google.ts";
import { currencyCode, epochSeconds, text, toMinor } from "./normalize.ts";
import type { NormalizedStoreEvent, StoreEventType } from "./index.ts";

type Json = Record<string, unknown>;

export type GooglePlayEvent = NormalizedStoreEvent & {
  package_name: string;
  started_at: number | null;
};

export interface PubSubPush {
  message_id: string;
  notification: Json;
  package_name: string;
}

/** What the webhook needs from Google: the purchase and order reads. */
export type GoogleReader = Pick<
  GooglePlayApi,
  "subscription" | "product" | "order"
>;

function invalidEvent(): never {
  throw new RequestError(400, "invalid_event", "Invalid provider event.");
}

const MAXIMUM_DATA_LENGTH = 64 * 1024;

/** The Pub/Sub push body, and the DeveloperNotification it carries. */
export function readPubSubPush(body: Json): PubSubPush {
  const message = body.message;
  if (!isPlainObject(message)) invalidEvent();
  const messageId = text(message.messageId) ?? text(message.message_id);
  const data = message.data;
  if (
    messageId === null || typeof data !== "string" || data.length < 1 ||
    data.length > MAXIMUM_DATA_LENGTH
  ) invalidEvent();
  let notification: unknown;
  try {
    const binary = atob(data);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    notification = JSON.parse(
      new TextDecoder("utf-8", { fatal: true }).decode(bytes),
    );
  } catch {
    invalidEvent();
  }
  if (!isPlainObject(notification)) invalidEvent();
  const packageName = text(notification.packageName);
  if (packageName === null) invalidEvent();
  return {
    message_id: messageId,
    notification,
    package_name: packageName,
  };
}

/** A Money (currencyCode, units, nanos) in minor units of its currency. */
export function moneyMinor(
  value: unknown,
): { currency: string; minor: number } | null {
  if (!isPlainObject(value)) return null;
  const currency = currencyCode(value.currencyCode);
  if (currency === null) return null;
  const units =
    typeof value.units === "string" && /^-?\d{1,15}$/.test(value.units)
      ? Number(value.units)
      : typeof value.units === "number" && Number.isSafeInteger(value.units)
      ? value.units
      : value.units === undefined
      ? 0
      : null;
  const nanos = typeof value.nanos === "number" && Number.isInteger(value.nanos)
    ? value.nanos
    : value.nanos === undefined
    ? 0
    : null;
  if (units === null || nanos === null || Math.abs(nanos) >= 1e9) return null;
  const minor = toMinor(units + nanos / 1e9, currency);
  return minor === null ? null : { currency, minor };
}

/** RFC 3339 as Google writes it (2026-12-04T10:15:30.123Z), in epoch seconds. */
function seconds(value: unknown): number | null {
  return epochSeconds(value);
}

const RENEWAL = /^(.+)\.\.\d{1,6}$/;

/** The subscription's first order: the order ID without its "..N" renewal suffix. */
export function firstOrderOf(orderId: string): string {
  return RENEWAL.exec(orderId)?.[1] ?? orderId;
}

function nothing(
  push: PubSubPush,
  type: StoreEventType,
  environment: "production" | "sandbox" = "production",
): GooglePlayEvent {
  return {
    event_id: `message:${push.message_id}`,
    type,
    environment,
    app_user_id: null,
    aliases: [],
    store: "play_store",
    product_id: null,
    transaction_id: null,
    original_transaction_id: null,
    purchased_at: null,
    currency: null,
    amount_minor: null,
    tax_minor: null,
    store_fee_minor: null,
    usd: null,
    refunded_minor: null,
    package_name: push.package_name,
    started_at: null,
  };
}

/** Reads an order; an order Google does not have yet is asked for again later. */
async function readOrder(api: GoogleReader, orderId: string): Promise<Json> {
  try {
    return await api.order(orderId);
  } catch (caught) {
    if (caught instanceof GoogleApiError && caught.failure === "not_found") {
      throw new GoogleApiError("unavailable", caught.status);
    }
    throw caught;
  }
}

/** What the buyer paid, the tax and Google's cut, from an order. */
function orderMoney(order: Json): {
  currency: string | null;
  amount: number | null;
  tax: number | null;
  fee: number | null;
} {
  const total = moneyMinor(order.total);
  if (total === null) {
    return { currency: null, amount: null, tax: null, fee: null };
  }
  const tax = moneyMinor(order.tax);
  const revenue = moneyMinor(order.developerRevenueInBuyerCurrency);
  const taxMinor = tax !== null && tax.currency === total.currency
    ? Math.min(tax.minor, total.minor)
    : null;
  // Google's revenue figure already has refunds taken off; for an order refunded
  // since, the cut cannot be told from it.
  const refunded = typeof order.state === "string" &&
    ["PENDING_REFUND", "PARTIALLY_REFUNDED", "REFUNDED"].includes(order.state);
  const fee = !refunded && taxMinor !== null && revenue !== null &&
      revenue.currency === total.currency
    ? Math.max(total.minor - taxMinor - Math.min(revenue.minor, total.minor), 0)
    : null;
  return {
    currency: total.currency,
    amount: total.minor,
    tax: taxMinor,
    fee,
  };
}

function aliases(appUserId: string | null, values: unknown[]): string[] {
  const seen = new Set(appUserId === null ? [] : [appUserId]);
  const list: string[] = [];
  for (const value of values) {
    const alias = text(value);
    if (alias === null || seen.has(alias)) continue;
    seen.add(alias);
    list.push(alias);
  }
  return list;
}

/** A paid order of a purchase, as a store event. */
async function payment(
  push: PubSubPush,
  api: GoogleReader,
  facts: {
    orderId: string;
    productId: string | null;
    appUserId: string | null;
    aliases: unknown[];
    test: boolean;
    startedAt: number | null;
    completedAt: number | null;
    subscription: boolean;
  },
): Promise<GooglePlayEvent> {
  const renewal = facts.subscription && RENEWAL.test(facts.orderId);
  const event: GooglePlayEvent = {
    ...nothing(push, renewal ? "renewal" : "initial_purchase"),
    event_id: facts.orderId,
    app_user_id: facts.appUserId,
    aliases: aliases(facts.appUserId, facts.aliases),
    product_id: facts.productId,
    transaction_id: facts.orderId,
    original_transaction_id: facts.subscription
      ? firstOrderOf(facts.orderId)
      : facts.orderId,
    purchased_at: facts.completedAt,
    started_at: facts.startedAt,
  };
  if (facts.test) return { ...event, environment: "sandbox" };
  const order = await readOrder(api, facts.orderId);
  // A payment still pending is asked for again; a cancelled order was never paid.
  if (order.state === "PENDING") throw new GoogleApiError("unavailable", 200);
  if (order.state === "CANCELED") return { ...event, type: "other" };
  const money = orderMoney(order);
  return {
    ...event,
    purchased_at: seconds(order.createTime) ?? facts.completedAt,
    currency: money.currency,
    amount_minor: money.amount,
    tax_minor: money.tax,
    store_fee_minor: money.fee,
  };
}

const SUBSCRIPTION_PAYMENTS: ReadonlySet<number> = new Set([1, 2, 4]);
const SUBSCRIPTION_CANCELED = 3;

/** One notification as a store event, reading Google where it names a payment or refund. */
export async function normalizeGooglePlay(
  push: PubSubPush,
  api: GoogleReader,
): Promise<GooglePlayEvent> {
  const n = push.notification;

  if (isPlainObject(n.testNotification)) {
    return {
      ...nothing(push, "other", "sandbox"),
      event_id: `test:${push.message_id}`,
    };
  }

  if (isPlainObject(n.subscriptionNotification)) {
    const s = n.subscriptionNotification;
    const kind = typeof s.notificationType === "number"
      ? s.notificationType
      : null;
    const purchaseToken = typeof s.purchaseToken === "string" &&
        s.purchaseToken.length > 0 && s.purchaseToken.length <= 4096
      ? s.purchaseToken
      : null;
    if (kind === null || purchaseToken === null) invalidEvent();
    if (!SUBSCRIPTION_PAYMENTS.has(kind)) {
      return nothing(
        push,
        kind === SUBSCRIPTION_CANCELED ? "cancellation" : "other",
      );
    }
    const subscription = await api.subscription(purchaseToken);
    const items = Array.isArray(subscription.lineItems)
      ? subscription.lineItems.filter(isPlainObject)
      : [];
    const item = items.find((line) =>
      text(line.latestSuccessfulOrderId) !== null
    );
    // Nothing paid yet (a pending purchase): nothing to record.
    if (!item) return nothing(push, "other");
    const ids = isPlainObject(subscription.externalAccountIdentifiers)
      ? subscription.externalAccountIdentifiers
      : {};
    const appUserId = text(ids.obfuscatedExternalAccountId);
    return await payment(push, api, {
      orderId: text(item.latestSuccessfulOrderId)!,
      productId: text(item.productId),
      appUserId,
      aliases: [ids.externalAccountId, ids.obfuscatedExternalProfileId],
      test: isPlainObject(subscription.testPurchase),
      startedAt: seconds(subscription.startTime),
      completedAt: null,
      subscription: true,
    });
  }

  if (isPlainObject(n.oneTimeProductNotification)) {
    const o = n.oneTimeProductNotification;
    const purchaseToken = typeof o.purchaseToken === "string" &&
        o.purchaseToken.length > 0 && o.purchaseToken.length <= 4096
      ? o.purchaseToken
      : null;
    if (o.notificationType !== 1 && o.notificationType !== 2) {
      return nothing(push, "other");
    }
    if (purchaseToken === null) invalidEvent();
    if (o.notificationType === 2) return nothing(push, "other");
    const purchase = await api.product(purchaseToken);
    const state = isPlainObject(purchase.purchaseStateContext)
      ? purchase.purchaseStateContext.purchaseState
      : null;
    const orderId = text(purchase.orderId);
    if (state !== "PURCHASED" || orderId === null) {
      return nothing(push, "other");
    }
    const line = Array.isArray(purchase.productLineItem)
      ? purchase.productLineItem.find(isPlainObject)
      : undefined;
    const appUserId = text(purchase.obfuscatedExternalAccountId);
    return await payment(push, api, {
      orderId,
      productId: text(line?.productId) ?? text(o.sku),
      appUserId,
      aliases: [purchase.obfuscatedExternalProfileId],
      test: isPlainObject(purchase.testPurchaseContext),
      startedAt: null,
      completedAt: seconds(purchase.purchaseCompletionTime),
      subscription: false,
    });
  }

  if (isPlainObject(n.voidedPurchaseNotification)) {
    const v = n.voidedPurchaseNotification;
    const orderId = text(v.orderId);
    if (orderId === null) invalidEvent();
    const partial = v.refundType === 2;
    let order: Json | null;
    try {
      order = await api.order(orderId);
    } catch (caught) {
      if (
        !(caught instanceof GoogleApiError) || caught.failure !== "not_found"
      ) {
        throw caught;
      }
      order = null;
    }
    let refunded: { currency: string; minor: number } | null = null;
    if (order !== null) {
      const history = isPlainObject(order.orderHistory)
        ? order.orderHistory
        : {};
      if (partial) {
        const events = Array.isArray(history.partialRefundEvents)
          ? history.partialRefundEvents.filter(isPlainObject)
          : [];
        const latest = events.reduce<Json | null>(
          (last, item) =>
            last === null ||
              (seconds(item.createTime) ?? 0) >= (seconds(last.createTime) ?? 0)
              ? item
              : last,
          null,
        );
        refunded = latest && isPlainObject(latest.refundDetails)
          ? moneyMinor(latest.refundDetails.total)
          : null;
      } else {
        const full = isPlainObject(history.refundEvent) &&
            isPlainObject(history.refundEvent.refundDetails)
          ? moneyMinor(history.refundEvent.refundDetails.total)
          : null;
        refunded = full ?? moneyMinor(order.total);
      }
    }
    // A quantity refund whose amount cannot be read is not taken as a whole one.
    if (partial && refunded === null) return nothing(push, "other");
    const lines = order !== null && Array.isArray(order.lineItems)
      ? order.lineItems.filter(isPlainObject)
      : [];
    return {
      ...nothing(push, "refund"),
      event_id: partial
        ? `${orderId}:refund:${push.message_id}`
        : `${orderId}:refund`,
      product_id: text(lines[0]?.productId),
      transaction_id: orderId,
      original_transaction_id: firstOrderOf(orderId),
      currency: refunded?.currency ?? null,
      refunded_minor: refunded?.minor ?? null,
    };
  }

  // A notification Google may add later, or a refund review: noted, nothing to do.
  return nothing(push, "other");
}
