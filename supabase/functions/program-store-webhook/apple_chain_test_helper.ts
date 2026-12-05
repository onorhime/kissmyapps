// A stand-in for Apple's certificate chain, built in memory for the tests: a
// P-384 root, a P-384 intermediate with Apple's intermediate marker and a P-256
// signing certificate with Apple's signing marker, each signed by the one above
// with ECDSA. No key is ever written to disk; each run makes new ones.
import { APPLE_INTERMEDIATE_MARKER, APPLE_SIGNING_MARKER } from "./apple.ts";

function length(n: number): number[] {
  if (n < 0x80) return [n];
  const bytes: number[] = [];
  for (let v = n; v > 0; v = Math.floor(v / 256)) bytes.unshift(v & 0xff);
  return [0x80 | bytes.length, ...bytes];
}
const tlv = (tag: number, ...parts: Uint8Array[]) => {
  const body = parts.reduce((all, part) => [...all, ...part], [] as number[]);
  return new Uint8Array([tag, ...length(body.length), ...body]);
};
const seq = (...parts: Uint8Array[]) => tlv(0x30, ...parts);
function oid(value: string): Uint8Array {
  const [a, b, ...rest] = value.split(".").map(Number);
  const out = [a * 40 + b];
  for (const part of rest) {
    const bytes = [part & 0x7f];
    for (let v = Math.floor(part / 128); v > 0; v = Math.floor(v / 128)) {
      bytes.unshift(0x80 | (v & 0x7f));
    }
    out.push(...bytes);
  }
  return tlv(0x06, new Uint8Array(out));
}
const integer = (bytes: Uint8Array) =>
  tlv(0x02, bytes[0] & 0x80 ? new Uint8Array([0, ...bytes]) : bytes);
const utf8 = (text: string) => tlv(0x0c, new TextEncoder().encode(text));
const name = (cn: string) => seq(tlv(0x31, seq(oid("2.5.4.3"), utf8(cn))));
function utc(ms: number): Uint8Array {
  const d = new Date(ms).toISOString();
  const text = d.slice(2, 4) + d.slice(5, 7) + d.slice(8, 10) +
    d.slice(11, 13) +
    d.slice(14, 16) + d.slice(17, 19) + "Z";
  return tlv(0x17, new TextEncoder().encode(text));
}

/** WebCrypto's r || s as the DER ECDSA-Sig-Value a certificate carries. */
function derSignature(raw: Uint8Array): Uint8Array {
  const half = raw.length / 2;
  const trim = (bytes: Uint8Array) => {
    let i = 0;
    while (i < bytes.length - 1 && bytes[i] === 0) i++;
    return bytes.subarray(i);
  };
  return seq(
    integer(trim(raw.subarray(0, half))),
    integer(trim(raw.subarray(half))),
  );
}

const ECDSA_SHA384 = "1.2.840.10045.4.3.3";
const ECDSA_SHA256 = "1.2.840.10045.4.3.2";

export interface Issued {
  der: Uint8Array<ArrayBuffer>;
  keys: CryptoKeyPair;
  cn: string;
}

export async function issue(options: {
  cn: string;
  curve: "P-256" | "P-384";
  issuer?: Issued;
  marker?: string;
  notBefore?: number;
  notAfter?: number;
  hash?: "SHA-256" | "SHA-384";
}): Promise<Issued> {
  const keys = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: options.curve },
    true,
    ["sign", "verify"],
  ) as CryptoKeyPair;
  const spki = new Uint8Array(
    await crypto.subtle.exportKey("spki", keys.publicKey),
  );
  const signer = options.issuer?.keys ?? keys;
  const hash = options.hash ?? "SHA-384";
  const algorithm = seq(oid(hash === "SHA-384" ? ECDSA_SHA384 : ECDSA_SHA256));
  const extensions = options.marker
    ? [tlv(0xa3, seq(seq(oid(options.marker), tlv(0x04, tlv(0x05)))))]
    : [];
  const tbs = seq(
    tlv(0xa0, integer(new Uint8Array([2]))),
    integer(crypto.getRandomValues(new Uint8Array(8)).map((b) => b & 0x7f)),
    algorithm,
    name(options.issuer?.cn ?? options.cn),
    seq(
      utc(options.notBefore ?? Date.now() - 86_400_000),
      utc(options.notAfter ?? Date.now() + 365 * 86_400_000),
    ),
    name(options.cn),
    spki,
    ...extensions,
  );
  const raw = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash },
      signer.privateKey,
      tbs,
    ),
  );
  const der = seq(
    tbs,
    algorithm,
    tlv(0x03, new Uint8Array([0, ...derSignature(raw)])),
  );
  return { der: new Uint8Array(der), keys, cn: options.cn };
}

export interface Chain {
  root: Issued;
  intermediate: Issued;
  leaf: Issued;
  rootSha256: string;
}

export async function chain(
  overrides: { leafMarker?: string; intermediateMarker?: string } = {},
): Promise<Chain> {
  const root = await issue({ cn: "Test Root CA - G3", curve: "P-384" });
  const intermediate = await issue({
    cn: "Test WWDR",
    curve: "P-384",
    issuer: root,
    marker: overrides.intermediateMarker ?? APPLE_INTERMEDIATE_MARKER,
  });
  const leaf = await issue({
    cn: "Test App Store Signing",
    curve: "P-256",
    issuer: intermediate,
    marker: overrides.leafMarker ?? APPLE_SIGNING_MARKER,
  });
  const rootSha256 = Array.from(
    new Uint8Array(await crypto.subtle.digest("SHA-256", root.der)),
    (b) => b.toString(16).padStart(2, "0"),
  ).join("");
  return { root, intermediate, leaf, rootSha256 };
}

const b64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes));
const b64url = (bytes: Uint8Array) =>
  b64(bytes).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

/** A JWS signed by `signer` (the chain's signing certificate unless told otherwise). */
export async function signJws(
  c: Chain,
  payload: Record<string, unknown>,
  options: { signer?: Issued; x5c?: Uint8Array[]; alg?: string } = {},
): Promise<string> {
  const header = {
    alg: options.alg ?? "ES256",
    x5c: (options.x5c ?? [c.leaf.der, c.intermediate.der, c.root.der]).map(
      b64,
    ),
  };
  const head = b64url(new TextEncoder().encode(JSON.stringify(header)));
  const body = b64url(new TextEncoder().encode(JSON.stringify(payload)));
  const signature = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      (options.signer ?? c.leaf).keys.privateKey,
      new TextEncoder().encode(`${head}.${body}`),
    ),
  );
  return `${head}.${body}.${b64url(signature)}`;
}
