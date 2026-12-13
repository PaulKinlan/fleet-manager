#!/usr/bin/env node
// fleetd/worker.mjs — Unified Per-VM Worker Supervisor Daemon (Fleet v2 Phase 3B).
//
// Consolidates per-VM periodic loops into one lightweight Node process:
//   - 30s heartbeat push to hub (/api/heartbeat) with CPU load, memory %, disk %, and hold state
//   - Fleet-wide provider cooldown sync (pushes local 429 horizons to hub, merges hub cooldowns locally)
//   - Serialized 2-min dispatch + reaper ticks and hourly housekeeping (no overlapping cron races)
import { execFile } from "node:child_process";
import { readFileSync, writeFileSync, existsSync, renameSync } from "node:fs";
import { join } from "node:path";
import { homedir, hostname, loadavg, cpus, totalmem, freemem } from "node:os";

const HOME = homedir();
const FD = join(HOME, ".fleet");
const FLEET = join(HOME, "fleet");
const CD_FILE = join(FD, "model-cooldown.json");

const rd = (p, d = "") => { try { return readFileSync(p, "utf8").trim(); } catch { return d; } };
const jr = (p, d = null) => { try { return JSON.parse(readFileSync(p, "utf8")); } catch { return d; } };

export function collectHostTelemetry(opts = {}) {
  const vm = opts.vm || process.env.FLEET_VM || rd(join(FD, "project")) || hostname().split(".")[0];
  const repo = opts.repo || rd(join(FD, "repo"));
  const hold = jr(join(FD, "hold"), { mode: "off" }) || { mode: "off" };
  const total = totalmem() || 1;
  const memPct = Math.round(100 * (1 - freemem() / total));
  return {
    vm,
    repo,
    vcpus: cpus().length,
    memMb: Math.round(total / (1024 * 1024)),
    memPct,
    load1: Number((loadavg()[0] || 0).toFixed(2)),
    status: "online",
    hold,
    at: new Date().toISOString(),
  };
}

/**
 * Merge local ~/.fleet/model-cooldown.json with hub-wide active cooldowns so every VM immediately
 * learns when another VM hits a provider quota horizon.
 */
export async function syncCooldowns({
  vm,
  cooldownPath = CD_FILE,
  fetchHub,
  nowMs = Date.now(),
} = {}) {
  const local = jr(cooldownPath, {}) || {};
  const activeLocal = {};
  for (const [prov, untilIso] of Object.entries(local)) {
    if (Date.parse(untilIso) > nowMs) activeLocal[prov] = untilIso;
  }

  let hubList = [];
  try {
    if (Object.keys(activeLocal).length) {
      await fetchHub("/api/cooldowns", { vm, cooldowns: activeLocal });
    }
    const r = await fetchHub("/api/cooldowns");
    hubList = Array.isArray(r?.cooldowns) ? r.cooldowns : [];
  } catch {
    return { merged: activeLocal, synced: false };
  }

  const merged = { ...activeLocal };
  for (const row of hubList) {
    if (!row?.provider || !row?.until_iso) continue;
    if (Date.parse(row.until_iso) <= nowMs) continue;
    if (!merged[row.provider] || row.until_iso > merged[row.provider]) {
      merged[row.provider] = row.until_iso;
    }
  }
  try {
    writeFileSync(cooldownPath + ".tmp", JSON.stringify(merged, null, 2));
    renameSync(cooldownPath + ".tmp", cooldownPath);
  } catch {}
  return { merged, synced: true };
}

function runSub(cmd, args, timeout = 120000) {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout, maxBuffer: 8 << 20 }, (err, out, se) => {
      resolve({ ok: !err, out: String(out || ""), err: String(se || err || "") });
    });
  });
}

// Daemon entrypoint
if (import.meta.url === `file://${process.argv[1]}`) {
  const HUB = process.env.FLEET_HUB || "fleet-manager";
  const VM = process.env.FLEET_VM || rd(join(FD, "project")) || hostname().split(".")[0];
  const DASH_PORT = Number(process.env.FLEET_DASHBOARD_PORT || 8000);
  const hubBase = VM === HUB ? `http://127.0.0.1:${DASH_PORT}` : `https://${HUB}.exe.xyz`;

  const fetchHub = async (path, body = null) => {
    const headers = {};
    const tokFile = join(FD, "tokens", HUB);
    if (VM !== HUB && existsSync(tokFile)) headers["X-Exedev-Authorization"] = `Bearer ${rd(tokFile)}`;
    const init = { signal: AbortSignal.timeout(15000), headers };
    if (body) { init.method = "POST"; init.body = JSON.stringify(body); headers["content-type"] = "application/json"; }
    const r = await fetch(hubBase + path, init);
    if (!r.ok) throw new Error(`hub ${path}: HTTP ${r.status}`);
    return r.json();
  };

  let busyTick = false;
  const heartbeat = async () => {
    try {
      await fetchHub("/api/heartbeat", collectHostTelemetry({ vm: VM }));
      await syncCooldowns({ vm: VM, fetchHub });
    } catch (err) { console.error("heartbeat failed:", err.message); }
  };
  const workTick = async () => {
    if (busyTick) return;
    busyTick = true;
    try {
      if (process.env.FLEET_MODE === "lean" && existsSync(join(FLEET, "remote/dispatch.sh"))) {
        await runSub("bash", [join(FLEET, "remote/dispatch.sh")], 240000);
      }
      if (existsSync(join(FLEET, "remote/reaper.mjs"))) {
        await runSub(process.execPath, [join(FLEET, "remote/reaper.mjs")], 60000);
      }
    } finally {
      busyTick = false;
    }
  };
  const hourlyTick = async () => {
    if (existsSync(join(FLEET, "remote/prune-landed.sh"))) await runSub("bash", [join(FLEET, "remote/prune-landed.sh")], 120000);
    if (existsSync(join(FLEET, "bin/fleet-tmp-clean"))) await runSub("bash", [join(FLEET, "bin/fleet-tmp-clean")], 120000);
  };

  console.log(`fleet-worker ${VM} started (hub=${HUB})`);
  heartbeat();
  setInterval(heartbeat, 30e3);
  // Leave scheduling to systemd unless the operator has retired the legacy timers.
  if (process.env.FLEET_WORKER_SCHEDULE === "1") {
    setInterval(workTick, 120e3);
    setInterval(hourlyTick, 3600e3);
  }
}
