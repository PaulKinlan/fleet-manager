#!/usr/bin/env bash
# tests/agent-runners.test.sh — hermetic tests for remote/runners/index.mjs pluggable AgentRunner layer.
set -euo pipefail
cd "$(dirname "$0")/.."

node --input-type=module -e '
import assert from "node:assert/strict";
import { RUNNERS, selectRunner } from "./remote/runners/index.mjs";

// 1. Command builders
const piSpec = RUNNERS["pi-rpc"].buildCommand({ workdir: "/w", prompt: "do X", model: "deepseek/deepseek-flash", contextPackPath: "/tmp/cp.md" });
assert.equal(piSpec.cmd, "pi");
assert.ok(piSpec.args.includes("--mode"));
assert.ok(piSpec.stdin.includes("/tmp/cp.md"));

const codexSpec = RUNNERS["codex-cli"].buildCommand({ workdir: "/w", prompt: "do X", model: "openai-codex/gpt-6-sol" });
assert.equal(codexSpec.cmd, "codex");
assert.ok(codexSpec.args.includes("--json"));
assert.ok(codexSpec.args.includes("gpt-6-sol"));

const claudeSpec = RUNNERS["claude-code"].buildCommand({ workdir: "/w", prompt: "do X", model: "pi-claude-code-provider/sonnet" });
assert.equal(claudeSpec.cmd, "claude");
assert.ok(claudeSpec.args.includes("stream-json"));
assert.ok(claudeSpec.args.includes("sonnet"));

const geminiSpec = RUNNERS["gemini-cli"].buildCommand({ workdir: "/w", prompt: "do X", model: "google/gemini-3-pro" });
assert.equal(geminiSpec.cmd, "gemini");
assert.ok(geminiSpec.args.includes("stream-json"));

// 2. Normalized event parsing across harnesses
assert.deepEqual(RUNNERS["pi-rpc"].parseEvent(JSON.stringify({ type: "tool_execution_start", toolName: "bash" })), { type: "tool_start", tool: "bash" });
assert.deepEqual(RUNNERS["codex-cli"].parseEvent(JSON.stringify({ type: "turn.completed", usage: { input_tokens: 100, output_tokens: 25, cached_input_tokens: 50 } })), { type: "usage", input: 100, output: 25, cacheRead: 50 });
assert.equal(RUNNERS["claude-code"].parseEvent(JSON.stringify({ type: "result", is_error: false, total_cost_usd: 0.12, usage: { input_tokens: 200, output_tokens: 50 } })).costUsd, 0.12);
assert.deepEqual(RUNNERS["gemini-cli"].parseEvent(JSON.stringify({ type: "tool_use", tool_name: "read_file" })), { type: "tool_start", tool: "read_file" });

// 3. Runner selection precedence and fail-closed unknown runner
const sel1 = selectRunner({ workflow: { runner: "codex-cli" }, env: {}, isAvailable: () => true });
assert.equal(sel1.runner.name, "codex-cli");
assert.equal(sel1.available, true);

const sel2 = selectRunner({ workflow: { runner: "codex-cli" }, role: "reviewer", env: { FLEET_RUNNER_REVIEWER: "claude-code" }, isAvailable: () => true });
assert.equal(sel2.runner.name, "claude-code");

const selMissing = selectRunner({ workflow: { runner: "gemini-cli" }, env: {}, isAvailable: () => false });
assert.equal(selMissing.available, false);

assert.throws(() => selectRunner({ env: { FLEET_RUNNER: "nonexistent" }, isAvailable: () => true }), /Unknown FLEET_RUNNER/);

console.log("agent-runners: all assertions passed");
'
