#!/usr/bin/env node
// dispatch.mjs — the deterministic dispatcher for FLEET_MODE=lean VMs (Paul, 2026-12-12: "there's a fundamental
// problem with the fleet-manager and how it coordinates"). Measured that day on project-vm: 588 lane-to-lane
// messages, coord 174 of 218 tool calls on messaging and 0 edits, standing role lanes using more tool calls than
// every implementer combined, and 17 merged PRs against 92 from one Antigravity swarm working the same queue.
// This script replaces the LLM coordination with code. Run by remote/dispatch.sh (fleet-dispatch.timer, 2 min).
//
// Each run, from ONE read of GitHub and the lane records:
//   1. retire  implementer lanes whose issue closed / PR merged or closed, or that stood down;
//              reviewer lanes whose verdict is on the current head; sweep lanes that finished their pass
//   2. wake    authors when a non-PASS review or comment lands on their PR (respawning the lane if it is gone);
//              reviewers when the head moved (one more round, at most FLEET_LEAN_REVIEW_ROUNDS)
//   3. nudge   implementer lanes idle without a ready PR (3 nudges, 30 min apart, then retire)
//   4. review  spawn rev-<pr> (cross-family, lanes.sh) for every ready fleet PR with no verdict on its head
//   5. spawn   gh-<n> implementer lanes up to FLEET_LEAN_WORKERS from: main-red, additive contracts, tasks,
//              then small found/bug issues; never an issue that is assigned or that any open PR references
//   6. sweeps  scheduled single passes (FLEET_LEAN_SWEEPS role:hours) and review-cadence briefs
//   7. metrics merged PRs per hour by branch prefix (fleet vs antigravity vs claude ...) -> dispatch-metrics.jsonl
// Flags: --dry-run (decide and print, change nothing), --status (print the current picture).
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync, readdirSync, existsSync, renameSync, appendFileSync, unlinkSync, statSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
let mergeQueue = null;
try { mergeQueue = await import(join(HERE, "merge-queue.mjs")); } catch {}
let workflowMod = null;
try { workflowMod = await import(join(HERE, "workflow.mjs")); } catch {}
let milestoneMod = null;
try { milestoneMod = await import(join(HERE, "milestone-branch.mjs")); } catch {}

const HOME = process.env.HOME, FD = join(HOME, ".fleet"), LD = join(FD, "lanes");
const LANES = join(HOME, "fleet/remote/lanes.sh");
const DRY = process.argv.includes("--dry-run"), STATUS = process.argv.includes("--status");
const E = process.env, num = (k, d) => (Number.isFinite(+E[k]) && E[k] !== "" ? +E[k] : d);
const VM = E.FLEET_VM;
const OP = (E.FLEET_OPERATOR || "operator").toLowerCase();
const NEED_OP_TAG = `needs-${OP}`;
const C = {
  workers: num("FLEET_LEAN_WORKERS", num("FLEET_MIN_PARALLEL", 6)),
  maxLanes: num("FLEET_MAX_LANES", 10),
  reviewers: num("FLEET_LEAN_REVIEWERS", 3),
  rounds: num("FLEET_LEAN_REVIEW_ROUNDS", 3),
  retryH: num("FLEET_AUTOPILOT_RETRY_H", 6),
  nudgeMin: num("FLEET_LEAN_NUDGE_MIN", 30),
  nudges: num("FLEET_LEAN_NUDGES", 3),
  found: num("FLEET_AUTOPILOT_FOUND", 8),
  choreBudgetPct: num("FLEET_CHORE_BUDGET_PCT", 15),
  choreMaxWorkers: num("FLEET_CHORE_MAX_WORKERS", 1),
  deterministicMerge: E.FLEET_DETERMINISTIC_MERGE,
  sweeps: (E.FLEET_LEAN_SWEEPS ?? "qa:24 ops:24 deps:168 docs:168").split(/\s+/).filter(Boolean).map((x) => { const [r, h] = x.split(":"); return { role: r, hours: +h || 24 }; }),
};
const ST = join(FD, "dispatch.json"), LOG = join(FD, "dispatch.log"), MET = join(FD, "dispatch-metrics.jsonl");
const now = Date.now(), iso = () => new Date().toISOString();
const actions = [];
const say = (m) => { actions.push(m); if (!DRY && !STATUS) appendFileSync(LOG, `${iso()} ${m}\n`); };

