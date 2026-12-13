// fleetd/state-machine.mjs — Explicit Deterministic Task State Machine (Fleet v2 Phase 3).
//
// Decouples control flow from LLMs: every task run moves only along legal transitions and records
// durable checkpoints so crashes, reboots, or provider 429s resume cleanly without replaying work.

export const STATES = Object.freeze([
  "QUEUED",
  "PLANNING",
  "IMPLEMENTING",
  "VERIFYING",
  "IN_REVIEW",
  "MERGE_QUEUED",
  "MERGED",
  "NEEDS_OPERATOR",
  "BLOCKED",
  "FAILED",
  "CANCELLED",
]);

export const TRANSITIONS = Object.freeze({
  QUEUED:         ["PLANNING", "IMPLEMENTING", "CANCELLED"],
  PLANNING:       ["QUEUED", "IMPLEMENTING", "NEEDS_OPERATOR", "BLOCKED", "FAILED", "CANCELLED"],
  IMPLEMENTING:   ["VERIFYING", "BLOCKED", "NEEDS_OPERATOR", "FAILED", "CANCELLED"],
  VERIFYING:      ["IN_REVIEW", "MERGE_QUEUED", "IMPLEMENTING", "NEEDS_OPERATOR", "FAILED", "CANCELLED"],
  IN_REVIEW:      ["MERGE_QUEUED", "IMPLEMENTING", "NEEDS_OPERATOR", "BLOCKED", "FAILED", "CANCELLED"],
  MERGE_QUEUED:   ["MERGED", "IMPLEMENTING", "NEEDS_OPERATOR", "BLOCKED", "FAILED", "CANCELLED"],
  NEEDS_OPERATOR: ["IMPLEMENTING", "IN_REVIEW", "MERGE_QUEUED", "QUEUED", "CANCELLED"],
  BLOCKED:        ["QUEUED", "IMPLEMENTING", "NEEDS_OPERATOR", "CANCELLED"],
  FAILED:         ["QUEUED", "IMPLEMENTING", "CANCELLED"],
  MERGED:         [],
  CANCELLED:      [],
});

export const TERMINAL_STATES = new Set(["MERGED", "CANCELLED"]);

export function canTransition(from, to) {
  const allowed = TRANSITIONS[from];
  return Array.isArray(allowed) && allowed.includes(to);
}

export function assertTransition(from, to) {
  if (!canTransition(from, to)) {
    throw new Error(`Illegal fleet state transition: ${from} -> ${to}`);
  }
}

/**
 * Decide next state deterministically after local verification completes.
 * - Passed + Tier 0 -> MERGE_QUEUED (skip LLM review)
 * - Passed + Tier 1/2 -> IN_REVIEW
 * - Failed + healRounds < maxHealRounds -> IMPLEMENTING (auto-heal)
 * - Failed + healRounds >= maxHealRounds -> NEEDS_OPERATOR
 */
export function nextAfterVerify({ passed, tier = 1, healRounds = 0, maxHealRounds = 2 }) {
  if (passed) return tier === 0 ? "MERGE_QUEUED" : "IN_REVIEW";
  if (healRounds < maxHealRounds) return "IMPLEMENTING";
  return "NEEDS_OPERATOR";
}
