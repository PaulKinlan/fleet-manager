#!/usr/bin/env node
// remote/hub-cmd.mjs — Deterministic Hub Slash Commands (0 LLM tokens).
//
// Handles operational queries and controls (/status, /cost, /work, /hold, /approve, /help) directly
// in code so Telegram/CLI/UI checks respond in <1s without waking the hub coordinator LLM.
// Non-slash messages return { handled: false } for normal LLM routing.
import { execFileSync } from "node:child_process";
import { join } from "node:path";
import { homedir } from "node:os";

const HELP_TEXT = [
  "Deterministic hub commands (0 LLM tokens):",
  "  /status [vm]                         — VMs, lanes, alerts, holds",
  "  /cost [24h|7d|30d]                   — token & spend summary",
  "  /work [vm]                           — open PRs, active lanes, recent merges",
  "  /hold <vm|all> <off|no-new-work|full> [hours] [reason]",
  "  /approve <repo-or-vm> <pr-number>    — add 'operator-approved' label to a Tier-2 PR",
  "  /plan <owner/repo> <title> | <goal>  — create a milestone in fleetd for vertical-slice planning",
  "  /help                                — show this list",
].join("\n");

export function parseHubCommand(raw) {
  const s = String(raw || "").trim();
  if (!s.startsWith("/")) return null;
  const parts = s.slice(1).trim().split(/\s+/);
  const cmd = (parts.shift() || "").toLowerCase().replace(/@.*$/, "");
  return { cmd, args: parts, raw: s };
}

const fmtK = (n) => {
  n = Number(n) || 0;
  return n >= 1e9 ? `${(n / 1e9).toFixed(1)}B` : n >= 1e6 ? `${(n / 1e6).toFixed(1)}M` : n >= 1e3 ? `${(n / 1e3).toFixed(0)}k` : String(Math.round(n));
};

