#!/usr/bin/env node
// reaper.mjs — kill errant processes on this VM (systemd timer, every 2 min). Deterministic, no LLM.
//
// Agents sometimes leave behind runaway work: tests or tools that run for hours, headless Chrome that
// never exits, busy-loops, memory hogs. Every process tree hanging off a pi lane's tool call (or orphaned
// to init) is a "job". The reaper kills a job when:
//   - runtime        : it has run longer than FLEET_REAP_MAX_MIN (default 120)
//   - browser        : it contains Chrome/Chromium and is older than FLEET_REAP_BROWSER_MIN (45)
//   - orphan-browser : an orphaned Chrome tree older than 5 min (nobody will ever close it)
//   - cpu-hog        : averaged > FLEET_REAP_HOG_CPU % (90) CPU for > FLEET_REAP_HOG_MIN (30) min
//   - count          : one WORKTREE holding more than FLEET_REAP_MAX_PROCS (100) live non-browser
//                      processes for FLEET_REAP_PROCS_MIN (2) min: an unbounded fork/recursion loop, which
//                      idle-waits under the CPU rule, keeps every child young under the age rule and stays
//                      small under the memory rule (fleet-7dwq)
//   - memory         : RSS > FLEET_REAP_MAX_RSS_MB (4000) for the tree AND the VM is above 80% memory
//   - pressure       : the VM is out of memory (>92%) on two runs in a row; the biggest job older than
//                      10 min goes. Load average is NOT used: on exe.dev it is dominated by hypervisor
//                      steal (75-87% measured 2026-10-05), so it killed tiny idle jobs for nothing.
// pi lanes, the supervisor loop, tmux, fleet services, brokers and long-lived dev servers that are
// idle are never touched. After a kill, the owning lane (or coord, for orphans) is told what was killed
// and how to avoid it next time. Every kill is logged to ~/.fleet/reaper.jsonl (watchdog + dashboard).

import { execFile } from "node:child_process";
import { readFileSync, writeFileSync, appendFileSync, existsSync, mkdirSync, readdirSync, readlinkSync } from "node:fs";
import { join } from "node:path";
import { homedir, userInfo, loadavg, cpus, totalmem, freemem } from "node:os";

