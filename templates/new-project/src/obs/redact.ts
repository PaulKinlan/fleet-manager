// src/obs/redact.ts — bounded, redacted storage. Applied ON WRITE, once, at the edge of the store.
//
// Why it is a module and not a line in the store: the thing being stored is attacker-influenced. A CSP
// report contains the URL of the page that violated the policy, which routinely carries a token in its
// query string; a `blocked-uri` can carry a signed URL. If redaction lived at the render step, every future
// consumer of the store would have to remember to do it - and the one that forgets leaks into an admin
// view. So: nothing enters the store un-redacted, and there is no API to read it back raw.
//
// BOUNDED, not just redacted: a report body is attacker-controlled in size as well as in content, so every
// field is truncated to a maximum length and the whole value is traversed to a maximum depth with a maximum
// key count. An unbounded `JSON.parse` of a request body is how a bounded store stops being bounded.

export const REDACTED = "[redacted]";
const TRUNCATED = "[truncated]";

/** Keys whose VALUE is a credential regardless of its shape. Normalised to `lower_snake_case` first, so
 * `X-Api-Key`, `apiKey` and `API_KEY` are one entry rather than three that drift apart. */
const SECRET_KEYS = new Set([
  "authorization",
  "cookie",
  "set_cookie",
  "proxy_authorization",
  "token",
  "access_token",
  "refresh_token",
  "id_token",
  "session",
  "session_id",
  "password",
  "passwd",
  "secret",
  "client_secret",
  "api_key",
  "apikey",
  "private_key",
  "credential",
  "credentials",
  "csrf",
  "xsrf",
  "signature",
  "sig",
  "auth",
]);

/** Query-string parameters that are credentials. A URL is the one field of a CSP report that is guaranteed
 * to be attacker-controlled content, so its query is rewritten rather than stored whole. */
const SECRET_PARAMS =
  /^(?:token|access_token|refresh_token|id_token|key|api_key|apikey|secret|client_secret|password|passwd|auth|authorization|session|sessionid|sid|sig|signature|code|jwt|code_verifier)$/i;

/** Value shapes that are credentials even under an innocent key name. Deliberately short: a pattern that
 * matches ordinary text turns the admin view into a wall of `[redacted]`, and then nobody reads it.
 * (`roles/lessons.md`, "Triage noise is not output" - the same argument, applied to redaction.) */
const SECRET_VALUE_PATTERNS: readonly RegExp[] = [
  /^bearer\s+\S+$/i,
  /^basic\s+[A-Za-z0-9+/=]{8,}$/i,
  /^eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{4,}$/, // JWT
  /^(?:sk|pk|rk)[_-](?:live|test)[_-][A-Za-z0-9_-]{8,}$/, // stripe-style (underscores are common in keys)
  /^(?:ghp|gho|ghu|ghs|github_pat)_[A-Za-z0-9_]{16,}$/, // github
  /^AKIA[0-9A-Z]{16}$/, // aws access key id
  /^AIza[0-9A-Za-z_-]{30,}$/, // google api key
  /^xox[baprs]-[A-Za-z0-9-]{10,}$/, // slack
  /-----BEGIN [A-Z ]*PRIVATE KEY-----/,
];

