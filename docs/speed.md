# The fleet speed standard

**Owner:** the `architect` role (`roles/architect.md`) owns this document and the per-repo budgets in it.
**Scope:** every repo the fleet lands changes in (11 project VMs + the hub's own `fleet` repo).
**Measured baseline:** `docs/speed-measurements-2026-10-11.md` (every number in the budgets table below,
with the command that produced it, the run count and the date).
**Check it with:** `bin/fleet-budget` (read-only; prints this VM's medians against the budgets, the per-lane
non-merger share and the per-tier split from the newest cached log, and exits non-zero when a repo is over).
**The plans:** every budget whose status is not OK has a bead below it, ranked by measured win; the fleet-wide
rules (R9–R14) are `fleet-1ojy.5`, `.10`, `.11`, `.13`.

Paul, 2026-10-11: *"We need to architect each fleet and the architecture of the system so that we get ultimate
merge speed and CI speed. This should be core to all work. It might require architectural changes to file
layouts, componentisation, architectural layers."* And, ruling out the cheap answer: *"The VM pool is not the
issue, the way you test and how it's structured is the issue."*

**Hardware is not a lever.** Every project VM is 8 vCPU / 16 GiB and that is adequate. A gate that is slow is
slow because the suite is serialised, untiered, monolithic, or rebuilding the world — never because the box is
small. No proposal in this standard may be "run it somewhere else" or "get a bigger machine"; if the suite
itself must get smaller or tiered, say that.

## 1. The budgets

| # | Rule | Budget | How to check |
|---|---|---|---|
| R1 | **The full gate** (the merger's merged union) | **≤ 300 s** median over the last 20 PASS runs of the *current* gate command, on 8 vCPU. | `bin/fleet-budget` |
| R2 | **The fast gate** (the implementer's gate) | **≤ 60 s** median, and a strict subset of the full gate. | `bin/fleet-budget --fast` |
| R3 | **Both gates exist** in `~/.fleet/check.conf` (`CHECK_CMD`, `CHECK_FAST_CMD`) for every repo, even when the full gate is under budget. | `grep -c CHECK_FAST_CMD ~/.fleet/check.conf` |
| R4 | **A gate may only be over budget with a dated exception** in the table below: the measurement, the structural plan (a bead id), and the target. | this table + the bead |

A budget is a **ceiling on duration and a floor on coverage**: a gate that is fast because it runs nothing is
worse than a slow one (R14).

### Per-repo budgets (measured 2026-10-11; "target" is what the structural plan in section 2 reaches)

| repo | full gate now (median / max / n) | fast gate now | status | structural target | bead |
|---|---|---|---|---|---|
| voicebox | **730 s** / 1577 s / 58 | 66 s | full **over budget** by 2.4× | ≤ 240 s | fleet-1ojy.1 |
| chrome-agent-platform | **437 s** / 1115 s / 87 | 152 s | full **over** + fast **over** 2.5× | full ≤ 230 s, fast ≤ 60 s | fleet-r4nb + fleet-1ojy.2 |
| agents-factory | **358 s** / 387 s / 14 | 38 s | full **over** and growing 0.24 s/test | ≤ 180 s | fleet-1ojy.4 |
| web-uplift | **282 s** / 1591 s / 145 | 31 s | full at the edge (max 5.6× median) | ≤ 90 s | fleet-1ojy.3 |
| gendn | 90 s / 1324 s / 224 | 92 s | within budget, **unbounded tail** (14.7× median) | tail ≤ 2× median | fleet-1ojy.6 |
| fleet-manager (hub, 2 vCPU) | 148 s / 778 s / 42 | **none** | R3 violation (85 % of runs are non-merger) | fast ≤ 60 s | fleet-1ojy.7 |
| chrome-platform-showcase | 75 s / 107 s / 49 | 67 s | R2 violation (fast is not a subset) | fast ≤ 25 s | fleet-1ojy.9 |
| audio-feed | 65 s / 491 s / 81 | 58 s | R2 violation (fast is 89 % of full) | full ≤ 35 s, fast ≤ 20 s | fleet-1ojy.9 |
| learnings | 55 s / 91 s / 36 | **none** | R3 violation | fast ≤ 30 s | fleet-1ojy.14 |
| pi-chaos-relay | 31 s / 42 s / 15 | 42 s | R2 violation (fast **exceeds** full) | fast ≤ 15 s | fleet-1ojy.9 |
| mwg-train | 28.5 s / 246 s / 176 | **none** | R3 violation (low priority: excluded from the pause) | fast ≤ 20 s | fleet-1ojy.14 |
| web-ai-showcase | 8 s / 1601 s / 68 | **none** | **runs no tests at all** (R14) | unit tier in the gate, ≤ 300 s | fleet-1ojy.8 |

## 2. The four structural levers, in priority order

Every change to a repo's shape is justified by a *symptom* and reaches for these in order. A proposal that
reaches for lever 4 while lever 1 is unmade is the wrong proposal.

**R5 — Test architecture (lever 1: this is where nearly all the time is).**
- Every suite is *tiered*: a fast tier that covers what a change can affect (pure unit, no browser, no server,
  no network), and deeper tiers that the union pays once.
- Selection is *affected-only*, driven by a changed-path → suite map, and the map **fails loudly** on an
  unmapped file (`agents-factory tools/fast-gate.sh` and `web-uplift scripts/test-fast.mjs` are the reference
  implementations).
- Independent suites run in **parallel processes**, not sequentially inside one process. A test file is the
  unit of parallelism; a run that imports 293 tests into one process pays 293 tests of wall time.
- *Check:* the record's `coverage`/`suites`/`unmapped` block in `~/.fleet/checks/<tree>.fast.json`; and
  `bin/fleet-budget --tiers` for the per-tier split in a cached gate log.

**R6 — File layout and ownership (lever 2).**
- One owner per file, small surfaces. The measurement is the 30-day collision list:
  `git log --first-parent --since=30.days --name-only --format='' origin/<default> | sort | uniq -c | sort -rn | head -20`.
  A file at the top of that list that is *not* a generated artefact is a defect: it is where every lane
  collides and where every rebase is paid.
- A test file that every test addition edits (a central `regression.mjs`, a 3 000-line `test_containment.py`)
  is a layout defect, not a test-style preference.
- *Check:* the collision list above, plus the largest tracked test files
  (`git ls-files | grep -E '(^|/)(tests?|spec)/' | xargs wc -l | sort -rn | head`).

**R7 — Componentisation and layers (lever 3).**
- Shared state lives in a fixture/factory that each suite constructs, never in a module-global, a fixed port,
  a fixed temp directory or a file under `$HOME`. A suite that needs the machine is a suite that cannot run in
  parallel (R5) and cannot be trusted (R8).
- Modules have explicit contracts (an exported seam per responsibility) so a build can walk the dependency graph
  and a test can exercise one layer.
- *Check:* `grep -rnE 'process\.env|os\.homedir|listen\([0-9]+|/tmp/[a-z]+' tests/` and whether two copies of the
  suite can run concurrently (`fleet-heavy` slots > 1 during a fast gate).

**R8 — Build (lever 4).**
- A gate does not rebuild the world to run a test. Builds are incremental and content-cached; a build step that
  takes longer than the tests it enables is a build defect.
- A gate command that runs the build **twice** (fast tier and full tier) pays it twice per change.
- *Check:* the step boundaries in the cached log (`grep -nE '^> |^\[gate\]' <log>`) and the `secs` of a fast run
  vs a full run of the same tree.

## 3. A gate that can fail for reasons outside the diff is a defect

Three named pathologies, measured on this fleet. Each is a P-level defect in the suite that has it — the same
priority as a wrong test, because it costs every later landing a full gate plus a lane round-trip.

**P1 — Shared mutable state between suites.** A suite that writes a path the host also owns (or another suite
reads) is red or green depending on execution order.
*Observed:* `fleet-6fu3` — a suite wrote `$HOME/.fleet/check.conf`, so running the full gate destroyed the VM's
gate configuration; the failure was order-dependent and "looked intermittent". *Fix:* never point a test at a
shared path; give the test its own `HOME`/`XDG`/tmpdir (`mktemp -d`), and prefer isolation to snapshot/restore
(restore is skipped when the suite is killed).
*Check:* `grep -rnE '\$HOME|/tmp/[a-z-]+|check\.conf' tests/` plus a fresh `HOME=$(mktemp -d)` run.

**P2 — Order dependence.** A suite that only passes when run after another, or in the order the runner happens
to pick.
*Observed:* the config clobber above was order-dependent by construction (whatever the last write left survived).
*Fix:* each suite constructs its own fixtures; no suite depends on another's side effects.
*Check:* run the tier with a shuffled file order (`node --test` picks files in parallel; `deno test --shuffle`)
and once per file in isolation.

**P3 — A suite that asserts on the machine or on other agents' files.** Any assertion whose truth depends on
wall-clock duration, CPU load, or a file another lane is editing is measuring the host, not the code.
*Observed:* `fleet-32au` — the full gate failed non-deterministically *under its own load*
(`tests/cgroup-containment.test.sh` 25 passed/1 failed at a string present three times; the same tree passed when
re-run), and `fleet-txtu` — a 15-second wall-clock bound expired under gate load and cascaded six assertions.
*Fix:* delete the timing/load sensitivity (poll the real condition instead of sleeping), inject a clock, or move
the assertion to a tier that runs without contention. Never "retry until green".
*Check:* the suite must pass while the VM is deliberately loaded (`fleet-heavy` full gate alongside a fast gate)
and must not fail differently on a second run of the same tree.

## 4. Review economics

**R9 — Exactly one cross-family review per change.** One reviewer lane, one verdict
(`VERDICT: PASS | PASS-with-notes | FAIL`) with its evidence, on a pinned tip. A review that finds issues
files `review-finding` beads, and WHICH ONES HOLD THE LANDING is not a judgement call:

- **P0/P1 correctness or security findings HOLD the landing.** The branch goes back to its author. An
  override is Paul's alone, recorded on the bead with his words. (This rule was written the other way round
  first - "findings do not hold the landing" - and an independent reviewer called it out as wrong, correctly:
  "put it on main and fix it after" ships the defect to every lane and hides it from the gate that would
  have caught it.)
- **P2 correctness or security findings also hold** unless the reviewer explicitly records that the finding
  cannot be reached from the change under review, with the path that shows it.
- **P3 and everything cosmetic do not hold**: they become beads and the work lands, which is the "speed"
  half of this standard and the reason the round limit below exists at all.
- A **PASS-with-notes** verdict that carries an unaddressed P1/P2 is a FAIL for landing purposes. The
  verdict word is not the clearance; the findings are.

**R10 — Round limit.** A second review round is allowed **only** when the tip changed after the first verdict
(a new pin). A **third** FAIL is not a fourth round: it escalates to coord for a decision (park, split, or
escalate to Paul). Verdicts on a superseded pin are not verdicts.

*Measured today (hub DB, 566 beads):* 105 beads carry a `VERDICT:` line; **30 of them carry 3 or more**
(mean 2.6 rounds per reviewed bead, worst 15 — `fleet-1n0z`; 27 % of all verdict lines are FAIL; 415
FAIL-flavoured comments across the DB). At a lane spawn + a model turn + often a re-gate per round, that is the
single largest avoidable cost in the fleet after the gate itself.

*How to check:* count `VERDICT:` comments per bead —
`bd export --all | jq -r '[.id, ([.comments[]?.text | select(test("VERDICT"))] | length)] | @tsv' | sort -k2 -rn | head`.

## 5. Integration speed

**R11 — Batch the landing.** Every cleared item whose union is green lands on one tip behind **one** full gate;
only a red union splits the batch (oldest lands alone, the rest go back through the queue). The merger already
merges several cleared beads onto one tip (`roles/merger.md`); the check is whether the repos are *delivering*
it: landings per full-gate run.

**R12 — Never re-gate an unchanged tree.** The verdict is cached per commit **tree**; `fleet-check --status
<sha>` reads it. A second gate on the same tree is wasted capacity, and "re-run it to be sure" is forbidden in
`roles/common.md` for the same reason.

**R13 — Only the merger runs the full gate.** Implementers run the fast gate (R2) and nothing else.
*Measured today:* across the eleven project VMs, **915 of the 1 781 recorded full-gate runs came from a
non-merger lane — 54.0 h of VM time** (voicebox alone: 166 runs / 32.9 h, 77 % of its gate time). Where that
time bought a landing, it bought one the merger's gate would have re-bought anyway.
*Check:* `jq -r '.lane' ~/.fleet/checks/*.json | sort | uniq -c | sort -rn` (per VM; or `bin/fleet-budget --lanes`).

## 6. Coverage: a gate that runs nothing is a worse defect than a slow gate

**R14 — The gate must cover what a change can affect.** A repo whose gate runs none of its test files is
certifying nothing; a repo whose fast gate has unmapped changed files is guessing.
*Observed today:* `web-ai-showcase`'s `CHECK_CMD` runs nine `scripts/check-*.mjs` gates and **no test file**,
while the repo carries 47 `test/*.test.mjs` and its own CI runs `node --test "test/**/*.test.mjs"` — an 8 s
full gate that says nothing about the code. And every chrome-agent-platform fast record that carries a coverage
block (94 of them) names 1–6 changed files with no mapped suite, including changed *test* files that do not map
to themselves.
*Check:* the `unmapped`/`suites` block in the fast record; for the full gate, that at least one entry in the log
matches `^running|^== |^ok \|`.

**R15 — A gate marker is a contract: one anchored vocabulary shared by the producer and the consumer, and a
producer outside it reads UNKNOWN, never zero.** Coverage is only as true as the line it is read from: a
consumer that recognises a marker its producer never emits (or that matches a line which is not a marker)
reports coverage of something other than the run that happened.

| token | means | emitted by |
|---|---|---|
| `fast-gate: running: <suite>` | dispatched, outcome not yet known | `templates/new-project/tools/fast-gate.sh` |
| `fast-gate: passed: <suite>` | the suite executed and passed | template |
| `fast-gate: failed: <suite>` | it executed and failed | template |
| `fast-gate: unmapped: <path>` | a changed path with no suite — loud, exits non-zero | template |
| `fast-gate: ran: <suite>` / `completed:` | a project harness's own wording for the same two facts | the project's harness |
| `fast-gate: unknown: <reason>` | the gate never reached its harness (a fmt/lint failure) | any producer |
| `== tests/<suite>` / `-- <suite> finished in Ns` | the fleet's own fast gate starting and finishing a suite | `remote/fast-gate.sh` |

`remote/check-coverage.py` accepts exactly these, **anchored at line start with the `fast-gate:` prefix
required**: `^fast-gate:\s*(?:running|ran|passed|completed|failed):\s*(.*)$`, `^fast-gate:\s*unmapped:`,
`^fast-gate:\s*unknown:`. A project built from the template is inside the set by construction —
`tests/project-template.test.sh` D4/D5/D6/D9 pin it. The anchoring is not decoration: `fleet-agch` measured what
its absence costs — with the prefix OPTIONAL and the suite marker knowing only `passed|completed`, a **failing**
run (which reports the suites it dispatched) matched nothing and every changed file was published as unmapped
*at the moment every suite had run*, while a test **name** containing the token was harvested into file names:
**sixteen "files" on a run that had four**, several of them English words (`and`, `for`, `line`, `loud`, `out`,
`said`, `the`, `coverage`) plus a duration string.

*Check:* `grep -n 'fast-gate:' remote/check-coverage.py` prints the accepted vocabulary, and
`grep -n 'fast-gate:' templates/new-project/tools/fast-gate.sh` the template's producer. A producer outside the
vocabulary is not an error: it reads UNKNOWN by design — a missing verdict rather than a false PASS — and the
record must then name the changed files as **NOT demonstrated to be exercised** rather than listing them as
unmapped: `jq -r '.coverage.coverage, .coverage.unknown_reason' ~/.fleet/checks/<tree>.fast.json`.

## 7. How this is checked, and by whom

- `bin/fleet-budget` — per-VM: current medians per gate kind, the budget, the pass/fail, and the per-tier split
  from a cached log. Run it in the monthly `architecture-pass` and attach it to the pass's bead.
- The `architect` role owns R1–R8 (the shape of the repo) and files the beads; `coord` owns R9–R11 (sequencing
  and the review rounds); `merger` owns R11–R13 (batching and the single union gate); `implementer` owns the
  local shape of a change (R6, R8) and the tier its tests go into (R5).
- A budget is re-measured when the gate command or the suite changes materially (R4), and the monthly pass
  re-measures all of them.

## Appendix A — proof: this standard names the two failures that produced it

| what actually happened | rule that catches it | why it would have fired |
|---|---|---|
| `fleet-6fu3`: a suite wrote the VM's `~/.fleet/check.conf`, so gating destroyed the gate config; the failure was order-dependent and recurred every run | **P1 + P2** (§3) and R5 (isolation) | the suite's *own* write target is the check: a fresh `HOME=$(mktemp -d)` run, or the grep in P1's check, names it before it lands |
| `fleet-6fu3` also carried **8 verdicts and 15 FAIL-flavoured comments**; `fleet-1n0z` 15 verdicts, `fleet-wj4s` 12 | **R10** (§4) | a third FAIL on an unchanged tip is over the round limit: it escalates instead of looping |
| `fleet-lqta` / `fleet-32au`: the merger's full gate went red on `tests/cgroup-containment.test.sh` "for reasons that are NOT this branch" — a string present three times in every candidate tree; a re-run of the same tree passed | **P3** (§3) + R12 | the assertion measures the host under its own load; the rule requires the suite to pass under deliberate load, and names the re-run of an identical tree as the evidence that the failure is not the diff |
| `fleet-txtu`: a 15 s wall-clock bound expired under gate load and cascaded six dependent assertions | **P3** (§3) | same rule: latency bounds inside a gate are a defect unless the clock is injected |
| the fleet's own gate grew 287 → 1 515 tests in five days with **no budget** (25 s → 358 s) | **R1/R4** (§1) + R5 tiering | R4 requires the new median to be re-stated (and re-planned) when the command or the suite changes materially |
