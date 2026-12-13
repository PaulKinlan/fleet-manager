#!/usr/bin/env bash
# tests/fleetd.test.sh — hermetic tests for fleetd/state-machine.mjs and fleetd/db.mjs (node:sqlite WAL).
set -euo pipefail
cd "$(dirname "$0")/.."

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

T="$T" node --input-type=module -e '
import assert from "node:assert/strict";
import { join } from "node:path";
import { canTransition, assertTransition, nextAfterVerify } from "./fleetd/state-machine.mjs";
import { openFleetDb } from "./fleetd/db.mjs";

// 1. State machine rules
assert.equal(canTransition("QUEUED", "IMPLEMENTING"), true);
assert.equal(canTransition("QUEUED", "MERGED"), false);
assert.throws(() => assertTransition("MERGED", "IMPLEMENTING"), /Illegal fleet state transition/);
assert.equal(nextAfterVerify({ passed: true, tier: 0 }), "MERGE_QUEUED");
assert.equal(nextAfterVerify({ passed: true, tier: 1 }), "IN_REVIEW");
assert.equal(nextAfterVerify({ passed: false, healRounds: 1, maxHealRounds: 2 }), "IMPLEMENTING");
assert.equal(nextAfterVerify({ passed: false, healRounds: 2, maxHealRounds: 2 }), "NEEDS_OPERATOR");

// 2. Durable SQLite store
const db = openFleetDb(join(process.env.T, "fleetd.sqlite"));
const ms = db.createMilestone({ repo: "org/app", title: "Live Cursors", goal: "Collaborative cursor overlay" });
assert.equal(ms.title, "Live Cursors");

const r1 = db.createRun({ vm: "app", repo: "org/app", milestoneId: ms.id, issueNum: 101, title: "Protocol contract", kind: "feature", tier: 1, runner: "codex-cli", model: "openai-codex/gpt-6-sol" });
db.transitionRun(r1.id, "IMPLEMENTING");
db.recordUsage(r1.id, { costUsd: 0.85, inputTokens: 40000, outputTokens: 3000 });
db.transitionRun(r1.id, "VERIFYING", { headSha: "abc1234", prNum: 201 });
db.transitionRun(r1.id, "IN_REVIEW", { incrementReview: true });
db.transitionRun(r1.id, "MERGE_QUEUED");
const r1Done = db.transitionRun(r1.id, "MERGED");
assert.equal(r1Done.state, "MERGED");
assert.equal(r1Done.review_rounds, 1);

const r2 = db.createRun({ vm: "app", repo: "org/app", issueNum: 102, title: "Fix typo", kind: "chore", tier: 0, runner: "pi-sdk", model: "deepseek/deepseek-flash" });
db.transitionRun(r2.id, "IMPLEMENTING");
db.recordUsage(r2.id, { costUsd: 0.05, inputTokens: 5000, outputTokens: 200 });
db.transitionRun(r2.id, "VERIFYING", { prNum: 202 });
db.transitionRun(r2.id, "MERGE_QUEUED");
db.transitionRun(r2.id, "MERGED");

// Illegal transition fails closed
assert.throws(() => db.transitionRun(r1.id, "IMPLEMENTING"));

// Events audit log
const evs = db.getRunEvents(r1.id);
assert.ok(evs.length >= 6);

// Approvals inbox
const apr = db.createApproval({ runId: r1.id, vm: "app", repo: "org/app", prNum: 205, kind: "tier2-merge", title: "Auth refactor", reason: "touches src/auth/" });
assert.equal(db.listPendingApprovals().length, 1);
const dec = db.decideApproval(apr.id, "approved", "operator");
assert.equal(dec.status, "approved");
assert.equal(db.listPendingApprovals().length, 0);

// Milestone progress & economics
const msList = db.listMilestones("org/app");
assert.equal(msList[0].total_runs, 1);
assert.equal(msList[0].merged_runs, 1);

const eco = db.economicsSummary();
assert.equal(eco.total_runs, 2);
assert.equal(eco.total_merged, 2);
assert.equal(eco.total_cost_usd, 0.9);
assert.equal(eco.cost_per_merged_pr, 0.45);
assert.equal(eco.feature_share_pct, 50);
assert.equal(eco.chore_share_pct, 50);

db.close();
console.log("fleetd: all assertions passed");
'
