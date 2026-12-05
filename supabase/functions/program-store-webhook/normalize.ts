// Plain values read from a store's body: text, numbers, currencies, amounts and times.

/** Digits after the decimal point, ISO 4217; every other currency has two. */
export const MINOR_EXPONENT: Readonly<Record<string, number>> = {
  BIF: 0,
  CLP: 0,
  DJF: 0,
  GNF: 0,
  ISK: 0,
  JPY: 0,
  KMF: 0,
  KRW: 0,
  PYG: 0,
  RWF: 0,
  UGX: 0,
  UYI: 0,
  VND: 0,
  VUV: 0,
  XAF: 0,
  XOF: 0,
  XPF: 0,
  BHD: 3,
  IQD: 3,
  JOD: 3,
  KWD: 3,
  LYD: 3,
  OMR: 3,
  TND: 3,
};

/** A string of 1 to 200 characters without control characters, else null. */
export function text(value: unknown): string | null {
  if (typeof value !== "string" || value.length < 1 || value.length > 200) {
    return null;
  }
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return null;
  }
  return value;
}

export function finite(value: unknown): number | null {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

export function currencyCode(value: unknown): string | null {
  return typeof value === "string" && /^[A-Za-z]{3}$/.test(value)
    ? value.toUpperCase()
    : null;
}

/** A decimal price in minor units of its currency, its sign dropped. */
export function toMinor(
  value: unknown,
  currency: string | null,
): number | null {
  const number = finite(value);
  if (number === null || currency === null) return null;
  const minor = Math.round(
    Math.abs(number) * 10 ** (MINOR_EXPONENT[currency] ?? 2),
  );
  return Number.isSafeInteger(minor) ? minor : null;
}

/** ISO 8601 as Adapty writes it (2024-11-15T10:45:36.181000+0000), in epoch seconds. */
export function epochSeconds(value: unknown): number | null {
  if (typeof value !== "string") return null;
  const match =
    /^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.\d{1,9})?(Z|[+-]\d{2}:?\d{2})?$/
      .exec(value);
  if (!match) return null;
  const [, y, mo, d, h, mi, s, zone] = match;
  let offsetMinutes = 0;
  if (zone && zone !== "Z") {
    const digits = zone.replace(":", "");
    offsetMinutes = (digits[0] === "-" ? -1 : 1) *
      (Number(digits.slice(1, 3)) * 60 + Number(digits.slice(3, 5)));
  }
  const ms = Date.UTC(+y, +mo - 1, +d, +h, +mi, +s) - offsetMinutes * 60_000;
  return Number.isFinite(ms) && ms > 0 ? Math.floor(ms / 1000) : null;
}
