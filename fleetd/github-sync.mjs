// fleetd/github-sync.mjs — Conditional ETag GitHub API Sync (Fleet v2 Phase 3B).
//
// Centralizes GitHub reads behind SQLite `gh_cache` using HTTP `If-None-Match` ETags.
// 304 Not Modified responses do not count against GitHub's primary rate limit and avoid
// redundant JSON parsing across VMs.

export async function fetchGitHubCached({
  db,
  repo,
  endpoint,
  token = process.env.GITHUB_TOKEN || "",
  apiBase = process.env.FLEET_GH_API_BASE || "https://api.github.com",
  fetchImpl = globalThis.fetch,
} = {}) {
  if (!db || !repo || !endpoint) throw new Error("db, repo, and endpoint are required");
  const cleanEp = endpoint.startsWith("/") ? endpoint : `/${endpoint}`;
  const url = `${apiBase.replace(/\/$/, "")}/repos/${repo}${cleanEp}`;
  const cached = db.getGhCache(repo, cleanEp);

  const headers = {
    accept: "application/vnd.github+json",
    "user-agent": "fleetd-v2",
  };
  if (token) headers.authorization = `Bearer ${token}`;
  if (cached?.etag) headers["if-none-match"] = cached.etag;

  const res = await fetchImpl(url, { headers, signal: AbortSignal.timeout(20000) });
  if (res.status === 304 && cached) {
    return { status: 304, cached: true, etag: cached.etag, data: cached.payload };
  }
  if (!res.ok) {
    throw new Error(`GitHub ${cleanEp} failed: HTTP ${res.status}`);
  }
  const data = await res.json();
  const etag = res.headers?.get?.("etag") || "";
  db.setGhCache(repo, cleanEp, etag, data);
  return { status: res.status, cached: false, etag, data };
}
