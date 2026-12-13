# The review cadence: how the fleet's regular reviews actually run

Owner: **Paul** (decides policy) · **the project coord** (owns the queue and the routing) ·
**the fleet repo** (owns the mechanism: `remote/review-cadence.sh`, this file).

This answers Paul's question *"how do we run the regular agent-factory reviews?"* with a schedule that is
written down, mechanical and observable. It is deliberately built on timers that already exist and on **beads**,
because a review that only appears in a report is a review nobody acts on. The history this is written against:
`roles/lessons.md` — `factory-nightly.sh` passed a raw `--target`, `lib/embargo.py` fail-closed, and a complete
audit's 37 findings became **0 beads** (fleet-clou). **Findings are work items or they are nothing.**

## The three kinds of review, and when each runs

| | What it looks at | Trigger | Where the result goes |
|---|---|---|---|
| **Pre-landing review** | one `fleet/<x>` branch, delta = `merge-base..tip` | the author's hand-off to coord (`merge-queue`) | `VERDICT:` comment on the bead; `FAIL` holds the landing |
| **Post-landing review (daily)** | every merge on `origin/<default>` with no `reviewed` label, and every `review-finding` bead nobody has touched | `review-cadence.sh --daily` — daily, from `remote/sync-canonical.sh` (project VMs) and `remote/hub-tick.sh` (hub) | ONE bead labelled `review-sweep` for the coord; per-row reviewer lanes; findings as beads |
| **Weekly deep review** | the week's landings **as a whole** (drift between features, three ways to do one thing, tests with no tiers, screens never looked at as screens) | `review-cadence.sh --weekly` (7 days) | ONE bead labelled `review-weekly` |
| **Monthly architecture pass** | the project's *shape*: layout, test tiers, tooling, boundaries | `review-cadence.sh --monthly` (30 days) | ONE bead labelled `architecture-pass` for the `architect` role |

The pre-landing review is the flow already in `roles/common.md` (implementer → fast gate → cross-family review →
`merge-queue` → merger). It is unchanged on purpose: **the merger's landing procedure gets no new steps**
(Paul, 2026-10-05; recorded as the refused shape in `fleet-zfba`).

## Relationship to the nightly factory audit (fleet-253x)

