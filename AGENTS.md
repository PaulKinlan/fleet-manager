# fleet — Agent & Contributor Guide

This repository contains the control plane, provisioning scripts, supervision daemons, web dashboards, and role prompts for running autonomous `pi` coding agent fleets on exe.dev VMs. See [README.md](README.md) for the high-level architecture and CLI usage.

## Architecture Overview

- **Hub VM (`FLEET_HUB`, default `fleet-manager`):** Runs the web dashboard (`dashboard/server.mjs`), the deterministic watchdog (`watchdog/watchdog.mjs`), auth brokering (`remote/auth-broker.sh`), and the hub coordinator lane (`coord`). Only the hub holds `~/.ssh/exe_dev_api` and OAuth refresh tokens.
- **Project VMs:** One VM per managed repository. Each runs `fleet-inbox` (`inbox/server.mjs` on `:7777`), `fleet-vmui` (`vmui/server.mjs`), `fleet-reaper.timer` (`remote/reaper.mjs`), and headless agent lanes (`remote/lanes.sh` / `remote/lane-host.mjs` or `sdk-host/host.mjs`).
- **Configuration:** Defaults live in `fleet.conf`. Machine-specific and personal values (`FLEET_OPERATOR`, `FLEET_GH_OWNER`, `FLEET_ALERT_EMAIL`, `FLEET_JOURNAL_REPO`, `FLEET_FACTORY_REPO`, `FLEET_MODE`, `FLEET_BEADS`, `FLEET_SCALE_POOLS`) belong in `~/.fleet/local.conf` (never committed).

## Modes of Operation

1. **Lean Mode (`FLEET_MODE=lean`, `FLEET_BEADS=off`):**
   - Lanes run directly inside their repo worktree (`FLEET_LANE_CWD`) so `pi` loads the target repository's `AGENTS.md`.
   - `remote/dispatch.mjs` (`fleet-dispatch.timer`, every 2 min) deterministically spawns `gh-<n>` implementers, spawns cross-family `rev-<pr>` reviewers for ready PRs, wakes authors on non-PASS feedback, wakes the merger on PASS-on-head PRs, and retires completed lanes.
   - Prompts use `roles/lean/header.md` plus the matching short role prompt (`roles/lean/{implementer,reviewer,merger,coord,sweep}.md`).
   - `inbox/policy.mjs` rejects lane-to-lane chatter in lean mode; only tagged escalations to `coord` (`[blocked]`, `[needs-operator]`, `[question]`, `[urgent]`) are allowed.

2. **Beads Mode (`FLEET_BEADS=on`):**
   - Uses `bd` (Beads) for task tracking, `remote/autopilot.sh` to keep work in flight, `roles/common.md` + `roles/<role>.md` prompts, and `remote/review-cadence.sh` for daily/weekly/monthly review sweeps.
   - `FLEET_BEADS_SYNC=local` (default) keeps project Dolt databases local to each VM rather than pushing `refs/dolt/data` to the project's GitHub repo.

## Code Map