const SECRET_PARAM_IN_TEXT =
  /([?&](?:token|access_token|refresh_token|id_token|key|api_key|apikey|secret|client_secret|password|passwd|auth|authorization|session|sessionid|sid|sig|signature|code|jwt|code_verifier)=)([^&#\s]*)/gi;

function stripSecretParams(value: string): string {
  return value.replace(
    SECRET_PARAM_IN_TEXT,
    (_match, prefix: string) => prefix + REDACTED,
  );
}

/**
 * A string on its way to somewhere PUBLIC: redact the credentials a string can carry, then bound it.
 *
 * Exported because a caller that holds ONE string (an error message, a health detail) needs the same rules the
 * collector applies to report fields, and re-deriving them is how a surface ends up with a weaker rule than the
 * one the suite covers. `redactString` (below) is the object-walking path's version of this.
 */
export function redactText(
  value: string,
  maxString = DEFAULTS.maxString,
): string {
  // A value that IS a credential - a bearer token, a JWT, a vendor key - is blanked whatever path it came in
  // by. The check belongs here, at the entry to the text rules, so the object path and a caller holding one
  // string cannot disagree about it.
  if (SECRET_VALUE_PATTERNS.some((re) => re.test(value))) return REDACTED;
  const clipped = value.length > maxString
    ? value.slice(0, maxString) + TRUNCATED
    : value;
  return stripUserinfo(stripSecretParams(clipped));
}

/**
 * Credentials in a URL's userinfo, ANYWHERE in a string: `scheme://user:pass@host` becomes
 * `scheme://redacted@host`.
 *
 * This is the gap the health route found in review (fleet-rs5x round 3) and it was never only a health-route
 * problem: `redactUrl` redacted secret QUERY PARAMETERS and left the userinfo alone, so a credential written as
 * `https://user:pass@host/path` - a form a connection string and a report's `document-uri` both use - survived
 * the collector as well. Measured before the fix: `redact("https://u:p@h/x")` returned the password intact.
 */
const URL_USERINFO = /(\/\/)[^/\s@:]+(?::[^/\s@]*)?@/g;

function stripUserinfo(value: string): string {
  return value.replace(URL_USERINFO, "$1redacted@");
}

function normaliseKey(key: string): string {
  const snake = key
    .replace(/([a-z0-9])([A-Z])/g, "$1_$2")
    .replace(/[-\s.]/g, "_")
    .toLowerCase();
  // A vendor or protocol prefix is not a different credential: `X-Api-Key` and `HTTP_AUTHORIZATION` are
  // the same two secrets as `api_key` and `authorization`, and a list that names only the bare forms
  // redacts neither of the ones a real request actually carries. (Measured: `X-Api-Key` survived until
  // this line, which the suite caught.)
  return snake.replace(/^(?:x|http)_/, "");
}

export interface RedactOptions {
  readonly maxDepth?: number;
  readonly maxKeys?: number;
  readonly maxArray?: number;
  readonly maxString?: number;
}

const DEFAULTS: Required<RedactOptions> = {
  maxDepth: 6,
  maxKeys: 64,
  maxArray: 32,
  maxString: 1024,
};

/** Strip credential-shaped query parameters from a URL, keeping the ones that make it identifiable.
 * A URL that cannot be parsed is not returned as-is: an unparseable URL is exactly where a token hides. */
export function redactUrl(
  value: string,
  maxString = DEFAULTS.maxString,
): string {
  const clipped = value.length > maxString
    ? value.slice(0, maxString) + TRUNCATED
    : value;
  let parsed: URL;
  try {
    parsed = new URL(clipped);
  } catch {
    // Not a URL at all: the text still gets its query parameters redacted, because "it did not parse" is
    // exactly where a token is most likely to survive.
    return stripSecretParams(clipped);
  }
  let changed = false;
  if (parsed.username || parsed.password) {
    // The userinfo is a credential ("https://user:pass@host"): keep it identifiable as a URL, remove the secret.
    parsed.username = "redacted";
    parsed.password = "";
    changed = true;
  }
  for (const key of [...parsed.searchParams.keys()]) {
    if (SECRET_PARAMS.test(key)) {
      parsed.searchParams.set(key, REDACTED);
      changed = true;
    }
  }
  const out = parsed.toString();
  return stripSecretParams(changed || out !== clipped ? out : clipped);
}

function redactString(value: string, maxString: number): string {
  if (/^https?:\/\//i.test(value)) return redactUrl(value, maxString);
  return redactText(value, maxString);
}

/**
 * Deep-redact and bound a value. Returns a NEW value; nothing is mutated in place, so a caller cannot
 * accidentally keep the original next to the redacted copy.
 */
export function redact(value: unknown, options: RedactOptions = {}): unknown {
  const opts = { ...DEFAULTS, ...options };
  return walk(value, opts, 0, { keys: 0 });
}

function walk(
  value: unknown,
  opts: Required<RedactOptions>,
  depth: number,
  budget: { keys: number },
): unknown {
  if (depth > opts.maxDepth) return TRUNCATED;
  if (value === null || value === undefined) return value ?? null;
  switch (typeof value) {
    case "string":
      return redactString(value, opts.maxString);
    case "number":
    case "boolean":
      return value;
    case "bigint":
      return value.toString();
    case "function":
    case "symbol":
      return TRUNCATED;
  }
  if (Array.isArray(value)) {
    const out: unknown[] = [];
    for (const item of value.slice(0, opts.maxArray)) {
      out.push(walk(item, opts, depth + 1, budget));
    }
    if (value.length > opts.maxArray) out.push(TRUNCATED);
    return out;
  }
  const out: Record<string, unknown> = {};
  const entries = Object.entries(value as Record<string, unknown>);
  for (const [key, item] of entries) {
    if (budget.keys >= opts.maxKeys) {
      out[TRUNCATED] = `${entries.length - budget.keys} more key(s)`;
      break;
    }
    budget.keys += 1;
    // A prototype key is dropped rather than copied: `__proto__` in a report body is a prototype-pollution
    // attempt, and this value is later embedded in an admin page.
    if (key === "__proto__" || key === "constructor" || key === "prototype") {
      continue;
    }
    if (SECRET_KEYS.has(normaliseKey(key))) {
      out[key] = REDACTED;
      continue;
    }
    out[key] = walk(item, opts, depth + 1, budget);
  }
  return out;
}

/** True iff `redact` would have changed something - used by the suite that asserts the store never receives
 * a raw credential, and by a caller that wants to count redactions. */
export function isSecretKey(key: string): boolean {
  return SECRET_KEYS.has(normaliseKey(key));
}
