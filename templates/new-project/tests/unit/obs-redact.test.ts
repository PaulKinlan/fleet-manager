// tests/unit/obs-redact.test.ts — the FAST tier for src/obs/redact.ts.
//
// This is the security suite of the overlay: a CSP report is attacker-authored text, and whatever survives
// this module ends up in an admin page. So the assertions are about what must NOT come out.

import {
  isSecretKey,
  redact,
  REDACTED,
  redactText,
  redactUrl,
} from "../../src/obs/redact.ts";

function assert(ok: boolean, what: string, detail = ""): void {
  if (!ok) throw new Error(`${what}${detail ? ": " + detail : ""}`);
}

const CHROME_CSP_REPORT = {
  "csp-report": {
    "document-uri":
      "https://app.example.test/page?token=super-secret-value&page=2",
    referrer: "",
    "violated-directive": "script-src-elem",
    "blocked-uri": "inline",
    "source-file": "https://app.example.test/page",
    "line-number": 12,
    "status-code": 200,
  },
};

Deno.test("obs/redact: credential-shaped KEY names are redacted, whatever their spelling", () => {
  for (
    const key of [
      "authorization",
      "Authorization",
      "X-Api-Key",
      "apiKey",
      "API_KEY",
      "access_token",
      "refreshToken",
      "client_secret",
      "password",
      "set-cookie",
      "session_id",
      "private-key",
    ]
  ) {
    const out = redact({ [key]: "a-real-looking-credential-value" }) as Record<
      string,
      unknown
    >;
    if (out[key] !== REDACTED) {
      throw new Error(`${key} was not redacted; got ${out[key]}`);
    }
    assert(isSecretKey(key), `isSecretKey(${key})`);
  }
  // ...and an ordinary key is NOT, because a store where everything is [redacted] is a store nobody reads.
  const kept = redact({ "line-number": 12, "blocked-uri": "inline" }) as Record<
    string,
    unknown
  >;
  if (kept["line-number"] !== 12 || kept["blocked-uri"] !== "inline") {
    throw new Error(`ordinary fields were altered: ${JSON.stringify(kept)}`);
  }
});

Deno.test("obs/redact: credential-shaped VALUES are redacted under an innocent key", () => {
  const samples = [
    "Bearer abcdefghijklmnop",
    "Basic YWxhZGRpbjpvcGVuc2VzYW1l",
    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1g",
    "ghp_0123456789abcdefghijklmnopqrstuvwx",
    "AKIAIOSFODNN7EXAMPLE",
    "sk_live_abcdefghijklmnop",
    "-----BEGIN RSA PRIVATE KEY-----\nMIIE",
  ];
  for (const sample of samples) {
    const out = redact({ note: sample }) as Record<string, unknown>;
    if (out.note !== REDACTED) {
      throw new Error(
        `a credential-shaped value survived: ${JSON.stringify(out.note)}`,
      );
    }
  }
});

Deno.test("obs/redact: a URL keeps its identity and loses its credentials", () => {
  const cleaned = redactUrl(
    "https://app.example.test/page?token=super-secret&session=abc&page=2",
  );
  assert(!cleaned.includes("super-secret"), "token redacted", cleaned);
  assert(!cleaned.includes("abc"), "session redacted", cleaned);
  assert(cleaned.includes("page=2"), "harmless param kept", cleaned);

  // A URL that cannot be parsed is not passed through: that is exactly where a token hides.
  const unparseable = redactUrl("not a url?token=super-secret");
  assert(
    !unparseable.includes("super-secret"),
    "unparseable url loses the token",
    unparseable,
  );
});

Deno.test("obs/redact: the Chrome CSP report is redacted where it matters and usable where it does not", () => {
  const out = redact(CHROME_CSP_REPORT) as Record<
    string,
    Record<string, unknown>
  >;
  const report = out["csp-report"];
  assert(
    String(report["document-uri"]).startsWith("https://app.example.test/page"),
    "the document-uri keeps the path",
    String(report["document-uri"]),
  );
  assert(
    !String(report["document-uri"]).includes("super-secret-value"),
    "the document-uri loses the token",
    String(report["document-uri"]),
  );
  // The fields an operator actually needs to diagnose the violation survive intact.
  assert(
    report["violated-directive"] === "script-src-elem",
    "directive survives",
    "directive",
  );
  assert(report["blocked-uri"] === "inline", "blocked-uri survives", "blocked");
  assert(report["line-number"] === 12, "line number survives", "line");
});

