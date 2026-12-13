// work.mjs — GET /work: what is in progress on this VM, from GitHub + the lanes (Paul, 2026-12-12: "How do I see
// the work in progress now that beads is off?" and "make sure that there are visible PRs so that we have the
// historic public record").
//
// Three lists, joined on branch / issue number:
//   lanes    every registered lane: role, model, busy, its item (gh#/pr#/bead), worktree branch, commits ahead of
//            main, whether those commits are PUSHED and whether a PR exists for the branch. A lane with commits
//            but no PR is `unpublished`: work nobody outside the VM can see. gh-watch nudges those lanes.
//   prs      every open PR in the repo (fleet's and everyone else's), with draft / review / checks state
//   issues   open `task` / `found` issues that are assigned or have a linked open PR (i.e. claimed)
//   merged   PRs merged in the last 72 h: the public record of what landed
// Cached FLEET_WORK_TTL_S (90 s); GitHub through the exe.dev integration (GH_HOST=github.int.exe.xyz).
import { execFile } from "node:child_process";
import { readFileSync, readdirSync, existsSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";

const HOME = homedir();
const LD = join(HOME, ".fleet", "lanes");
const TTL = Number(process.env.FLEET_WORK_TTL_S || 90) * 1000;
const run = (cmd, args, opts = {}) => new Promise((r) => execFile(cmd, args, { timeout: 45000, maxBuffer: 32 << 20, encoding: "utf8", ...opts,
  env: { ...process.env, GH_HOST: "github.int.exe.xyz", GH_PROMPT_DISABLED: "1", ...(opts.env || {}) } }, (e, o) => r(e ? null : String(o))));
const jparse = (s, d) => { try { return JSON.parse(s); } catch { return d; } };
const read = (f) => { try { return readFileSync(f, "utf8"); } catch { return ""; } };
const confVal = (txt, k) => (txt.match(new RegExp(`^${k}=['"]?([^'"\\n]*)`, "m")) || [])[1] || "";

export function repoSlug() {
  const r = read(join(HOME, ".fleet", "repo")).trim();
  if (r) return r.replace(/^https?:\/\/github\.com\//, "").replace(/\.git$/, "");
  return "";
}

// One summary word for a PR's checks: pass | fail | pending | none
function checks(roll) {
  if (!Array.isArray(roll) || !roll.length) return "none";
  const st = roll.map((c) => (c.conclusion || c.state || c.status || "").toUpperCase());
  if (st.some((s) => ["FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED"].includes(s))) return "fail";
  if (st.some((s) => ["PENDING", "QUEUED", "IN_PROGRESS", "EXPECTED", "WAITING"].includes(s))) return "pending";
  return "pass";
}

async function laneRows(dflt, prByBranch) {
  let files = []; try { files = readdirSync(LD).filter((f) => f.endsWith(".conf")); } catch {}
  return Promise.all(files.map(async (f) => {
    const lane = f.slice(0, -5), conf = read(join(LD, f));
    const st = jparse(read(join(LD, `${lane}.state.json`)), {});
    const wd = confVal(conf, "WORKDIR");
    const row = { lane, role: confVal(conf, "ROLE"), item: confVal(conf, "BEAD"), model: st.model || read(join(LD, `${lane}.model`)).trim(),
      busy: !!st.busy, parked: existsSync(join(LD, `${lane}.stop`)), since: st.since || null, workdir: wd };
    if (!wd || !existsSync(wd)) return { ...row, checkout: "missing" };
    const g = (...a) => run("git", ["-C", wd, ...a], { timeout: 10000 });
    const branch = (await g("rev-parse", "--abbrev-ref", "HEAD"))?.trim() || "";
    row.branch = branch;
    if (!branch || branch === "HEAD" || branch === dflt) return row;
    row.ahead = Number((await g("rev-list", "--count", `origin/${dflt}..HEAD`))?.trim() || 0);
    const up = (await g("rev-parse", "--verify", "-q", `origin/${branch}`))?.trim();
    const head = (await g("rev-parse", "HEAD"))?.trim();
    row.pushed = !!up && (up === head || (await g("merge-base", "--is-ancestor", "HEAD", up)) !== null);
    row.unpushed = up ? Number((await g("rev-list", "--count", `${up}..HEAD`))?.trim() || 0) : row.ahead;
    row.dirty = ((await g("status", "--porcelain", "--untracked-files=no")) || "").trim().split("\n").filter(Boolean).length;
    const pr = prByBranch.get(branch);
    if (pr) row.pr = pr.number;
    if (!row.item && pr) row.item = `pr#${pr.number}`;
    // the gap the public record cares about: commits on this VM that no PR shows
    // publish: none (nothing to show) | current (PR shows every commit) | behind (PR exists, local commits not pushed) | no-pr
    row.publish = !row.ahead ? "none" : !pr ? "no-pr" : row.unpushed > 0 ? "behind" : "current";
    row.unpublished = row.publish === "no-pr" || row.publish === "behind";
    return row;
  }));
}

let cache = { at: 0, val: null, inflight: null };
export async function work(fresh = false) {
  if (!fresh && cache.val && Date.now() - cache.at < TTL) return cache.val;
  if (cache.inflight) return cache.inflight;
  cache.inflight = (async () => {
    const slug = repoSlug();
    const dflt = read(join(HOME, ".fleet", "default-branch")).trim() || "main";
    const since = new Date(Date.now() - 72 * 3600e3).toISOString().slice(0, 10);
    const [prsRaw, issRaw, mergedRaw] = slug ? await Promise.all([
      run("gh", ["pr", "list", "-R", slug, "--state", "open", "--limit", "200", "--json",
        "number,title,isDraft,author,headRefName,updatedAt,createdAt,labels,reviewDecision,statusCheckRollup,url,closingIssuesReferences"]),
      run("gh", ["issue", "list", "-R", slug, "--state", "open", "--limit", "300", "--json", "number,title,assignees,labels,updatedAt,url"]),
      run("gh", ["pr", "list", "-R", slug, "--state", "merged", "--limit", "100", "--search", `merged:>=${since}`, "--json", "number,title,author,mergedAt,headRefName,url"]),
    ]) : [null, null, null];
    const prsJ = jparse(prsRaw, null), issJ = jparse(issRaw, null), mergedJ = jparse(mergedRaw, null);
    const prs = (prsJ || []).map((p) => ({ number: p.number, title: p.title, draft: p.isDraft, author: p.author?.login || "",
      branch: p.headRefName, updated: p.updatedAt, created: p.createdAt, url: p.url, review: p.reviewDecision || "",
      checks: checks(p.statusCheckRollup), labels: (p.labels || []).map((l) => l.name),
      fixes: (p.closingIssuesReferences || []).map((i) => i.number) }));
    const prByBranch = new Map(prs.map((p) => [p.branch, p]));
    const linked = new Map(); for (const p of prs) for (const n of p.fixes) linked.set(n, p.number);
    const issues = (issJ || []).map((i) => ({ number: i.number, title: i.title, url: i.url, updated: i.updatedAt,
      assignees: (i.assignees || []).map((a) => a.login), labels: (i.labels || []).map((l) => l.name), pr: linked.get(i.number) || null }))
      .filter((i) => i.labels.some((l) => l === "task" || l === "found") && (i.assignees.length || i.pr));
    const lanes = await laneRows(dflt, prByBranch);
    // issues a lane names (gh#N) count as claimed even before a PR exists
    for (const l of lanes) { const m = /^gh#(\d+)$/.exec(l.item || ""); if (m) { const i = issues.find((x) => x.number === +m[1]); if (i) i.lane = l.lane; } }
    for (const l of lanes) if (l.pr) { const p = prByBranch.get(l.branch); if (p) p.lane = l.lane; }
    const val = { repo: slug, default_branch: dflt, at: new Date().toISOString(), github_ok: prsJ !== null && issJ !== null,
      lanes, prs, issues, merged: (mergedJ || []).map((p) => ({ number: p.number, title: p.title, author: p.author?.login || "",
        merged: p.mergedAt, url: p.url, branch: p.headRefName })).sort((a, b) => (b.merged || "").localeCompare(a.merged || "")),
      unpublished: lanes.filter((l) => l.unpublished).map((l) => ({ lane: l.lane, branch: l.branch, ahead: l.ahead, unpushed: l.unpushed, pr: l.pr || null, publish: l.publish, busy: l.busy })) };
    cache = { at: Date.now(), val, inflight: null };
    return val;
  })().catch((e) => { cache.inflight = null; return { error: String(e) }; });
  return cache.inflight;
}

if (import.meta.url === `file://${process.argv[1]}`) console.log(JSON.stringify(await work(true), null, 1));
