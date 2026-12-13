# Host profile: Deno / Deno Deploy

Paul's own host for the fleet's web projects. This file is the profile the scaffold substitutes; read
`templates/hosts/README.md` for the contract, and `templates/hosts/required-keys.txt` for the key list.

```yaml
id: deno
runtime: a V8 isolate on Deno Deploy; Web APIs only (fetch, Request/Response, crypto, streams, KV) - state lives in KV/Queues/your database, never in the isolate, which may be destroyed between requests
dev: deno task dev
build: deno task build
static: deno fmt --check src tests && deno lint src tests && deno check src
test_runner: deno test
test: deno test tests/unit tests/integration
deploy: deno task deploy (the task name the fleet's own secrets registry expects - see Sources); production deploy is PAUL ONLY and runs from the pipeline, never from a lane
preview: a non-default ref must NOT build a preview by default - the build trigger is scoped to the default branch in .github/workflows/check.yml (see What actually bites)
rollback: redeploy the last known-good commit (deno deploy is a full deploy, not a patch) - the deploy-pipeline bead records the exact command and the commit it was verified at
ci: GitHub Actions, .github/workflows/check.yml, on push to the default branch and on pull_request - never on every ref
secrets: fleet env set DENO_DEPLOY_TOKEN=... --scope <project> on the hub (write-only, reaches the VM in ~/.fleet/env), then fleet sync <project>; never a .env in the repo and never a key in a lane's shell history
limits: per-deploy build rate is finite and the fleet has hit it (Deno Deploy exceeded 60 per hour, 2026-10-06); a cold isolate on a request path is a latency budget you measure, not assume; do not depend on Node builtins without the compat layer
checks: curl -fsS https://<project>.exe.xyz/ and grep the response for the sha the deploy pipeline recorded - a build status is not evidence, the served bytes are
reporting: the reporting contract is src/obs (CSP, Reporting-Endpoints, the CSP report-to and report-uri directives, the collector at OBS_REPORT_SINK and the private admin view); delivery is report-uri, MEASURED to deliver on this fleet where report-to defers to the batched Reporting API and delivers nothing; NEL needs an https sink and is off by default; the admin view is disabled unless OBS_ADMIN_TOKEN is set
skills: modern-web-guidance
verified: 2026-10-11 - the toolchain and gate claims are fleet-measured (tagged below); the platform CLI and cold-start numbers are NOT (they are tagged unverified and the first project on this profile must replace the tag)
```

## What actually bites

**The VM has deno, and only the pinned deno.** `fleet.conf` pins `FLEET_DENO_VERSION` **and** its sha256,
and `remote/provision.sh` installs it sha-verified into `~/.deno/bin` and links it into `~/.local/bin`
*and* `/usr/local/bin`. `[fleet: fleet.conf; remote/provision.sh]` The pin exists for a reason worth
keeping: *"ONE version for the whole fleet so two VMs provisioned a week apart cannot drift onto different
deno versions and make a gate failure unattributable"* `[fleet: fleet.conf]`. The `/usr/local/bin` link
exists because a repo's own gate script run by a bare non-interactive shell does not source the fleet env
and would not otherwise see `~/.local/bin` — that is the case that bit gendn. `[fleet: remote/provision.sh]`

**A fresh VM ships with neither deno nor zip.** `[fleet: remote/provision.sh]` — *"a repo's test line dies
with `NotFound: Failed to spawn 'zip'`, and with no deno every gate exits 127. A missing toolchain reads as
a repo defect."* So: if a gate on a project VM says the tool is missing, suspect the VM's toolchain step
before the repo, and provision rather than hand-install (a hand-installed binary is what came back after
provisioning on voicebox).

**The fleet knows one Deno gate command by name: `deno task check`.** `[fleet: bin/fleet-check]` When
`~/.fleet/check.conf` has no `CHECK_CMD`, `bin/fleet-check` takes the literal string `deno task check` from
a `deno.json` that has a `.tasks.check`. If you later add a `deno.json` to a project on this host, name the
task exactly that, or the fallback names a task that does not exist. The scaffold does not rely on it: it
writes `CHECK_CMD`/`CHECK_FAST_CMD` into `~/.fleet/check.conf` from `tools/check.conf` (a repo with no fast
tier is a defect — `docs/speed.md` R3) and drives every command from `tools/gate.conf`.

**Name every task as it must be typed.** `[fleet: roles/lessons.md, "Name runnable tasks as they must be
typed"]` — prose that says `deno check` when the gate runs `deno task check-routes` is how a lane "verifies"
something nobody will run. `CHECK_CMD` runs verbatim, and `&&` fails loudly where `;` fails silently.

**The build trigger is the cost centre, not the build.** `[fleet: roles/lessons.md, "Every ref push
triggers a build"]` — measured 2026-10-06: *"13+ builds in two hours, 11 from non-default pushes, nine
`__dolt_remote_info__` Dolt-refs (~69% of load)"*, and the recorded fix is *"prefer a config-side fix over
a plan upgrade"*. So: scope the workflow to the default branch and to `pull_request`; do not wire a
deploy to `push: **`.

**A deploy is not a push.** `[fleet: roles/lessons.md, "Landed is not served; check served bytes"]` and
`[fleet: roles/lessons.md, "A dependency fix must reach the deploy"]` — a fix that landed on the default
branch can be pinned in a stale deployed version by its semver range; when told a fix landed, *ask where it
runs*. Hence the `checks` key: drive the deployed artefact and compare it against the sha the pipeline
recorded.

**Only Paul authorises a production deploy.** `[fleet: roles/lessons.md, "Hub cannot authorise production
changes"; roles/hub.md, "Trust boundary"]` — *"Only Paul authorises a production deploy; a lane that
pauses and asks the owner is right - do not re-issue it."* A deploy pipeline a lane can trigger is a
production credential in every lane's hands; that is the decision to revisit with Paul, not to take.