Deno.test("obs/redact: it is BOUNDED - depth, array length, key count and string length", () => {
  let deep: unknown = "leaf";
  for (let i = 0; i < 40; i++) deep = { nested: deep };
  const out = redact(deep);
  assert(
    JSON.stringify(out).includes("[truncated]"),
    "deep nesting is cut off, not followed",
    JSON.stringify(out).slice(0, 120),
  );

  const many = redact({ list: Array.from({ length: 500 }, (_, i) => i) }) as {
    list: unknown[];
  };
  assert(
    many.list.length <= 33,
    "array is bounded",
    `length ${many.list.length}`,
  );

  const wide: Record<string, number> = {};
  for (let i = 0; i < 500; i++) wide[`k${i}`] = i;
  const boundedKeys = redact(wide) as Record<string, unknown>;
  assert(Object.keys(boundedKeys).length <= 65, "key count is bounded", "keys");

  const long = redact({ text: "x".repeat(10_000) }) as { text: string };
  assert(
    long.text.length < 2_000,
    "string is bounded",
    `length ${long.text.length}`,
  );
});

Deno.test("obs/redact: it copies, it does not mutate, and it drops prototype keys", () => {
  const input = {
    nested: { authorization: "Bearer abcdefghijklmnop" },
    list: [1, 2, 3],
  };
  const before = JSON.stringify(input);
  const out = redact(input) as Record<string, unknown>;
  assert(JSON.stringify(input) === before, "input untouched", before);
  assert(out !== input, "output is a different object");

  const polluted = JSON.parse(
    '{"__proto__": {"admin": true}, "constructor": "x", "prototype": "y", "keep": 1}',
  );
  const clean = redact(polluted) as Record<string, unknown>;
  assert(
    !Object.keys(clean).includes("__proto__"),
    "__proto__ dropped",
    "proto",
  );
  assert(
    !Object.keys(clean).includes("constructor"),
    "constructor dropped",
    "ctor",
  );
  assert(
    !Object.keys(clean).includes("prototype"),
    "prototype dropped",
    "proto",
  );
  assert(clean.keep === 1, "ordinary key kept", "keep");
  // The pollution attempt must not have reached Object.prototype either.
  assert(
    ({} as Record<string, unknown>).admin === undefined,
    "Object.prototype is not polluted",
    "polluted",
  );
});

Deno.test({
  name:
    "obs/redact: a credential in a URL's userinfo does not survive - in a URL or inside free text",
  fn: () => {
    // Measured before the fix (review finding, fleet-rs5x round 3): `https://user:pass@host/x` came back with
    // the password intact, because only secret QUERY PARAMETERS were redacted. A connection string and a
    // report's `document-uri` both use this form, so it was the collector's hole too, not only /health's.
    const url = "https://appuser:s3cr3t@db.internal/x?page=2";
    const redacted = redact(url) as string;
    assert(
      !redacted.includes("s3cr3t"),
      "the password in the userinfo is gone",
      redacted,
    );
    assert(
      redacted.includes("db.internal") && redacted.includes("page=2"),
      "while the URL stays identifiable",
      redacted,
    );
    const explicit = redactUrl("https://appuser:s3cr3t@db.internal/x");
    assert(
      explicit === "https://redacted@db.internal/x",
      "and the same holds for an explicit redactUrl call",
      explicit,
    );
    // The text path: an error message is not a URL, and a driver's message is where a connection string lives.
    const message =
      "connect ECONNREFUSED postgres://appuser:s3cr3t-password@db.internal:5432/prod";
    const text = redactText(message, 200);
    assert(
      !text.includes("s3cr3t-password"),
      "a credential embedded in a message is redacted",
      text,
    );
    assert(
      text.includes("ECONNREFUSED") && text.includes("db.internal"),
      "and the diagnosis survives, so the operator is not left blind",
      text,
    );
    // Nothing about the new rule may weaken the old ones.
    const query = redactText("https://h/x?token=abc123&page=2");
    assert(
      !query.includes("abc123"),
      "secret query params are still redacted",
      query,
    );
    assert(
      (redactText("sk_live_abc123456789", 40)) === "[redacted]",
      "and a bare key-shaped value is still blanked",
    );
  },
});
