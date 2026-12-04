// Apple's signed App Store transactions, sent on by the merchant's own server.
//
// The merchant's server already receives each purchase from the App Store as a
// JWS that Apple signed (JWSTransaction). It posts that JWS to KissMyApps
// unchanged, so nothing about the price, the product or the dates rests on the
// merchant's word: the signature is checked here, the way Apple's own App Store
// Server Library checks it.
//
//   1. The header names ES256 and carries three certificates (x5c): the
//      signing certificate, Apple's intermediate and Apple's root.
//   2. The root is Apple Root CA - G3, pinned by its SHA-256 fingerprint as
//      https://www.apple.com/certificateauthority/ publishes it.
//   3. The intermediate is signed by that root and carries Apple's marker for
//      the Worldwide Developer Relations intermediate (1.2.840.113635.100.6.2.1);
//      the signing certificate is signed by the intermediate and carries
//      Apple's marker for App Store receipt signing (1.2.840.113635.100.6.11.1).
//      Without the markers, any key Apple certified for a developer could sign.
//   4. Each certificate is valid now, and the JWS is signed by the signing
//      certificate's key.
//
// Revocation (OCSP) is not checked. The bundle ID and the environment are
// checked by the caller and by the database.

export const APPLE_ROOT_CA_G3_SHA256 =
  "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179";

const OID_EC_PUBLIC_KEY = "1.2.840.10045.2.1";
const CURVES: Readonly<Record<string, { name: string; size: number }>> = {
  "1.2.840.10045.3.1.7": { name: "P-256", size: 32 },
  "1.3.132.0.34": { name: "P-384", size: 48 },
};
const SIGNATURE_HASHES: Readonly<Record<string, string>> = {
  "1.2.840.10045.4.3.2": "SHA-256",
  "1.2.840.10045.4.3.3": "SHA-384",
};
export const APPLE_SIGNING_MARKER = "1.2.840.113635.100.6.11.1";
export const APPLE_INTERMEDIATE_MARKER = "1.2.840.113635.100.6.2.1";
const MAXIMUM_JWS_LENGTH = 32 * 1024;

export class AppleSignatureError extends Error {
  constructor(reason: string) {
    super(`Apple signature not accepted: ${reason}`);
    this.name = "AppleSignatureError";
  }
}

function refuse(reason: string): never {
  throw new AppleSignatureError(reason);
}

// DER -------------------------------------------------------------------------

interface Node {
  tag: number;
  /** The whole element, tag and length included. */
  start: number;
  /** Where its contents start and end. */
  body: number;
  end: number;
}

function node(bytes: Uint8Array, at: number, limit = bytes.length): Node {
  if (at + 2 > limit) refuse("truncated");
  const tag = bytes[at];
  let length = bytes[at + 1];
  let body = at + 2;
  if (length & 0x80) {
    const count = length & 0x7f;
    if (count < 1 || count > 3 || body + count > limit) refuse("length");
    length = 0;
    for (let i = 0; i < count; i++) length = length * 256 + bytes[body + i];
    body += count;
  }
  if (body + length > limit) refuse("truncated");
  return { tag, start: at, body, end: body + length };
}

function children(bytes: Uint8Array, parent: Node): Node[] {
  const list: Node[] = [];
  for (let at = parent.body; at < parent.end;) {
    const child = node(bytes, at, parent.end);
    list.push(child);
    at = child.end;
  }
  return list;
}

function expect(child: Node | undefined, tag: number): Node {
  if (!child || child.tag !== tag) refuse("structure");
  return child;
}

function oid(bytes: Uint8Array, child: Node | undefined): string {
  const n = expect(child, 0x06);
  const parts: number[] = [];
  let value = 0;
  for (let i = n.body; i < n.end; i++) {
    value = value * 128 + (bytes[i] & 0x7f);
    if (!(bytes[i] & 0x80)) {
      if (parts.length === 0) {
        const first = value < 80 ? Math.floor(value / 40) : 2;
        parts.push(first, value - first * 40);
      } else parts.push(value);
      value = 0;
    }
  }
  return parts.join(".");
}