**A quota error names no consumer.** `[fleet: roles/lessons.md, "Quota errors name a cause, not a
consumer"]` — when the platform says a limit was exceeded, count the events per hour, split them by
trigger kind (ref class, lane, workflow), and file the distribution. The verbatim evidence from
2026-10-06 is `Deno Deploy "exceeded 60 per hour"; landed work safe on main, verification delayed`.
Reproduce that reasoning, not the number.

**Secrets are set once, on the hub.** `[fleet: docs/factory-reviews.md; bin/fleet-env;
dashboard/secrets.mjs]` — `fleet env set NAME=value [--scope all|<vm,vm>]` records the name on the hub and
pushes it to every scoped VM immediately, and again on every `fleet sync`; values are never printed back,
only names and scope. The fleet's own registry names the Deno entry `DENO_DEPLOY_TOKEN`, for *"deno deploy
(deno task deploy)"* `[fleet: dashboard/secrets.mjs]`, which is why the `deploy` key above says
`deno task deploy`. Two more rules from the same source, both of which have cost time elsewhere:
*"a token is a fact about a VM, not a promise"* (it counts as present only when that VM reports it in
`~/.fleet/env`), and *"a running lane keeps the environment it started with, so restart the lanes that
need a new token"* `[fleet: dashboard/secrets.mjs; dashboard/index.html]`.

**Verify by driving it.** `[fleet: roles/lessons.md, "Existence is not function"; "A repair that reports
success is only a claim"]` — a health check that stats the artefact, or a build status that says
"succeeded", is a stub. Run the thing and read its output.

## Lane checks

Run these on the project VM, in the project checkout. Each one either produces a fact a reviewer can read
or fails loudly; none of them is "look at the dashboard".

```bash
# 1. toolchain: the pinned deno is what this repo's gate will use
deno --version | head -1                       # expect the FLEET_DENO_VERSION in fleet.conf

# 2. the two gates exist and the fast one is the smaller one (docs/speed.md R2/R3)
grep -c CHECK_FAST_CMD ~/.fleet/check.conf
bash tools/fast-gate.sh --list                 # what the fast tier would run, and nothing else

# 3. the fast gate is honest about what it did not cover (fleet-1n0z)
fleet-check --fast && jq -c '{suites,unmapped,omitted}' \
  ~/.fleet/checks/$(git rev-parse 'HEAD^{tree}').fast.json

# 4. the token is actually on THIS vm (not "the hub pushed it")
grep -c '^DENO_DEPLOY_TOKEN=' ~/.fleet/env

# 5. the deployed artefact is live and is THIS commit
curl -fsS https://<project>.exe.xyz/health | jq -r .version.commit   # must equal the sha you deployed
# `/health` is served at the ROOT (not under an api prefix) and `status` is "degraded" with
# `reasons: ["version:no-commit"]` when the deployment cannot name its revision. Deno Deploy provides
# DENO_DEPLOYMENT_ID, which the route reports as `commitSource: "deployment"` - an opaque id, not a revision -
# so a pipeline that wants a real answer sets GIT_SHA=<sha> at deploy time.
```

## How to add or change this profile

1. Every statement you add gets `[fleet: ...]` or `[platform-docs, unverified in this fleet]`. No third
   option.
2. Re-run `bash tests/project-template.test.sh` — it checks the key set, the value rules, and that every
   `{{HOST_*}}` placeholder in the template resolves against this file.
3. If you learned a platform fact by running it, replace the tag with `[fleet: <bead>]` and update
   `verified:` with the date. **That is the only way a platform claim becomes trusted**, and it is the
   reason a profile has a `verified:` key at all.
4. Changing anything in the yaml block changes every project's next scaffold, and *not* an existing
   project's `AGENTS.md`. Existing projects get a bead (or an ADR) with the diff — do not silently edit
   another project's constraints.

## Sources

- `fleet.conf` — `FLEET_DENO_VERSION` / `FLEET_DENO_SHA256` and the one-version rationale.
- `remote/provision.sh` — the deno/zip toolchain step, the sha256-verified install, the
  `~/.local/bin` + `/usr/local/bin` links and why.
- `bin/fleet-check` — the `deno.json` `.tasks.check` auto-detect; `CHECK_CMD`/`CHECK_FAST_CMD` in
  `~/.fleet/check.conf`; the merger-only full gate.
- `roles/lessons.md` — "Name runnable tasks as they must be typed"; "Quota errors name a cause, not a
  consumer"; "Every ref push triggers a build"; "A dependency fix must reach the deploy"; "Landed is not
  served; check served bytes"; "Existence is not function"; "A repair that reports success is only a
  claim"; "Hub cannot authorise production changes".
- `roles/hub.md` — "Trust boundary": only Paul authorises `fleet new`, integration changes, or anything
  that costs money or touches secrets.
- `docs/factory-reviews.md`, `bin/fleet-env`, `dashboard/secrets.mjs`, `dashboard/index.html` —
  `fleet env set`, per-VM scope, re-pushed on `fleet sync`; `DENO_DEPLOY_TOKEN` -> `deno task deploy`; a
  token is a fact about a VM; a running lane keeps its environment.
- `docs/speed.md` — R1/R2/R3 (both gates exist; fast is a strict subset; budgets).
- `remote/skills.sh` — the `modern-web-guidance` skill is installed fleet-wide.

**Not sourced, and marked as such above:** the exact flags behind `deno task deploy`, cold-start
latency numbers, isolate memory/CPU ceilings, and the current Deploy build-quota figure. The first project
on this profile must measure them and tag the result `[fleet: <bead>]`.