| Path | Runs on | Purpose |
|---|---|---|
| `fleet.conf` | all | Default settings: hub name, ports, `pi` packages, model rotations, thinking levels, watchdog/reaper thresholds. |
| `bin/fleet` | hub | Control plane CLI over the exe.dev HTTPS API (`new`, `sync`, `ls`, `status`, `send`, `sh`, `lanes`, `tokens`, `hold`, `env`, `pool`, `rm`). |
| `bin/fleet-send` | all | Cross-VM and intra-VM message delivery into `fleet-inbox`. |
| `bin/fleet-heavy` / `bin/fleet-gate` / `bin/fleet-check` | all | Per-VM flock queue for heavy jobs, detached bounded gate execution, and cached commit-tree check verdicts. |
| `bin/fleet-secret` / `bin/fleet-env` | all | Secret/env var management. Credential-like vars are stored in `~/.fleet/secrets.env` (`0600`) and accessed only via `fleet-secret run -- <cmd>`. |
| `bin/fleet-defect` + `inbox/defect.mjs` | all → hub | Deduplicated reporting of fleet-tooling bugs without waking lanes. |
| `inbox/server.mjs` + `inbox/policy.mjs` | all | HTTP inbox (`:7777`), message spooling, wake/digest/lean policy, Maildir polling (`inbox/maildir.mjs`), VM status (`inbox/status.mjs`), GitHub work view (`inbox/work.mjs`), usage rollups (`inbox/usage.mjs`, `inbox/rollup.mjs`). |
| `dashboard/` | hub | Attention-first Command Center (`server.mjs`, `index.html`, `app.js`, `v2-views.mjs`, SSE `/api/events`, Decision Inbox, Milestones, Live Runs inspector + diff, Economics & ROI, `usage-explorer.mjs`, `usage-archive.mjs`, `logins.mjs`, `secrets.mjs`, `relay.mjs`). |
| `fleetd/` | hub / project | Durable `node:sqlite` WAL store (`db.mjs`, `state-machine.mjs`), ETag GitHub sync (`github-sync.mjs`), and unified per-VM worker supervisor daemon (`worker.mjs`). |
| `vmui/` | all | Per-VM web UI (`server.mjs`, `index.html`, live lane SSE + `/api/lane/diff`). |
| `watchdog/watchdog.mjs` + `watchdog/pool-scale.mjs` | hub | Deterministic 5-minute supervision sweep and exe.dev pool vCPU autoscaler. |
| `remote/provision.sh` / `remote/hub-setup.sh` / `remote/snapshot-base.sh` | project / hub | Idempotent VM provisioning (Node/nvm, Deno pin, `pi`, extensions, systemd units, worktrees) and golden base VM snapshot builder/cloner. |
| `remote/lanes.sh` / `remote/run-lane.sh` / `remote/lane-host.mjs` / `remote/runner-host.mjs` | all | Headless lane lifecycle and multi-harness runner host (`pi-sdk`/`pi-rpc`, `codex-cli`, `claude-code`, `gemini-cli` via `remote/runners/index.mjs`). |
| `remote/dispatch.mjs` / `remote/merge-queue.mjs` / `remote/hub-cmd.mjs` | project / hub | Deterministic lean-mode issue/PR dispatcher (chore cap, feature-first sort, stacked `milestone-branch.mjs`), deterministic Tier 0/1/2 merge queue, and 0-token hub slash commands. |
| `remote/workflow.mjs` / `remote/context-pack.mjs` | project | Repo `WORKFLOW.md` Blueprint parser and deterministic 16 KB Context Pack generator. |
| `remote/reaper.mjs` | all | Per-VM runaway process and browser reaper. |
| `remote/auth-broker.sh` / `remote/muse-cred.sh` / `remote/muse-fresh.sh` | hub | Refreshes hub OAuth/session logins and pushes stripped access tokens to project VMs. |
| `remote/pick-model.sh` / `remote/model-policy.sh` | all | Model rotation, cooldown handling, cross-family reviewer selection, and `FLEET_MODEL_ONLY`/`FLEET_MODEL_DENY` enforcement. |
| `roles/*.md` | all | Role prompts (`common.md`, `hub.md`, `coord.md`, `merger.md`, `implementer.md`, `reviewer.md`, `architect.md`, `designer.md`, `lean/*.md`, `specialists/*.md`, `lessons.md`). |
| `sdk-host/` | all | Pinned `@earendil-works/pi-coding-agent` SDK host (`package.json` is the single version pin). |
| `docs/` | all | Design docs: `speed.md`, `reviews.md`, `house-style.md`, `muse.md`, `new-project.md`, `factory-reviews.md`, `producer-verdict.md`. |
| `tests/*.test.sh` | all | Hermetic regression tests (throwaway temp dirs, stubbed CLIs, no network). |

## Testing & Verification

- **Targeted suites:** Run `bash tests/<suite>.test.sh`. See `remote/check-map.tsv` for the mapping from changed files to suites.
- **Fast gate:** `bash remote/fast-gate.sh` runs the mapped suites for files changed relative to `origin/main`.
- **Full syntax checks:**
  - Shell scripts (`bin/*` non-`.py` and `remote/*.sh`): `bash -n`
  - Python scripts (`bin/*.py`, `remote/*.py`): `python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())"`
  - JavaScript/ESM (`remote/*.mjs`, `watchdog/*.mjs`, `inbox/*.mjs`, `dashboard/*.mjs`, `vmui/*.mjs`, `sdk-host/*.mjs`): `node --check`
- Note that `bin/*` scripts are checked with `bash -n` unless they end in `.py`; keep Node.js CLI implementations in `remote/*.mjs` behind a thin shell wrapper in `bin/`.

## Conventions & Guardrails

- **No secrets or personal data in the repo:** Keep personal emails, GitHub orgs, VM names, bot handles, billing data, and usage snapshots out of git. Put them in `~/.fleet/local.conf` or `~/.fleet/secrets.env`.
- **Fail closed on auth and identity:** Never trust spoofable client headers (such as raw `x-exedev-email`). Keep `tests/http-authz.test.sh` and `tests/identity-check.test.sh` passing.
- **Keep `remote/check-map.tsv` updated:** Every new or renamed file/test should have a valid mapping so `tests/fast-gate-map.test.sh` passes.
- **Prompt budget:** `roles/common.md` is included in every non-lean lane prompt; keep it concise (soft advisory 16 KB, hard cap 64 KB) and put detailed reference material in `roles/lessons.md`.