const HOME = homedir(), ME = userInfo().username, DRY = process.argv.includes("--dry-run");
// fleet-gp8e: the inbox is addressed by PORT, and the port is the ONE thing this tool took from a file under
// HOME (conf.FLEET_INBOX_PORT) rather than from the environment - every other fleet caller reads
// FLEET_INBOX_PORT. So isolating HOME did NOT isolate the target: a fixture HOME has no fleet.conf, the lookup
// fell through, and the post went to 7777, the REAL hub inbox. tests/reaper.test.sh runs this file LIVE (no
// --dry-run) with a fixture HOME whose .fleet/env says FLEET_VM=test-vm, which is where every "[reaper] ... on
// test-vm" notification came from. Two independent guards, either of which is sufficient:
//   1. read the port from the environment first, like every other caller, so a fixture CAN redirect it;
//   2. fail closed when HOME is not this machine's real home, so a fixture CANNOT reach the shared inbox even
// userInfo().homedir comes from the password database and ignores HOME, while os.homedir() (above) follows
// HOME - which is exactly what makes "is this a fixture?" answerable at runtime.
// NOTE: INBOX_PORT is derived BELOW, after `const conf` - reading conf up here is a TDZ ReferenceError that
// takes the whole reaper down (caught by tests/reaper.test.sh immediately).
const REAL_HOME = (() => { try { return userInfo().homedir || ""; } catch { return ""; } })();
const FIXTURE_HOME = REAL_HOME !== "" && HOME !== REAL_HOME;
const conf = {};
for (const f of [join(HOME, "fleet/fleet.conf"), join(HOME, ".fleet/local.conf")]) if (existsSync(f))
  for (const m of readFileSync(f, "utf8").matchAll(/^([A-Z_]+)="?([^"#\n]*?)"?\s*(?:#.*)?$/gm)) conf[m[1]] = m[2].trim();
// fleet-gp8e: read the port from the environment FIRST, like every other fleet caller, so a fixture CAN redirect
// it; then refuse to notify at all if this is a fixture that did NOT redirect (its only target left would be
// the shared inbox). Two guards, either sufficient. Both must sit after `const conf` above.
const DEFAULT_INBOX_PORT = 7777;
const INBOX_PORT = Number(process.env.FLEET_INBOX_PORT ?? conf.FLEET_INBOX_PORT ?? DEFAULT_INBOX_PORT);
const PORT_FROM_ENV = process.env.FLEET_INBOX_PORT !== undefined && process.env.FLEET_INBOX_PORT !== "";
// A fixture may only notify when it aimed the port at something PRIVATE. There are two ways to get that
// wrong: say nothing (the original fleet-gp8e bug - the fallback landed on the shared inbox) or NAME the
// shared port. The second is not hypothetical: probing this very fix with FLEET_INBOX_PORT=7777 delivered a
// real message to the live hub inbox. So a fixture home never reaches the default port, however it arrived.
const NOTIFY_BLOCKED = FIXTURE_HOME && (!PORT_FROM_ENV || INBOX_PORT === DEFAULT_INBOX_PORT);
const N = (k, d) => Number(process.env[k] ?? conf[k] ?? d);
const MAX_MIN = N("FLEET_REAP_MAX_MIN", 120), QUEUE_MAX_MIN = N("FLEET_REAP_QUEUE_MAX_MIN", Math.max(MAX_MIN + 15, 135)), BROWSER_MIN = N("FLEET_REAP_BROWSER_MIN", 45), HOG_CPU = N("FLEET_REAP_HOG_CPU", 90), HOG_MIN = N("FLEET_REAP_HOG_MIN", 30), MAX_RSS_MB = N("FLEET_REAP_MAX_RSS_MB", 4000),
  // fleet-7dwq: PROCESS COUNT PER WORKTREE. Measured 2026-10-12 on agents-factory: a lane's worktree reached
  // 572 live `tools/fast-gate.sh` processes, one new every ~7 s, THE SCRIPT RE-INVOKING ITSELF, while load
  // was 1.9 and 6.5 GB stayed free. Every other rule missed it and would keep missing it: the loop
  // IDLE-WAITS (three sampled processes at 0.0% CPU, wchan do_wait) so `HOG_CPU for HOG_MIN` can never fire;
  // the runaway rule clocks ONE job over MAX_MIN while each child is seconds old; RSS stays small. The first
  // resource it exhausts is the PROCESS TABLE, and COUNT is the one signal this shape cannot hide.
  // Keyed by WORKTREE, not by job tree, for two measured reasons: a loop that re-invokes itself through
  // `setsid`/`nohup` detaches each generation, so per-job counting sees 572 jobs of one process; and the
  // OLDEST process can exit while the loop grows, so any key derived from a process identity would reset the
  // very streak that is supposed to catch it (the same pid-as-identity trap as fleet-5450r).
  // Excluded: BROWSER processes. A legitimate sharded browser gate (fleet-1ojy.1: 4 workers) holds ~100
  // Chrome processes in one worktree, and killing that would destroy the speed work this fleet is doing; the
  // runaway measured here was shell/script recursion. A loop made only of browsers is therefore NOT counted.
  // Not killed on FIRST sight: the count must stay above the limit for PROCS_MIN minutes, so a transient
  // burst of tool processes is not a victim; the first sighting is logged loudly instead.
  PROCS_MAX = N("FLEET_REAP_MAX_PROCS", 100), PROCS_MIN = N("FLEET_REAP_PROCS_MIN", 2),
  // A lane's own long-lived MODEL HOST, spawned by the pi provider (pi-muse-msp spawns `muse serve` per pi
  // process and talks MSP to it for the life of the session). Two measured facts (2026-10-13, on the hub):
  //   * it is a CHILD OF THE LANE PROCESS, which is exactly how this file defines a job root, so without the
  //     exclusion below every muse lane's model host becomes a job — and `running 120 min (limit 120)` then
  //     kills it mid-session, the reaper attributes the kill to a lane, and the lane is told to "avoid" using
  //     its own model. Measured with `--dry-run --list` while a lane ran on muse: the host was listed as a job
  //     (`[?] 1m 5% 224MB .../muse-bin-1.4.7-R6101.1 serve`).
  //   * it is ~90-220 MB and grows with the session, so on a VM that trips the memory-pressure rule it is a
  //     candidate for "largest job" — killing it there frees real memory, which is why this is an EXCLUSION
  //     FROM BEING A JOB UNDER A LIVE LANE and not an entry in PROTECT: a host whose lane has died (ppid 1)
  //     must still be collected, or a SIGKILLed lane leaks its host for ever.
  HELPER_MIN = N("FLEET_REAP_HELPER_MIN", 10);
const PROC_DIR = process.env.FLEET_TEST_PROC_DIR || "/proc";
// fleet-ecpcz: VERIFIED IDENTITY, not substring matching. A real Muse session host runs `muse serve` or
// `muse-bin-<version> serve`. Exemption requires positive identification via /proc/[pid]/exe. If the
// executable cannot be read or resolved, the process is NOT exempt and is reaped like any other job.
const isMuseHost = (p) => {
  if (!/^(?:\S*\/)?(?:muse|muse-bin-[0-9]\S*)\s+serve(?:\s|$)/.test(p.args.trim())) return false;
  if (!/^muse(-bin-[0-9].*)?$/.test(p.comm)) return false;
  try {
    const exe = readlinkSync(`${PROC_DIR}/${p.pid}/exe`);
    return /(?:^|\/)(muse|muse-bin-[0-9]\S*)$/.test(exe);
  } catch {
    return false; // Fail-closed: unreadable exe is NOT exempt
  }
};
const KILL_WAIT_MS = N("FLEET_REAP_KILL_WAIT_MS", 8000);
const VM = (() => { try { return readFileSync(join(HOME, ".fleet/env"), "utf8").match(/FLEET_VM=(\S+)/)[1]; } catch { return "?"; } })();
const STATE = join(HOME, ".fleet/reaper-state.json"), LOG = join(HOME, ".fleet/reaper.jsonl");
mkdirSync(join(HOME, ".fleet"), { recursive: true });

// Long-lived helpers that are never jobs (even when orphaned or children of pi).
const PROTECT = /--session-id|lane-host\.mjs|sdk-host\/host\.mjs|fleet\/bin\/fleet |fleet\/remote\/[a-z-]+\.sh|run-lane\.sh|lanes\.sh|fleet\/inbox\/server\.mjs|fleet\/dashboard\/|watchdog\.mjs|reaper\.mjs|autopilot\.sh|pi-intercom|intercom\/broker|mcp-adapter|tmux|sshd|systemd|sd-pam|dbus|exe-init|exe-scroll|shelley|ssh-agent|dolt sql-server|gpg-agent/;
const BROWSER = /chrome|chromium|headless_shell|headless-shell|chrome_crashpad|msedge|firefox/i;
// fleet-qybl9: fleet-heavy's own processes. A tree that contains one has WAITED for a heavy slot, and the
// tree root's age is therefore queue wait + run - the runaway rules below have to clock the work, not the wait.
// DELIBERATELY STRICTER than the pattern `queued` uses below (which is unchanged): a WAITER is a process whose
// command line RUNS fleet-heavy ('bash bin/fleet-heavy <cmd>', 'bash /home/.../fleet-heavy <cmd>'), whereas a
// WORK process may merely MENTION it (a suite named fleet-heavy.test.sh, a bash -c string containing the word).
// Misreading work as a waiter would exclude it from the work clock and weaken the rule, so the token must end
// at a boundary and cannot be glued to other characters.
const HEAVY_WAITER = /(^|\s)(\S*\/)?fleet-heavy(\s|$)/;
const CRASHPAD = /chrome_crashpad/i;
const isCrashpad = (p) => CRASHPAD.test(p.comm) || CRASHPAD.test(p.args);
const sh = (cmd, args) => new Promise((r) => execFile(cmd, args, { timeout: 20000, maxBuffer: 32 << 20 }, (e, o) => r(e ? "" : String(o))));

const ps = (await sh("ps", ["-eo", "pid=,ppid=,etimes=,pcpu=,rss=,user=,comm=,args="])).split("\n").map((l) => l.trim().match(/^(\d+)\s+(\d+)\s+(\d+)\s+([\d.]+)\s+(\d+)\s+(\S+)\s+(\S+)\s+(.*)$/)).filter(Boolean)
  .map((m) => ({ pid: +m[1], ppid: +m[2], age: +m[3], cpu: +m[4], rss: +m[5], user: m[6], comm: m[7], args: m[8] }));
const byPid = new Map(ps.map((p) => [p.pid, p]));
const kids = new Map(); for (const p of ps) { if (!kids.has(p.ppid)) kids.set(p.ppid, []); kids.get(p.ppid).push(p); }
const subtree = (p) => { const out = [p]; for (const k of kids.get(p.pid) || []) out.push(...subtree(k)); return out; };
// fleet-7dwq: which WORKTREE a process is working in. cwd is the primary signal (readable for our own
// processes); a /worktrees/<name> path in argv is the fallback for a process that chdir'd away (a browser
// helper, a runner that moved to /tmp).
// fleet-br2tv: THE KEY IS THE WORKTREE ROOT AND NOTHING ELSE. `ps` prints the whole command line in `args`
// INCLUDING argv[0], so an unanchored capture of `/...worktrees/<name>` swallowed the command prefix and made
// `bash /wt/x.sh` and `python3 /wt/x.py` two DIFFERENT keys of 55 processes each - a mixed-interpreter fork
// loop walked through a limit of 100, and the state key and the log named a "worktree" that was not one. So
// the argv form matches ONE whole whitespace-delimited token that starts with `/`, while the cwd form stays a
// whole-path match (a cwd may legitimately contain spaces). Both still normalise to the worktree ROOT, so two
// processes in `wt/tools` and `wt/tests` land in one group.
const WT_CWD_RE = /^(.*\/worktrees\/[^/]+)(?:\/|$)/;
const WT_ARG_RE = /(?:^|\s)(\/\S*\/worktrees\/[^/\s]+)(?=\/|\s|$)/;
const worktreeOf = (p) => {
  let cwd = null;
  try { cwd = readlinkSync(`${PROC_DIR}/${p.pid}/cwd`); } catch {}
  const m = WT_CWD_RE.exec(cwd || "") || WT_ARG_RE.exec(p.args);
  return m ? m[1] : null;
};
// fleet-qybl9: WAITING FOR A SLOT IS NOT RUNNING. fleet-heavy occupies ONE process for the whole wait + the
// run (it forks the command as a child with FLEET_HEAVY_HELD=1 and waits), so the waiter's pid is the job's
// parent throughout and its age is wait + work. The child that actually runs the command has the age of the
// slot. Measured: a 1500s-bounded gate queued 15:15, granted the slot 17:17, killed at 17:17:44 for 'running
// 123 min' after 14 SECONDS of work. Returns null when the tree has no waiter, which means the root's age IS
// the job's age and every rule below behaves exactly as before.
const workAgeMin = (tree) => {
  const waiterPids = new Set(tree.filter((p) => HEAVY_WAITER.test(p.args)).map((p) => p.pid));
  if (!waiterPids.size) return null;
  // fleet-qybl9, ROUND TWO (reviewer finding, reproduced by rows 39a/39b): the clock is the process
  // fleet-heavy SPAWNED when it got the slot - NOT every process that is merely 'not a waiter'. Production has
  // a detached gate worker as an ANCESTOR of the waiter: bin/fleet-check:764 starts it at queue time
  // ('setsid nohup bash "$worker_script" ...') and :739 runs 'fleet-heavy timeout ...' inside it. That ancestor
  // carries the queue wait too, so 'everything except the waiters' still read 123 min on a job that had worked
  // 14 seconds, and both the old code and the first version of this fix killed it. Walk DOWN from each waiter
  // instead: what it spawned is the work, whatever its depth.
  const inTree = new Set(tree.map((p) => p.pid));
  const ages = [];
  const walk = (pid) => {
    for (const k of kids.get(pid) || []) {
      if (!inTree.has(k.pid)) continue;                                  // outside this job: not this job's clock
      if (!waiterPids.has(k.pid) && k.age > 0 && k.age < 3e7) ages.push(Math.round(k.age / 60));
      walk(k.pid);                                                       // through nested waiters, to the work
    }
  };
  for (const pid of waiterPids) walk(pid);
  return ages.length ? Math.max(...ages) : 0;   // no descendant yet = still waiting, so no runtime to charge
};

// lane pane pids -> lane name
// lane-host pids -> lane name (headless lanes write <lane>.state.json)
const lanePane = new Map();
try { for (const f of readdirSync(join(HOME, ".fleet/lanes")).filter((x) => x.endsWith(".state.json"))) { try { const st = JSON.parse(readFileSync(join(HOME, ".fleet/lanes", f), "utf8")); if (st.host_pid && st.host !== "sdk") lanePane.set(+st.host_pid, st.lane); } catch {} } } catch {}
// (sdk host: all lanes share one pid, so a job's lane comes from its FLEET_LANE env, which the host sets per lane)
// Live lanes, whichever host runs them: a lane whose state file names a live host pid (fleet-dis: on sdk VMs
// the old pane mapping was empty, so every detached gate looked orphaned and browser gates died at 10 min).
const liveLanes = new Set();
try { for (const f of readdirSync(join(HOME, ".fleet/lanes")).filter((x) => x.endsWith(".state.json"))) { try { const st = JSON.parse(readFileSync(join(HOME, ".fleet/lanes", f), "utf8")); if (st.host_pid) { process.kill(+st.host_pid, 0); liveLanes.add(st.lane); } } catch {} } } catch {}
function laneOf(p) {
  for (let q = p, n = 0; q && n < 60; q = byPid.get(q.ppid), n++) if (lanePane.has(q.pid)) return lanePane.get(q.pid);
  // detached (setsid nohup) jobs lose their ancestry but keep the lane's environment
  try { const m = readFileSync(`/proc/${p.pid}/environ`, "utf8").split("\0").find((e) => e.startsWith("FLEET_LANE=")); if (m) return m.slice(11) || null; } catch {}
  return null;
}
// Job owners: the pi lane processes and pi-subagents background runners. Their children are tool calls/jobs.
// Everything else (Shelley, ssh sessions, Paul's own shells, system services) is out of scope.
const owners = ps.filter((p) => p.user === ME && (/--session-id/.test(p.args) || /pi-subagents/.test(p.args) || /sdk-host\/host\.mjs/.test(p.args)) && !/intercom|mcp-adapter/.test(p.args));
const ownerSet = new Set(owners.map((p) => p.pid));
function otherService(pid) {
  let cg = ""; try { cg = readFileSync(`/proc/${pid}/cgroup`, "utf8"); } catch { return false; }
  const m = cg.match(/system\.slice\/(?:[^/\n]*\.slice\/)?([^/\n]+\.service)/); if (!m) return false;
  return !/^fleet-lane@|^fleet-sdk-host\.service$/.test(m[1]);
}
const roots = [
  ...ps.filter((p) => ownerSet.has(p.ppid) && !ownerSet.has(p.pid) && !PROTECT.test(p.args) && !isMuseHost(p)).map((r) => ({ r, orphan: false })),
  // orphans: my processes re-parented to init / systemd --user (e.g. a `setsid nohup` dev server, a test runner whose shell died)
  // (a process in some OTHER systemd service's cgroup - the inbox, vmui, dashboard, timers - is that service's, not an orphan)
  ...ps.filter((p) => p.user === ME && !PROTECT.test(p.args) && !ownerSet.has(p.pid) && (p.ppid === 1 || /systemd --user/.test(byPid.get(p.ppid)?.args || "")) && !otherService(p.pid))
    .map((r) => ({ r, orphan: true })),
];
const jobs = roots.map(({ r, orphan }) => {
  const tree = subtree(r).filter((p) => p.user === ME && !ownerSet.has(p.pid) && !PROTECT.test(p.args));
  const bound = Math.max(0, ...tree.map((p) => { const m = p.args.match(/(?:^|\/)timeout(?:\s+(?:-k|--kill-after)[= ]\S+|\s+--\S+)*\s+(\d+)(s)?\b/); return m ? +m[1] : 0; }));
  return { root: r, tree, lane: laneOf(r), orphan,
    boundMin: bound ? Math.ceil(bound / 60) + 2 : 0,
    // etimes can read as ~2^32 for a process mid-exit/zombie (fleet-7m3: "68719477 min"): treat as unknown
    ageMin: r.age > 0 && r.age < 3e7 ? Math.round(r.age / 60) : 0,
    // queued behind fleet-heavy's flock = waiting its turn, not a hog (fleet-13q)
    queued: tree.some((p) => /fleet-heavy|flock .*heavy/.test(p.args)) && tree.reduce((s, p) => s + p.cpu, 0) < 5, workAgeMin: workAgeMin(tree), cpu: tree.reduce((s, p) => s + p.cpu, 0), rssMb: Math.round(tree.reduce((s, p) => s + p.rss, 0) / 1024),
    browser: tree.some((p) => BROWSER.test(p.comm) || BROWSER.test(p.args.split(" ")[0])) };
});

const state = existsSync(STATE) ? JSON.parse(readFileSync(STATE, "utf8")) : { pressure: 0 };
state.unreaped = state.unreaped || {};
// Clean up unreaped processes that have disappeared or whose PID was recycled (fleet-ezsf)
for (const [pidStr, info] of Object.entries(state.unreaped)) {
  const p = byPid.get(+pidStr);
  const recycled = p && info.age !== undefined && info.age < 3e7 && p.age < info.age;
  if (!p || recycled) {
    delete state.unreaped[pidStr];
  } else if (p.age < 3e7) {
    info.age = p.age;
  }
}
const isUnreaped = (job) => Boolean(
  state.unreaped &&
  job.tree.length > 0 &&
  job.tree.every((p) => state.unreaped[p.pid])
);

const memPct = N("FLEET_TEST_MEM_PCT", Math.round(100 * (1 - freemem() / totalmem()))), load = loadavg()[0], ncpu = cpus().length;
const pressured = memPct > 92;
state.pressure = pressured ? (state.pressure || 0) + 1 : 0;

// Active browsers on the VM: actual browsers (not crashpad helpers)
const activeBrowsers = ps.filter((p) => p.user === ME && !isCrashpad(p) && (BROWSER.test(p.comm) || BROWSER.test(p.args.split(" ")[0])));

const victims = [];
const busyKeys = new Set();   // every process IDENTITY above the busy threshold in ANY tree this run (fleet-7wiie/5450r)
// fleet-5450r: a PID is a LOCATION, not an IDENTITY - so every streak key carries the process START TIME,
// which the kernel never reuses for that pid (the full note is below). Hoisted out of the per-job loop so the
// worktree streak can key on process identity too.
const nowMs = Date.now();
const startId = (p) => {
  try { return readFileSync(`/proc/${p.pid}/stat`, "utf8").split(") ")[1].split(" ")[19]; } catch {}
  return `etimes:${p.age}`;
};
const keyOf = (p) => `${p.pid}:${startId(p)}`;

// fleet-7dwq: group every in-scope process by the worktree it runs in, and treat a worktree over PROCS_MAX
// as ONE victim holding all of its processes (the per-job loop below cannot: 572 detached one-process jobs
// would be 572 victims, each paying its own KILL_WAIT_MS).
const procsGroups = new Map(), aboveLimit = new Set(), groupVictims = [], claimed = new Set();
for (const p of ps) {
  if (p.user !== ME || ownerSet.has(p.pid) || PROTECT.test(p.args)) continue;
  if (BROWSER.test(p.comm) || BROWSER.test(p.args.split(" ")[0])) continue;   // browsers are never counted
  // Group by worktree, or by cwd / ppid if not in a worktree (catches non-worktree fork loops e.g. ~/journal, subagents)
  let cwd = null;
  try { cwd = readlinkSync(`${PROC_DIR}/${p.pid}/cwd`); } catch {}
  const wt = worktreeOf(p) || cwd || `ppid:${p.ppid}`;
  if (!procsGroups.has(wt)) procsGroups.set(wt, []);
  procsGroups.get(wt).push(p);
}
state.procs = state.procs || {};
for (const [wt, list] of procsGroups) {
  const n = list.length;
  if (n <= PROCS_MAX) continue;
  aboveLimit.add(wt);
  const since = state.procs[wt]?.since ?? nowMs;
  state.procs[wt] = { since, count: n };
  const overMin = Math.round((nowMs - since) / 60000);
  if (overMin < PROCS_MIN) {
    console.log(`  WARN ${n} live processes in ${wt} (limit ${PROCS_MAX}), ${overMin} min above the limit (kills at ${PROCS_MIN} min): ${list[0].args.slice(0, 100)}`);
    continue;
  }
  const oldest = list.reduce((a, b) => (b.age > a.age ? b : a));
  // Same rule as every other kill: a group already killed and unreapable is not re-alerted every 2 minutes.
  if (list.every((p) => state.unreaped[p.pid])) continue;
  const lane = laneOf(oldest);
  const g = { root: oldest, tree: list, lane, orphan: !lane && !ownerSet.has(oldest.ppid),
    ageMin: oldest.age > 0 && oldest.age < 3e7 ? Math.round(oldest.age / 60) : 0, workAgeMin: null, boundMin: 0,
    cpu: list.reduce((s, p) => s + p.cpu, 0), rssMb: Math.round(list.reduce((s, p) => s + p.rss, 0) / 1024),
    browser: false, queued: false, worktree: wt };
  for (const p of list) claimed.add(p.pid);
  groupVictims.push({ j: g, why: `${n} live processes in one worktree (limit ${PROCS_MAX}) - an unbounded fork/recursion loop in ${wt}, ${overMin} min above the limit` });
}
// These worktree victims are NEVER suppressed by the queue/bound rules below: a loop that re-invokes itself
// re-arms `timeout` on every generation, so a bound on it is not a bound.
victims.push(...groupVictims);
for (const j of jobs) {
  if (claimed.has(j.root.pid)) continue;   // this job's processes are already one worktree-count victim
  let why = null;
  if (j.orphan && j.lane && liveLanes.has(j.lane)) j.orphan = false; // detached by its lane on purpose (setsid gate)

  // Unreapable processes (e.g. PID-namespace init / zombies already killed) have already been
  // reported and cannot be reaped by external signals; don't re-alert or re-kill (fleet-ezsf).
  if (isUnreaped(j)) continue;

  const crashpad = isCrashpad(j.root);
  if (crashpad) {
    // A chrome_crashpad_handler helper has PPID 1 and its own PGID/SID by design (fleet-9agp).
    // It is an active helper while its parent browser is alive, and an orphan once the browser exits.
    const dbMatch = j.root.args.match(/--database=([^\s]+)/);
    const dbPath = dbMatch ? dbMatch[1] : null;

    const activeBrowser = activeBrowsers.find((b) => {
      // 1. Same lane and close startup lifetime overlap
      if (j.lane && laneOf(b) && j.lane === laneOf(b) && Math.abs(j.root.age - b.age) <= 60) return true;
      // 2. Matching user-data-dir or database path
      if (dbPath && (b.args.includes(dbPath) || (b.args.includes("--user-data-dir=") && dbPath.includes(b.args.match(/--user-data-dir=([^\s]+)/)?.[1] || "___")))) return true;
      // 3. Close startup lifetime overlap: spawned within 60s of the browser's launch
      if (Math.abs(j.root.age - b.age) <= 60) return true;
      return false;
    });

    if (activeBrowser) {
      j.orphan = false;
      j.lane = j.lane || laneOf(activeBrowser);
      const bJob = jobs.find((job) => job.tree.some((p) => p.pid === activeBrowser.pid));
      if (bJob && bJob.boundMin) j.boundMin = Math.max(j.boundMin || 0, bJob.boundMin);
    }
  }

  const busyProcs = j.tree.filter((p) => p.cpu > (HOG_CPU / 2));
  // fleet-7wiie: BUSY TIME, NOT LIFETIME. busyAgeMin used to be the process's AGE (ps etimes), so a long-lived
  // process that spiked above the CPU threshold ONCE was killed on that first sighting and the notice claimed it
  // had been a hog for 30+ minutes - a duration nobody measured. busySince is the timestamp the current hot
  // streak began, kept in the reaper's own state across samples: a first sighting starts the clock at NOW, so
  // nothing is killed on first sight, and a process that cools below the busy threshold is forgotten and starts
  // again. The file already knew this: the queue exclusion above says a long elapsed time is not a long busy
  // time, and the pi-lane rule (:286) already requires TWO consecutive hot runs. This is that same measure,
  // applied to the rule that kills jobs.
  // fleet-5450r: THE KEY NEEDS A COMPONENT THE KERNEL DOES NOT REUSE, because A PID IS A LOCATION, NOT AN
  // IDENTITY. When the kernel recycles a number the new process arrives as the SAME key while the old entry is
  // still present, inherits a hot streak it never earned, and is killed on first sight. Pruning departed pids is
  // necessary and cannot see this: the key was never absent. So the key is the process's START TIME, which the
  // reviewer's case cannot fake. Same root cause as the shared sdk-host pid and as k1fu's stale .who pid: a pid
  // used as an identity. THREE TIMES IN ONE NIGHT.
  // Production reads the kernel's own starttime (/proc/<pid>/stat field 22) - exact and never reused for that
  // pid. A synthetic fixture pid has no /proc entry, so we fall back to the etimes that row was given; that is
  // stable within a fixture and would drift in production, which is HARMLESS BY CONSTRUCTION: a drifted key only
  // starts a NEW streak, so the fallback can only make the reaper more conservative, never quicker to kill.
  state.busy = state.busy || {};
  for (const p of busyProcs) { const k = keyOf(p); if (!state.busy[k]) state.busy[k] = { since: nowMs }; }
  const busyMin = busyProcs.length
    ? Math.max(...busyProcs.map((p) => { const k = keyOf(p); return Math.round((nowMs - (state.busy[k]?.since ?? nowMs)) / 60000); }))
    : 0;
  for (const p of busyProcs) busyKeys.add(keyOf(p));
  // fleet-qybl9: THE AGE THE RUNAWAY RULES USE. A job that went through fleet-heavy's queue is charged for
  // its WORK, not for the time it spent waiting (j.workAgeMin); any other tree keeps the root's age. The
  // same value is what the reason quotes, so the number in the message is the number that decided the kill.
  const ageMin = j.workAgeMin === null ? j.ageMin : j.workAgeMin;

  if (j.orphan && j.browser && j.ageMin >= 10) why = `orphaned browser (${j.ageMin} min, nobody will close it)`;
  // A STRANDED MODEL HOST, collected unconditionally: the lane that owned it is gone (that is what orphan means),
  // nothing will ever talk to it again, and the rule below deliberately exempts low-CPU orphans from the age
  // limit — so without this line a SIGKILLed lane's `muse serve` sits at ~200 MB for ever, one per crash.
  else if (j.orphan && isMuseHost(j.root) && j.ageMin >= HELPER_MIN) why = `stranded model host for a lane that is gone (${j.ageMin} min, ${j.rssMb} MB, nobody will close it)`;
  else if (j.browser && j.ageMin >= BROWSER_MIN) why = `browser running ${j.ageMin} min (limit ${BROWSER_MIN})`;
  else if (j.rssMb > MAX_RSS_MB && memPct > 80) why = `using ${j.rssMb} MB RAM (limit ${MAX_RSS_MB})`;
  else if (ageMin >= MAX_MIN && (!j.orphan || j.cpu > 5 || (j.queued && j.ageMin >= QUEUE_MAX_MIN))) why = `running ${ageMin} min (limit ${MAX_MIN})`;
  else if (j.cpu > HOG_CPU && (j.orphan ? j.ageMin >= HOG_MIN : busyMin >= HOG_MIN)) why = `${j.orphan ? "orphaned" : "runaway"} busy process at ${Math.round(j.cpu)}% CPU (process age ${j.ageMin} min${j.orphan ? "" : `, measured busy ${busyMin} min`})`;
  // fleet-d9lw: queued exemption is bounded by QUEUE_MAX_MIN. A legitimate queued waiter waits for minutes,
  // not forever; a wedged loop sitting at <5% CPU in fleet-heavy must not cancel the kill reason indefinitely.
  if (why && j.queued && !j.browser && j.ageMin < QUEUE_MAX_MIN) why = null;   // waiting in the fleet-heavy queue: leave it
  if (why && j.boundMin && ageMin < j.boundMin && !why.startsWith("using")) why = null;   // within its own declared bound
  if (why) victims.push({ j, why });
}
if (state.pressure >= 2 && !victims.length) {
  // only a job that actually HOLDS memory can relieve memory pressure (fleet-13q killed a 10 MB job)
  const big = jobs.filter((j) => j.ageMin >= 10 && !j.queued && j.rssMb >= 300 && !isUnreaped(j)).sort((a, b) => (b.rssMb + b.cpu * 20) - (a.rssMb + a.cpu * 20))[0];
  if (big) victims.push({ j: big, why: `VM out of memory (${memPct}% used on two checks); largest job (${big.rssMb} MB, ${Math.round(big.cpu)}% CPU)` });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
async function kill(j) {
  const pids = j.tree.map((p) => p.pid).reverse();
  for (const pid of pids) { try { process.kill(pid, "SIGTERM"); } catch {} }
  await sleep(KILL_WAIT_MS);
  for (const pid of pids) if (alive(pid)) { try { process.kill(pid, "SIGKILL"); } catch {} }
  return pids.filter(alive);
}
const cmdOf = (j) => j.root.args.slice(0, 160);
async function tell(lane, text) {
  if (NOTIFY_BLOCKED) {
    process.stderr.write(`reaper: not notifying ${lane}: HOME ${HOME} is not this machine's real home ${REAL_HOME}, so this is a fixture run, and it did not set FLEET_INBOX_PORT, so the only target left is the shared inbox on ${INBOX_PORT}. Set FLEET_INBOX_PORT to a private port to test delivery.\n`);
    return;
  }
  try {
    await fetch(`http://localhost:${INBOX_PORT}/msg`, { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ to: lane, from_lane: "reaper", text }), signal: AbortSignal.timeout(15000) });
  } catch {}
}
const ADVICE = "How to avoid this:\n- Put `timeout <N>` on every command and keep it realistic.\n- Run suites, builds and browsers through `fleet-heavy`.\n- Always close browsers and kill dev servers in a finally/trap (`trap 'kill 0' EXIT`).\n- Don't start watchers or servers you won't stop.\n- If a test legitimately needs longer, say so on the bead and split it up rather than letting it run unbounded.";

const killed = [];
for (const { j, why } of victims) {
  const rec = { at: new Date().toISOString(), vm: VM, lane: j.lane, orphan: j.orphan, why, cmd: cmdOf(j), pids: j.tree.length, age_min: j.ageMin, cpu: Math.round(j.cpu), rss_mb: j.rssMb, dry: DRY };
  if (!DRY) {
    const unkilled = await kill(j);
    if (unkilled.length > 0) {
      for (const p of unkilled) {
        state.unreaped[p] = {
          firstKilledAt: Date.now(),
          age: byPid.get(p)?.age ?? j.root.age,
          why,
          cmd: rec.cmd,
        };
      }
      rec.unreaped_pids = unkilled;
    }
  }
  appendFileSync(LOG, JSON.stringify(rec) + "\n"); killed.push(rec);
  if (!DRY) await tell(j.lane || "coord",
    `[reaper] I killed a runaway process ${j.lane ? "that one of your tool calls started" : "that no lane owns any more (orphaned)"} on ${VM}: \`${rec.cmd}\`.\nReason: ${why}. It was ${j.tree.length} process(es), ${j.ageMin} min old, ${rec.cpu}% CPU, ${rec.rss_mb} MB.\n` +
    `If you were waiting on it, it won't finish. Re-run it bounded, or rethink the approach. Then record what you changed in your process on the relevant bead. ${j.lane ? "" : "As coord, find which lane or sub-agent started it and make sure it learns from this."}\n${ADVICE}`);
}
// Spinning pi lanes: a lane process burning >= 90% CPU for two consecutive runs while idle -> restart it.
const HZ = 100; state.cpu = state.cpu || {};
for (const o of owners.filter((p) => /--session-id/.test(p.args) && !/sdk-host/.test(p.args))) {
  let ticks = null; try { const f = readFileSync(`/proc/${o.pid}/stat`, "utf8").split(") ")[1].split(" "); ticks = +f[11] + +f[12]; } catch {}
  const prev = state.cpu[o.pid]; state.cpu[o.pid] = { ticks, at: Date.now(), hot: 0 };
  if (!prev || ticks === null) continue;
  const pct = 100 * ((ticks - prev.ticks) / HZ) / ((Date.now() - prev.at) / 1000);
  state.cpu[o.pid].hot = pct >= 90 ? (prev.hot || 0) + 1 : 0;
  const lane = laneOf(o);
  if (state.cpu[o.pid].hot >= 2 && lane) {
    const rec = { at: new Date().toISOString(), vm: VM, lane, why: `pi lane process spinning at ${Math.round(pct)}% CPU for 2 runs`, cmd: "pi (lane)", restart: true, dry: DRY };
    appendFileSync(LOG, JSON.stringify(rec) + "\n"); killed.push(rec); state.cpu[o.pid].hot = 0;
    if (!DRY) await new Promise((r) => execFile("bash", [join(HOME, "fleet/remote/lanes.sh"), "restart", lane, "reaper: your pi process was spinning at ~100% CPU (huge context or a render loop); restarted. Keep tool output small (use head/tail, write big output to files) and compact if your context is very large."], { timeout: 60000 }, () => r()));
  }
}
for (const pid of Object.keys(state.cpu)) if (!byPid.has(+pid)) delete state.cpu[pid];
for (const k of Object.keys(state.busy || {})) if (!busyKeys.has(k)) delete state.busy[k];   // key = pid:start, so a recycled pid is a different process
// A worktree that is no longer over the limit is forgotten, so the streak can never be inherited by a later
// burst in the same path - the same "an absent key must not be treated as evidence" rule as state.busy.
for (const wt of Object.keys(state.procs || {})) if (!aboveLimit.has(wt)) delete state.procs[wt];
writeFileSync(STATE, JSON.stringify(state));
console.log(`reaper: ${jobs.length} job(s), ${killed.length} ${DRY ? "would be " : ""}killed; mem ${memPct}% load ${load.toFixed(1)}/${ncpu}`);
if (DRY || process.argv.includes("--list")) for (const j of jobs) {
  const un = isUnreaped(j);
  const tag = un ? "unreaped" : (j.lane || (j.orphan ? "orphan" : "?"));
  console.log(`  [${tag}] ${j.ageMin}m ${Math.round(j.cpu)}% ${j.rssMb}MB ${j.browser ? "BROWSER " : ""}${cmdOf(j).slice(0, 110)}${un ? " (killed, unreapable)" : ""}`);
}
for (const k of killed) console.log(`  KILL ${k.why}: ${k.cmd.slice(0, 100)}`);
