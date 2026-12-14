import { assertEquals } from "https://deno.land/std@0.224.0/assert/mod.ts";

// Generate an ephemeral RSA private key in-memory so firebase-admin cert() initializes cleanly in unit tests.
const keyPair = await crypto.subtle.generateKey(
  {
    name: "RSASSA-PKCS1-v1_5",
    modulusLength: 2048,
    publicExponent: new Uint8Array([1, 0, 1]),
    hash: "SHA-256",
  },
  true,
  ["sign", "verify"],
);
const pkcs8 = new Uint8Array(await crypto.subtle.exportKey("pkcs8", keyPair.privateKey));
const b64Key = btoa(String.fromCharCode(...pkcs8));
const pemKey = `-----BEGIN PRIVATE KEY-----\n${b64Key}\n-----END PRIVATE KEY-----\n`;

Deno.env.set("SUPABASE_URL", "https://mock.supabase.co");
Deno.env.set("SUPABASE_SECRET_KEYS", JSON.stringify({ default: "mock_secret_key" }));
Deno.env.set("SUPABASE_PUBLISHABLE_KEYS", JSON.stringify({ default: "mock_pub_key" }));
Deno.env.set(
  "FIREBASE_SERVICE_ACCOUNT_B64",
  btoa(JSON.stringify({
    project_id: "mock-project",
    private_key: pemKey,
    client_email: "mock@mock-project.iam.gserviceaccount.com",
  })),
);

const { resolveCallerDisplayName } = await import("./index.ts");

Deno.test("resolveCallerDisplayName prefers trimmed full_name when present", () => {
  assertEquals(
    resolveCallerDisplayName({ full_name: "  Ahmed Karam  ", username: "ahmed" }),
    "Ahmed Karam",
  );
});

Deno.test("resolveCallerDisplayName falls back to username when full_name is null or blank", () => {
  assertEquals(
    resolveCallerDisplayName({ full_name: null, username: "AhmedKaram" }),
    "AhmedKaram",
  );
  assertEquals(
    resolveCallerDisplayName({ full_name: "   ", username: "  AhmedKaram  " }),
    "AhmedKaram",
  );
});

Deno.test("resolveCallerDisplayName falls back to TalkMate User when profile or names are missing", () => {
  assertEquals(resolveCallerDisplayName(null), "TalkMate User");
  assertEquals(resolveCallerDisplayName(undefined), "TalkMate User");
  assertEquals(resolveCallerDisplayName({ full_name: "", username: "" }), "TalkMate User");
});
