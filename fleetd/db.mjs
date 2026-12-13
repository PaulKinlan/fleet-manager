// fleetd/db.mjs — Durable SQLite Control-Plane Store (Fleet v2 Phase 3).
//
// Uses Node's built-in `node:sqlite` (WAL mode, zero external dependencies) as a single durable
// store for milestones, task runs, append-only state/event logs, operator approval inbox items,
// and feature-vs-chore cost economics.
import { DatabaseSync } from "node:sqlite";
import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { randomUUID } from "node:crypto";
import { assertTransition } from "./state-machine.mjs";

const SCHEMA = `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS milestones (
  id TEXT PRIMARY KEY,
  repo TEXT NOT NULL,
  title TEXT NOT NULL,
  goal TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'active',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS runs (
  id TEXT PRIMARY KEY,
  vm TEXT NOT NULL,
  repo TEXT NOT NULL,
  milestone_id TEXT,
  issue_num INTEGER,
  pr_num INTEGER,
  title TEXT NOT NULL DEFAULT '',
  kind TEXT NOT NULL DEFAULT 'feature',
  tier INTEGER NOT NULL DEFAULT 1,
  runner TEXT NOT NULL DEFAULT 'pi-sdk',
  model TEXT NOT NULL DEFAULT '',
  state TEXT NOT NULL DEFAULT 'QUEUED',
  head_sha TEXT NOT NULL DEFAULT '',
  cost_usd REAL NOT NULL DEFAULT 0,
  input_tokens INTEGER NOT NULL DEFAULT 0,
  output_tokens INTEGER NOT NULL DEFAULT 0,
  heal_rounds INTEGER NOT NULL DEFAULT 0,
  review_rounds INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (milestone_id) REFERENCES milestones(id)
);

CREATE TABLE IF NOT EXISTS run_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  run_id TEXT NOT NULL,
  at TEXT NOT NULL,
  type TEXT NOT NULL,
  from_state TEXT,
  to_state TEXT,
  detail_json TEXT NOT NULL DEFAULT '{}',
  FOREIGN KEY (run_id) REFERENCES runs(id)
);

CREATE TABLE IF NOT EXISTS approvals (
  id TEXT PRIMARY KEY,
  run_id TEXT,
  vm TEXT NOT NULL,
  repo TEXT NOT NULL DEFAULT '',
  pr_num INTEGER,
  kind TEXT NOT NULL,
  title TEXT NOT NULL,
  reason TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL DEFAULT 'pending',
  decided_by TEXT,
  created_at TEXT NOT NULL,
  decided_at TEXT,
  FOREIGN KEY (run_id) REFERENCES runs(id)
);

CREATE TABLE IF NOT EXISTS vms (
  vm TEXT PRIMARY KEY,
  repo TEXT NOT NULL DEFAULT '',
  pool TEXT NOT NULL DEFAULT '',
  vcpus INTEGER NOT NULL DEFAULT 0,
  mem_mb INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'online',
  hold_json TEXT NOT NULL DEFAULT '{}',
  load1 REAL NOT NULL DEFAULT 0,
  steal_pct REAL NOT NULL DEFAULT 0,
  disk_pct REAL NOT NULL DEFAULT 0,
  last_heartbeat_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS provider_cooldowns (
  provider TEXT PRIMARY KEY,
  until_iso TEXT NOT NULL,
  reason TEXT NOT NULL DEFAULT '',
  reported_by_vm TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS gh_cache (
  repo TEXT NOT NULL,
  endpoint TEXT NOT NULL,
  etag TEXT NOT NULL DEFAULT '',
  payload_json TEXT NOT NULL,
  fetched_at TEXT NOT NULL,
  PRIMARY KEY (repo, endpoint)
);

CREATE INDEX IF NOT EXISTS idx_runs_state ON runs(state);
CREATE INDEX IF NOT EXISTS idx_runs_milestone ON runs(milestone_id);
CREATE INDEX IF NOT EXISTS idx_events_run ON run_events(run_id, id);
CREATE INDEX IF NOT EXISTS idx_approvals_status ON approvals(status);
`;

