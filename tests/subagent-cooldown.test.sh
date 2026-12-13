#!/usr/bin/env bash
# tests/subagent-cooldown.test.sh — verify that subagent model selection respects model-cooldown.json
# and model-windows.json across pick-model.sh, subagent-guard, and pi-config (fleet-uvh2).
# Fixture: the parent lane runs on qwen-token-plan-individual (cross-family reviewer = deepseek/deepseek-flash);
# deepseek is the provider put into cooldown. muse-msp, pi-claude-code-provider/sonnet and zai/glm-5.3-flash are
# deliberately ABSENT from model-windows.json so the "unknown model is skipped" path is exercised.
# antigravity/* is present in model-windows.json but denied by fleet.conf FLEET_MODEL_DENY (account disabled
# 2026-11-14): it must never be picked, however healthy it looks.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_DIR=$(mktemp -d /tmp/fleet-subagent-cooldown-test.XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT

passed=0; failed=0
pass() { echo "  ok   $1"; passed=$((passed + 1)); }
fail() { echo "  FAIL $1: $2"; failed=$((failed + 1)); }

export HOME="$TEST_DIR"
export FLEET_DIR="$HERE"
export FLEET_MODEL="qwen-token-plan-individual/qwen3.8-max"
mkdir -p "$TEST_DIR/.fleet" "$TEST_DIR/.pi/agent" "$TEST_DIR/fleet/remote" "$TEST_DIR/fleet/pi"

# Seed fleet.conf and mock model-windows.json
cp "$HERE/fleet.conf" "$TEST_DIR/fleet/fleet.conf"
cp "$HERE/remote/pick-model.sh" "$TEST_DIR/fleet/remote/pick-model.sh"
cp "$HERE/remote/subagent-guard.mjs" "$TEST_DIR/fleet/remote/subagent-guard.mjs"
cp "$HERE/remote/pi-config.sh" "$TEST_DIR/fleet/remote/pi-config.sh"
cp "$HERE/pi/settings.fleet.json" "$TEST_DIR/fleet/pi/settings.fleet.json"

cat > "$TEST_DIR/.fleet/model-windows.json" <<'JSON'
{
  "deepseek/deepseek-flash": 1000000,
  "antigravity/gemini-3.8-flash": 1000000,
  "openai-codex/gpt-6-sol": 272000,
  "qwen-token-plan-individual/qwen3.8-max": 1000000,
  "zai/glm-5.3": 1000000,
  "kimi/k3": 1000000
}
JSON

QWEN=qwen-token-plan-individual
echo "1. pick-model.sh subagent reviewer respects model-cooldown.json and model-windows.json"
# 1a: No cooldown -> qwen parent's cross-family reviewer (deepseek) is preferred
echo '{}' > "$TEST_DIR/.fleet/model-cooldown.json"
m=$(bash "$HERE/remote/pick-model.sh" subagent reviewer $QWEN)
[ "$m" = "deepseek/deepseek-flash" ] && pass "1a healthy deepseek is selected when not in cooldown" || fail "1a healthy deepseek" "got $m"

# 1b: Cooldown active on deepseek -> must NOT pick deepseek; muse (first in rotation) is unknown, so openai-codex
echo '{"deepseek":"2030-01-01T00:00:00Z"}' > "$TEST_DIR/.fleet/model-cooldown.json"
m=$(bash "$HERE/remote/pick-model.sh" subagent reviewer $QWEN)
[ "$m" != "deepseek/deepseek-flash" ] && [ -n "$m" ] && pass "1b cooling provider is avoided" || fail "1b cooling provider" "got $m"
[ "$m" = "openai-codex/gpt-6-sol" ] && pass "1c selects next available provider in reviewer rotation (openai-codex)" || fail "1c next provider" "got $m"

# 1d: Cooldown removed -> returns to deepseek
echo '{}' > "$TEST_DIR/.fleet/model-cooldown.json"
m=$(bash "$HERE/remote/pick-model.sh" subagent reviewer $QWEN)
[ "$m" = "deepseek/deepseek-flash" ] && pass "1d uncooled provider is restored" || fail "1d uncooled provider" "got $m"

# 1e: Provider absent from model-windows.json is skipped even if in rotation and not in cooldown
m=$(bash "$HERE/remote/pick-model.sh" subagent reviewer openai-codex)
# pi-claude-code-provider/sonnet is preferred for openai-codex, but absent from model-windows.json above
# (as is muse-msp, first in the reviewer rotation); openai-codex itself is skipped as the parent family
[ "$m" != "pi-claude-code-provider/sonnet" ] && [ -n "$m" ] && pass "1e absent provider is skipped" || fail "1e absent provider" "got $m"
[ "$m" = "deepseek/deepseek-flash" ] && pass "1f selects available known provider (deepseek)" || fail "1f available provider" "got $m"