export async function executeHubCommand(text, deps = {}) {
  const parsed = parseHubCommand(text);
  if (!parsed) return { handled: false };

  const dashBase = deps.dashBase || `http://127.0.0.1:${process.env.FLEET_DASHBOARD_PORT || 8000}`;
  const fetchJson = deps.fetchJson || (async (path) => {
    const r = await fetch(dashBase + path, { signal: AbortSignal.timeout(15000) });
    return r.json();
  });
  const runFleet = deps.runFleet || ((args) => execFileSync(join(homedir(), "fleet/bin/fleet"), args, { encoding: "utf8", timeout: 30000 }).trim());
  const runGh = deps.runGh || ((args) => execFileSync("gh", args, { encoding: "utf8", timeout: 30000 }).trim());

  const { cmd, args } = parsed;

  if (cmd === "help") return { handled: true, ok: true, reply: HELP_TEXT };

  if (cmd === "status") {
    const filterVm = args[0] || "";
    const [st, wd] = await Promise.all([fetchJson("/api/state?hours=24"), fetchJson("/api/watchdog")]);
    const vms = (st.vms || []).filter((v) => !filterVm || v.vm === filterVm);
    if (!vms.length) return { handled: true, ok: false, reply: filterVm ? `No VM named '${filterVm}'.` : "No VMs reported." };
    const alerts = wd?.latest?.alerts || [];
    const lines = vms.map((v) => {
      const lanes = v.health?.lanes || [];
      const hold = v.status?.hold?.mode && v.status.hold.mode !== "off" ? ` [hold:${v.status.hold.mode}]` : "";
      return `• ${v.vm}: ${lanes.length} lane(s) (${lanes.join(", ") || "none"})${hold}`;
    });
    if (alerts.length) {
      lines.push("", `Alerts (${alerts.length}):`, ...alerts.slice(0, 5).map((a) => `  ⚠ ${a.text}`));
    } else {
      lines.push("", "Alerts: none");
    }
    return { handled: true, ok: true, reply: lines.join("\n") };
  }

  if (cmd === "cost") {
    const win = args[0] || "24h";
    const hours = win === "30d" ? 720 : win === "7d" ? 168 : 24;
    const st = await fetchJson(`/api/state?hours=${hours}`);
    const rows = (st.vms || []).flatMap((v) => v.usage?.rows || []);
    const tokens = rows.reduce((s, r) => s + (r.input || 0) + (r.output || 0) + (r.cacheRead || 0) + (r.cacheWrite || 0), 0);
    const cost = rows.reduce((s, r) => s + (r.cost || 0), 0);
    const byVm = new Map();
    for (const v of st.vms || []) {
      const vr = v.usage?.rows || [];
      const vt = vr.reduce((s, r) => s + (r.input || 0) + (r.output || 0) + (r.cacheRead || 0) + (r.cacheWrite || 0), 0);
      const vc = vr.reduce((s, r) => s + (r.cost || 0), 0);
      if (vt > 0 || vc > 0) byVm.set(v.vm, { tokens: vt, cost: vc });
    }
    const lines = [
      `Spend (${win}): ${fmtK(tokens)} tokens · $${cost.toFixed(2)} est.`,
      ...[...byVm.entries()].sort((a, b) => b[1].tokens - a[1].tokens).slice(0, 8)
        .map(([vm, d]) => `  • ${vm}: ${fmtK(d.tokens)} tokens ($${d.cost.toFixed(2)})`),
    ];
    return { handled: true, ok: true, reply: lines.join("\n") };
  }

  if (cmd === "work") {
    const filterVm = args[0] || "";
    const w = await fetchJson("/api/work");
    const vms = (w.vms || []).filter((v) => v.repo && (!filterVm || v.vm === filterVm));
    if (!vms.length) return { handled: true, ok: false, reply: "No VMs with GitHub repos found." };
    const lines = vms.map((v) => {
      const busy = (v.lanes || []).filter((l) => l.busy).length;
      const openPrs = (v.prs || []).length;
      const merged = (v.merged || []).length;
      return `• ${v.vm} (${v.repo}): ${busy} working · ${openPrs} open PR(s) · ${merged} merged (72h)`;
    });
    return { handled: true, ok: true, reply: lines.join("\n") };
  }

  if (cmd === "hold") {
    const [target, mode, hours, ...rest] = args;
    if (!target || !["off", "no-new-work", "full"].includes(mode || "")) {
      return { handled: true, ok: false, reply: "Usage: /hold <vm|all> <off|no-new-work|full> [hours] [reason]" };
    }
    if (!/^[a-z0-9][a-z0-9._-]{0,40}$/i.test(target)) {
      return { handled: true, ok: false, reply: "Invalid VM target name." };
    }
    const cmdArgs = ["hold", target, mode, ...(hours ? [hours] : []), ...(rest.length ? [rest.join(" ")] : [])];
    const out = runFleet(cmdArgs);
    return { handled: true, ok: true, reply: out || `Hold set: ${target} -> ${mode}` };
  }

  if (cmd === "approve") {
    const [repoOrVm, prRaw] = args;
    const prNum = String(prRaw || "").replace(/^#/, "");
    if (!repoOrVm || !/^\d+$/.test(prNum)) {
      return { handled: true, ok: false, reply: "Usage: /approve <owner/repo> <pr-number>" };
    }
    let repo = repoOrVm;
    if (!repo.includes("/")) {
      const w = await fetchJson("/api/work");
      const found = (w.vms || []).find((v) => v.vm === repoOrVm && v.repo);
      if (!found) return { handled: true, ok: false, reply: `Cannot resolve repo for VM '${repoOrVm}'. Pass owner/repo.` };
      repo = found.repo;
    }
    if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo)) {
      return { handled: true, ok: false, reply: `Invalid repo slug '${repo}'.` };
    }
    runGh(["pr", "edit", prNum, "-R", repo, "--add-label", "operator-approved"]);
    return { handled: true, ok: true, reply: `Approved ${repo}#${prNum} (added 'operator-approved' label).` };
  }

  if (cmd === "plan") {
    const repo = args[0] || "";
    const restText = args.slice(1).join(" ").trim();
    if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo) || !restText) {
      return { handled: true, ok: false, reply: "Usage: /plan <owner/repo> <milestone title> | <goal>" };
    }
    const [titlePart, ...goalParts] = restText.split("|");
    const title = titlePart.trim();
    const goal = goalParts.join("|").trim();
    const postJson = deps.postJson || (async (path, body) => {
      const r = await fetch(dashBase + path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), signal: AbortSignal.timeout(15000) });
      return r.json();
    });
    const created = await postJson("/api/milestones", { repo, title, goal });
    if (!created?.ok) return { handled: true, ok: false, reply: `Failed to create milestone: ${created?.error || "unknown error"}` };
    return { handled: true, ok: true, reply: `Created milestone ${created.milestone.id} (${repo}): "${title}". Spawn a planner with roles/lean/milestone-planner.md to decompose into vertical slices.` };
  }

  return { handled: false };
}

// CLI entrypoint: node remote/hub-cmd.mjs "/status"
if (import.meta.url === `file://${process.argv[1]}`) {
  const input = process.argv.slice(2).join(" ");
  const res = await executeHubCommand(input);
  if (!res.handled) {
    process.stderr.write("not a deterministic hub command\n");
    process.exit(3);
  }
  console.log(res.reply);
  process.exit(res.ok ? 0 : 1);
}
