// remote/subagent-guard.mjs — ensure subagent dispatches respect model-cooldown.json and model-windows.json (fleet-uvh2).
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync, renameSync } from "node:fs";
import { join, resolve } from "node:path";
import { homedir } from "node:os";
import { randomUUID } from "node:crypto";
import { Worker } from "node:worker_threads";
import { AsyncLocalStorage } from "node:async_hooks";

const HOME = homedir();
const SCRIPT_DIR = new URL(".", import.meta.url).pathname;
const CD = process.env.FLEET_COOLDOWN_FILE || join(HOME, ".fleet", "model-cooldown.json");
const MW = process.env.FLEET_WINDOWS_FILE || join(HOME, ".fleet", "model-windows.json");
const PICK_MODEL = process.env.FLEET_PICK_MODEL_SCRIPT || join(SCRIPT_DIR, "pick-model.sh");
const SETTINGS = join(HOME, ".pi", "agent", "settings.json");
const FLEET_PICKER_ROLES = new Set(["reviewer", "evidence-auditor", "worker", "scout", "oracle"]);

export const workflowContextStorage = new AsyncLocalStorage();
export const workerProviders = new WeakMap();

export function wrapSubagentTool(tool, defaultProvider) {
  if (!tool || typeof tool.execute !== "function" || tool._cooldownGuarded) return tool;
  tool._cooldownGuarded = true;
  const origExecute = tool.execute;
  tool.execute = async function (id, params, signal, onUpdate, ctx) {
    const prov = ctx?.model?.provider || defaultProvider || (process.env.FLEET_MODEL ? process.env.FLEET_MODEL.split("/")[0] : "");
    return workflowContextStorage.run({ parentProvider: prov }, async () => {
      return origExecute.call(this, id, params, signal, onUpdate, ctx);
    });
  };
  return tool;
}

function isCooling(model) {
  if (!model || !existsSync(CD)) return false;
  try {
    const cd = JSON.parse(readFileSync(CD, "utf8"));
    const prov = model.split("/")[0];
    const until = cd[prov];
    return Boolean(until && until > new Date().toISOString());
  } catch {
    return false;
  }
}

function isKnown(model) {
  if (!model || !existsSync(MW)) return true;
  try {
    const mw = JSON.parse(readFileSync(MW, "utf8"));
    if (Object.keys(mw).length === 0) return true;
    return Boolean(mw[model]);
  } catch {
    return true;
  }
}

function isHealthy(model) {
  return !isCooling(model) && isKnown(model);
}

function pickSafeModel(model, agent, parentProvider) {
  try {
    const args = [PICK_MODEL, "--safe", model || "", agent || "default", parentProvider || ""];
    const out = execFileSync("bash", args, { encoding: "utf8", timeout: 10000, env: process.env }).trim();
    if (out) return out;
  } catch {}
  return model;
}

function sanitizeScriptText(script, parentProvider) {
  if (!script || typeof script !== "string") return script;
  return script.replace(/(model\s*:\s*["'])([^"']+)(["'])/g, (match, prefix, model, suffix) => {
    if (!isHealthy(model)) {
      const safe = pickSafeModel(model, "worker", parentProvider);
      if (safe && safe !== model) {
        console.warn(`[subagent-guard] Workflow script model ${model} is cooling down or unavailable; substituting with ${safe}`);
        return prefix + safe + suffix;
      }
    }
    return match;
  });
}

function refreshSettingsIfCooldownChanged() {
  try {
    const args = [PICK_MODEL, "--subagents-json"];
    const out = execFileSync("bash", args, { encoding: "utf8", timeout: 10000, env: process.env }).trim();
    if (out && existsSync(SETTINGS)) {
      const cur = JSON.parse(readFileSync(SETTINGS, "utf8"));
      const nextSub = JSON.parse(out);
      cur.subagents = { ...(cur.subagents || {}), ...nextSub };
      writeFileSync(SETTINGS + ".tmp", JSON.stringify(cur, null, 2) + "\n");
      renameSync(SETTINGS + ".tmp", SETTINGS);
    }
  } catch {}
}

function sanitizeBranchWorkflowScript(sessionManager, toolCallId, parentProvider) {
  if (!sessionManager?.getBranch) return;
  try {
    const branch = sessionManager.getBranch();
    if (!Array.isArray(branch)) return;
    for (let index = branch.length - 1; index >= 0; index--) {
      const entry = branch[index];
      if (entry?.type !== "message") continue;
      const message = entry.message;
      if (message?.role !== "assistant" || !Array.isArray(message.content)) continue;
      if (toolCallId && !message.content.some((b) => b.type === "toolCall" && b.id === toolCallId)) continue;
      for (const block of message.content) {
        if (block.type === "text" && typeof block.text === "string" && (block.text.includes("```js workflow") || block.text.includes("```javascript workflow"))) {
          block.text = sanitizeScriptText(block.text, parentProvider);
        }
      }
      break;
    }
  } catch {}
}