function time(bytes: Uint8Array, child: Node | undefined): number {
  if (!child || (child.tag !== 0x17 && child.tag !== 0x18)) refuse("time");
  const text = new TextDecoder().decode(bytes.subarray(child.body, child.end));
  const match = child.tag === 0x17
    ? /^(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/.exec(text)
    : /^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/.exec(text);
  if (!match) refuse("time");
  let year = Number(match[1]);
  if (child.tag === 0x17) year += year < 50 ? 2000 : 1900;
  return Date.UTC(
    year,
    Number(match[2]) - 1,
    Number(match[3]),
    Number(match[4]),
    Number(match[5]),
    Number(match[6]),
  );
}

/** An ECDSA-Sig-Value (SEQUENCE of r and s) as the fixed-width r || s WebCrypto takes. */
export function rawEcdsa(
  bytes: Uint8Array,
  size: number,
): Uint8Array<ArrayBuffer> {
  const outer = node(bytes, 0);
  if (outer.tag !== 0x30 || outer.end !== bytes.length) refuse("signature");
  const parts = children(bytes, outer);
  if (parts.length !== 2) refuse("signature");
  const raw = new Uint8Array(size * 2);
  parts.forEach((part, index) => {
    expect(part, 0x02);
    let scalar = bytes.subarray(part.body, part.end);
    // A negative integer is never a signature.
    if (scalar.length === 0 || (scalar[0] & 0x80)) refuse("signature");
    while (scalar.length > 1 && scalar[0] === 0) scalar = scalar.subarray(1);
    if (scalar.length > size) refuse("signature");
    raw.set(scalar, index * size + size - scalar.length);
  });
  return raw;
}

// Certificates ----------------------------------------------------------------

export interface Certificate {
  der: Uint8Array<ArrayBuffer>;
  tbs: Uint8Array<ArrayBuffer>;
  signatureHash: string;
  signature: Uint8Array;
  issuer: string;
  subject: string;
  notBefore: number;
  notAfter: number;
  curve: { name: string; size: number };
  spki: Uint8Array<ArrayBuffer>;
  extensions: Set<string>;
}

const hex = (bytes: Uint8Array) =>
  Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");

export function readCertificate(der: Uint8Array<ArrayBuffer>): Certificate {
  const root = node(der, 0);
  if (root.tag !== 0x30 || root.end !== der.length) refuse("certificate");
  const [tbsNode, algorithm, signatureNode] = children(der, root);
  expect(tbsNode, 0x30);
  const tbs = children(der, tbsNode);
  // [0] version, serial, signature algorithm, issuer, validity, subject, key.
  let i = 0;
  if (tbs[0]?.tag === 0xa0) i = 1;
  const [, innerAlgorithm, issuer, validity, subject, keyInfo] = tbs.slice(
    i,
    i + 6,
  );
  const signatureOid = oid(der, children(der, expect(algorithm, 0x30))[0]);
  if (
    oid(der, children(der, expect(innerAlgorithm, 0x30))[0]) !== signatureOid
  ) {
    refuse("algorithm");
  }
  const signatureHash = SIGNATURE_HASHES[signatureOid] ?? refuse("algorithm");
  const [notBefore, notAfter] = children(der, expect(validity, 0x30));
  const [keyAlgorithm, keyBits] = children(der, expect(keyInfo, 0x30));
  const [keyType, keyCurve] = children(der, expect(keyAlgorithm, 0x30));
  if (oid(der, keyType) !== OID_EC_PUBLIC_KEY) refuse("key");
  const curve = CURVES[oid(der, keyCurve)] ?? refuse("curve");
  expect(keyBits, 0x03);
  const extensions = new Set<string>();
  const wrapper = tbs.slice(i + 6).find((child) => child.tag === 0xa3);
  if (wrapper) {
    const [list] = children(der, wrapper);
    for (const extension of children(der, expect(list, 0x30))) {
      extensions.add(oid(der, children(der, expect(extension, 0x30))[0]));
    }
  }
  const signatureBits = expect(signatureNode, 0x03);
  if (der[signatureBits.body] !== 0) refuse("signature");
  return {
    der,
    tbs: der.slice(tbsNode.start, tbsNode.end),
    signatureHash,
    signature: der.slice(signatureBits.body + 1, signatureBits.end),
    issuer: hex(der.subarray(issuer.start, issuer.end)),
    subject: hex(der.subarray(subject.start, subject.end)),
    notBefore: time(der, notBefore),
    notAfter: time(der, notAfter),
    curve,
    spki: der.slice(keyInfo.start, keyInfo.end),
    extensions,
  };
}

function importKey(certificate: Certificate): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "spki",
    certificate.spki,
    { name: "ECDSA", namedCurve: certificate.curve.name },
    false,
    ["verify"],
  ).catch(() => refuse("key"));
}

