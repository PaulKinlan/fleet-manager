#!/usr/bin/env node
// remote/context-pack.mjs — Deterministic Context Pack Builder (Fleet v2 Phase 2).
//
// Assembles a bounded, high-signal architectural briefing BEFORE an implementer LLM takes turn 1:
//   - Repo invariants (WORKFLOW.md / AGENTS.md summary)
//   - Milestone / parent epic context & sibling slices
//   - Referenced file symbol outlines (exported functions/classes/types — never raw 50KB dumps)
//   - Explicit vertical-slice completion contract (anti-miniature-change framing)
import { readFileSync, writeFileSync, existsSync, mkdirSync } from "node:fs";
import { join, dirname, resolve, relative } from "node:path";
import { loadWorkflow } from "./workflow.mjs";

const MAX_BYTES = 16 * 1024;

/**
 * Extract candidate repo-relative file paths from an issue/spec body (backticked or `owns:` lines).
 */
export function extractReferencedPaths(text = "") {
  const found = new Set();
  for (const m of String(text).matchAll(/`([A-Za-z0-9_./-]+\.[A-Za-z0-9]{1,8})`/g)) {
    const p = m[1].replace(/^\.\//, "");
    if (!p.includes("..") && !p.startsWith("/")) found.add(p);
  }
  for (const m of String(text).matchAll(/^\s*(?:owns|files?|paths?)\s*:\s*(.+)$/gim)) {
    for (const tok of m[1].split(/[,\s]+/)) {
      const p = tok.replace(/^[`'"]+|[`'"]+$/g, "").replace(/^\.\//, "");
      if (p.includes("/") && !p.includes("..") && !p.startsWith("/")) found.add(p);
    }
  }
  return [...found];
}

/**
 * Extract compact symbol signatures from JS/TS/Python/Shell source files without invoking an LLM.
 */
export function extractSymbols(source = "", ext = "") {
  const lines = String(source).split(/\r?\n/);
  const sigs = [];
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i];
    if (/^\s*export\s+(?:default\s+)?(?:async\s+)?(?:function|class|interface|type|const|enum)\s+\w+/.test(l)
      || /^\s*(?:async\s+)?def\s+\w+\s*\(/.test(l)
      || /^\s*class\s+\w+/.test(l)
      || (ext === "sh" && /^[a-zA-Z_][a-zA-Z0-9_]*\s*\(\)\s*\{/.test(l))) {
      sigs.push(`L${i + 1}: ${l.trim().slice(0, 120)}`);
    }
    if (sigs.length >= 25) break;
  }
  return sigs;
}

/**
 * Build a deterministic markdown Context Pack for a task/milestone slice.
 */
export function buildContextPack({
  repoDir,
  issue = {},
  milestone = null,
  workflow = null,
  outPath = null,
} = {}) {
  const wf = workflow || loadWorkflow(repoDir);
  const sections = [];

  sections.push(`# Context Pack: ${issue.number ? `#${issue.number} ` : ""}${issue.title || "Task"}`);
  sections.push([
    "## Delivery Contract (Vertical Slice)",
    "- Deliver the **complete vertical slice** described below: implementation, integration/unit tests, and verification.",
    "- Do **not** shrink scope into a partial stub or micro-chore to finish early.",
    "- Reuse existing repo abstractions listed below rather than duplicating helpers.",
    wf.fastCheckCmd ? `- Fast verification gate: \`${wf.fastCheckCmd}\`` : "",
    wf.checkCmd ? `- Full verification gate: \`${wf.checkCmd}\`` : "",
  ].filter(Boolean).join("\n"));

  if (milestone) {
    const siblings = (milestone.slices || []).map((s) => `- [${s.status || "open"}] ${s.title}`).join("\n");
    sections.push(`## Milestone Context: ${milestone.title}\n${milestone.goal || ""}${siblings ? `\n\n### Sibling Slices\n${siblings}` : ""}`);
  }

  if (issue.body) {
    sections.push(`## Task Specification\n${String(issue.body).trim().slice(0, 4000)}`);
  }

  // Extract symbol outlines for referenced files that exist inside repoDir
  const root = repoDir ? resolve(repoDir) : null;
  if (root && existsSync(root)) {
    const refs = extractReferencedPaths(`${issue.body || ""}\n${milestone?.goal || ""}`);
    const outlines = [];
    for (const rel of refs.slice(0, 12)) {
      const full = resolve(root, rel);
      const relCheck = relative(root, full);
      if (relCheck.startsWith("..") || !existsSync(full)) continue;
      try {
        const src = readFileSync(full, "utf8");
        const ext = rel.split(".").pop()?.toLowerCase() || "";
        const syms = extractSymbols(src, ext);
        if (syms.length) {
          outlines.push(`### \`${rel}\` (${src.split(/\r?\n/).length} lines)\n\`\`\`\n${syms.join("\n")}\n\`\`\``);
        }
      } catch {}
    }
    if (outlines.length) {
      sections.push(`## Referenced File Outlines\n${outlines.join("\n\n")}`);
    }

    // Include bounded excerpts of key repo context files (e.g. WORKFLOW.md promptBody)
    if (wf.promptBody) {
      sections.push(`## Repo Workflow Rules (${wf._source})\n${wf.promptBody.slice(0, 2500)}`);
    }
  }

  let pack = sections.join("\n\n").trim() + "\n";
  if (Buffer.byteLength(pack, "utf8") > MAX_BYTES) {
    pack = pack.slice(0, MAX_BYTES - 80) + "\n\n[...context pack truncated to 16 KB budget]\n";
  }

  if (outPath) {
    mkdirSync(dirname(outPath), { recursive: true });
    writeFileSync(outPath, pack, "utf8");
  }
  return pack;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const repoDir = process.argv[2] || process.cwd();
  const title = process.argv[3] || "Task";
  const body = process.argv[4] || "";
  process.stdout.write(buildContextPack({ repoDir, issue: { title, body } }));
}
