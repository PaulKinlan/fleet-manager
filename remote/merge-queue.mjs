#!/usr/bin/env node
// remote/merge-queue.mjs — Deterministic Merge Queue & PR Tier Classifier (Fleet v2 Phase 1).
//
// Replaces the standing LLM `merger` lane for the 95% happy path: verifies review verdict on the
// current head SHA, CI/check status, mergeability, unresolved threads, main-red gate, and Tier-2
// operator approval deterministically via GitHub API, then squash-merges with 0 LLM tokens.
// Only invokes an ephemeral agent when a real merge conflict needs resolution.
//
// Usage:
//   node remote/merge-queue.mjs [--dry-run] [--status] [--repo owner/repo]
import { execFileSync } from "node:child_process";
import { readFileSync, existsSync } from "node:fs";
import { join } from "node:path";

const DEFAULT_TIER0_PATHS = [
  /\.md$/i,
  /^docs\//i,
  /^LICENSE$/i,
  /^\.gitignore$/,
  /package-lock\.json$/,
  /pnpm-lock\.yaml$/,
  /yarn\.lock$/,
];

const DEFAULT_TIER2_PATHS = [
  /(^|\/)(auth|authz|oauth|security|secret|secrets|billing|payment|crypto|infra|terraform)(\/|\.|_|-|$)/i,
  /^\.github\/workflows\//,
  /^remote\/auth-broker\.sh$/,
  /^inbox\/server\.mjs$/,
  /^dashboard\/server\.mjs$/,
];

