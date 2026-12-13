# How the regular (nightly) software-factory reviews run

*Answer to Paul's "how do we run the regular agent-factory reviews?", written 2026-10-09.
Machinery by the factory-keys brief (bead `fleet-253x`).*

> **Don't conflate this with `docs/reviews.md`.** That file (roles lab, bead `fleet-obus`) is the
> cadence for reviewing *finished work* — daily `review-sweep`, weekly `review-weekly`, monthly
> `architecture-pass`, filed as beads from the existing 5-min/15-min timers. It does **not** depend
> on this nightly line being green, and an empty `review-sweep` bead means "nothing finished is
> unreviewed", **not** "no factory findings exist". This file is the machinery underneath: what the
> nightly audit runs, on what, and how its findings become beads.

## The short answer

- **What:** `factory line project-audit --engine pi --sink file` — the 11-station audit
  (secret-scan → threat-model → vuln-discovery/verify/triage → deps → modern-web → ui-ux →
  perf-review → docs-drift → qa-station).
- **When:** every night at **03:00 UTC** (±20 min), from the systemd timer **`fleet-factory.timer`**
  on each project VM; it runs `/home/exedev/fleet/remote/factory-nightly.sh`. There is no daily
  hand-run: the timer is the runner.
- **On what:** a fresh detached worktree of the project's `origin/<default>` (`~/worktrees/<project>-factory`),
  fast-forwarded by the timer, so the audit is of what landed, not of a checkout a lane left behind.
- **Where the findings go:** a per-run report + delta on the VM (`~/agents/findings/`,
  `~/agents/reports/`, `~/.fleet/factory/<date>.log`); the run then messages the VM's
  **coord** with a required triage order, and the coord files the real *new* findings as
  **beads in the project's own DB**. Findings become beads through coord triage, not directly
  from the nightly (why, below).
- **Who owns it after that:** the same autopilot → implementer → reviewer → merger loop as any
  other bead. Nothing about a factory bead is special except its `[agent]` title and the
  `Fingerprint:`/provenance lines in its description.

## The nightly path, end to end

```
fleet-factory.timer (03:00 UTC, Persistent, +0-20m jitter)
  └─ fleet-factory.service
       └─ /bin/bash ~/fleet/remote/factory-nightly.sh
            ├─ create this run's log (~/.fleet/factory/run-<UTC-stamp>.log; latest.log -> newest)
            ├─ fast-forward the factory itself (~/agents; bounded, non-fatal, revision logged)
            ├─ preflight: re-point /usr/bin/node at the pinned node if a divergent copy exists
            ├─ git fetch; reset ~/worktrees/<project>-factory to origin/<default>; git clean -qfdx
            ├─ derive visibility from the repo (public|private; defaults private) and pass --visibility
            ├─ factory line project-audit --target <worktree> --engine ${FLEET_FACTORY_ENGINE:-pi} --sink ${FLEET_FACTORY_SINK:-file}
            │    log -> ~/.fleet/factory/run-<UTC-stamp>.log  (latest.log -> newest; one file per run)
            ├─ log the verdict in $LOG: "[factory-nightly] audit finished (exit N): <status>"
            └─ fleet-send <vm> coord
                 exit 0  -> "COMPLETED the audit … triage is required every night"
                 exit !=0 -> "COULD NOT COMPLETE the audit … findings are UNKNOWN, not zero"
```

The script exits with the audit's own status, so a halted nightly leaves `fleet-factory.service`
`failed` with a non-zero `ExecMainStatus` instead of reading as success. **Note:** today that is a
diagnostic only — `Persistent=true` reschedules regardless, and no unit sets `OnFailure=`. If
`Persistent=true` is ever dropped or an `OnFailure=` unit added, a non-zero exit becomes *visible*
behaviour, so decide then whether that is wanted (a retry, or an alert to Paul).

Every project VM runs it for its own project.

## The engine authenticates with no key on the VM

The sandboxed `pi` engine runs inside bubblewrap with `$HOME` hidden, so `~/.pi` session auth is
deliberately unreachable. It authenticates through the dispatcher's **credential broker**
(`lib/credential_broker.py`) to exe.dev's managed BYOK endpoint (`deepseek/deepseek-flash`), with
a generated `models.json` in pi's agent directory. **No API key exists on any fleet VM**, and the
nightly needs none. This is why the review is "regular" and cheap rather than a per-run key chore.

Per-VM overrides for the nightly go in `~/.fleet/local.conf` (it is sourced *after* `fleet.conf`,
which already pins `FLEET_FACTORY_LINE`/`FLEET_FACTORY_SINK`, so an environment variable cannot
override those two):

```bash
# ~/.fleet/local.conf on one VM
export FLEET_FACTORY_ENGINE=deepseek     # default pi; pi already needs no key
export FLEET_FACTORY_LINE=project-audit
export FLEET_FACTORY_SINK=file
```

If a future station needs a provider that has *no* keyless managed endpoint, distribute the key
once and it reaches every VM (and is re-pushed on every `fleet sync`):

```
# on the hub
fleet env set <PROVIDER>_API_KEY=<value>      # e.g. ANTHROPIC_API_KEY=…
fleet env list                                # names only; values are never printed
```

Never use `exe-dev-*` models: they bill exe.dev credits.

## Where the findings go, and why the sink is `file`

The nightly target is a `git clean -qfdx` worktree, so it has **no initialized Beads DB** — the
project's DB lives in `~/<project>/.beads`. A `--sink beads` run against that worktree would file
into (or create) an empty DB *in the worktree*, not the project's. So the sink stays `file`, and
the durable path from finding to bead is the **coord triage** the run messages:

