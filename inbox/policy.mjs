// inbox/policy.mjs - which messages may wake a lane, and how much of them it reads.
//
// Enforces message wake rules as pure functions (no I/O) so tests/inbox-policy.test.sh can pin every rule.
//
//   classify(msg, ctx) -> { action: "live" | "digest" | "reject", reason }
//   clip(text, limit, saveFull) -> text no longer than ~limit, pointing at the full body

const OPERATOR = (process.env.FLEET_OPERATOR || "operator").toLowerCase();
const OPERATOR_SET = new Set(["operator", "owner", OPERATOR]);

// Senders that are the fleet's own machinery or the human operator: always live, never clipped below AUTOMATED_MAX.
export const AUTOMATED = new Set(["gate", "gh-watch", "dispatch", "watchdog", "reaper", "autopilot", "hold", "dashboard", "provision",
  "hub-tick", "cli", "shelley", "operator", "owner", OPERATOR]);

// A lane may wake its target immediately only with one of these leading tags, and only
// TAGGED_PER_HOUR times per sender->target per hour. Everything else waits for the digest.
export const WAKE_TAGS = [...new Set(["operator", "urgent", "needs-operator", "blocked", "landed", "done", "question", OPERATOR, `needs-${OPERATOR}`])];
const escRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const TAG_RE = new RegExp(`^\\s*\\[(${WAKE_TAGS.map(escRe).join("|")})\\]`, "i");
export const wakeTag = (text) => (TAG_RE.exec(text || "") || [])[1]?.toLowerCase() || null;

// A unified diff in a cross-VM message is a patch delivery. Fleet code has one owner (the hub);
// project lanes file defects with `fleet-defect` instead.
export const looksLikeDiff = (text) => /^diff --git /m.test(text || "") ||
  (/^--- (a\/|\/dev\/null)/m.test(text || "") && /^\+\+\+ b\//m.test(text || "")) ||
  /^@@ -\d+(,\d+)? \+\d+(,\d+)? @@/m.test(text || "");

export const DIFF_REJECT_TEXT = "rejected: this message carries a diff. Fleet tooling has one owner (the hub) and is not " +
  "patched over the inbox. File the problem in one line and carry on: " +
  "fleet-defect \"<what is wrong>\" --where <file:line>. For project code, push a fleet/* branch instead.";

/**
 * @param msg  {from_vm, from_lane, to, text}
 * @param ctx  {vm, hub, localDigestTo:Set<lane>, taggedPerHour, taggedLog:Map, now}
 */
export function classify(msg, ctx) {
  const fromVm = (msg.from_vm || "").toLowerCase(), lane = msg.from_lane || "";
  if (OPERATOR_SET.has(fromVm)) return { action: "live", reason: "operator" };
  if (AUTOMATED.has(lane)) return { action: "live", reason: "automated" };
  const local = fromVm === ctx.vm;
  if (!local && looksLikeDiff(msg.text)) return { action: "reject", reason: "diff" };
  // FLEET_MODE=lean (ctx.lean): lanes coordinate on GitHub, not by message. A lane may only reach coord (tagged,
  // rate-limited below); anything else from one lane to another is rejected with the reason.
  if (ctx.lean && local && lane !== "coord" && msg.to !== "coord") return { action: "reject", reason: "lean-no-lane-messages" };
  if (ctx.lean && local && msg.to === "coord" && !wakeTag(msg.text)) return { action: "reject", reason: "lean-untagged" };
  // Lane-to-lane on one VM: only messages to the busy routers (coord by default) are batched; a
  // coord's instructions to its own implementers stay immediate.
  if (local && !ctx.localDigestTo.has(msg.to)) return { action: "live", reason: "local-direct" };
  const tag = wakeTag(msg.text);
  if (tag) {
    const k = `${fromVm}/${lane}->${msg.to}`, now = ctx.now ?? Date.now();
    const recent = (ctx.taggedLog.get(k) || []).filter((t) => now - t < 3600e3);
    if (recent.length < ctx.taggedPerHour) { recent.push(now); ctx.taggedLog.set(k, recent); return { action: "live", reason: `tag:${tag}` }; }
    ctx.taggedLog.set(k, recent);
    return { action: "digest", reason: `tag:${tag}:over-rate` };
  }
  return { action: "digest", reason: local ? "local-untagged" : "remote-untagged" };
}

/** Keep the head of a long message and point at the full text (written by saveFull, which returns a path). */
export function clip(text, limit, saveFull) {
  if (!text || text.length <= limit) return text;
  const path = saveFull(text);
  return `${text.slice(0, limit)}\n[...clipped: ${text.length} bytes in total. Full text: ${path} - read it only if you need the detail.]`;
}

/** Live-message size limit for a sender. */
export function limitFor(msg, { laneMax, automatedMax }) {
  if (OPERATOR_SET.has((msg.from_vm || "").toLowerCase()) || ["dashboard", "shelley", "operator", "owner", OPERATOR].includes((msg.from_lane || "").toLowerCase())) return Infinity;
  return AUTOMATED.has(msg.from_lane || "") ? automatedMax : laneMax;
}