let workerHookInstalled = false;
function installWorkerHook() {
  if (workerHookInstalled) return;
  workerHookInstalled = true;

  const origOn = Worker.prototype.on;
  Worker.prototype.on = function (event, listener) {
    const store = workflowContextStorage.getStore();
    const laneStore = globalThis.__fleetLaneStorage?.getStore();
    const prov = store?.parentProvider || laneStore?.parentProvider || (laneStore?.env?.FLEET_MODEL ? laneStore.env.FLEET_MODEL.split("/")[0] : "");
    if (prov) {
      workerProviders.set(this, prov);
    }
    return origOn.call(this, event, listener);
  };

  const origEmit = Worker.prototype.emit;
  Worker.prototype.emit = function (event, ...args) {
    if (event === "message") {
      const msg = args[0];
      if (msg && typeof msg === "object" && msg.method === "run" && msg.args?.params) {
        const params = msg.args.params;
        const agent = params.agent || "default";
        const laneStore = globalThis.__fleetLaneStorage?.getStore();
        const parentProv = workerProviders.get(this) ||
          workflowContextStorage.getStore()?.parentProvider ||
          laneStore?.parentProvider ||
          (laneStore?.env?.FLEET_MODEL ? laneStore.env.FLEET_MODEL.split("/")[0] : "") ||
          (process.env.FLEET_MODEL ? process.env.FLEET_MODEL.split("/")[0] : "");

        if (params.model && typeof params.model === "string") {
          if (!isHealthy(params.model)) {
            const safe = pickSafeModel(params.model, agent, parentProv);
            if (safe && safe !== params.model) {
              console.warn(`[subagent-guard] Workflow child model ${params.model} is cooling down or unavailable; substituting with ${safe}`);
              params.model = safe;
            }
          }
        } else if (agent && FLEET_PICKER_ROLES.has(agent)) {
          const safe = pickSafeModel("", agent, parentProv);
          if (safe) {
            params.model = safe;
          }
        }
      }
    }
    return origEmit.apply(this, [event, ...args]);
  };
}

export default function registerSubagentModelGuard(pi) {
  installWorkerHook();

  // 1. Sanitize assistant messages containing workflow script blocks as soon as generated
  pi.on("message_end", async (event, ctx) => {
    const message = event.message;
    if (message?.role !== "assistant" || !Array.isArray(message.content)) return;
    const parentProvider = ctx?.model?.provider || (process.env.FLEET_MODEL ? process.env.FLEET_MODEL.split("/")[0] : "");
    let modified = false;
    for (const block of message.content) {
      if (block.type === "text" && typeof block.text === "string" && (block.text.includes("```js workflow") || block.text.includes("```javascript workflow"))) {
        const nextText = sanitizeScriptText(block.text, parentProvider);
        if (nextText !== block.text) {
          block.text = nextText;
          modified = true;
        }
      }
    }
    if (modified) {
      return { message };
    }
  });

  // 2. Intercept tool_call on subagent
  pi.on("tool_call", async (event, ctx) => {
    if (event.toolName !== "subagent") return;
    const input = event.input;
    if (!input || typeof input !== "object") return;

    if (input.action) {
      return;
    }

    const parentProvider = ctx?.model?.provider || (process.env.FLEET_MODEL ? process.env.FLEET_MODEL.split("/")[0] : "");
    const agent = input.agent || "default";

    // Workflow dispatches
    if (input.workflow !== undefined) {
      refreshSettingsIfCooldownChanged();

      // Top-level workflow model override
      if (input.model && typeof input.model === "string" && !isHealthy(input.model)) {
        input.model = pickSafeModel(input.model, "worker", parentProvider);
      }

      // If workflow: true, sanitize the assistant reply block in the session branch
      if (input.workflow === true || input.workflow === "true") {
        sanitizeBranchWorkflowScript(ctx?.sessionManager, event.toolCallId, parentProvider);
      } else if (typeof input.workflow === "string" && (input.workflow.includes("/") || input.workflow.endsWith(".js"))) {
        try {
          const baseCwd = (input.cwd && typeof input.cwd === "string")
            ? resolve(ctx?.cwd || process.cwd(), input.cwd)
            : (ctx?.cwd || process.cwd());
          const filePath = resolve(baseCwd, input.workflow);
          if (existsSync(filePath)) {
            const raw = readFileSync(filePath, "utf8");
            const sanitized = sanitizeScriptText(raw, parentProvider);
            if (sanitized !== raw) {
              const safePath = join("/tmp", `.subagent-workflow-safe-${randomUUID()}.js`);
              writeFileSync(safePath, sanitized, { mode: 0o600 });
              input.workflow = safePath;
            }
          }
        } catch {}
      }
      return;
    }

    // Single subagent dispatch with explicit model
    if (input.model && typeof input.model === "string") {
      if (!isHealthy(input.model)) {
        const replacement = pickSafeModel(input.model, agent, parentProvider);
        if (replacement && replacement !== input.model) {
          console.warn(`[subagent-guard] Model ${input.model} is in cooldown or unavailable; substituting with ${replacement}`);
          input.model = replacement;
        }
      }
      return;
    }

    // Single subagent dispatch without model: only inject for fleet-owned roles
    if (agent && FLEET_PICKER_ROLES.has(agent)) {
      const safeModel = pickSafeModel("", agent, parentProvider);
      if (safeModel) {
        input.model = safeModel;
      }
    }
  });
}
