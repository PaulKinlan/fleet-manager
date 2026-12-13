// remote/runners/index.mjs — Pluggable Multi-Harness AgentRunner Registry (Fleet v2 Phase 2).
//
// Decouples Fleet's deterministic control plane from any single CLI harness. Every runner builds a
// bounded subprocess invocation and normalizes streaming output into Fleet's uniform event schema:
//   { type: "text" | "tool_start" | "tool_end" | "usage" | "error" | "done", ... }
//
// Supported runners:
//   - pi-sdk / pi-rpc  (default; existing Fleet multi-provider pi harness)
//   - codex-cli        (OpenAI Codex CLI headless exec mode)
//   - claude-code      (Anthropic Claude Code headless stream-json mode)
//   - gemini-cli       (Google Gemini CLI headless stream-json mode)
import { execFileSync, spawn } from "node:child_process";

const safeJson = (line) => {
  try { return JSON.parse(line); } catch { return null; }
};

function commandExists(bin) {
  try {
    execFileSync("which", [bin], { stdio: "ignore", timeout: 3000 });
    return true;
  } catch {
    return false;
  }
}

function buildPromptWithContext(prompt, contextPackPath) {
  if (!contextPackPath) return prompt;
  return `Read the deterministic Context Pack at ${contextPackPath} first before editing any files.\n\n${prompt}`;
}

