// quota-horizon.mjs — how long a failing provider should cool down, decided from the error itself.
//
// WHY THIS EXISTS (fleet-2y1x): the failover used to write a flat 90 minutes for any quota-class error,
// but the errors carry their own horizon. Tonight's live instances: kimi/k3 is WEEKLY-exhausted and got a
// 90-minute cooldown (file shows the lane-host millisecond signature) — so every 90 minutes the rotation
// hands kimi out again, it burns turns returning 429s, and cools for another 90. A provider that answers
// "quota will reset at 10-24 16:00:00 UTC" is telling the fleet when to come back; a flat 90 minutes
// converts a 13-day exhaustion into a nightly flapping loop. (The 13-day qwen entry in tonight's cooldown
// file was written BY HAND — nothing in the repo could produce it. This module is that code.)
//
// Decision order:
//   1. unregistered  "not registered" / "model not found"        -> 24 h (does not self-heal fast, but a
//                     registration fix should get a chance tomorrow; retrying every 20 min is noise)
//   2. reset date    a FUTURE date in the error body              -> that moment (+1 min), capped at
//                     now + 31 d so a garbage date cannot wedge a provider for a season
//   3. quota class   quota/credit/402/exceeded without a date     -> 90 min (the old default)
//   4. otherwise     rate-limit / auth / unknown                  -> 20 min (the old default)
// A reset date in the past is stale, not a horizon: fall through to the class defaults.
//
// Shapes in the wild this parses (both measured 2026-10-11):
//   zai:  "[1310][Weekly/Monthly Limit Exhausted ... reset at 2026-10-11 17:10:20]"
//   qwen: "Your token-plan 1-month quota has been exhausted. The quota will reset at 10-24 16:00:00 UTC."

const CAP_MS = 31 * 24 * 60 * 60e3;

function parseResetMs(errMsg, nowMs) {
  // Scan EVERY date the error carries and take the first FUTURE one (fleet-2y1x review P2): a message can
  // hold both a stale "last reset" and the real "next reset", and the first match being past must not
  // discard the horizon that follows it.
  // full ISO date-time: "reset at 2026-10-11 17:10:20"
  for (const m of errMsg.matchAll(/resets?\s+(?:at\s+|by\s+)?(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?/g)) {
    const ms = Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +(m[6] || 0));
    if (ms > nowMs) return ms;
  }
  // month-day (providers that omit the year): "will reset at 10-24 16:00:00 UTC"
  for (const m of errMsg.matchAll(/resets?\s+(?:at\s+|by\s+)?(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?/g)) {
    const now = new Date(nowMs);
    const thisYearMs = Date.UTC(now.getUTCFullYear(), +m[1] - 1, +m[2], +m[3], +m[4], +(m[5] || 0));
    if (thisYearMs > nowMs) return thisYearMs;
    // A next-year candidate is always >11 months out - beyond the 31-day cap - so rolling is never
    // trustworthy: a month-day whose this-year reading is in the past is a STALE message (the live errors
    // carry fresh horizons), and rolling it used to wedge the provider for the full 31 days of the cap
    // (fleet-2y1x review P1). Fall through to the class defaults instead.
  }
  return null;
}

export function cooldownUntil(errMsg, nowMs = Date.now()) {
  if (/not registered|model not found|no such model/i.test(errMsg || "")) {
    return { untilMs: nowMs + 24 * 60 * 60e3, reason: "unregistered", desc: "24 h (model not registered on this VM)" };
  }
  const resetMs = parseResetMs(errMsg || "", nowMs);
  if (resetMs !== null) {
    const untilMs = Math.min(resetMs + 60e3, nowMs + CAP_MS); // +1 min buffer, capped at 31 d
    return { untilMs, reason: "reset-date", desc: `until ${new Date(untilMs).toISOString()} (reset date carried by the error)` };
  }
  if (/quota|usage limit|insufficient|balance|credit|payment|\b402\b|exceeded/i.test(errMsg || "")) {
    return { untilMs: nowMs + 90 * 60e3, reason: "quota", desc: "90 min (quota-class error, no reset date)" };
  }
  return { untilMs: nowMs + 20 * 60e3, reason: "rate/auth", desc: "20 min (rate-limit/auth)" };
}
