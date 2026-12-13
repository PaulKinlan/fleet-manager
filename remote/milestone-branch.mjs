// remote/milestone-branch.mjs — Stacked Milestone Feature Branch Helper (Fleet v2 Phase 2B).
//
// When related vertical-slice issues carry a `milestone:<slug>` label (or `milestone/<slug>`),
// slices can stack onto a shared `milestone/<slug>` integration branch rather than landing
// fragmented micro-PRs directly to `main`.
import { execFileSync } from "node:child_process";

const SLUG_RE = /^[a-z0-9][a-z0-9._-]{0,48}$/i;

/**
 * Extract normalized milestone slug from an issue's labels (`milestone:<slug>` or `milestone/<slug>`).
 */
export function extractMilestoneSlug(labels = []) {
  for (const raw of labels) {
    const name = typeof raw === "string" ? raw : raw?.name || "";
    const m = name.match(/^milestone[:/]([a-z0-9][a-z0-9._-]{0,48})$/i);
    if (m && SLUG_RE.test(m[1])) return m[1].toLowerCase();
  }
  return null;
}

/**
 * Resolve the base branch for a new slice worktree: `milestone/<slug>` if labelled, else defaultBranch.
 */
export function resolveBaseBranch(issue, defaultBranch = "main") {
  const slug = extractMilestoneSlug(issue?.labels || []);
  if (!slug) return { baseBranch: defaultBranch, milestoneSlug: null, stacked: false };
  return { baseBranch: `milestone/${slug}`, milestoneSlug: slug, stacked: true };
}

/**
 * Ensure `milestone/<slug>` exists locally (and optionally push to origin) branched off baseRef.
 */
export function ensureMilestoneBranch({ repoDir, slug, baseRef = "main", push = false, execGit = null } = {}) {
  if (!SLUG_RE.test(slug || "")) throw new Error(`Invalid milestone slug: ${slug}`);
  const git = execGit || ((args) => execFileSync("git", ["-C", repoDir, ...args], { encoding: "utf8", timeout: 30e3, stdio: ["ignore", "pipe", "pipe"] }));
  const branch = `milestone/${slug.toLowerCase()}`;
  let exists = false;
  try {
    git(["rev-parse", "--verify", "--quiet", `refs/heads/${branch}`]);
    exists = true;
  } catch {
    try {
      git(["rev-parse", "--verify", "--quiet", `refs/remotes/origin/${branch}`]);
      git(["branch", branch, `origin/${branch}`]);
      exists = true;
    } catch {}
  }
  if (!exists) {
    git(["branch", branch, baseRef]);
  }
  if (push) {
    git(["push", "-u", "origin", branch]);
  }
  return { branch, created: !exists };
}
