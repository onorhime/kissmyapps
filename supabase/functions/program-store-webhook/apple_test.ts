import { assertEquals, assertRejects } from "@std/assert";
import {
  APPLE_ROOT_CA_G3_SHA256,
  AppleSignatureError,
  verifyAppleJws,
} from "./apple.ts";
import { chain, issue, signJws } from "./apple_chain_test_helper.ts";

const payload = {
  transactionId: "2000000812345678",
  bundleId: "com.speaksix.app",
  environment: "Production",
};

Deno.test("a JWS signed through the pinned root is read", async () => {
  const c = await chain();
  const jws = await signJws(c, payload);
  assertEquals(
    await verifyAppleJws(jws, { rootSha256: c.rootSha256 }),
    payload,
  );
});

Deno.test("Apple's own root is the one pinned unless a test says otherwise", async () => {
  assertEquals(APPLE_ROOT_CA_G3_SHA256.length, 64);
  const c = await chain();
  await assertRejects(
    async () => verifyAppleJws(await signJws(c, payload)),
    AppleSignatureError,
    "root",
  );
});

Deno.test("a payload changed after signing is refused", async () => {
  const c = await chain();
  const [head, , sig] = (await signJws(c, payload)).split(".");
  const forged = btoa(JSON.stringify({ ...payload, bundleId: "com.other" }))
    .replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
  await assertRejects(
    () =>
      verifyAppleJws(`${head}.${forged}.${sig}`, { rootSha256: c.rootSha256 }),
    AppleSignatureError,
    "signature",
  );
});

Deno.test("a JWS signed by another key than the signing certificate's is refused", async () => {
  const c = await chain();
  const other = await chain();
  await assertRejects(
    async () =>
      verifyAppleJws(await signJws(c, payload, { signer: other.leaf }), {
        rootSha256: c.rootSha256,
      }),
    AppleSignatureError,
    "signature",
  );
});

Deno.test("a signing certificate without Apple's marker is refused, even under the root", async () => {
  // Such as a certificate Apple issued to a developer, whose key the developer holds.
  const c = await chain({ leafMarker: "1.2.840.113635.100.6.1.2" });
  await assertRejects(
    async () =>
      verifyAppleJws(await signJws(c, payload), { rootSha256: c.rootSha256 }),
    AppleSignatureError,
    "signing certificate",
  );
});

Deno.test("an intermediate without Apple's marker is refused", async () => {
  const c = await chain({ intermediateMarker: "1.2.840.113635.100.6.2.99" });
  await assertRejects(
    async () =>
      verifyAppleJws(await signJws(c, payload), { rootSha256: c.rootSha256 }),
    AppleSignatureError,
    "intermediate",
  );
});

Deno.test("an intermediate the pinned root did not sign is refused", async () => {
  const c = await chain();
  const stranger = await issue({ cn: "Test Root CA - G3", curve: "P-384" });
  const fake = await issue({
    cn: "Test WWDR",
    curve: "P-384",
    issuer: stranger,
    marker: "1.2.840.113635.100.6.2.1",
  });
  const leaf = await issue({
    cn: "Test App Store Signing",
    curve: "P-256",
    issuer: fake,
    marker: "1.2.840.113635.100.6.11.1",
  });
  const jws = await signJws(c, payload, {
    signer: leaf,
    x5c: [leaf.der, fake.der, c.root.der],
  });
  await assertRejects(
    () => verifyAppleJws(jws, { rootSha256: c.rootSha256 }),
    AppleSignatureError,
    "chain",
  );
});

Deno.test("an expired certificate is refused", async () => {
  const c = await chain();
  const jws = await signJws(c, payload);
  await assertRejects(
    () =>
      verifyAppleJws(jws, {
        rootSha256: c.rootSha256,
        now: () => Date.now() + 2 * 365 * 86_400_000,
      }),
    AppleSignatureError,
    "expired",
  );
});

Deno.test("anything but ES256 with three certificates is refused", async () => {
  const c = await chain();
  await assertRejects(
    async () =>
      verifyAppleJws(await signJws(c, payload, { alg: "none" }), {
        rootSha256: c.rootSha256,
      }),
    AppleSignatureError,
    "algorithm",
  );
  await assertRejects(
    async () =>
      verifyAppleJws(
        await signJws(c, payload, { x5c: [c.leaf.der, c.root.der] }),
        { rootSha256: c.rootSha256 },
      ),
    AppleSignatureError,
    "certificates",
  );
  for (const bad of [null, 42, "a.b", "a.b.c.d", "x".repeat(40_000)]) {
    await assertRejects(
      () => verifyAppleJws(bad, { rootSha256: c.rootSha256 }),
      AppleSignatureError,
    );
  }
});