export const RUNNERS = {
  "pi-rpc": {
    name: "pi-rpc",
    binary: "pi",
    buildCommand({ workdir, prompt, model, contextPackPath, thinking }) {
      const args = ["--mode", "rpc"];
      if (model) args.push("--model", model);
      if (thinking) args.push("--thinking", thinking);
      return {
        cmd: "pi",
        args,
        cwd: workdir,
        stdin: JSON.stringify({ id: "r1", type: "prompt", message: buildPromptWithContext(prompt, contextPackPath) }) + "\n",
      };
    },
    parseEvent(line) {
      const j = safeJson(line);
      if (!j) return null;
      if (j.type === "tool_execution_start") return { type: "tool_start", tool: j.toolName || "tool" };
      if (j.type === "tool_execution_end") return { type: "tool_end", tool: j.toolName || "tool", ok: !j.isError };
      if (j.type === "message_update" && j.assistantMessageEvent?.type === "text_delta") {
        return { type: "text", text: j.assistantMessageEvent.delta || "" };
      }
      if (j.type === "agent_settled" || j.type === "agent_end") return { type: "done" };
      if (j.type === "error") return { type: "error", message: String(j.error || j.message || "error") };
      return null;
    },
  },

  "codex-cli": {
    name: "codex-cli",
    binary: "codex",
    buildCommand({ workdir, prompt, model, contextPackPath }) {
      const args = ["exec", "--json", "--full-auto", "-C", workdir];
      if (model) args.push("-m", model.replace(/^openai-codex\//, ""));
      args.push(buildPromptWithContext(prompt, contextPackPath));
      return { cmd: "codex", args, cwd: workdir };
    },
    parseEvent(line) {
      const j = safeJson(line);
      if (!j) return null;
      if (j.type === "item.started" && j.item?.type === "command_execution") {
        return { type: "tool_start", tool: "shell", detail: j.item.command || "" };
      }
      if (j.type === "item.completed" && j.item?.type === "command_execution") {
        return { type: "tool_end", tool: "shell", ok: j.item.exit_code === 0 };
      }
      if (j.type === "item.completed" && j.item?.type === "agent_message") {
        return { type: "text", text: j.item.text || "" };
      }
      if (j.type === "turn.completed") {
        const u = j.usage || {};
        return { type: "usage", input: u.input_tokens || 0, output: u.output_tokens || 0, cacheRead: u.cached_input_tokens || 0 };
      }
      if (j.type === "error" || j.type === "turn.failed") {
        return { type: "error", message: String(j.message || j.error?.message || "codex error") };
      }
      return null;
    },
  },

  "claude-code": {
    name: "claude-code",
    binary: "claude",
    buildCommand({ workdir, prompt, model, contextPackPath }) {
      const args = ["-p", buildPromptWithContext(prompt, contextPackPath), "--output-format", "stream-json", "--verbose"];
      if (model) args.push("--model", model.replace(/^pi-claude-code-provider\//, ""));
      return { cmd: "claude", args, cwd: workdir };
    },
    parseEvent(line) {
      const j = safeJson(line);
      if (!j) return null;
      if (j.type === "assistant" && Array.isArray(j.message?.content)) {
        const text = j.message.content.filter((b) => b.type === "text").map((b) => b.text).join("");
        const tool = j.message.content.find((b) => b.type === "tool_use");
        if (tool) return { type: "tool_start", tool: tool.name };
        if (text) return { type: "text", text };
      }
      if (j.type === "result") {
        const u = j.usage || {};
        return {
          type: "done",
          ok: !j.is_error,
          costUsd: Number(j.total_cost_usd || 0),
          input: u.input_tokens || 0,
          output: u.output_tokens || 0,
          cacheRead: u.cache_read_input_tokens || 0,
        };
      }
      return null;
    },
  },

  "gemini-cli": {
    name: "gemini-cli",
    binary: "gemini",
    buildCommand({ workdir, prompt, model, contextPackPath }) {
      const args = ["-p", buildPromptWithContext(prompt, contextPackPath), "--output-format", "stream-json", "--yolo"];
      if (model) args.push("-m", model.replace(/^google\//, ""));
      return { cmd: "gemini", args, cwd: workdir };
    },
    parseEvent(line) {
      const j = safeJson(line);
      if (!j) return null;
      if (j.type === "tool_use") return { type: "tool_start", tool: j.tool_name || "tool" };
      if (j.type === "tool_result") return { type: "tool_end", tool: j.tool_name || "tool", ok: j.status !== "error" };
      if (j.type === "message" && j.role === "assistant") return { type: "text", text: j.content || "" };
      if (j.type === "result") {
        const st = j.stats || {};
        return { type: "done", ok: j.status !== "error", input: st.input_tokens || 0, output: st.output_tokens || 0 };
      }
      if (j.type === "error") return { type: "error", message: String(j.message || "gemini error") };
      return null;
    },
  },
};

// Alias pi-sdk to pi-rpc command adapter for uniform lookup
RUNNERS["pi-sdk"] = RUNNERS["pi-rpc"];

/**
 * Resolve which AgentRunner to use for a task (env > role override > workflow > default pi-rpc).
 */
export function selectRunner({ workflow = {}, role = "implementer", env = process.env, isAvailable = commandExists } = {}) {
  const roleKey = `FLEET_RUNNER_${String(role || "implementer").toUpperCase().replace(/[^A-Z0-9]/g, "_")}`;
  const requested = (env[roleKey] || env.FLEET_RUNNER || workflow.runner || "pi-rpc").trim().toLowerCase();
  const runner = RUNNERS[requested];
  if (!runner) {
    throw new Error(`Unknown FLEET_RUNNER '${requested}'. Supported: ${Object.keys(RUNNERS).join(", ")}`);
  }
  if (!isAvailable(runner.binary)) {
    return { runner, available: false, reason: `binary '${runner.binary}' not found on PATH` };
  }
  return { runner, available: true, reason: "ok" };
}

/**
 * Execute one bounded step through a runner, invoking onEvent(ev) for each normalized event.
 */
export function executeRunnerStep(runnerName, opts, onEvent = () => {}) {
  const runner = RUNNERS[runnerName];
  if (!runner) return Promise.reject(new Error(`Unknown runner: ${runnerName}`));
  const spec = runner.buildCommand(opts);
  const timeoutMs = (Number(opts.maxMinutes || 45)) * 60e3;

  return new Promise((resolve) => {
    const t0 = Date.now();
    const child = spawn(spec.cmd, spec.args, {
      cwd: spec.cwd || process.cwd(),
      env: { ...process.env, ...(opts.env || {}) },
      stdio: [spec.stdin ? "pipe" : "ignore", "pipe", "pipe"],
    });
    if (spec.stdin) {
      child.stdin.write(spec.stdin);
      child.stdin.end();
    }
    let buf = "", stderr = "", killed = false;
    const stats = { input: 0, output: 0, cacheRead: 0, costUsd: 0, toolCalls: 0 };
    const timer = setTimeout(() => {
      killed = true;
      try { child.kill("SIGTERM"); } catch {}
    }, timeoutMs);

    child.stdout.on("data", (chunk) => {
      buf += chunk.toString("utf8");
      let nl;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line) continue;
        const ev = runner.parseEvent(line);
        if (!ev) continue;
        if (ev.type === "tool_start") stats.toolCalls++;
        if (ev.input) stats.input += ev.input;
        if (ev.output) stats.output += ev.output;
        if (ev.cacheRead) stats.cacheRead += ev.cacheRead;
        if (ev.costUsd) stats.costUsd += ev.costUsd;
        onEvent(ev);
      }
    });
    child.stderr.on("data", (chunk) => { stderr = (stderr + chunk.toString("utf8")).slice(-4000); });
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({
        ok: code === 0 && !killed,
        exitCode: code,
        timedOut: killed,
        durationMs: Date.now() - t0,
        stats,
        stderr: stderr.trim(),
      });
    });
  });
}
