# Host profile: Cloudflare Workers / Pages

> **Provenance warning, read first.** As of **2026-10-11** this fleet has **no measured Cloudflare
> source**: a search of `~/fleet` for `cloudflare|wrangler|workerd` returns exactly two files, and both are
> the *secrets registry* (`dashboard/secrets.mjs`, `dashboard/index.html`) — nothing about how a Worker is
> built, deployed, rolled back or limited. Every platform claim in this file is therefore tagged
> `[platform-docs, unverified in this fleet]`, and the first project scaffolded onto this host **must run
> §Lane checks against a real deploy, record the answers in an ADR in its own repo, and replace the tags**.
> Until then, treat the yaml values below as a starting point, not as facts.

```yaml
id: cloudflare
runtime: a V8 isolate (workerd) at the edge; Web APIs (fetch, Request/Response, streams, WebCrypto) and Cloudflare bindings (KV, R2, D1, Queues, Durable Objects); Node builtins only through the nodejs_compat flag
dev: npx wrangler dev
build: npx wrangler deploy --dry-run --outdir dist
static: npx prettier --check . && npx eslint .
test_runner: npx vitest run
test: npx vitest run
deploy: npx wrangler deploy - production deploy is PAUL ONLY and runs from the pipeline, never from a lane (see What actually bites)
preview: npx wrangler versions upload produces a preview URL; keep it OFF for every ref except the default branch and pull_request (see What actually bites)
rollback: npx wrangler rollback - verify at the first deploy that it returns the PREVIOUS version, not the current one
ci: GitHub Actions, .github/workflows/check.yml, on push to the default branch and on pull_request - never on every ref
secrets: fleet env set CLOUDFLARE_API_TOKEN=... --scope <project> puts the token on the VM in ~/.fleet/env; wrangler secret put NAME sets the RUNTIME secret the Worker reads - these are two different things and both must happen
limits: CPU time per request is capped (measure yours), subrequests per request are capped, and the worker bundle has a size ceiling that differs by plan - all three are unverified here and must be measured before anything relies on them
checks: npx wrangler versions list and curl -fsS https://<project>.<your-workers-subdomain>.workers.dev/ comparing the served body against the deployed version id
reporting: the reporting contract is src/obs (CSP, Reporting-Endpoints, the CSP report-to and report-uri directives, the collector at OBS_REPORT_SINK and the private admin view); delivery defaults to report-uri because report-to is MEASURED on this fleet to defer to the batched Reporting API and deliver nothing - on Workers that has NOT been re-measured, and Reporting-Endpoints/NEL are [platform-docs, unverified in this fleet] here; NEL needs an https sink and is off by default; the admin view is disabled unless OBS_ADMIN_TOKEN is set
skills: modern-web-guidance
verified: unverified - no lane in this fleet has run a Cloudflare deploy as of 2026-10-11; the yaml values above are the starting hypothesis and the first project on this host replaces this line with a date and a bead id
```

## What actually bites

**This is a `package.json` repo, and the fleet auto-detects the WRONG gate for it.** `[fleet:
bin/fleet-check]` — if `~/.fleet/check.conf` has no `CHECK_CMD`, `fleet-check` looks for
`package.json` and sets `CHECK_CMD="npm test"`, or **`npm run build && npm test`** when `package.json`
also has a `scripts.build`. It **never auto-detects a fast gate**: `CHECK_FAST_CMD` only ever comes from
`~/.fleet/check.conf`. So a `package.json` project with no `check.conf` is born with exactly the defect
`docs/speed.md` R3 forbids — a full gate, no fast tier. The scaffold writes `check.conf` for this reason;
a project that removes it has re-created the defect.

**And that auto-detected full gate builds twice.** `[fleet: docs/speed.md, R8]` — *"a gate command that
runs the build twice (fast tier and full tier) pays it twice per change."* `npm run build && npm test`
where `npm test` also builds is the shape to look for. Say which step costs what, in the measurement.

**Never `npm ci` in a worktree.** `[fleet: roles/common.md]` — run `fleet-deps`, which hard-links
`node_modules` from a per-VM store keyed by the lockfile (seconds instead of minutes), and re-run it after
any change to `package.json`/the lockfile. `fleet-check` runs it for you.

**Node is not where you think it is.** `[fleet: remote/provision.sh]` — node lives under `~/.nvm` and
`provision.sh` maintains `/usr/bin/node` as a symlink to the pinned copy, *even if a divergent file already
exists*, because sandboxed gates only see system paths. A gate that hand-installs a node breaks every
sandboxed factory station on that VM (this happened on voicebox).

**The build trigger is the cost centre, not the build.** `[fleet: roles/lessons.md, "Every ref push
triggers a build"]` — measured 2026-10-06: *"13+ builds in two hours, 11 from non-default pushes, nine
`__dolt_remote_info__` Dolt-refs (~69% of load)"*, and the recorded fix is *"prefer a config-side fix over
a plan upgrade"*. Workers Builds and Pages both build on ref events. Scope the trigger.

