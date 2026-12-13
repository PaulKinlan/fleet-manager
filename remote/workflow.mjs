// remote/workflow.mjs — In-repo WORKFLOW contract loader (Symphony / Blueprint pattern).
//
// Reads per-repo orchestration rules from:
//   1. <repo>/.fleet/workflow.json
//   2. <repo>/WORKFLOW.json
//   3. <repo>/WORKFLOW.md (YAML frontmatter between --- delimiters)
//
// Keeps Fleet decoupled from repo-specific conventions while letting each repo declare its own
// gates, review tiers, protected paths, chore budget, and preferred runner.
import { readFileSync, existsSync } from "node:fs";
import { join } from "node:path";

export const DEFAULT_WORKFLOW = Object.freeze({
  version: 1,
  mode: "lean",
  runner: "pi-sdk",
  checkCmd: "",
  fastCheckCmd: "",
  maxHealRounds: 2,
  choreBudgetPct: 15,
  choreMaxWorkers: 1,
  tier0MaxLoc: 40,
  tier2MaxLoc: 600,
  tier0Paths: [],
  tier2Paths: [],
  requireThreeVerdicts: false,
  requireChecks: false,
  contextFiles: ["AGENTS.md", "ARCHITECTURE.md", "docs/architecture.md"],
});

/**
 * Minimal zero-dependency YAML frontmatter parser supporting flat scalars and simple lists
 * (`key: value`, `key: [a, b]`, or multiline `- item`).
 */
export function parseSimpleFrontmatter(md) {
  const m = String(md || "").match(/^---\r?\n([\s\S]*?)\r?\n---/);
  if (!m) return {};
  const out = {};
  let curKey = null;
  for (const rawLine of m[1].split(/\r?\n/)) {
    const line = rawLine.replace(/#.*$/, "");
    if (!line.trim()) continue;
    const item = line.match(/^\s+-\s+(.*)$/);
    if (item && curKey) {
      if (!Array.isArray(out[curKey])) out[curKey] = [];
      out[curKey].push(parseScalar(item[1].trim()));
      continue;
    }
    const kv = line.match(/^([A-Za-z0-9_-]+)\s*:\s*(.*)$/);
    if (!kv) continue;
    const key = camelCase(kv[1]);
    const val = kv[2].trim();
    curKey = key;
    if (!val) {
      out[key] = [];
    } else if (val.startsWith("[") && val.endsWith("]")) {
      out[key] = val.slice(1, -1).split(",").map((x) => parseScalar(x.trim())).filter((x) => x !== "");
    } else {
      out[key] = parseScalar(val);
    }
  }
  return out;
}

function camelCase(k) {
  return k.replace(/[-_]([a-z])/g, (_, c) => c.toUpperCase());
}

function parseScalar(v) {
  const s = v.replace(/^['"]|['"]$/g, "");
  if (s === "true") return true;
  if (s === "false") return false;
  if (/^-?\d+(\.\d+)?$/.test(s)) return Number(s);
  return s;
}

export function loadWorkflow(repoDir) {
  if (!repoDir || !existsSync(repoDir)) return { ...DEFAULT_WORKFLOW };
  for (const rel of [".fleet/workflow.json", "WORKFLOW.json"]) {
    const p = join(repoDir, rel);
    if (existsSync(p)) {
      try {
        const parsed = JSON.parse(readFileSync(p, "utf8"));
        return { ...DEFAULT_WORKFLOW, ...parsed, _source: rel };
      } catch {}
    }
  }
  const mdPath = join(repoDir, "WORKFLOW.md");
  if (existsSync(mdPath)) {
    try {
      const raw = readFileSync(mdPath, "utf8");
      const fm = parseSimpleFrontmatter(raw);
      const body = raw.replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n?/, "").trim();
      return { ...DEFAULT_WORKFLOW, ...fm, promptBody: body, _source: "WORKFLOW.md" };
    } catch {}
  }
  return { ...DEFAULT_WORKFLOW };
}