export function openFleetDb(dbPath = ":memory:") {
  if (dbPath !== ":memory:") mkdirSync(dirname(dbPath), { recursive: true });
  const db = new DatabaseSync(dbPath);
  db.exec(SCHEMA);

  const now = () => new Date().toISOString();

  return {
    raw: db,
    close() { db.close(); },

    createMilestone({ id = `ms-${randomUUID().slice(0, 8)}`, repo, title, goal = "" }) {
      const ts = now();
      db.prepare("INSERT INTO milestones (id, repo, title, goal, status, created_at, updated_at) VALUES (?, ?, ?, ?, 'active', ?, ?)")
        .run(id, repo, title, goal, ts, ts);
      return this.getMilestone(id);
    },

    getMilestone(id) {
      return db.prepare("SELECT * FROM milestones WHERE id = ?").get(id) || null;
    },

    listMilestones(repo = null) {
      const rows = repo
        ? db.prepare("SELECT * FROM milestones WHERE repo = ? ORDER BY created_at DESC").all(repo)
        : db.prepare("SELECT * FROM milestones ORDER BY created_at DESC").all();
      return rows.map((m) => {
        const counts = db.prepare("SELECT state, COUNT(*) AS n FROM runs WHERE milestone_id = ? GROUP BY state").all(m.id);
        const byState = Object.fromEntries(counts.map((c) => [c.state, c.n]));
        const total = counts.reduce((s, c) => s + c.n, 0);
        const merged = byState.MERGED || 0;
        return { ...m, total_runs: total, merged_runs: merged, by_state: byState };
      });
    },

    createRun({
      id = `run-${randomUUID().slice(0, 8)}`,
      vm,
      repo,
      milestoneId = null,
      issueNum = null,
      prNum = null,
      title = "",
      kind = "feature",
      tier = 1,
      runner = "pi-sdk",
      model = "",
      state = "QUEUED",
    }) {
      const ts = now();
      db.prepare(`INSERT INTO runs (id, vm, repo, milestone_id, issue_num, pr_num, title, kind, tier, runner, model, state, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
        .run(id, vm, repo, milestoneId, issueNum, prNum, title, kind, tier, runner, model, state, ts, ts);
      db.prepare("INSERT INTO run_events (run_id, at, type, from_state, to_state, detail_json) VALUES (?, ?, 'created', NULL, ?, ?)")
        .run(id, ts, state, JSON.stringify({ kind, tier, runner, model }));
      return this.getRun(id);
    },

    getRun(id) {
      return db.prepare("SELECT * FROM runs WHERE id = ?").get(id) || null;
    },

    transitionRun(id, toState, detail = {}) {
      const run = this.getRun(id);
      if (!run) throw new Error(`Run not found: ${id}`);
      assertTransition(run.state, toState);
      const ts = now();
      const healDelta = detail.incrementHeal ? 1 : 0;
      const revDelta = detail.incrementReview ? 1 : 0;
      const headSha = detail.headSha ?? run.head_sha;
      const prNum = detail.prNum ?? run.pr_num;
      db.prepare(`UPDATE runs SET state = ?, head_sha = ?, pr_num = ?, heal_rounds = heal_rounds + ?, review_rounds = review_rounds + ?, updated_at = ? WHERE id = ?`)
        .run(toState, headSha, prNum, healDelta, revDelta, ts, id);
      db.prepare("INSERT INTO run_events (run_id, at, type, from_state, to_state, detail_json) VALUES (?, ?, 'transition', ?, ?, ?)")
        .run(id, ts, run.state, toState, JSON.stringify(detail));
      return this.getRun(id);
    },

    recordUsage(id, { costUsd = 0, inputTokens = 0, outputTokens = 0, model = null } = {}) {
      const ts = now();
      db.prepare(`UPDATE runs SET cost_usd = cost_usd + ?, input_tokens = input_tokens + ?, output_tokens = output_tokens + ?,
        model = COALESCE(?, model), updated_at = ? WHERE id = ?`)
        .run(costUsd, inputTokens, outputTokens, model, ts, id);
      db.prepare("INSERT INTO run_events (run_id, at, type, detail_json) VALUES (?, ?, 'usage', ?)")
        .run(id, ts, JSON.stringify({ costUsd, inputTokens, outputTokens, model }));
      return this.getRun(id);
    },

    getRunEvents(runId, afterId = 0) {
      return db.prepare("SELECT * FROM run_events WHERE run_id = ? AND id > ? ORDER BY id ASC").all(runId, afterId)
        .map((r) => ({ ...r, detail: JSON.parse(r.detail_json || "{}") }));
    },

    createApproval({ id = `apr-${randomUUID().slice(0, 8)}`, runId = null, vm, repo = "", prNum = null, kind = "tier2-merge", title, reason = "" }) {
      const ts = now();
      db.prepare("INSERT INTO approvals (id, run_id, vm, repo, pr_num, kind, title, reason, status, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?)")
        .run(id, runId, vm, repo, prNum, kind, title, reason, ts);
      return db.prepare("SELECT * FROM approvals WHERE id = ?").get(id);
    },

    listPendingApprovals() {
      return db.prepare("SELECT * FROM approvals WHERE status = 'pending' ORDER BY created_at ASC").all();
    },

    decideApproval(id, status, decidedBy = "operator") {
      if (!["approved", "rejected"].includes(status)) throw new Error(`Invalid decision: ${status}`);
      const ts = now();
      db.prepare("UPDATE approvals SET status = ?, decided_by = ?, decided_at = ? WHERE id = ? AND status = 'pending'")
        .run(status, decidedBy, ts, id);
      return db.prepare("SELECT * FROM approvals WHERE id = ?").get(id) || null;
    },

    upsertVmHeartbeat({ vm, repo = "", pool = "", vcpus = 0, memMb = 0, status = "online", hold = null, load1 = 0, stealPct = 0, diskPct = 0 }) {
      const ts = now();
      const holdJson = hold == null ? "" : JSON.stringify(hold);
      db.prepare(`INSERT INTO vms (vm, repo, pool, vcpus, mem_mb, status, hold_json, load1, steal_pct, disk_pct, last_heartbeat_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(vm) DO UPDATE SET
          repo = CASE WHEN excluded.repo != '' THEN excluded.repo ELSE vms.repo END,
          pool = CASE WHEN excluded.pool != '' THEN excluded.pool ELSE vms.pool END,
          vcpus = excluded.vcpus, mem_mb = excluded.mem_mb, status = excluded.status,
          hold_json = CASE WHEN excluded.hold_json != '' THEN excluded.hold_json ELSE vms.hold_json END,
          load1 = excluded.load1, steal_pct = excluded.steal_pct,
          disk_pct = excluded.disk_pct, last_heartbeat_at = excluded.last_heartbeat_at`)
        .run(vm, repo, pool, vcpus, memMb, status, holdJson, load1, stealPct, diskPct, ts);
      return db.prepare("SELECT * FROM vms WHERE vm = ?").get(vm);
    },

    listVms() {
      return db.prepare("SELECT * FROM vms ORDER BY vm ASC").all()
        .map((v) => ({ ...v, hold: JSON.parse(v.hold_json || "{}") }));
    },

    setProviderCooldown({ provider, untilIso, reason = "", reportedByVm = "" }) {
      const ts = now();
      db.prepare(`INSERT INTO provider_cooldowns (provider, until_iso, reason, reported_by_vm, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(provider) DO UPDATE SET
          until_iso = CASE WHEN excluded.until_iso > provider_cooldowns.until_iso THEN excluded.until_iso ELSE provider_cooldowns.until_iso END,
          reason = excluded.reason, reported_by_vm = excluded.reported_by_vm, updated_at = excluded.updated_at`)
        .run(String(provider).toLowerCase(), untilIso, reason, reportedByVm, ts);
      return db.prepare("SELECT * FROM provider_cooldowns WHERE provider = ?").get(String(provider).toLowerCase());
    },

    getActiveCooldowns(atIso = now()) {
      return db.prepare("SELECT * FROM provider_cooldowns WHERE until_iso > ? ORDER BY provider ASC").all(atIso);
    },

    getGhCache(repo, endpoint) {
      const row = db.prepare("SELECT * FROM gh_cache WHERE repo = ? AND endpoint = ?").get(repo, endpoint);
      return row ? { ...row, payload: JSON.parse(row.payload_json) } : null;
    },

    setGhCache(repo, endpoint, etag, payload) {
      const ts = now();
      db.prepare(`INSERT INTO gh_cache (repo, endpoint, etag, payload_json, fetched_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(repo, endpoint) DO UPDATE SET etag = excluded.etag, payload_json = excluded.payload_json, fetched_at = excluded.fetched_at`)
        .run(repo, endpoint, etag || "", JSON.stringify(payload), ts);
    },

    economicsSummary(sinceIso = "1970-01-01T00:00:00.000Z") {
      const byKind = db.prepare(`SELECT kind, COUNT(*) AS runs, SUM(CASE WHEN state='MERGED' THEN 1 ELSE 0 END) AS merged,
        ROUND(SUM(cost_usd), 4) AS cost_usd, SUM(input_tokens + output_tokens) AS tokens
        FROM runs WHERE created_at >= ? GROUP BY kind`).all(sinceIso);
      const byRunner = db.prepare(`SELECT runner, COUNT(*) AS runs, SUM(CASE WHEN state='MERGED' THEN 1 ELSE 0 END) AS merged,
        ROUND(SUM(cost_usd), 4) AS cost_usd
        FROM runs WHERE created_at >= ? GROUP BY runner`).all(sinceIso);
      const totals = db.prepare(`SELECT COUNT(*) AS runs, SUM(CASE WHEN state='MERGED' THEN 1 ELSE 0 END) AS merged,
        ROUND(SUM(cost_usd), 4) AS cost_usd, SUM(input_tokens + output_tokens) AS tokens
        FROM runs WHERE created_at >= ?`).get(sinceIso);
      const feat = byKind.find((x) => x.kind === "feature") || { runs: 0, merged: 0, cost_usd: 0, tokens: 0 };
      const chore = byKind.find((x) => x.kind === "chore") || { runs: 0, merged: 0, cost_usd: 0, tokens: 0 };
      const totalRuns = (feat.runs || 0) + (chore.runs || 0);
      const totalMerged = totals?.merged || 0;
      return {
        since: sinceIso,
        total_runs: totalRuns,
        total_merged: totalMerged,
        total_cost_usd: totals?.cost_usd || 0,
        total_tokens: totals?.tokens || 0,
        cost_per_merged_pr: totalMerged > 0 ? Number(((totals.cost_usd || 0) / totalMerged).toFixed(4)) : null,
        feature_share_pct: totalRuns > 0 ? Math.round((100 * (feat.runs || 0)) / totalRuns) : 100,
        chore_share_pct: totalRuns > 0 ? Math.round((100 * (chore.runs || 0)) / totalRuns) : 0,
        by_kind: byKind,
        by_runner: byRunner,
      };
    },
  };
}