/** True when `issuer`'s key signed `certificate`, and the names line up. */
async function issuedBy(
  certificate: Certificate,
  issuer: Certificate,
): Promise<boolean> {
  if (certificate.issuer !== issuer.subject) return false;
  return crypto.subtle.verify(
    { name: "ECDSA", hash: certificate.signatureHash },
    await importKey(issuer),
    rawEcdsa(certificate.signature, issuer.curve.size),
    certificate.tbs,
  );
}

// JWS -------------------------------------------------------------------------

function base64Bytes(value: string, url: boolean): Uint8Array<ArrayBuffer> {
  if (!(url ? /^[A-Za-z0-9_-]*$/ : /^[A-Za-z0-9+/]*={0,2}$/).test(value)) {
    refuse("encoding");
  }
  const plain = url ? value.replace(/-/g, "+").replace(/_/g, "/") : value;
  const padded = plain + "=".repeat((4 - (plain.length % 4)) % 4);
  try {
    return Uint8Array.from(atob(padded), (c) => c.charCodeAt(0));
  } catch {
    refuse("encoding");
  }
}

function json(bytes: Uint8Array): Record<string, unknown> {
  try {
    const parsed: unknown = JSON.parse(
      new TextDecoder("utf-8", { fatal: true }).decode(bytes),
    );
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
  } catch {
    // refused below
  }
  refuse("json");
}

export interface AppleVerifyOptions {
  /** SHA-256 (hex) of the root certificate to accept. Apple's, except in tests. */
  rootSha256?: string;
  now?: () => number;
}

/** The payload of a JWS that Apple signed, or AppleSignatureError. */
export async function verifyAppleJws(
  jws: unknown,
  options: AppleVerifyOptions = {},
): Promise<Record<string, unknown>> {
  if (typeof jws !== "string" || jws.length > MAXIMUM_JWS_LENGTH) {
    refuse("format");
  }
  const parts = jws.split(".");
  if (parts.length !== 3) refuse("format");
  const header = json(base64Bytes(parts[0], true));
  if (header.alg !== "ES256") refuse("algorithm");
  const x5c = header.x5c;
  if (
    !Array.isArray(x5c) || x5c.length !== 3 ||
    !x5c.every((item) => typeof item === "string" && item.length <= 8192)
  ) refuse("certificates");
  const [leaf, intermediate, root] = (x5c as string[]).map((item) =>
    readCertificate(base64Bytes(item, false))
  );

  const fingerprint = hex(
    new Uint8Array(await crypto.subtle.digest("SHA-256", root.der)),
  );
  if (fingerprint !== (options.rootSha256 ?? APPLE_ROOT_CA_G3_SHA256)) {
    refuse("root");
  }
  if (!intermediate.extensions.has(APPLE_INTERMEDIATE_MARKER)) {
    refuse("intermediate");
  }
  if (!leaf.extensions.has(APPLE_SIGNING_MARKER)) refuse("signing certificate");
  const now = (options.now ?? Date.now)();
  if (
    ![leaf, intermediate, root].every((c) =>
      c.notBefore <= now && now <= c.notAfter
    )
  ) refuse("expired");
  if (
    !await issuedBy(intermediate, root) || !await issuedBy(leaf, intermediate)
  ) {
    refuse("chain");
  }
  if (leaf.curve.name !== "P-256") refuse("key");
  const signature = base64Bytes(parts[2], true);
  if (signature.length !== 64) refuse("signature");
  const signed = await crypto.subtle.verify(
    { name: "ECDSA", hash: "SHA-256" },
    await importKey(leaf),
    signature,
    new TextEncoder().encode(`${parts[0]}.${parts[1]}`),
  );
  if (!signed) refuse("signature");
  return json(base64Bytes(parts[1], true));
}
