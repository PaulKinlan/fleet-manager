#!/usr/bin/env bash
# tests/milestone-branch.test.sh — Hermetic tests for remote/milestone-branch.mjs and /plan in hub-cmd.mjs.
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Create a real throwaway git repo with a main branch
git init -q -b main "$TMP/repo"
git -C "$TMP/repo" config user.name "Test Bot"
git -C "$TMP/repo" config user.email "bot@example.com"
echo "hello" > "$TMP/repo/README.md"
git -C "$TMP/repo" add README.md
git -C "$TMP/repo" commit -q -m "initial"

node --input-type=module - "$REPO" "$TMP/repo" <<'NODE'
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";

const [REPO, REPO_DIR] = process.argv.slice(2);
const { extractMilestoneSlug, resolveBaseBranch, ensureMilestoneBranch } = await import(`file://${REPO}/remote/milestone-branch.mjs`);
const { executeHubCommand } = await import(`file://${REPO}/remote/hub-cmd.mjs`);

// 1. Label extraction & base branch resolution
assert.equal(extractMilestoneSlug([{ name: "feature" }, { name: "milestone:realtime-cursors" }]), "realtime-cursors");
assert.equal(extractMilestoneSlug(["milestone/Auth-V2"]), "auth-v2");
assert.equal(extractMilestoneSlug(["bug", "size-M"]), null);

const stacked = resolveBaseBranch({ labels: [{ name: "milestone:realtime-cursors" }] });
assert.deepEqual(stacked, { baseBranch: "milestone/realtime-cursors", milestoneSlug: "realtime-cursors", stacked: true });

const normal = resolveBaseBranch({ labels: [{ name: "feature" }] });
assert.deepEqual(normal, { baseBranch: "main", milestoneSlug: null, stacked: false });

// 2. Branch creation & idempotency in real git repo
const c1 = ensureMilestoneBranch({ repoDir: REPO_DIR, slug: "realtime-cursors", baseRef: "main" });
assert.deepEqual(c1, { branch: "milestone/realtime-cursors", created: true });

const branches = execFileSync("git", ["-C", REPO_DIR, "branch", "--list", "milestone/realtime-cursors"], { encoding: "utf8" });
assert.match(branches, /milestone\/realtime-cursors/);

const c2 = ensureMilestoneBranch({ repoDir: REPO_DIR, slug: "realtime-cursors", baseRef: "main" });
assert.deepEqual(c2, { branch: "milestone/realtime-cursors", created: false });

// Invalid slug fails closed
assert.throws(() => ensureMilestoneBranch({ repoDir: REPO_DIR, slug: "../bad" }), /Invalid milestone slug/);

// 3. Deterministic /plan slash command in hub-cmd.mjs
const calls = [];
const res = await executeHubCommand("/plan acme/web Realtime cursors | Presence + live cursors with E2E tests", {
  postJson: async (path, body) => {
    calls.push({ path, body });
    return { ok: true, milestone: { id: "ms-12345678", ...body } };
  },
});
assert.equal(res.handled, true);
assert.equal(res.ok, true);
assert.equal(calls.length, 1);
assert.equal(calls[0].path, "/api/milestones");
assert.equal(calls[0].body.repo, "acme/web");
assert.equal(calls[0].body.title, "Realtime cursors");
assert.equal(calls[0].body.goal, "Presence + live cursors with E2E tests");
assert.match(res.reply, /ms-12345678/);

// Bad /plan usage returns helpful error
const bad = await executeHubCommand("/plan not-a-repo");
assert.equal(bad.handled, true);
assert.equal(bad.ok, false);
assert.match(bad.reply, /Usage: \/plan/);

console.log("PASS: milestone-branch stacking & deterministic /plan command");
NODE

echo "milestone-branch.test.sh: ALL PASS"