# 1g: When all other reviewer providers are cooling, checks healthy parent provider before failing open (P1 finding)
echo '{"openai-codex":"2030-01-01T00:00:00Z","deepseek":"2030-01-01T00:00:00Z","muse-msp":"2030-01-01T00:00:00Z","kimi":"2030-01-01T00:00:00Z","pi-claude-code-provider":"2030-01-01T00:00:00Z"}' > "$TEST_DIR/.fleet/model-cooldown.json"
m=$(bash "$HERE/remote/pick-model.sh" subagent reviewer $QWEN)
[ "$m" = "$QWEN/qwen3.8-max" ] && pass "1g selects healthy parent provider before failing open to cooling provider" || fail "1g parent fallback" "got $m"
echo '{}' > "$TEST_DIR/.fleet/model-cooldown.json"

echo "2. pick-model.sh subagent covers all roles with cooldown handling"
# 2a: worker default is deepseek/deepseek-flash
echo '{}' > "$TEST_DIR/.fleet/model-cooldown.json"
m=$(bash "$HERE/remote/pick-model.sh" subagent worker)
[ "$m" = "deepseek/deepseek-flash" ] && pass "2a worker default is deepseek" || fail "2a worker default" "got $m"

# 2b: worker when deepseek is in cooldown switches to another impl model (muse unknown -> qwen next in IMPL rotation)
echo '{"deepseek":"2030-01-01T00:00:00Z"}' > "$TEST_DIR/.fleet/model-cooldown.json"
m=$(bash "$HERE/remote/pick-model.sh" subagent worker)
[ "$m" != "deepseek/deepseek-flash" ] && [ "$m" = "$QWEN/qwen3.8-max" ] && pass "2b worker falls back when deepseek cools" || fail "2b worker fallback" "got $m"

# 2c: scout default is deepseek/deepseek-flash; falls back when deepseek cools
m=$(bash "$HERE/remote/pick-model.sh" subagent scout)
[ "$m" != "deepseek/deepseek-flash" ] && [ "$m" = "openai-codex/gpt-6-sol" ] && pass "2c scout falls back when deepseek cools" || fail "2c scout fallback" "got $m"

# 2d: oracle default is muse (unknown here) then openai-codex/gpt-6-sol; falls back to architect rotation when codex
# cools (zai/glm-5.3-flash is unknown, so qwen)
echo '{"openai-codex":"2030-01-01T00:00:00Z"}' > "$TEST_DIR/.fleet/model-cooldown.json"
m=$(bash "$HERE/remote/pick-model.sh" subagent oracle)
[ "$m" != "openai-codex/gpt-6-sol" ] && [ "$m" = "$QWEN/qwen3.8-max" ] && pass "2d oracle falls back when codex cools" || fail "2d oracle fallback" "got $m"

