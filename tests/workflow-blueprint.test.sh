#!/usr/bin/env bash
# tests/workflow-blueprint.test.sh — hermetic tests for remote/workflow.mjs and remote/context-pack.mjs.
set -euo pipefail
cd "$(dirname "$0")/.."

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

T="$T" node --input-type=module -e '
import assert from "node:assert/strict";
import { mkdirSync, writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { loadWorkflow, parseSimpleFrontmatter } from "./remote/workflow.mjs";
import { buildContextPack, extractReferencedPaths, extractSymbols } from "./remote/context-pack.mjs";

const repo = join(process.env.T, "repo");
mkdirSync(join(repo, "src"), { recursive: true });
writeFileSync(join(repo, "WORKFLOW.md"), `---
runner: codex-cli
chore-budget-pct: 10
tier0-max-loc: 30
require-three-verdicts: true
tier2-paths:
  - src/auth/*
  - infra/*
---

Always keep API contracts backwards-compatible.
`);
writeFileSync(join(repo, "src/api.ts"), `
export interface Session { id: string; }
export async function createSession(userId: string): Promise<Session> {
  return { id: userId };
}
`);

const wf = loadWorkflow(repo);
assert.equal(wf.runner, "codex-cli");
assert.equal(wf.choreBudgetPct, 10);
assert.equal(wf.tier0MaxLoc, 30);
assert.equal(wf.requireThreeVerdicts, true);
assert.deepEqual(wf.tier2Paths, ["src/auth/*", "infra/*"]);
assert.ok(wf.promptBody.includes("backwards-compatible"));

const refs = extractReferencedPaths("owns: src/api.ts\nIgnore `../etc/passwd` and `/etc/hosts`");
assert.deepEqual(refs, ["src/api.ts"]);

const syms = extractSymbols(readFileSync(join(repo, "src/api.ts"), "utf8"), "ts");
assert.equal(syms.length, 2);

const outPath = join(process.env.T, "pack.md");
const pack = buildContextPack({
  repoDir: repo,
  issue: { number: 77, title: "Add session refresh", body: "owns: src/api.ts\nImplement token refresh." },
  milestone: { title: "Auth v2", goal: "Stateless sessions", slices: [{ status: "merged", title: "Session contract" }] },
  outPath,
});
assert.ok(pack.includes("Delivery Contract (Vertical Slice)"));
assert.ok(pack.includes("Milestone Context: Auth v2"));
assert.ok(pack.includes("export async function createSession"));
assert.ok(pack.includes("backwards-compatible"));
assert.equal(readFileSync(outPath, "utf8"), pack);
assert.ok(Buffer.byteLength(pack, "utf8") <= 16 * 1024);

console.log("workflow-blueprint: all assertions passed");
'