1. the line writes the delta report for the target and the local findings store;
2. the run messages the coord with the exact log/delta paths, the target sha and the factory
   revision;
3. the coord delegates a subagent that reads the delta, files a bead for each real **new**
   finding (claiming it as `<vm>-coord`, not duplicating beads that already exist), and comments
   the bead ids plus a 2-line summary in its next hub report.

This is deliberate coexistence with other actors (originally Paul's now-retired tmux fleet), which may file factory beads for
the same repo: a second filer would duplicate them. (`FLEET_FACTORY_SINK=beads` is the switch once
a project's beads DB is reachable from the run — e.g. a target manifest whose `beads_path` points
at the persistent checkout — and this fleet owns the board.)

## What happens to a bead that is never addressed

There is no separate "factory backlog" that rots:

- **Autopilot** (`remote/autopilot.sh`, every 10 min) keeps `FLEET_MIN_PARALLEL` beads in flight
  and nudges the coord to claim the next unassigned ready bead, up to
  `FLEET_AUTOPILOT_MAX_PER_DAY`.
- **The watchdog** (hub, every 5 min) re-dispatches in-progress beads whose holder lane is gone,
  restarts stalled lanes, and reports what needs Paul.
- An unclaimed bead simply stays `ready` on the board; it is not lost. If it needs a decision from
  Paul it should be labelled so and say so on the bead.
- To keep a bead out of autopilot, label it `no-auto`; to park a bead whose branch exists, label it
  `merge-blocked`/`parked`.

## How a human sees it

- **Dashboard → Beads tab** (`https://<hub>.exe.xyz/`): every fleet DB, so a factory bead
  shows up exactly like any other, with its `[secret-scan]`/`[vuln-discovery]` title and the
  `Fingerprint:` line in the description.
- **The nightly logs**, per VM: one file per run, `~/.fleet/factory/run-<UTC-stamp>.log`, with
  `~/.fleet/factory/latest.log` a symlink to the newest (kept 60 days). Older daily logs from
  before 2026-10-09 are `~/.fleet/factory/<YYYYMMDD>.log`. Plus the per-station run dirs under
  `~/agents/runs/` and the delta report under `~/agents/findings/`.
- The coord's message names the exact run log, so the triage reads the file for *that* run.
- **The hub report**: the coord includes the triage summary in its next hub report.

**Proposed (not built — another agent owns `dashboard/`):** a read-only **Factory** panel, one row
per VM, fed by a small `factory/last-run.json` the nightly writes next to its log:
`{vm, finished_at, target, target_sha, factory_rev, exit_code, stations:{name: status}, new_findings,
beads_filed:[id]}`. Green row = exit 0, no station ERROR, triage bead ids present; red row = the
name of the first failing station. That is the one thing Paul cannot currently see at a glance —
whether last night's review actually ran and triaged.

## The 2026-10-09 incident (fixed, and now regression-guarded)

The nightly was erroring at **station 1 (secret-scan)** with `No API key found for the selected
model`, 0 findings, 0 beads — and it was not just two VMs: on **2026-10-09, 10 of the 11 project
VMs HALTED** at station 1-2, and only `agents-factory` (still on a pre-sandbox revision) completed.

- **Cause:** the VM was running a factory revision from **before** the keyless-broker wiring
  (`b165178`, pulled 08 Oct 06:00; the fix `1663390`/`8bc5abe`/`81ca303` landed 08 Oct 23:10 →
  09 Oct 00:17). The sandbox had just started hiding `~/.pi`, so the old code had nothing to
  authenticate with. Reproduced exactly against `b165178` on 2026-10-09.
- **Why the suite missed it:** every test proved one *piece* of the path (broker forwards keylessly;
  child env carries a placeholder; `models.json` is well-formed), but none drove `run_agent` end to
  end with an **empty host environment** — the fleet's actual condition — so a revision that never
  registered the keyless provider passed all tests and failed on every VM.
- **The fix:** the keyless wiring already in `main` (unchanged upstream code), plus
  `tests/test_pi_keyless_broker.py` (branch `fleet/factory-keys`) which pins "a sandboxed pi run
  authenticates with zero host credentials" and fails 2/2 against the incident revision.
- **Why it cannot silently recur:** the nightly now fast-forwards `~/agents` (bounded) and logs the
  factory revision in every run, and provisioning makes `/usr/bin/node` the pinned symlink *even if
  a divergent copy is already there*.
- **A second, independent failure on project VMs:** sandboxed stations can die with
  `ToolPinError: trusted tool 'node' resolved to /usr/bin/node, not the configured path
  .../nvm/.../node` if a project gate hand-installs a separate `/usr/bin/node`. Fixed twice over:
  `provision.sh` corrects a divergent copy, and the **nightly preflight re-asserts it every
  run**, so a same-day hand-install cannot break that night's audit.

## Still open / worth knowing

- `FLEET_FACTORY_SINK=beads` is the switch to file directly once a project's DB is reachable from a
  clean worktree (a target manifest whose `beads_path` points at the persistent checkout) and this
  fleet owns the board; until then `file` + coord triage is deliberate.
- The gated `secret-scan`/`vuln-triage` stations stop the whole line on a critical finding even in
  production code the project knows about; if that becomes a nightly-halt pattern, the answer is a
  suppression/exclusion in the target, not weakening the gate.
