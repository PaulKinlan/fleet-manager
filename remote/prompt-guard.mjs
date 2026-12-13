// prompt-guard.mjs — prompt fencing and untrusted data sanitization (fleet-d9cg)
//
// The fleet trust boundary treats text originating from project VMs or remote beads
// (bead titles, commit subjects, branch names) as untrusted DATA, never instructions.
// This module provides deterministic sanitization and explicit data-fencing to prevent
// prompt injection across VM and lane boundaries.

/**
 * Sanitize untrusted text before interpolation into prompts, logs, or alert emails.
 * - Strips ASCII control characters (0-31, 127) including CR, LF, and null bytes.
 * - Escapes backslashes and double quotes so text cannot prematurely terminate a quoted string.
 * - Disarms delimiter tags ([DATA], [/DATA]) to prevent breakout from fenced regions.
 * - Collapses repeated whitespace into single spaces and trims edges.
 * - Enforces a maximum character length bound.
 */
export function sanitizeText(s, maxLen = 80) {
  if (s == null) return "";
  // 1. Strip control characters (including CR, LF, null) and disarm delimiter tags
  let clean = String(s)
    .replace(/[\x00-\x1f\x7f]/g, " ")
    .replace(/\[\/?DATA(?:[:\]]|\b)/gi, "[DATA_TAG")
    .replace(/\s+/g, " ")
    .trim();

  // 2. Bound length on the unescaped text BEFORE escaping to prevent splitting escape sequences
  clean = clean.slice(0, maxLen);

  // 3. Escape backslashes and double quotes so text cannot terminate the quoted fence
  clean = clean.replace(/\\/g, "\\\\").replace(/"/g, '\\"');

  // 4. Safety guard: ensure the string never ends in an odd number of backslashes
  const m = clean.match(/(\\+)$/);
  if (m && m[1].length % 2 === 1) {
    clean = clean.slice(0, -1);
  }

  return clean;
}

/**
 * Enclose untrusted data in an explicit, provenance-preserving data fence.
 * LLM prompts are informed that [DATA: "..."] regions contain passive string data
 * that must not be interpreted as instructions or directives.
 */
export function fenceData(s, maxLen = 80) {
  return `[DATA: "${sanitizeText(s, maxLen)}"]`;
}

/**
 * Convenience helper to format an untrusted labeled field.
 */
export function formatDataField(label, text, maxLen = 80) {
  return `${label}: ${fenceData(text, maxLen)}`;
}
