#!/usr/bin/env bash
# tests/merge-queue.test.sh — hermetic tests for remote/merge-queue.mjs (PR tiers, verdicts, merge queue).
set -euo pipefail
cd "$(dirname "$0")/.."

node --input-type=module -e '
import assert from "node:assert/strict";
import { classifyPrTier, parseReviewVerdict, summarizeChecks, evaluatePrMergeability, runMergeQueue } from "./remote/merge-queue.mjs";

// 1. PR tier classification
const t0 = classifyPrTier({ additions: 8, deletions: 4, labels: [] }, [{ path: "docs/guide.md" }]);
assert.equal(t0.tier, 0, "small docs PR is tier 0");

const t1 = classifyPrTier({ additions: 120, deletions: 30, labels: [] }, [{ path: "src/feature.ts" }]);
assert.equal(t1.tier, 1, "normal feature PR is tier 1");

const t2Path = classifyPrTier({ additions: 10, deletions: 2, labels: [] }, [{ path: "src/auth/token.ts" }]);
assert.equal(t2Path.tier, 2, "auth path triggers tier 2");

const t2Loc = classifyPrTier({ additions: 500, deletions: 200, labels: [] }, [{ path: "src/big.ts" }]);
assert.equal(t2Loc.tier, 2, "large diff >600 LOC triggers tier 2");

const t2Label = classifyPrTier({ additions: 5, deletions: 1, labels: [{ name: "security" }] }, [{ path: "README.md" }]);
assert.equal(t2Label.tier, 2, "security label overrides tier 0");

// 2. Structured and classic verdict parsing
const sv = parseReviewVerdict("Looks good\n```fleet-verdict\n{\"verdict\":\"PASS\",\"head\":\"abc1234\",\"correctness\":\"PASS\",\"performance\":\"PASS\",\"security\":\"PASS\"}\n```", "abc1234deadbeef");
assert.equal(sv.verdict, "PASS");
assert.equal(sv.matchesHead, true);
assert.equal(sv.structured, true);

const cv = parseReviewVerdict("[fleet rev-1 m] VERDICT: PASS on head abc1234 — correctness: PASS; performance: PASS; security: PASS", "abc1234deadbeef");
assert.equal(cv.verdict, "PASS");
assert.equal(cv.security, "PASS");

const failv = parseReviewVerdict("[fleet rev-1 m] VERDICT: FAIL on head abc1234", "abc1234deadbeef");
assert.equal(failv.verdict, "FAIL");

// 3. Checks summary
assert.equal(summarizeChecks({ statusCheckRollup: [{ name: "ci", conclusion: "SUCCESS" }] }).status, "pass");
assert.equal(summarizeChecks({ statusCheckRollup: [{ name: "ci", conclusion: "FAILURE" }] }).status, "fail");
assert.equal(summarizeChecks({ statusCheckRollup: [{ name: "ci", status: "IN_PROGRESS", conclusion: "" }] }).status, "pending");
assert.equal(summarizeChecks({ headRefOid: "abc1234567" }, [{ body: "pnpm check passed on abc1234" }]).status, "pass");

// 4. Mergeability rules
const basePr = {
  number: 10, isDraft: false, headRefOid: "abc1234567890", labels: [{ name: "ready" }],
  additions: 50, deletions: 10, mergeable: "MERGEABLE", statusCheckRollup: [{ name: "ci", conclusion: "SUCCESS" }],
};
const passDetails = {
  files: [{ path: "src/app.ts" }],
  reviews: [{ oid: "abc1234567890", body: "VERDICT: PASS on head abc1234 — correctness: PASS; performance: PASS; security: PASS" }],
};
assert.equal(evaluatePrMergeability(basePr, passDetails, { requireThreeVerdicts: true }).action, "merge");
assert.equal(evaluatePrMergeability(basePr, passDetails, { mainRedOpen: true }).action, "wait");
assert.equal(evaluatePrMergeability({ ...basePr, mergeable: "CONFLICTING" }, passDetails).action, "conflict");

// Tier-0 auto-merges without LLM review
const docPr = { ...basePr, number: 11, additions: 5, deletions: 2 };
assert.equal(evaluatePrMergeability(docPr, { files: [{ path: "docs/readme.md" }], reviews: [] }).action, "merge");

// Tier-2 holds for operator approval until labelled operator-approved
const authPr = { ...basePr, number: 12 };
assert.equal(evaluatePrMergeability(authPr, { ...passDetails, files: [{ path: "src/auth/login.ts" }] }).action, "needs-approval");
assert.equal(evaluatePrMergeability({ ...authPr, labels: [{ name: "ready" }, { name: "operator-approved" }] }, { ...passDetails, files: [{ path: "src/auth/login.ts" }] }).action, "merge");

// 5. runMergeQueue execution order & callbacks
const mergedCalls = [];
const conflicts = [];
const approvals = [];
const res = runMergeQueue({
  slug: "org/repo",
  prs: [
    { ...basePr, number: 20, mergeable: "CONFLICTING" },
    { ...docPr, number: 11 },
    { ...authPr, number: 12 },
    { ...basePr, number: 10 },
  ],
  detailsMap: new Map([
    [10, passDetails],
    [11, { files: [{ path: "docs/x.md" }], reviews: [] }],
    [12, { ...passDetails, files: [{ path: "src/auth/login.ts" }] }],
    [20, passDetails],
  ]),
  execGh: (args) => { mergedCalls.push(args.join(" ")); return ""; },
  onConflict: (p) => conflicts.push(p.number),
  onNeedsApproval: (p) => approvals.push(p.number),
});
assert.deepEqual(res.merged, [10, 11], "merges eligible PRs oldest-first");
assert.deepEqual(conflicts, [20], "reports conflict PR");
assert.deepEqual(approvals, [12], "escalates tier-2 PR");
assert.equal(mergedCalls.length, 2);
console.log("merge-queue: all assertions passed");
'