function run(cmd, args, timeout = 60e3) {
  try { return execFileSync(cmd, args, { encoding: "utf8", timeout, stdio: ["ignore", "pipe", "pipe"], maxBuffer: 64 << 20 }); }
  catch (e) { return e.stdout ? String(e.stdout) + String(e.stderr || "") : null; }
}
const gh = (args, timeout = 90e3) => { const o = run("gh", args, timeout); try { return JSON.parse(o); } catch { return null; } };
const readJson = (p, d) => { try { return JSON.parse(readFileSync(p, "utf8")); } catch { return d; } };
const state = Object.assign({ tried: {}, seen: {}, rounds: {}, nudges: {}, sweeps: {}, briefs: {}, metricsAt: 0, details: {} }, readJson(ST, {}));
const save = () => { if (DRY || STATUS) return; writeFileSync(ST + ".tmp", JSON.stringify(state)); renameSync(ST + ".tmp", ST); };

// ---------- inputs ----------
const P = readFileSync(join(FD, "project"), "utf8").trim();
const repoDir = join(HOME, P);
const repoWorkflow = workflowMod ? workflowMod.loadWorkflow(repoDir) : {};
if (repoWorkflow.choreBudgetPct != null && E.FLEET_CHORE_BUDGET_PCT == null) C.choreBudgetPct = Number(repoWorkflow.choreBudgetPct);
if (repoWorkflow.choreMaxWorkers != null && E.FLEET_CHORE_MAX_WORKERS == null) C.choreMaxWorkers = Number(repoWorkflow.choreMaxWorkers);
const slug = (run("git", ["-C", repoDir, "config", "--get", "remote.origin.url"]) || "").trim().replace(/^.*github(\.int\.exe\.xyz|\.com)[:/]/, "").replace(/\.git$/, "");
if (!slug) { console.error("dispatch: no repo slug"); process.exit(0); }
let hold = "off";
try { hold = JSON.parse(run("curl", ["-s", "-m", "10", `http://localhost:${E.FLEET_INBOX_PORT || 7777}/hold`]) || "{}").hold?.mode || "off"; } catch {}