function matchAny(filePath, patterns) {
  for (const pat of patterns) {
    if (pat instanceof RegExp) {
      if (pat.test(filePath)) return true;
    } else if (typeof pat === "string" && pat) {
      const rx = new RegExp("^" + pat.replace(/[.+^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*") + "$", "i");
      if (rx.test(filePath)) return true;
    }
  }
  return false;
}

/**
 * Classify a PR into verification tier:
 *   tier 0: trivial docs/deps/config (<= tier0MaxLoc, no protected paths) -> deterministic checks only
 *   tier 1: normal feature/code PR -> deterministic checks + cross-family LLM review
 *   tier 2: high-risk (protected paths, > tier2MaxLoc, or security/tier-2 label) -> review + operator approval
 */
export function classifyPrTier(pr, files = [], workflow = {}) {
  const lbls = (pr.labels || []).map((l) => (typeof l === "string" ? l : l.name)).filter(Boolean);
  const tier0MaxLoc = Number(workflow.tier0MaxLoc ?? process.env.FLEET_TIER0_MAX_LOC ?? 40);
  const tier2MaxLoc = Number(workflow.tier2MaxLoc ?? process.env.FLEET_TIER2_MAX_LOC ?? 600);
  const tier0Paths = workflow.tier0Paths?.length ? workflow.tier0Paths : DEFAULT_TIER0_PATHS;
  const tier2Paths = workflow.tier2Paths?.length ? workflow.tier2Paths : DEFAULT_TIER2_PATHS;
  const loc = Number(pr.additions || 0) + Number(pr.deletions || 0);
  const filePaths = (files || []).map((f) => (typeof f === "string" ? f : f.path)).filter(Boolean);

  if (lbls.some((l) => /^(tier-2|security|needs-operator-approval)$/i.test(l))) {
    return { tier: 2, reason: "label requires operator approval" };
  }
  const hitTier2 = filePaths.find((fp) => matchAny(fp, tier2Paths));
  if (hitTier2) {
    return { tier: 2, reason: `touches protected path ${hitTier2}` };
  }
  if (loc > tier2MaxLoc) {
    return { tier: 2, reason: `large diff (${loc} LOC > ${tier2MaxLoc})` };
  }
  if (lbls.includes("tier-0") && !hitTier2) {
    return { tier: 0, reason: "explicit tier-0 label" };
  }
  if (filePaths.length > 0 && loc <= tier0MaxLoc && filePaths.every((fp) => matchAny(fp, tier0Paths))) {
    return { tier: 0, reason: `small low-risk diff (${loc} LOC in tier-0 paths)` };
  }
  if (lbls.some((l) => /^(docs|dependencies)$/i.test(l)) && filePaths.length > 0 && filePaths.every((fp) => matchAny(fp, tier0Paths))) {
    return { tier: 0, reason: "docs/dependencies PR in safe paths" };
  }
  return { tier: 1, reason: "standard code PR" };
}

/**
 * Parse a review body for structured JSON verdict or standard `VERDICT: PASS|FAIL` line.
 */
export function parseReviewVerdict(body = "", headOid = "") {
  const shortSha = (headOid || "").slice(0, 7);
  // 1. Structured JSON fence: ```fleet-verdict { "verdict": "PASS", "head": "...", ... } ```
  const jsonMatch = body.match(/```(?:fleet-verdict|json)\s*(\{[\s\S]*?\})\s*```/i);
  if (jsonMatch) {
    try {
      const obj = JSON.parse(jsonMatch[1]);
      const v = String(obj.verdict || "").toUpperCase();
      if (v === "PASS" || v === "FAIL") {
        const matchesHead = !headOid || !obj.head || headOid.startsWith(obj.head) || obj.head.startsWith(shortSha);
        return {
          verdict: v,
          matchesHead,
          correctness: String(obj.correctness || v).toUpperCase(),
          performance: String(obj.performance || v).toUpperCase(),
          security: String(obj.security || v).toUpperCase(),
          structured: true,
        };
      }
    } catch {}
  }
  // 2. Classic line format: VERDICT: PASS on head <sha> — correctness: PASS; performance: PASS; security: PASS
  const m = body.match(/VERDICT:\s*(PASS(?:-with-notes)?|FAIL)\b/i);
  if (!m) return null;
  const verdict = m[1].toUpperCase().startsWith("PASS") ? "PASS" : "FAIL";
  const matchesHead = !headOid || (shortSha && body.includes(shortSha));
  const sub = (k) => {
    const sm = body.match(new RegExp(`${k}\\s*:\\s*(PASS|FAIL)`, "i"));
    return sm ? sm[1].toUpperCase() : null;
  };
  return {
    verdict,
    matchesHead,
    correctness: sub("correctness"),
    performance: sub("performance"),
    security: sub("security"),
    structured: false,
  };
}

/**
 * Summarize GitHub statusCheckRollup (CI checks) into pass | fail | pending | none.
 */
export function summarizeChecks(pr, comments = []) {
  const rollup = Array.isArray(pr.statusCheckRollup) ? pr.statusCheckRollup : [];
  if (rollup.length > 0) {
    let pending = false;
    const failed = [];
    for (const c of rollup) {
      const conclusion = String(c.conclusion || c.state || "").toUpperCase();
      const status = String(c.status || "").toUpperCase();
      if (["FAILURE", "ERROR", "TIMED_OUT", "ACTION_REQUIRED", "CANCELLED"].includes(conclusion)) {
        failed.push(c.name || c.context || "check");
      } else if (["PENDING", "QUEUED", "IN_PROGRESS", "EXPECTED"].includes(status) || ["PENDING", ""].includes(conclusion)) {
        pending = true;
      }
    }
    if (failed.length) return { status: "fail", failed };
    if (pending) return { status: "pending", failed: [] };
    return { status: "pass", failed: [] };
  }
  // Fallback: check-pass comment naming current head SHA (e.g. `pnpm check passed on <sha>`)
  const shortSha = (pr.headRefOid || "").slice(0, 7);
  if (shortSha && comments.some((c) => /check passed|gate:\s*PASS|tests? passed/i.test(c.body || "") && (c.body || "").includes(shortSha))) {
    return { status: "pass", failed: [] };
  }
  return { status: "none", failed: [] };
}

/**
 * Deterministic mergeability evaluation for a single PR.
 * Returns { ready, action: "merge"|"conflict"|"fix-checks"|"needs-approval"|"wait", reason, tier, tierReason }.
 */
export function evaluatePrMergeability(pr, details = {}, opts = {}) {
  const lbls = (pr.labels || []).map((l) => (typeof l === "string" ? l : l.name)).filter(Boolean);
  const files = details.files || pr.files || [];
  const { tier, reason: tierReason } = classifyPrTier(pr, files, opts.workflow || {});

  if (pr.isDraft) return { ready: false, action: "wait", reason: "draft PR", tier, tierReason };
  if (opts.requireReadyLabel !== false && !lbls.includes("ready")) {
    return { ready: false, action: "wait", reason: "missing ready label", tier, tierReason };
  }
  if (opts.mainRedOpen && !lbls.includes("main-red")) {
    return { ready: false, action: "wait", reason: "main-red issue open", tier, tierReason };
  }
  if (pr.mergeable === "CONFLICTING" || pr.mergeStateStatus === "DIRTY") {
    return { ready: false, action: "conflict", reason: "merge conflict with base branch", tier, tierReason };
  }
  const checks = summarizeChecks(pr, details.comments || []);
  if (checks.status === "fail") {
    return { ready: false, action: "fix-checks", reason: `checks failing: ${checks.failed.join(", ")}`, tier, tierReason, failedChecks: checks.failed };
  }
  if (checks.status === "pending") {
    return { ready: false, action: "wait", reason: "CI checks pending", tier, tierReason };
  }
  if (opts.requireChecks && checks.status === "none") {
    return { ready: false, action: "wait", reason: "no check pass recorded for head SHA", tier, tierReason };
  }
  const unresolved = Number(details.unresolvedThreads ?? 0);
  if (unresolved > 0) {
    return { ready: false, action: "wait", reason: `${unresolved} unresolved review thread(s)`, tier, tierReason };
  }

  // Tier 0: deterministic checks suffice, no LLM review required.
  if (tier > 0) {
    const reviews = details.reviews || [];
    const headOid = pr.headRefOid || "";
    const verdictsOnHead = reviews
      .map((r) => {
        const parsed = parseReviewVerdict(r.body || "", headOid);
        if (!parsed) return null;
        const oidMatch = r.oid && headOid && (r.oid === headOid || r.oid.startsWith(headOid.slice(0, 7)));
        return (parsed.matchesHead || oidMatch) ? parsed : null;
      })
      .filter(Boolean);

    if (!verdictsOnHead.length) {
      return { ready: false, action: "wait", reason: "no review verdict on current head SHA", tier, tierReason };
    }
    const latest = verdictsOnHead[verdictsOnHead.length - 1];
    if (latest.verdict !== "PASS") {
      return { ready: false, action: "wait", reason: "latest review verdict on head is FAIL", tier, tierReason };
    }
    if (opts.requireThreeVerdicts) {
      if (latest.correctness !== "PASS" || latest.performance !== "PASS" || latest.security !== "PASS") {
        return { ready: false, action: "wait", reason: "review missing explicit PASS for correctness/performance/security", tier, tierReason };
      }
    }
  }

  if (tier === 2) {
    const opApproved = lbls.includes("operator-approved") || Boolean(details.operatorApproved);
    if (!opApproved) {
      return { ready: false, action: "needs-approval", reason: `tier-2 requires operator approval (${tierReason})`, tier, tierReason };
    }
  }

  return { ready: true, action: "merge", reason: tier === 0 ? "tier-0 checks green" : "checks green and verdict PASS on head", tier, tierReason };
}

/**
 * Process a batch of PRs oldest-first, merging eligible ones via `execGh` (or dry-run logging).
 */
export function runMergeQueue({
  slug,
  prs = [],
  detailsMap = new Map(),
  mainRedOpen = false,
  dryRun = false,
  workflow = {},
  requireChecks = false,
  requireThreeVerdicts = false,
  execGh = null,
  onConflict = null,
  onNeedsApproval = null,
  onFixChecks = null,
} = {}) {
  const ghExec = execGh || ((args) => execFileSync("gh", args, { encoding: "utf8", timeout: 90e3, stdio: ["ignore", "pipe", "pipe"] }));
  const sorted = [...prs].sort((a, b) => (a.number || 0) - (b.number || 0));
  const results = [];

  for (const pr of sorted) {
    const details = detailsMap instanceof Map ? (detailsMap.get(pr.number) || {}) : (detailsMap[pr.number] || {});
    const ev = evaluatePrMergeability(pr, details, { mainRedOpen, workflow, requireChecks, requireThreeVerdicts });
    if (ev.action === "conflict") {
      if (onConflict) onConflict(pr, ev);
      results.push({ number: pr.number, ...ev, merged: false });
      continue;
    }
    if (ev.action === "fix-checks") {
      if (onFixChecks) onFixChecks(pr, ev);
      results.push({ number: pr.number, ...ev, merged: false });
      continue;
    }
    if (ev.action === "needs-approval") {
      if (onNeedsApproval) onNeedsApproval(pr, ev);
      results.push({ number: pr.number, ...ev, merged: false });
      continue;
    }
    if (!ev.ready) {
      results.push({ number: pr.number, ...ev, merged: false });
      continue;
    }

    if (dryRun) {
      results.push({ number: pr.number, ...ev, merged: false, dryRun: true });
      continue;
    }

    try {
      ghExec(["pr", "merge", String(pr.number), "-R", slug, "--squash", "--delete-branch"]);
      results.push({ number: pr.number, ...ev, merged: true });
    } catch (e) {
      const msg = String(e?.stderr || e?.message || e);
      if (/conflict|not mergeable|base branch was modified/i.test(msg)) {
        if (onConflict) onConflict(pr, { ...ev, action: "conflict", reason: msg.slice(0, 200) });
        results.push({ number: pr.number, ...ev, action: "conflict", reason: msg.slice(0, 200), merged: false });
      } else {
        results.push({ number: pr.number, ...ev, action: "error", reason: msg.slice(0, 200), merged: false });
      }
    }
  }

  return {
    checked: results.length,
    merged: results.filter((r) => r.merged).map((r) => r.number),
    conflicts: results.filter((r) => r.action === "conflict").map((r) => r.number),
    needsApproval: results.filter((r) => r.action === "needs-approval").map((r) => r.number),
    results,
  };
}

// CLI entrypoint
if (import.meta.url === `file://${process.argv[1]}`) {
  const dryRun = process.argv.includes("--dry-run");
  const statusOnly = process.argv.includes("--status");
  const repoIdx = process.argv.indexOf("--repo");
  let slug = repoIdx >= 0 ? process.argv[repoIdx + 1] : "";
  if (!slug) {
    const fd = join(process.env.HOME || "", ".fleet");
    if (existsSync(join(fd, "repo"))) slug = readFileSync(join(fd, "repo"), "utf8").trim();
  }
  if (!slug) {
    console.error("usage: merge-queue.mjs [--repo owner/repo] [--dry-run] [--status]");
    process.exit(2);
  }
  const ghJson = (args) => JSON.parse(execFileSync("gh", args, { encoding: "utf8", timeout: 90e3, maxBuffer: 32 << 20 }));
  const prs = ghJson(["pr", "list", "-R", slug, "--state", "open", "-L", "200", "--json", "number,title,headRefName,headRefOid,isDraft,labels,additions,deletions,mergeable,mergeStateStatus,statusCheckRollup,files"]);
  const fleetPrs = prs.filter((p) => (p.headRefName || "").startsWith("fleet/"));
  const issues = ghJson(["issue", "list", "-R", slug, "--state", "open", "--label", "main-red", "-L", "10", "--json", "number"]);
  const detailsMap = new Map();
  for (const p of fleetPrs) {
    const d = ghJson(["pr", "view", String(p.number), "-R", slug, "--json", "reviews,comments,files"]);
    detailsMap.set(p.number, {
      reviews: (d.reviews || []).map((r) => ({ id: r.id, body: r.body || "", state: r.state, oid: r.commit?.oid || "" })),
      comments: (d.comments || []).map((c) => ({ id: c.id, body: c.body || "" })),
      files: d.files || p.files || [],
    });
  }
  const res = runMergeQueue({ slug, prs: fleetPrs, detailsMap, mainRedOpen: issues.length > 0, dryRun: dryRun || statusOnly });
  console.log(JSON.stringify(res, null, 2));
}