Paul's question "how do we run the regular agent-factory reviews?" has **two halves**, owned separately:
1. **Does the nightly factory line actually run?** — `fleet-253x` (P1, "sandboxed pi engine has no model
   credentials, every station ERRORs, 0 findings -> 0 beads"). That is the factory's own plumbing and it is being
   fixed there; a `docs/factory-reviews.md` may be written for it. **This file does not depend on that fix**: the
   cadence below reviews finished WORK (branches and landings) with the `reviewer` role, not with a factory line,
   so it produces beads whether or not the nightly line is green.
2. **What happens to work when it is done, and who is accountable for it being looked at** — this file.

The two must not be confused when reading a dashboard: an empty `review-sweep` bead means "nothing finished is
unreviewed", not "no factory findings exist".

## What runs when, in one line each

- **Nightly 03:00 local** — the software-factory `project-audit` line on a fresh copy of `origin/<default>`
  (`systemd/fleet-factory.timer` → `remote/factory-nightly.sh`). It is the *factory's* audit: secret-scan,
  accessibility, docs-drift, … It does **not** review a change, and its sink is `file` (it must not file beads);
  the coord triages what it should become beads. Do not confuse it with the cadence below.
- **Every 5 minutes** — `remote/sync-canonical.sh` (project VMs) resets the canonical checkout, then runs the
  cadence checks directly: **daily** `review-cadence.sh --daily` → **weekly** `--weekly` → **monthly**
  `--monthly`, each gated by its own stamp file (`~/.fleet/review-<pass>.stamp`, 1d/7d/30d). They sit *outside*
  the script's hourly prune/`branch-triage` block on purpose, so a pass starts within about 5 minutes of its
  stamp expiring rather than up to an hour later. No new timer, no new scheduler: same script, same stamps, and
  the whole loop is three `stat` calls on the 5-minute path.
- **Every 15 minutes** — `remote/hub-tick.sh` on the hub runs the same three for the hub's own repo (`~/fleet`).
- **On demand** — a coord can run any of the three by hand (`bash ~/fleet/remote/review-cadence.sh --daily`), and
  `--print` shows what it would do without writing anything.

## Who triages, and what "not addressed" means

1. `review-cadence.sh` writes **facts**, not opinions: the merge sha, the age in days, the bead ids in the merge
   subject, and the findings whose `updated_at` is older than `FLEET_FINDING_STALE_DAYS` (3).
2. It creates or updates **one** open bead labelled `review-sweep` (P2) in the project's DB, **assigned to
   `<vm>-coord` on purpose** (unassigned it would be `bd ready` work, and autopilot would hand an implementer lane
   a bead whose body says "spawn a reviewer lane per row"), and sends coord one line. The bead is the queue; the
   message is only the nudge. A clean project produces **no bead at all**
   (an existing sweep bead is closed with a "nothing left to review" comment) — so "no sweep bead" is a
   statement you can read off the dashboard.
3. **The coord** spawns a reviewer lane per row — `bash ~/fleet/remote/lanes.sh spawn rev-<n> "" <bead> reviewer` —
   with a model family different from the author's. Post-landing rows are **follow-ups**, so they never block a
   landing; a row whose author lane is gone is still reviewed (that is the point of the cadence).
4. Findings arrive as `review-finding` beads, filed by the reviewer with a reproduction (see
   `roles/reviewer.md`). The coord owns them from there: P1/P2 correctness or security get an owner and move
   first; P3 is polish and may wait, visibly, on the bead.
5. **Escalation after N days** is part of the script, not a hope: a landed change unreviewed for
   `FLEET_REVIEW_STALE_DAYS` (3) is marked OVERDUE in the sweep bead, and **when the overdue set changes** the
   hub coord gets one short message (`fleet-send <hub> coord`). Repeats are silent: the bead is the record, the
   message is the nudge, and the hub coord is the one who decides whether Paul needs to hear it. The hub never
   messages itself about its own repo.
6. `review-weekly` and `architecture-pass` are the *other* two owners' queues: the weekly bead is routed to a
   reviewer lane by the coord at the same time it packs a `merge-queue`; the monthly one to the `architect` role.

## How Paul sees the result

- **Dashboard → Beads tab:** `review-sweep`, `review-weekly`, `architecture-pass` and `review-finding` are
  ordinary beads, so they show with their owner, priority, comments and age. Assigning or clicking ▶ Start/↻
  Restart on one wakes that VM's coord, exactly like any other bead.
- **`bd list -l review-sweep`** on a project VM shows the current queue; `bd list -l review-finding --status open`
  shows what a review found and nobody has fixed.
- **Trace:** the reviewer lane's verdict comments are on the reviewed bead (`bd comments <bead>`), each carrying
  the pinned delta (`merge-base..tip`) and the gate record it quoted.

### Board treatment of the cadence's beads (DONE, on main `7806c9d`)

`dashboard/lifecycle.mjs`, `inbox/lifecycle.mjs` and `vmui/lifecycle.mjs` treat a few coordination labels
specially: `isCoordination = /merge-slot$/ || /^(fleet-board|branch-triage|gt:slot|review-sweep|review-weekly|
architecture-pass)$/`. The three cadence labels were **added on main in `7806c9d`** ("coordination beads: the
review cadence's recurring beads ... are not work items - filter them from the boards like branch-triage"), so a
sweep bead shows as coordination rather than as fresh backlog - while `review-finding` and `design-finding` beads
stay ordinary work, which is the point: findings are work, the sweep that lists them is a queue.

## Tests

The machine here has regression tests in the fleet repo, runnable directly with no harness to install (they
build throwaway repos and stub `bd`/`fleet-check`/`systemctl`; no network, no beads DB, no real lane):

```bash
bash tests/review-cadence.test.sh      # 29 assertions: unreviewed landing, EMPTY beads DB, reviewed landing,
                                       # unreadable beads DB, missing main ref, --print, no repo at all
bash tests/fleet-land-message.test.sh  # 42 assertions: block vs prose, two blocks, --from-comment, fallback,
                                       # fields above the block, the gate line, Release-note trailers,
                                       # unrelated/stale gate tree rejection, batch merge tree isolation,
                                       # stale local branch preference (fleet-agl1)
bash tests/lessons.test.sh             # 8 assertions: size ceiling, no role-file copies, index coverage,
                                       # heading floor, manifest integrity (fleet-5qt8)
bash tests/lessons-tokens.test.sh      # token survival check: asserts every required token in original source
                                       # is preserved in compressed file or justified in manifest (fleet-5qt8)
bash tests/lanes.test.sh               # 45 assertions: the spawn ROLE argument, specialist vs implementer cap,
                                       # fail-closed role check, clean retire of a specialist lane (.state.json included),
                                       # active model metadata tracking (fleet-qev1), SDK-mode parked/running lane
                                       # lifecycle predicates and list state reporting (fleet-1jny), error-idle zombie
                                       # detection and specialist slot unblocking, and SDK mode child attribution (fleet-i9ro)
bash tests/provision.test.sh           # 33 assertions: journal pre-push hook conditionality (hub vs project VM),
                                       # autopilot-off say helper, bd shim warning filtering, caller logging & audit
                                       # trail, flock concurrency locking, re-provision notification suppression,
                                       # and timer enablement checks (fleet-tscz)
bash tests/fleet-gate-check.test.sh    # 26 assertions: fleet-gate & fleet-check preemption survival, bounded
                                       # retry loop, SIGTERM trap handling, unstranded check records
bash tests/watchdog-smoke.test.sh      # 34 assertions: syntax check, dry-run execution and state isolation,
                                       # out-of-work review/to-land awareness (fleet-fasj), active hold
                                       # suppression and cooldown deferral without state loss (fleet-69nb),
                                       # legacy baseline migration and preservation, disk alert dedup,
                                       # worsening escalation, and hysteresis clearing (fleet-uzbm),
                                       # hung lane turn completion detection, healthy lane protection,
                                       # child process protection, dead pi process recovery, down
                                       # lane start rule preservation (fleet-omee), idle lane
                                       # protection against repeated reboot/fresh churn (fleet-vk8p),
                                       # and error-idle zombie lane detection, demand gating, & recovery (fleet-i9ro)
bash tests/inbox-delivery.test.sh      # 14 assertions: message delivery, immediate transport retry
                                       # deduplication, genuine retry repeat markers & sequence tags,
                                       # original ID preservation across multiple repeats, retry count
                                       # isolation, receipt visibility, and fleet-send exit code handling (fleet-u566)
bash tests/http-authz.test.sh          # 27 assertions: inbox /park hub-only gate, fail-closed caller identity
                                       # on missing attestation, dashboard owner gate on all mutating routes (fleet-juev)
bash tests/fleet-tmp-clean.test.sh     # 35 assertions: dead-PID run dir cleanup, live PID preservation, aged
                                       # live-PID preservation, repo/worktree/beads under /tmp protection, protected
                                       # infrastructure exclusion, stale /tmp age retention, home cache pruning
                                       # (uv, npx, fleet-deps, deno, npm, nvm, puppeteer), strict non-touch constraints
                                       # (worktrees, beads, check logs), dry-run mode, bounded log reporting (fleet-7qt2)
bash tests/prompt-injection.test.sh    # 15 assertions: prompt-guard control char sanitization, quote escaping,
                                       # delimiter breakout disarming, boundary truncation without quote/slash escape
                                       # splitting, watchdog review directive fencing, merger nudge provenance fencing,
                                       # inbox dispatch prompt fencing, autopilot candidate fencing, and landing message
                                       # title sanitization (fleet-d9cg)
```

Why they exist: both scripts fail *quietly* when they fail — a sweep that reports "clean" without looking, a
landing message that silently degrades to the bead title. Every one of those cases is a test case, and the
before/after (14 failing assertions against the revision that was reviewed, 0 against the fix) is in the
commit messages. A directory-wide runner and CI for the fleet repo do not exist yet; that is proposed separately
(`fleet-usoy`), and these two files are written for plain bash/git/jq so that harness can absorb them unchanged.

## What this cadence is NOT

- **Not a re-run of the gate.** The reviewer quotes the cached `fleet-check` verdict for the tree under review.
  Re-running suites is what made one change cost five runs of a 25-45 minute gate on a 2-vCPU VM.
- **Not a second copy of the factory's audit.** The nightly `project-audit` finds classes of defect; the cadence
  finds *unreviewed finished work* and *unaddressed findings*. Before filing, the reviewer searches
  (`bd search <keyword> --status open --desc-contains`) so the same file:line is not filed twice.
- **Not a per-change-set factory review trigger.** That proposal is `fleet-zfba` and it is deliberately NOT a
  merger step; if Paul wants it, it belongs repo-owned or as a fleet watcher, still to be decided.
- **Not a substitute for the pre-landing review.** The cadence exists to catch what got past it (and what was
  landed by someone else); it is not permission to land unreviewed work.
- **Not an improvised review.** Every review is a `reviewer` lane with the same checklist
  (`roles/reviewer.md`), so a review's depth does not depend on which coord wrote the brief that day.
