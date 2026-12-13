# fleet

Control plane, supervision, and agent orchestration tooling for running autonomous [pi](https://github.com/badlogic/pi-mono) coding agent fleets on [exe.dev](https://exe.dev/) VMs — one isolated VM per project, coordinated from a single hub.

```text
Operator ──Telegram/email──▶ chaos-relay ──▶ <hub>-coord (pi, optional ~/journal writer)
                                                 │  fleet new / fleet send / fleet ls / fleet sync
                                                 │  exe.dev peer integrations fl-<vm> (no API keys on VMs)
                        ┌────────────────────────┼────────────────────────┐
              <project-a>.exe.xyz                               <project-b>.exe.xyz
              fleet-inbox :7777 ──▶ coord    (routes work or acts as contact point in lean mode)
                                    merger   (merges reviewed branches/PRs)
                                    <lane>   (implementers/reviewers in ~/worktrees/<project>-<lane>)
```

## Key Features

- **Hub-and-spoke isolation:** One VM per project (`fleet new <project> <owner/repo>`). Only the hub holds the exe.dev API signing key (`~/.ssh/exe_dev_api`) and subscription refresh tokens. Project VMs get scoped GitHub integrations and short-lived brokered tokens.
- **Two coordination modes:**
  - **Lean mode (`FLEET_MODE=lean`, `FLEET_BEADS=off`):** GitHub Issues and PRs are the single source of truth. A deterministic dispatcher (`remote/dispatch.mjs`, every 2 min) spawns implementers (`gh-<n>`), cross-family reviewers (`rev-<pr>`), and wakes the merger on verified `PASS` PRs. Lanes run inside their repo worktree so the repo's `AGENTS.md` drives the workflow.
  - **Beads mode (`FLEET_BEADS=on`):** Uses [Beads (`bd`)](https://github.com/gastownhall/beads) as a structured task ledger with `coord`, `merger`, and specialist lanes (`implementer`, `reviewer`, `architect`, `designer`), plus an autopilot timer.
- **Cross-family model rotation & review:** Spreads lanes across configured model providers (`fleet.conf`), enforces allow/deny policies (`remote/model-policy.sh`), and assigns a different model family for independent code reviews (`remote/pick-model.sh`).
- **Deterministic v2 control plane:**
  - **Deterministic merge queue & chore cap (`remote/merge-queue.mjs`, `remote/dispatch.mjs`):** Classifies PRs into Tier 0/1/2, auto-merges green approved PRs without waking an LLM merger, caps chores at `FLEET_CHORE_BUDGET_PCT=15`, prioritizes vertical feature slices, and supports stacked `milestone/<slug>` branches (`remote/milestone-branch.mjs`).
  - **Pluggable agent harnesses & Context Packs (`remote/runners/index.mjs`, `remote/runner-host.mjs`, `remote/context-pack.mjs`, `remote/workflow.mjs`):** Run `pi`, `codex-cli`, `claude-code`, or `gemini-cli` behind one uniform lane socket/state/log contract, pre-loaded with a deterministic repo Context Pack and `WORKFLOW.md` Blueprint.
  - **0-token hub slash commands (`remote/hub-cmd.mjs`):** `/status`, `/cost`, `/work`, `/hold`, `/approve`, `/plan`, `/help` execute deterministically in code without burning LLM tokens.
  - **Durable SQLite state & unified worker (`fleetd/`):** Zero-dependency `node:sqlite` WAL store for milestones, runs, approvals, VM heartbeats, fleet-wide provider cooldown sync, and conditional ETag GitHub caching (`fleetd/github-sync.mjs`), plus golden base VM snapshots (`remote/snapshot-base.sh`).
  - **Watchdog (`watchdog/watchdog.mjs`), Reaper (`remote/reaper.mjs`), & Heavy-job queue (`bin/fleet-heavy`, `bin/fleet-gate`):** Deterministic supervision, runaway process cleanup, pool autoscaling, and per-VM build/test serialization.
- **Attention-first Command Center UI (`dashboard/`, `vmui/`):** Live SSE 4-view hub dashboard (`Inbox` with 1-click approvals & 0-token `/cmd` bar, `Milestones` with Blueprint Pipeline pills, `Live Runs` with slide-over log/git-diff inspector & steer/abort controls, and `Economics` with Feature-vs-Chore ratio, Cost/PR, Runner ROI, and fleet-wide provider cooldowns).

## Prerequisites

- An [exe.dev](https://exe.dev/) account with an API signing key (`~/.ssh/exe_dev_api`) on your hub VM.
- exe.dev BYOK LLM integrations (e.g. `deepseek`, `zai`, `kimi`, `qwen`) and/or hub subscription logins (Claude CLI, OpenAI Codex OAuth, optional Muse CLI).
- exe.dev GitHub App installed on the repositories you want the fleet to manage.
- Node.js 20+, `jq`, `git`, `bash`, and `systemd` on the fleet VMs.

## Quickstart

1. **Clone onto your hub VM** at `~/fleet`:
   ```bash
   git clone https://github.com/PaulKinlan/fleet-manager.git ~/fleet
   ```

2. **Create `~/.fleet/local.conf`** with your personal overrides (this file is sourced after `fleet.conf` and never committed):
   ```bash
   # ~/.fleet/local.conf
   FLEET_HUB=fleet-manager
   FLEET_OPERATOR=alice
   FLEET_GH_OWNER=your-github-username
   FLEET_ALERT_EMAIL=you@example.com
   # Optional:
   # FLEET_JOURNAL_REPO=your-org/journal
   # FLEET_FACTORY_REPO=https://github.com/your-org/agents.git
   # FLEET_SCALE_POOLS="fleet-1"
   ```

3. **Provision the hub** and start the coordinator lane:
   ```bash
   bash ~/fleet/remote/hub-setup.sh
   bash ~/fleet/remote/lanes.sh start coord
   bash ~/fleet/remote/lanes.sh log coord 50
   ```

4. **Create a project VM:**
   ```bash
   fleet new my-app your-org/my-app
   ```
   To run a project VM in **lean GitHub-issues mode**, add `FLEET_MODE=lean` and `FLEET_BEADS=off` to `~/.fleet/local.conf` on that VM and run `fleet sync my-app`.

## Hub CLI (`bin/fleet`)

```bash
fleet new <project> <owner/repo> [--cpu 4 --memory 16GB --disk 100GB]
fleet ls
fleet status <project>
fleet logs <project>
fleet send <project> [lane] "<message>"
fleet lanes <project> list|start|stop|restart <lane>
fleet sync <project>|--all
fleet hold <project|all> off|no-new-work|full [hours] [reason]
fleet env set|unset|list|sync ...
fleet auth-push
fleet cost
fleet trace <project|hub> [lane]
fleet rm <project> --yes
```

## Repository Layout

| Path | Purpose |
|---|---|
| `fleet.conf` | Default configuration (models, rotations, limits, watchdog/reaper thresholds). Override per VM in `~/.fleet/local.conf`. |
| `bin/` | Hub control plane (`fleet`), cross-VM messaging (`fleet-send`), gate/heavy queues (`fleet-heavy`, `fleet-gate`, `fleet-check`), secrets helper (`fleet-secret`), and maintenance tools. |
| `remote/` | Provisioning (`provision.sh`, `hub-setup.sh`, `snapshot-base.sh`), headless/multi-harness lane hosts (`lanes.sh`, `run-lane.sh`, `lane-host.mjs`, `runner-host.mjs`, `runners/`), lean dispatcher (`dispatch.mjs`), deterministic merge queue (`merge-queue.mjs`), Blueprint/Context Pack (`workflow.mjs`, `context-pack.mjs`, `milestone-branch.mjs`), 0-token slash commands (`hub-cmd.mjs`), auth brokering, reaper, and model policy. |
| `fleetd/` | Durable `node:sqlite` WAL store (`db.mjs`, `state-machine.mjs`), ETag GitHub cache (`github-sync.mjs`), and unified per-VM worker daemon (`worker.mjs`). |
| `inbox/` | Per-VM HTTP inbox (`:7777`) handling message spooling, wake/digest policy (`policy.mjs`), Maildir ingestion (`maildir.mjs`), VM status (`status.mjs`), GitHub work view (`work.mjs`), and usage rollups (`usage.mjs`, `rollup.mjs`). |
| `dashboard/` | Attention-first SSE hub dashboard (`server.mjs`, `index.html`, `app.js`, `v2-views.mjs`, usage explorer, logins, secrets, chat relay admin). |
| `vmui/` | Per-VM live status UI. |
| `watchdog/` | Deterministic hub supervisor (`watchdog.mjs`) and pool autoscaler (`pool-scale.mjs`). |
| `roles/` | Prompt definitions for each lane role (`common.md`, `hub.md`, `coord.md`, `merger.md`, `implementer.md`, `reviewer.md`, `architect.md`, `designer.md`, `lean/*.md`, `specialists/*.md`). |
| `sdk-host/` | Pinned `pi` SDK host bundle. |
| `systemd/` | Unit and timer templates installed by provisioning. |
| `templates/` | Project scaffolding templates (`fleet new --template new-project`). |
| `tests/` | Hermetic bash/Node/Python regression tests (`bash tests/<name>.test.sh`). |

## Running Tests

Tests are plain bash scripts using throwaway directories and stubbed CLIs (no network or live exe.dev VMs required):

```bash
# Run an individual suite
bash tests/inbox-policy.test.sh
bash tests/dispatch.test.sh
bash tests/lessons.test.sh

# Run syntax checks across all shell, Python, and JS/MJS files
for f in remote/*.sh; do bash -n "$f"; done
for f in remote/*.mjs watchdog/*.mjs inbox/*.mjs dashboard/*.mjs vmui/*.mjs sdk-host/*.mjs; do node --check "$f"; done
```

## Security

Fleet's HTTP services are built to run behind exe.dev's private authenticated proxy. Read [SECURITY.md](SECURITY.md) before deploying.

## License

[MIT](LICENSE)