**The token goes on the VM; the secret goes in the Worker. They are different.** `[fleet:
dashboard/secrets.mjs; dashboard/index.html]` — the fleet's secrets registry records
`CLOUDFLARE_API_TOKEN` for *"wrangler (Cloudflare Workers, Pages, R2)"*, values are write-only on the hub,
and they reach a VM in `~/.fleet/env`. That authorises **wrangler**; it does not put anything in the
Worker's runtime environment (`wrangler secret put` does that). Also: *"a token is a fact about a VM, not a
promise"* — it counts as present only when that VM reports it in `~/.fleet/env`, and **a running lane keeps
the environment it started with**, so restart the lanes that need a new token.

**A deploy is not a push.** `[fleet: roles/lessons.md, "Landed is not served; check served bytes";
"A dependency fix must reach the deploy"]` — a fix that landed on the default branch can be pinned in a
stale deployed version; when told a fix landed, *ask where it runs*. Compare the served body against the
deployed version id, not against a build status.

**Only Paul authorises a production deploy.** `[fleet: roles/lessons.md, "Hub cannot authorise production
changes"; roles/hub.md, "Trust boundary"]` — a `wrangler deploy` credential in every lane's hands is the
decision to revisit with Paul, not one to take.

**Name every script as it must be typed.** `[fleet: roles/lessons.md, "Name runnable tasks as they must be
typed"]` — prose that says `wrangler deploy` when CI runs `npx wrangler deploy` (or `npm run deploy`) is how
a lane "verifies" something nobody will run.

**Verify by driving it.** `[fleet: roles/lessons.md, "Existence is not function"; "A repair that reports
success is only a claim"]` — a deploy that reported success and a Worker that is not serving the new code
are the same event from the outside. `curl` it.

## Lane checks

Run these on the project VM after a deploy, and record what they return — this is also the measurement that
retires the `unverified` tag on this profile.

```bash
# 1. the two gates exist and the fast one is the smaller one (docs/speed.md R2/R3)
grep -c CHECK_FAST_CMD ~/.fleet/check.conf
bash tools/fast-gate.sh --list

# 2. the fast gate is honest about what it did not cover (fleet-1n0z)
fleet-check --fast && jq -c '{suites,unmapped,omitted}' \
  ~/.fleet/checks/$(git rev-parse 'HEAD^{tree}').fast.json

# 3. the token is actually on THIS vm (not "the hub pushed it")
grep -c '^CLOUDFLARE_API_TOKEN=' ~/.fleet/env

# 4. the deployed artefact is live and is THIS version
npx wrangler versions list          # the version id the pipeline recorded
curl -fsS https://<project>.<subdomain>.workers.dev/health | jq -r .version.commit
# `/health` is at the ROOT. Cloudflare Pages provides CF_PAGES_COMMIT_SHA, which the route reports as
# `commitSource: "deployment"`; set GIT_SHA=<sha> when the pipeline knows a revision the platform does not.
```

## How to add or change this profile

1. Every statement gets `[fleet: ...]` or `[platform-docs, unverified in this fleet]`. No third option —
   and a claim you personally never ran does not become `[fleet: ...]` by being written twice.
2. Re-run `bash tests/project-template.test.sh`.
3. When a check above returns a real number, replace the tag with `[fleet: <bead>]` **and** update
   `verified:` with the date. That is the only way a platform claim becomes trusted here.
4. Changing the yaml block changes every *future* scaffold, not an existing project's `AGENTS.md`. Existing
   projects get a bead with the diff.

## Sources

- `dashboard/secrets.mjs` — the CLI/secret catalogue: `CLOUDFLARE_API_TOKEN` for *"wrangler (Cloudflare
  Workers, Pages, R2)"*, `DENO_DEPLOY_TOKEN` for *"deno deploy (deno task deploy)"*; values are write-only;
  *"a token is a fact about a VM, not a promise."*
- `dashboard/index.html` — *"A running lane keeps the environment it started with, so restart the lanes
  that need a new token."*
- `bin/fleet-check` — the `package.json` auto-detect (`npm test`, or `npm run build && npm test`), the
  absence of any fast-gate auto-detect, and the merger-only full gate.
- `roles/common.md` — `fleet-deps` instead of `npm ci` in a worktree.
- `remote/provision.sh` — the pinned node at `/usr/bin/node` and why a hand-installed one breaks sandboxed
  stations.
- `roles/lessons.md` — "Every ref push triggers a build"; "Landed is not served; check served bytes";
  "A dependency fix must reach the deploy"; "Existence is not function"; "A repair that reports success is
  only a claim"; "Hub cannot authorise production changes"; "Name runnable tasks as they must be typed".
- `roles/hub.md` — "Trust boundary".
- `docs/speed.md` — R2/R3 (both gates; fast is a strict subset), R8 (the build twice).

**Everything else in this file is platform documentation and is unverified in this fleet.** That includes:
the exact `wrangler` subcommands, cold-start behaviour, CPU-ms and subrequest ceilings, bundle size limits
by plan, preview-URL behaviour, and what `wrangler rollback` actually reverts to.