function parseConf(p) { const o = {}; for (const l of readFileSync(p, "utf8").split("\n")) { const m = l.match(/^([A-Z_]+)=['"]?(.*?)['"]?$/); if (m) o[m[1]] = m[2]; } return o; }
function lanes() {
  const out = [];
  for (const f of readdirSync(LD)) {
    if (!f.endsWith(".conf")) continue;
    const name = f.slice(0, -5), conf = parseConf(join(LD, f));
    const st = readJson(join(LD, `${name}.state.json`), {});
    const last = Date.parse(st.last_turn_at || st.last_event_at || st.since || 0) || 0;
    const wd = conf.WORKDIR;
    const branch = wd && existsSync(wd) ? (run("git", ["-C", wd, "rev-parse", "--abbrev-ref", "HEAD"]) || "").trim() : "";
    let age = 1e9; try { age = (now - statSync(join(LD, f)).mtimeMs) / 60e3; } catch {}
    out.push({ name, age, role: conf.ROLE, bead: conf.BEAD || "", wd, branch, busy: !!st.busy, turns: st.turns || 0, model: st.model || "",
      stopped: existsSync(join(LD, `${name}.stop`)), running: !!st.pid && !existsSync(join(LD, `${name}.stop`)), idleMin: last ? (now - last) / 60e3 : 1e9 });
  }
  return out;
}
const L = lanes();
const prs = gh(["pr", "list", "-R", slug, "--state", "open", "-L", "400", "--json", "number,title,headRefName,headRefOid,isDraft,labels,closingIssuesReferences,body,updatedAt,additions,deletions,mergeable,mergeStateStatus,statusCheckRollup,files"]);
const issues = gh(["issue", "list", "-R", slug, "--state", "open", "-L", "600", "--json", "number,title,labels,assignees"]);
if (!prs || !issues) { console.error("dispatch: gh read failed"); if (!STATUS) appendFileSync(LOG, `${iso()} skip: gh read failed\n`); process.exit(0); }
const labels = (x) => (x.labels || []).map((l) => l.name);
const openIssue = new Map(issues.map((i) => [i.number, i]));
const prByBranch = new Map(prs.map((p) => [p.headRefName, p]));
// issues any open PR (anyone's) points at: Closes via GitHub's link, Refs/#n in the body
const referenced = new Set();
for (const p of prs) {
  for (const r of p.closingIssuesReferences || []) referenced.add(r.number);
  for (const m of (p.body || "").matchAll(/(?:closes|fixes|resolves|refs?)\s+#(\d+)/gi)) referenced.add(+m[1]);
}
const isFleetPr = (p) => p.headRefName.startsWith("fleet/");
const ghNum = (bead) => { const m = bead.match(/^(?:gh|pr)#(\d+)$/); return m ? +m[1] : null; };
const prOfLane = (l) => {
  if (l.branch && prByBranch.has(l.branch)) return prByBranch.get(l.branch);
  const n = ghNum(l.bead);   // the lane may have switched branches: a fleet PR closing its issue
  return prs.find((p) => isFleetPr(p) && (p.closingIssuesReferences || []).some((r) => r.number === n)) || null;
};
// details (reviews + comments) for fleet PRs, refetched only when the PR changed
function details(p) {
  const c = state.details[p.number];
  if (c && c.updatedAt === p.updatedAt) return c;
  const d = gh(["pr", "view", String(p.number), "-R", slug, "--json", "reviews,comments,headRefOid"], 60e3);
  if (!d) return c || { reviews: [], comments: [] };
  const slim = (x) => ({ id: x.id, body: (x.body || "").slice(0, 600), state: x.state, oid: x.commit?.oid || "", at: x.submittedAt || x.createdAt });
  return (state.details[p.number] = { updatedAt: p.updatedAt, reviews: (d.reviews || []).map(slim), comments: (d.comments || []).map(slim) });
}
const verdictOnHead = (p, d) => d.reviews.some((r) => /VERDICT/i.test(r.body) && (r.oid === p.headRefOid || r.body.includes(p.headRefOid.slice(0, 7))));
const fleetPrs = prs.filter(isFleetPr);
const D = new Map(fleetPrs.map((p) => [p.number, details(p)]));

const lanesSh = (...a) => { if (DRY) { say(`(dry) lanes.sh ${a.join(" ")}`); return "started (dry)"; } return run("bash", [LANES, ...a], 240e3) || ""; };
const send = (lane, msg) => { if (DRY) return say(`(dry) -> ${lane}: ${msg.slice(0, 160)}`); process.env.FLEET_LANE = "dispatch"; run(join(HOME, "fleet/bin/fleet-send"), [VM, lane, msg], 30e3); };
const retire = (l, why) => { say(`retire ${l.name}: ${why}`); lanesSh(l.role === "implementer" || l.role === "reviewer" ? "retire" : "stop", l.name); delete state.nudges[l.name]; };

// ---------- status ----------
function metrics() {
  const since = new Date(now - 24 * 3600e3).toISOString().slice(0, 19);
  const m = gh(["pr", "list", "-R", slug, "--state", "merged", "--search", `merged:>=${since}Z`, "-L", "500", "--json", "headRefName,mergedAt"]) || [];
  const by = (h) => { const o = {}; for (const p of m) if (Date.parse(p.mergedAt) >= now - h * 3600e3) { const k = p.headRefName.split("/")[0]; o[k] = (o[k] || 0) + 1; } return o; };
  return { at: iso(), h1: by(1), h6: by(6), h24: by(24) };
}
if (STATUS) {
  const row = (l) => { const p = prOfLane(l); return `${l.name.padEnd(18)} ${String(l.role).padEnd(11)} ${(l.busy ? "busy" : l.stopped ? "stopped" : `idle ${Math.round(l.idleMin)}m`).padEnd(10)} ${l.bead.padEnd(9)} ${p ? `PR #${p.number}${p.isDraft ? " draft" : ""}${labels(p).includes("ready") ? " ready" : ""}` : "no PR"}  ${l.model}`; };
  console.log(`dispatch status ${VM} (${slug}) hold=${hold} workers target ${C.workers}\n`);
  for (const l of L.filter((l) => !l.stopped)) console.log(row(l));
  const rp = fleetPrs.filter((p) => labels(p).includes("ready"));
  console.log(`\nready fleet PRs: ${rp.map((p) => `#${p.number}${verdictOnHead(p, D.get(p.number)) ? "(verdict)" : "(awaiting review)"}`).join(" ") || "none"}`);
  const mt = metrics();
  console.log(`merged by branch prefix  1h ${JSON.stringify(mt.h1)}  6h ${JSON.stringify(mt.h6)}  24h ${JSON.stringify(mt.h24)}`);
  try { console.log("\nlast actions:\n" + readFileSync(LOG, "utf8").trim().split("\n").slice(-12).join("\n")); } catch {}
  process.exit(0);
}

// ---------- 1-3: implementer lanes ----------
const impl = L.filter((l) => l.role === "implementer" && !l.stopped);
for (const l of impl) {
  const n = ghNum(l.bead), p = prOfLane(l);
  if (l.busy) continue;
  if (!p && n === null) { if (l.idleMin > 60) { retire(l, `no issue, no open PR, idle ${Math.round(l.idleMin)} min`); l.gone = true; } continue; }   // legacy named lane
  if (!p && !openIssue.has(n)) { retire(l, `issue #${n} closed and no open PR`); l.gone = true; continue; }
  if (!p && l.idleMin > 20 && (state.nudges[l.name]?.n || 0) >= 1 && referenced.has(n)) { retire(l, `#${n} is taken by another PR`); l.gone = true; continue; }
  if (p && labels(p).includes("ready") && !p.isDraft) { delete state.nudges[l.name]; continue; }   // done: waits for review/merge
  // idle without a ready PR: nudge, then retire
  if (l.idleMin >= 15 && l.age >= 15) {
    const nd = state.nudges[l.name] || { n: 0, at: 0 };
    if (now - nd.at < C.nudgeMin * 60e3) continue;
    if (nd.n >= C.nudges) { retire(l, `idle ${Math.round(l.idleMin)} min after ${nd.n} nudges (${p ? `PR #${p.number} not ready` : "no PR"})`); l.gone = true; continue; }
    send(l.name, `[dispatch] You are idle and ${p ? `PR #${p.number} is not marked ready` : `there is no PR for #${n} yet`}. Carry on with your job to the end (ready label), or if you cannot finish: say why on the issue, unassign yourself, and stop. (nudge ${nd.n + 1}/${C.nudges})`);
    state.nudges[l.name] = { n: nd.n + 1, at: now }; say(`nudge ${l.name} (${nd.n + 1})`);
  }
}
// authors: wake on new non-PASS reviews/comments by others on their fleet PR
for (const p of fleetPrs) {
  const d = D.get(p.number), seen = new Set(state.seen[p.number] || []);
  const lane = impl.find((l) => !l.gone && prOfLane(l)?.number === p.number);
  const authorTag = lane ? `[fleet ${lane.name}` : "\u0000";
  const first = !(p.number in state.seen);
  const fresh = [...d.reviews, ...d.comments].filter((x) => !seen.has(x.id));
  state.seen[p.number] = [...seen, ...fresh.map((x) => x.id)].slice(-200);
  if (first) continue;   // first sight of this PR: what is already there is the baseline, not news
  const todo = fresh.filter((x) => !x.body.startsWith(authorTag) && !/VERDICT:\s*PASS/i.test(x.body) && !/pnpm check passed/i.test(x.body) && !/^\[dispatch\]/.test(x.body) && x.body.trim());
  if (!todo.length) continue;
  const summary = todo.map((x) => `- ${x.state || "comment"}: ${x.body.replace(/\s+/g, " ").slice(0, 200)}`).join("\n");
  if (lane) { send(lane.name, `[review] New feedback on your PR #${p.number}. Verify each point against the code, fix what is real (re-run the check, comment again), reply on each thread and resolve it:\n${summary}`); say(`wake ${lane.name}: ${todo.length} new on #${p.number}`); }
  else if (hold === "off" && L.filter((l) => l.role === "implementer" && !l.stopped && !l.gone).length < C.maxLanes) {
    const issue = (p.closingIssuesReferences || [])[0]?.number; if (!issue) continue;
    const name = `gh-${issue}`;
    const out = lanesSh("spawn", name, "", `gh#${issue}`, "implementer");
    say(`respawn ${name} for feedback on #${p.number}: ${out.trim().split("\n").pop()}`);
    if (/started|already/.test(out)) send(name, `[review] You are picking up your fleet PR #${p.number} (branch ${p.headRefName}; \`gh pr checkout ${p.number}\`). New feedback to address:\n${summary}`);
  }
}

// ---------- 2/4: reviewers ----------
const revs = L.filter((l) => l.role === "reviewer" && !l.stopped && /^pr#/.test(l.bead));
for (const l of revs) {
  const n = ghNum(l.bead), p = prs.find((x) => x.number === n);
  if (l.busy) continue;
  if (!p) { retire(l, `PR #${n} no longer open`); l.gone = true; continue; }
  const d = D.get(n) || details(p);
  if (verdictOnHead(p, d) && l.idleMin > 2) { retire(l, `verdict on #${n} @${p.headRefOid.slice(0, 7)}`); l.gone = true; continue; }
  if (l.idleMin > 30) { retire(l, `idle 30 min with no verdict on #${n} head; a fresh reviewer follows`); l.gone = true; }
}
let activeRevs = revs.filter((l) => !l.gone).length;
state.preReviewNotified = state.preReviewNotified || {};
for (const p of fleetPrs) {
  if (p.isDraft || !labels(p).includes("ready") || activeRevs >= C.reviewers) continue;
  const d = D.get(p.number);
  // Phase 1: deterministic tier & pre-review gate (skip LLM review for Tier-0; wake author on failing checks/conflict)
  if (mergeQueue) {
    const tierInfo = mergeQueue.classifyPrTier(p, p.files || d.files || [], repoWorkflow);
    if (tierInfo.tier === 0) {
      say(`tier-0 skip review #${p.number} (${tierInfo.reason})`);
      continue;
    }
    const checks = mergeQueue.summarizeChecks(p, d.comments || []);
    const conflict = p.mergeable === "CONFLICTING" || p.mergeStateStatus === "DIRTY";
    if (conflict || checks.status === "fail") {
      const key = `${p.number}:${p.headRefOid}:${conflict ? "conflict" : checks.failed.join(",")}`;
      if (state.preReviewNotified[p.number] !== key) {
        const lane = impl.find((l) => !l.gone && prOfLane(l)?.number === p.number);
        const reason = conflict ? "merge conflict with base branch" : `failing checks: ${checks.failed.join(", ")}`;
        if (lane) {
          send(lane.name, `[dispatch] Pre-review check blocked PR #${p.number} (${reason}). Fix and push before independent review runs.`);
          say(`pre-review wake ${lane.name}: #${p.number} (${reason})`);
        }
        state.preReviewNotified[p.number] = key;
      }
      continue;
    }
  }
  if (verdictOnHead(p, d) || revs.some((l) => !l.gone && ghNum(l.bead) === p.number)) continue;
  const r = state.rounds[p.number] || { n: 0, heads: [] };
  if (r.heads.filter((h) => h === p.headRefOid).length >= 2) continue;   // two reviewers already ran on this head without a verdict: no loops
  if (r.n >= C.rounds) { if (!r.escalated) { r.escalated = true; send("coord", `[needs-operator] PR #${p.number}: ${r.n} review rounds without a verdict PASS on the current head.`); say(`escalate #${p.number}`); } state.rounds[p.number] = r; continue; }
  const name = `rev-${p.number}`;
  const out = lanesSh("spawn", name, "", `pr#${p.number}`, "reviewer");
  say(`review #${p.number} @${p.headRefOid.slice(0, 7)} -> ${name}: ${out.trim().split("\n").pop()}`);
  if (/started|already/.test(out)) { r.n++; r.heads.push(p.headRefOid); state.rounds[p.number] = r; activeRevs++; }
}

// merger: deterministic merge queue (0 LLM tokens) when FLEET_DETERMINISTIC_MERGE=1 or no standing merger lane exists;
// falls back to waking a standing LLM merger lane when configured (back-port compatibility).
const merger = L.find((l) => l.name === "merger" && !l.stopped);
const useDetMerge = mergeQueue && (C.deterministicMerge === "1" || (C.deterministicMerge !== "0" && !merger));
state.mergeWoke = state.mergeWoke || {};
state.approvalEscalated = state.approvalEscalated || {};
if (useDetMerge && hold === "off") {
  const mainRedOpen = issues.some((i) => labels(i).includes("main-red"));
  const mq = mergeQueue.runMergeQueue({
    slug,
    prs: fleetPrs,
    detailsMap: D,
    mainRedOpen,
    dryRun: DRY,
    workflow: repoWorkflow,
    requireThreeVerdicts: Boolean(repoWorkflow.requireThreeVerdicts),
    execGh: (args) => execFileSync("gh", args, { encoding: "utf8", timeout: 90e3, stdio: ["ignore", "pipe", "pipe"] }),
    onConflict: (p, ev) => {
      const lane = impl.find((l) => !l.gone && prOfLane(l)?.number === p.number);
      const key = `conflict:${p.headRefOid}`;
      if (state.mergeWoke[p.number] !== key) {
        if (lane) send(lane.name, `[merge-conflict] PR #${p.number} cannot auto-merge (${ev.reason}). Rebase onto main, resolve conflicts, re-run checks, and push.`);
        else send("coord", `[blocked] PR #${p.number} has a merge conflict and no active author lane.`);
        state.mergeWoke[p.number] = key;
        say(`merge-conflict #${p.number}: ${lane ? `woke ${lane.name}` : "notified coord"}`);
      }
    },
    onNeedsApproval: (p, ev) => {
      if (state.approvalEscalated[p.number] !== p.headRefOid) {
        send("coord", `[needs-operator] Tier-2 PR #${p.number} passed review and checks (${ev.reason}). Add label 'operator-approved' or approve in the dashboard Decision Inbox to merge.`);
        state.approvalEscalated[p.number] = p.headRefOid;
        say(`tier-2 approval needed #${p.number}`);
      }
    },
  });
  for (const n of mq.merged) say(`deterministic merge #${n}`);
} else {
  const landable = fleetPrs.filter((p) => !p.isDraft && labels(p).includes("ready") && D.get(p.number).reviews.some((r) => /VERDICT:\s*PASS/i.test(r.body) && (r.oid === p.headRefOid || r.body.includes(p.headRefOid.slice(0, 7)))) && state.mergeWoke[p.number] !== p.headRefOid);
  if (merger && landable.length && !merger.busy) {
    send("merger", `[merge] Fleet PRs ready with a PASS verdict on their head: ${landable.map((p) => `#${p.number}`).join(" ")}. Verify every condition and land them (oldest first).`);
    for (const p of landable) state.mergeWoke[p.number] = p.headRefOid;
    say(`wake merger: ${landable.map((p) => "#" + p.number).join(" ")}`);
  }
}
for (const k of Object.keys(state.mergeWoke)) if (!fleetPrs.some((p) => p.number === +k)) delete state.mergeWoke[k];

// ---------- 5: implementers (feature-first + chore budget cap) ----------
const implLive = L.filter((l) => l.role === "implementer" && !l.stopped && !l.gone);
const activeImpl = implLive.filter((l) => { const p = prOfLane(l); return !(p && labels(p).includes("ready") && !p.isDraft); });
let free = Math.min(C.workers - activeImpl.length, C.maxLanes - implLive.length);
const held = new Set(implLive.map((l) => ghNum(l.bead)));
const today = iso().slice(0, 10);
if (!state.dailySpawns || state.dailySpawns.day !== today) state.dailySpawns = { day: today, feature: 0, chore: 0 };
if (free > 0 && hold === "off") {
  const wave = (ls) => Math.min(999, ...ls.filter((x) => x.startsWith("wave-")).map((x) => +x.slice(5)).filter(Number.isFinite));
  // Feature-first size rank: prefer cohesive vertical slices (size-L / size-M) over miniature size-S chores.
  const sliceRank = (ls) => ({ "size-L": 0, "size-M": 1, "size-S": 2 }[ls.find((x) => x.startsWith("size-"))] ?? 1);
  const skip = ["no-auto", "needs-operator", NEED_OP_TAG, "ideas", "coordination", "blocked"];
  const free_ = issues.filter((i) => !i.assignees.length && !referenced.has(i.number) && !held.has(i.number) && !labels(i).some((x) => skip.includes(x))
    && now - (state.tried[i.number] || 0) >= C.retryH * 3600e3);
  const has = (i, x) => labels(i).includes(x);
  const red = free_.filter((i) => has(i, "main-red"));
  const contracts = free_.filter((i) => has(i, "task") && has(i, "contract")).sort((a, b) => wave(labels(a)) - wave(labels(b)) || a.number - b.number);
  const tasks = free_.filter((i) => (has(i, "task") || has(i, "milestone") || has(i, "feature")) && !has(i, "contract") && !has(i, "needs-planning"))
    .sort((a, b) => wave(labels(a)) - wave(labels(b)) || (has(b, "critical-path") - has(a, "critical-path")) || (sliceRank(labels(a)) - sliceRank(labels(b))) || a.number - b.number);
  const foundAll = free_.filter((i) => !has(i, "task") && !has(i, "milestone") && !has(i, "feature") && !has(i, "main-red") && ["found", "bug", "perf", "enhancement"].some((x) => has(i, x)) && !has(i, "needs-planning"))
    .sort((a, b) => sliceRank(labels(a)) - sliceRank(labels(b)) || a.number - b.number).slice(0, C.found);

  // Enforce Chore Budget Cap when roadmap feature work exists so micro-chores never crowd out features.
  const featureQueue = [...red, ...contracts, ...tasks];
  const activeChoreLanes = activeImpl.filter((l) => {
    const n = ghNum(l.bead), iss = openIssue.get(n);
    return iss && !labels(iss).some((x) => ["task", "milestone", "feature", "main-red"].includes(x));
  }).length;
  const totalToday = state.dailySpawns.feature + state.dailySpawns.chore;
  const chorePctNow = totalToday > 0 ? (100 * state.dailySpawns.chore) / totalToday : 0;
  const allowChores = (featureQueue.length === 0)
    ? foundAll.slice(0, Math.max(1, C.choreMaxWorkers - activeChoreLanes))
    : (activeChoreLanes < C.choreMaxWorkers && (totalToday < 4 || chorePctNow < C.choreBudgetPct) ? foundAll.slice(0, C.choreMaxWorkers - activeChoreLanes) : []);

  const choreSet = new Set(allowChores.map((i) => i.number));
  for (const i of [...featureQueue, ...allowChores]) {
    if (free <= 0) break;
    const name = `gh-${i.number}`;
    const prevBase = process.env.FLEET_BASE_BRANCH;
    let stackedNote = "";
    if (milestoneMod) {
      const mb = milestoneMod.resolveBaseBranch(i);
      if (mb.stacked) {
        if (!DRY) {
          try { milestoneMod.ensureMilestoneBranch({ repoDir, slug: mb.milestoneSlug }); } catch {}
        }
        process.env.FLEET_BASE_BRANCH = mb.baseBranch;
        stackedNote = ` base=${mb.baseBranch}`;
      }
    }
    const out = lanesSh("spawn", name, "", `gh#${i.number}`, "implementer");
    if (prevBase === undefined) delete process.env.FLEET_BASE_BRANCH; else process.env.FLEET_BASE_BRANCH = prevBase;
    const ok = /started|already/.test(out);
    const kind = choreSet.has(i.number) ? "chore" : "feature";
    say(`spawn ${name} [${kind}]${stackedNote} (${labels(i).filter((x) => /task|milestone|feature|contract|found|bug|perf|main-red|size-|wave-/.test(x)).join(",")}): ${ok ? "ok" : out.trim().split("\n").pop()}`);
    state.tried[i.number] = now;
    if (!ok) { if (/lane cap/.test(out)) break; continue; }
    state.dailySpawns[kind] = (state.dailySpawns[kind] || 0) + 1;
    free--;
  }
}

// ---------- 6: sweeps ----------
for (const { role, hours } of C.sweeps) {
  if (!existsSync(join(HOME, "fleet/roles", `${role}.md`))) continue;
  const l = L.find((x) => x.name === role), s = state.sweeps[role] || {};
  if (l && !l.stopped) {
    if (!l.busy && s.startedAt && now - s.startedAt > 5 * 60e3 && l.idleMin > 10) { retire(l, `sweep pass done`); s.doneAt = now; state.sweeps[role] = s; }
    else if (!s.startedAt) { retire(l, "standing role lane: lean runs it as a scheduled pass"); state.sweeps[role] = { startedAt: now }; }
    continue;
  }
  if (hold !== "off" || now - (s.startedAt || 0) < hours * 3600e3) continue;
  if (now - (state.lastSweepAt || 0) < 30 * 60e3) continue;   // one sweep start per 30 min: never all at once
  state.lastSweepAt = now;
  if (!DRY) for (const f of ["sid", "started", "stop"]) try { unlinkSync(join(LD, `${role}.${f}`)); } catch {}
  const out = lanesSh("start", role);
  say(`sweep ${role} (every ${hours} h): ${out.trim().split("\n").pop()}`);
  state.sweeps[role] = { startedAt: now };
}
// review-cadence briefs (~/.fleet/reviews/<label>-<cycle>.md, weekly + monthly)
try {
  for (const f of readdirSync(join(FD, "reviews")).filter((f) => f.endsWith(".md")).sort()) {
    const key = f.slice(0, -3); if (state.briefs[key]) continue;
    if (statSync(join(FD, "reviews", f)).mtimeMs < now - 8 * 86400e3) { state.briefs[key] = "stale"; continue; }
    if (hold !== "off") break;
    const role = /architecture/.test(key) ? "architect" : "reviewer";
    const name = ("sw-" + key.replace(/^review-|^architecture-pass-/, (m) => (m.startsWith("arch") ? "arch-" : "")).toLowerCase().replace(/[^a-z0-9-]+/g, "-")).slice(0, 30).replace(/-$/, "");
    const out = lanesSh("spawn", name, "", `review:${key}`, role);
    say(`brief ${key} -> ${name} (${role}): ${out.trim().split("\n").pop()}`);
    state.briefs[key] = { lane: name, at: now };
  }
} catch {}
for (const [key, b] of Object.entries(state.briefs)) {
  if (!b?.lane || b.done) continue;
  const l = L.find((x) => x.name === b.lane);
  if (!l || l.stopped) { b.done = now; continue; }
  if (!l.busy && l.turns > 0 && l.idleMin > 10 && now - b.at > 5 * 60e3) { retire(l, `brief ${key} pass done`); b.done = now; }
}

// ---------- 7: metrics ----------
if (now - state.metricsAt > 15 * 60e3 && !DRY) { appendFileSync(MET, JSON.stringify(metrics()) + "\n"); state.metricsAt = now; }
// drop details for PRs that are gone
for (const k of Object.keys(state.details)) if (!fleetPrs.some((p) => p.number === +k)) delete state.details[k];
save();
if (DRY) console.log(actions.join("\n") || "nothing to do");