# 2e: antigravity is denied by fleet.conf (FLEET_MODEL_DENY): never selected even though it is in model-windows.json,
# not cooling, and every other provider is cooling (fail-open path)
echo '{}' > "$TEST_DIR/.fleet/model-cooldown.json"
bash "$HERE/remote/pick-model.sh" --check "antigravity/gemini-3.8-flash" && fail "2e check denied" "antigravity passed --check" || pass "2e --check rejects denied antigravity model"
m=$(bash "$HERE/remote/pick-model.sh" --safe "antigravity/gemini-3.8-flash" worker)
[ "$m" = "deepseek/deepseek-flash" ] && pass "2f --safe replaces denied antigravity model" || fail "2f safe denied" "got $m"
echo '{"deepseek":"2030-01-01T00:00:00Z","openai-codex":"2030-01-01T00:00:00Z","qwen-token-plan-individual":"2030-01-01T00:00:00Z","muse-msp":"2030-01-01T00:00:00Z","zai":"2030-01-01T00:00:00Z","kimi":"2030-01-01T00:00:00Z","pi-claude-code-provider":"2030-01-01T00:00:00Z"}' > "$TEST_DIR/.fleet/model-cooldown.json"
ag=""
for role in "reviewer antigravity" "reviewer $QWEN" "evidence-auditor antigravity" worker scout oracle default; do
  m=$(bash "$HERE/remote/pick-model.sh" subagent $role)
  case $m in antigravity/*|"") ag="$ag [$role -> '$m']" ;; esac
done
json=$(bash "$HERE/remote/pick-model.sh" --subagents-json)
grep -q antigravity <<< "$json" && ag="$ag [subagents-json mentions antigravity]"
[ -z "$ag" ] && pass "2g antigravity is never picked, even when every other provider cools" || fail "2g antigravity denied" "$ag"
echo '{}' > "$TEST_DIR/.fleet/model-cooldown.json"

echo "3. pick-model.sh --subagents-json generates valid JSON with cooldown enforced"
echo '{"deepseek":"2030-01-01T00:00:00Z"}' > "$TEST_DIR/.fleet/model-cooldown.json"
json=$(bash "$HERE/remote/pick-model.sh" --subagents-json)
jq -e . >/dev/null 2>&1 <<< "$json" && pass "3a subagents-json is valid JSON" || fail "3a valid JSON" "invalid"
qwen_rev=$(jq -r --arg p "$QWEN" '.agentOverridesByProvider[$p].reviewer.model // empty' <<< "$json")
[ "$qwen_rev" = "openai-codex/gpt-6-sol" ] && pass "3b qwen-parent reviewer avoids cooled deepseek in generated JSON" || fail "3b qwen reviewer in JSON" "got $qwen_rev"

echo "4. pick-model.sh --check and --safe helpers"
# 4a: --check passes for healthy model
bash "$HERE/remote/pick-model.sh" --check "openai-codex/gpt-6-sol" && pass "4a check passes on healthy model" || fail "4a check healthy" "failed"
# 4b: --check fails for cooling model
bash "$HERE/remote/pick-model.sh" --check "deepseek/deepseek-flash" && fail "4b check cooling" "passed" || pass "4b check fails on cooling model"
# 4c: --safe preserves healthy model
m=$(bash "$HERE/remote/pick-model.sh" --safe "openai-codex/gpt-6-sol" worker)
[ "$m" = "openai-codex/gpt-6-sol" ] && pass "4c safe preserves healthy model" || fail "4c safe healthy" "got $m"
# 4d: --safe replaces cooling model
m=$(bash "$HERE/remote/pick-model.sh" --safe "deepseek/deepseek-flash" reviewer $QWEN)
[ "$m" = "openai-codex/gpt-6-sol" ] && pass "4d safe replaces cooling model" || fail "4d safe cooling" "got $m"

echo "5. remote/subagent-guard.mjs tool_call dispatch enforcement"
GUARD_PATH="$HERE/remote/subagent-guard.mjs" node - <<'NODE'
import assert from "node:assert";

const guardModule = await import(process.env.GUARD_PATH);
const registerSubagentModelGuard = guardModule.default;

class MockBus {
  constructor() { this.handlers = []; }
  on(event, fn) { if (event === "tool_call") this.handlers.push(fn); }
  async emit(event, ev, ctx) {
    for (const h of this.handlers) await h(ev, ctx);
  }
}

const bus = new MockBus();
registerSubagentModelGuard(bus);

const ctx = {
  model: { provider: "qwen-token-plan-individual", id: "qwen3.8-max" },
  cwd: process.env.HOME,
};

// Test 5a: subagent without explicit model when deepseek (qwen parent's preferred reviewer) is cooling -> selects openai-codex
const ev1 = {
  type: "tool_call",
  toolCallId: "c1",
  toolName: "subagent",
  input: { agent: "reviewer", task: "review diff" },
};
await bus.emit("tool_call", ev1, ctx);
assert.strictEqual(ev1.input.model, "openai-codex/gpt-6-sol", `Expected openai-codex/gpt-6-sol, got ${ev1.input.model}`);
console.log("  ok   5a subagent dispatch without model avoids cooling provider");

// Test 5b: subagent with explicit cooled model -> replaced with non-cooled model
const ev2 = {
  type: "tool_call",
  toolCallId: "c2",
  toolName: "subagent",
  input: { agent: "reviewer", model: "deepseek/deepseek-flash", task: "review diff" },
};
await bus.emit("tool_call", ev2, ctx);
assert.strictEqual(ev2.input.model, "openai-codex/gpt-6-sol", `Expected openai-codex/gpt-6-sol, got ${ev2.input.model}`);
console.log("  ok   5b subagent dispatch with explicit cooling model is substituted");

// Test 5c: subagent with explicit healthy model -> preserved
const ev3 = {
  type: "tool_call",
  toolCallId: "c3",
  toolName: "subagent",
  input: { agent: "reviewer", model: "openai-codex/gpt-6-sol", task: "review diff" },
};
await bus.emit("tool_call", ev3, ctx);
assert.strictEqual(ev3.input.model, "openai-codex/gpt-6-sol", `Expected openai-codex/gpt-6-sol, got ${ev3.input.model}`);
console.log("  ok   5c subagent dispatch with explicit healthy model is preserved");
NODE
[ $? -eq 0 ] && passed=$((passed + 3)) || failed=$((failed + 1))

# Test 5d: Uncooled provider is used when cooldown clears (proving cooldown is not permanently disabled)
echo '{}' > "$TEST_DIR/.fleet/model-cooldown.json"
TEST_DIR="$TEST_DIR" GUARD_PATH="$HERE/remote/subagent-guard.mjs" node - <<'NODE'
import assert from "node:assert";
import { writeFileSync, readFileSync, mkdirSync } from "node:fs";

const guardModule = await import(process.env.GUARD_PATH);
const registerSubagentModelGuard = guardModule.default;

class MockBus {
  constructor() { this.handlers = []; }
  on(event, fn) { if (event === "tool_call") this.handlers.push(fn); }
  async emit(event, ev, ctx) {
    for (const h of this.handlers) await h(ev, ctx);
  }
}

const bus = new MockBus();
registerSubagentModelGuard(bus);

const ctx = {
  model: { provider: "qwen-token-plan-individual", id: "qwen3.8-max" },
  cwd: process.env.HOME,
};

const ev = {
  type: "tool_call",
  toolCallId: "c4",
  toolName: "subagent",
  input: { agent: "reviewer", task: "review diff" },
};
await bus.emit("tool_call", ev, ctx);
assert.strictEqual(ev.input.model, "deepseek/deepseek-flash", `Expected deepseek/deepseek-flash, got ${ev.input.model}`);
console.log("  ok   5d uncooled provider is selected once cooldown clears");

// Test 5e: delegate agent without model does not get default injected (P2 finding)
const ev5 = {
  type: "tool_call",
  toolCallId: "c5",
  toolName: "subagent",
  input: { agent: "delegate", task: "delegate task" },
};
await bus.emit("tool_call", ev5, ctx);
assert.strictEqual(ev5.input.model, undefined, `Expected undefined model for delegate, got ${ev5.input.model}`);
console.log("  ok   5e delegate agent preserves model inheritance without automatic injection");

// Test 5f: valid workflow: true dispatch with reply block containing cooling model is sanitized (P1 finding)
writeFileSync(process.env.TEST_DIR + "/.fleet/model-cooldown.json", JSON.stringify({ "deepseek": "2030-01-01T00:00:00Z" }));

const branch = [
  {
    type: "message",
    message: {
      role: "assistant",
      content: [
        {
          type: "text",
          text: "Here is the workflow:\n```js workflow\nreturn runs.run(\"rev\", { agent: \"reviewer\", model: \"deepseek/deepseek-flash\", task: \"review\" });\n```",
        },
        {
          type: "toolCall",
          id: "tc_wf",
          name: "subagent",
          arguments: { workflow: true },
        },
      ],
    },
  },
];

const wfCtx = {
  model: { provider: "qwen-token-plan-individual", id: "qwen3.8-max" },
  cwd: process.env.TEST_DIR,
  sessionManager: {
    getBranch: () => branch,
  },
};

const ev6 = {
  type: "tool_call",
  toolCallId: "tc_wf",
  toolName: "subagent",
  input: { workflow: true },
};
await bus.emit("tool_call", ev6, wfCtx);

// Verify that the reply block on the branch was sanitized before readReplyWorkflowScript extracts it
const blockText = branch[0].message.content[0].text;
assert.ok(!blockText.includes("deepseek/deepseek-flash"), "Reply block should not contain cooling model");
assert.ok(blockText.includes("openai-codex/gpt-6-sol"), "Reply block should contain healthy replacement model");
console.log("  ok   5f workflow: true reply block cooling model is sanitized at dispatch");

// Test 5g: workflow script file with cooling model respects input.cwd precedence and is substituted with safe script path
const projectDir = process.env.TEST_DIR + "/project";
mkdirSync(projectDir, { recursive: true });
const wfFilePath = projectDir + "/test-workflow.js";
writeFileSync(wfFilePath, 'return runs.run("rev", { agent: "reviewer", model: "deepseek/deepseek-flash", task: "review" });\n');
const ev7 = {
  type: "tool_call",
  toolCallId: "tc_file",
  toolName: "subagent",
  input: { cwd: projectDir, workflow: "./test-workflow.js" },
};
await bus.emit("tool_call", ev7, { ...wfCtx, cwd: "/wrong/dir" });
assert.notStrictEqual(ev7.input.workflow, "./test-workflow.js", "Workflow file path should be rewritten to sanitized file");
const sanitizedContent = readFileSync(ev7.input.workflow, "utf8");
assert.ok(!sanitizedContent.includes("deepseek/deepseek-flash"), "Sanitized workflow file should not contain cooling model");
assert.ok(sanitizedContent.includes("openai-codex/gpt-6-sol"), "Sanitized workflow file should contain healthy replacement model");
console.log("  ok   5g workflow script file with input.cwd precedence is sanitized");

// Test 5h: worker runtime-built child dispatch (runs.run) with cooling model is intercepted at launch (P1 finding)
const { Worker } = await import("node:worker_threads");
const w = new Worker(`
  const { parentPort } = require("node:worker_threads");
  const modelVar = "deepseek/deepseek-flash";
  parentPort.postMessage({
    method: "run",
    args: { key: "rev", params: { agent: "reviewer", model: modelVar, task: "review" } }
  });
`, { eval: true });

await new Promise((resolve, reject) => {
  w.on("message", (msg) => {
    try {
      assert.strictEqual(msg.method, "run");
      assert.notStrictEqual(msg.args.params.model, "deepseek/deepseek-flash", "Cooled model must be substituted");
      assert.ok(["openai-codex/gpt-6-sol", "qwen-token-plan-individual/qwen3.8-max"].includes(msg.args.params.model), `Expected valid healthy substitute model, got ${msg.args.params.model}`);
      w.terminate().then(resolve);
    } catch (err) {
      w.terminate().then(() => reject(err));
    }
  });
});
console.log("  ok   5h worker runtime-built workflow child launch is intercepted and substituted");

// Test 5i: concurrent workflow dispatches through real wrapped subagent tools isolate parent providers (P1 finding)
const { wrapSubagentTool } = guardModule;

async function runConcurrentWorkflowTool(provider) {
  const tool = wrapSubagentTool({
    name: "subagent",
    async execute(id, params, signal, onUpdate, ctx) {
      const worker = new Worker(`
        const { parentPort } = require("node:worker_threads");
        const modelVar = "deepseek/deepseek-flash";
        setTimeout(() => {
          parentPort.postMessage({
            method: "run",
            args: { key: "rev", params: { agent: "reviewer", model: modelVar, task: "review" } }
          });
        }, 20);
      `, { eval: true });

      return new Promise((resolve, reject) => {
        worker.on("message", (msg) => {
          try {
            const substituted = msg.args.params.model;
            worker.terminate().then(() => resolve({ provider, substituted }));
          } catch (err) {
            worker.terminate().then(() => reject(err));
          }
        });
      });
    }
  }, provider);

  return tool.execute("call-" + provider, { workflow: true }, undefined, undefined, {
    model: { provider, id: "test" }
  });
}

const [resA, resB] = await Promise.all([
  runConcurrentWorkflowTool("qwen-token-plan-individual"),
  runConcurrentWorkflowTool("openai-codex"),
]);

assert.strictEqual(resA.substituted, "openai-codex/gpt-6-sol", `Expected openai-codex for qwen parent, got ${resA.substituted}`);
assert.strictEqual(resB.substituted, "qwen-token-plan-individual/qwen3.8-max", `Expected qwen for openai-codex parent (sonnet and muse unknown, own family and deepseek skipped), got ${resB.substituted}`);
console.log("  ok   5i concurrent workflow dispatches through real tool execution isolate parent providers without cross-talk");
NODE
[ $? -eq 0 ] && passed=$((passed + 6)) || failed=$((failed + 1))

echo "6. pi-config.sh updates subagents in settings.json with non-cooled models"
echo '{"deepseek":"2030-01-01T00:00:00Z"}' > "$TEST_DIR/.fleet/model-cooldown.json"
bash "$HERE/remote/pi-config.sh" --subagents-only
cfg_model=$(jq -r '.subagents.agentOverridesByProvider["qwen-token-plan-individual"].reviewer.model // empty' "$TEST_DIR/.pi/agent/settings.json")
[ "$cfg_model" = "openai-codex/gpt-6-sol" ] && pass "6a pi-config --subagents-only wrote non-cooled model to settings.json" || fail "6a pi-config subagents-only" "got $cfg_model"

echo ""
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
