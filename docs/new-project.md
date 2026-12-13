# Starting a new project through the fleet

*What Paul asked for on 2026-10-11 — "I'd like also to be able to start new projects through this fleet …
a prompt (role maybe?) that really expands on a number of core constraints of the project, how it is hosted
… core constraints about reviews using the agents project we have, web development best practices with
modern-web-guidance, learnings from what we have been building, architecture best practices so we can have
hundreds of agents working on projects at the same time … also included other skills that we might need" —
and what now exists to answer it. Bead: `fleet-f93i`.*

Before this, `fleet new <project> [owner/repo]` only **adopted an existing repo**: there was no way to start
a project, no template, and nothing that carried the fleet's accumulated constraints into a fresh repo.
Every project so far re-learned them — a repo with no fast test tier, a landing path switched on "later",
review rounds with no limit.

## The pieces

| piece | what it is |
|---|---|
| `templates/new-project/` | a real, working repo skeleton. Not prose: `AGENTS.md` (the project's constraint file), `THREAT_MODEL.md`, `docs/adr/`, a fast tier and a full tier with affected-only selection and a fail-loud unmapped case, `tools/first-beads.sh`, and CI scoped to the default branch. |
| `templates/hosts/*.md` | one file per platform. A profile supplies every `{{HOST_*}}` value the template asks for, plus the platform's real constraints with a provenance tag on each. |
| `templates/hosts/required-keys.txt` | the single definition of the keys a profile must declare — read by `bin/fleet`, by `tests/project-template.test.sh` and by `templates/hosts/README.md`. |
| `roles/founder.md` | the lane that runs all of it: interview, scaffold, ADRs, provision, first beads, hand to a coord, retire. |
| `bin/fleet scaffold` / `bin/fleet new --template` | the mechanical half. `scaffold` writes the repo (no VM, no API call); `new --template` does that and then provisions as before, having installed both gates on the VM. |
| `tests/project-template.test.sh` | proves a scaffold is complete, in a temp dir, with no VM and no network. |

## What a new project actually gets, on day one

Read `templates/new-project/AGENTS.md` — it is generated per project, and every rule in it cites where it
came from. The short version:

1. **Two gates, installed.** `tools/fast-gate.sh` (affected-only, from `tools/suite-map.tsv`, **exits
   non-zero on a changed code file that maps to no suite**) and `tools/full-gate.sh` (static checks, every
   suite, then the browser tier through `tools/browser-gate.sh`). `fleet new --template` writes the repo's
   `tools/check.conf` to the VM's `~/.fleet/check.conf`, so
   `CHECK_CMD`/`CHECK_FAST_CMD` exist from the first commit. That matters because a repo with no fast tier is
   a defect (`docs/speed.md` R3) and `fleet-check` **never auto-detects a fast tier** — for a `package.json`
   repo its fallback full gate is `npm run build && npm test` with no fast tier at all (`bin/fleet-check`).
2. **The review rule, written down where lanes will read it.** One cross-family review per change, one
   verdict pinned to a sha, a second round only for a finding on a new tip, and a third FAIL escalating to
   coord rather than round four (`docs/speed.md` R9/R10; `roles/reviewer.md`). The nightly factory
   `project-audit` line and the daily/weekly/monthly cadence are named, with the rule that findings are
   beads or they are nothing (`docs/reviews.md`).
3. **The web-practice path.** The `modern-web-guidance` skill (installed fleet-wide by `remote/skills.sh`),
   the `modern-web` and `ui-ux-audit` stations, and `docs/house-style.md` with its measured ratios and states
   matrix.
4. **How it inherits the fleet's history.** Not by copying text: by `grep`-ing `roles/lessons.md` and by
   `docs/adr/` — the ADR convention is the scaffold's own ADR 0, because a decision that lives in a chat
   message dies with the session.
5. **The concurrency shape.** Test tiers, one owner per file, small surfaces, the collision check and the
   budget check in `AGENTS.md` §10 — `docs/speed.md` plus `roles/architect.md`, with the levers named in the
   order that pays.
6. **The observability contract, chosen by artefact kind.** `fleet scaffold --kind web-service` (the default)
   gives the repo the browser contract from `fleet-bopq`/`fleet-rs5x`: an enforced, app-specific CSP, the
   `Reporting-Endpoints` declaration, the CSP `report-to`/`report-uri` directives, a collector accepting both
   `application/reports+json` and `application/csp-report`, a private authenticated admin view, and bounded,
   redacted correlation-id tracing through one store. `--kind non-web-service` gets the trace/health/monitor
   contract and **no** browser headers; `--kind library` gets nothing unless its caller opts in. The
   reasoning, the header set and the MEASURED numbers (in Chrome 155, `report-uri` alone delivered a violation
   report immediately; adding `report-to` to the same policy delivered nothing in 70 s) are in the scaffold's
   `docs/observability.md` and `docs/adr/0001`, and the browser acceptance runs in the FULL gate through
   `tools/browser-gate.sh` — it SKIPs loudly where the tier does not apply.
7. **Five beads**, filed by `tools/first-beads.sh` in the project's own DB: the scaffold and its TODOs, the
   deploy pipeline, the first vertical slice, the threat model, the accessibility/UI pass.

## How a new host is added

**One file, and nothing else changes.** A host profile declares every key in
`templates/hosts/required-keys.txt` in a fenced ```yaml block, plus the prose parts
(`## What actually bites`, `## Lane checks`, `## How to add or change this profile`, `## Sources`), and every
statement in it carries either `[fleet: <path or bead>]` or `[platform-docs, unverified in this fleet]`.
There is no third option, because a claim nobody tested is a hypothesis (`roles/lessons.md`, *"Unreachable
because X" is a hypothesis about X until X is tested*).

```bash
cp templates/hosts/cloudflare.md templates/hosts/<new-id>.md    # start from the closest one
$EDITOR templates/hosts/<new-id>.md                             # all 17 keys, all 5 parts
bash tests/project-template.test.sh                             # keys present, values legal, placeholders resolve
bash bin/fleet scaffold probe --host <new-id> --dir /tmp/probe && rm -rf /tmp/probe
```

The template contains **no platform name anywhere** — it names `{{HOST_TEST_RUNNER}}`, and the profile
supplies the value. That is the whole extensibility mechanism, and it is checked: the test asserts that every
`{{HOST_*}}` placeholder the template uses resolves against every profile the fleet ships.

## The verification

```bash
bash tests/project-template.test.sh        # the scaffold, end to end, in a temp dir
bash bin/fleet scaffold probe --host deno --dir /tmp/probe
cd /tmp/probe && bash tools/fast-gate.test.sh && bash tools/full-gate.sh
```

`tests/project-template.test.sh` asserts, in a throwaway directory with no VM and no network:

- every shipped host profile declares **all 17 keys**, its values are legal (one line, no `"`, no `\`, no
  `|`), and the prose table in `templates/hosts/README.md` lists exactly the keys `required-keys.txt` defines;
- a scaffold leaves **no `{{…}}` anywhere**, every surviving marker is a `TODO(<owner>):`, and the result is
  a git repo with one commit;
- the scaffold's **fast gate fails loudly** on an unmapped changed file and passes on a mapped one, and the
  scaffold's own gate suite passes;
- the **full gate runs and passes**, so the repo is not born with a broken gate;
- `tools/first-beads.sh` files five beads with the right labels and priorities, and is idempotent;
- `roles/founder.md` exists and still contains its two refusals (host, first milestone).

## What has NO source in this fleet (read this before trusting the host profiles)

The brief asked for each constraint to cite a real source, and for the places with none to be named rather
than invented. These are the gaps, as of 2026-10-11:

1. **Cloudflare has no measured source in this fleet at all.** `grep -rli 'cloudflare\|wrangler\|workerd'` over
   `~/fleet` returns exactly two files, and both are the secrets registry (`dashboard/secrets.mjs` — one line
   mapping `CLOUDFLARE_API_TOKEN` to *"wrangler (Cloudflare Workers, Pages, R2)"*). So `templates/hosts/cloudflare.md`
   is tagged `[platform-docs, unverified in this fleet]` throughout, and its `verified:` key says `unverified`.
   Every platform-specific number Paul asked for — cold starts, request/subrequest limits, CPU ms, bundle-size
   ceilings, preview URLs, what `wrangler rollback` reverts to — is a **hypothesis** there, and the first
   project on that host is required to run `## Lane checks`, record the answers in an ADR and replace the tags.
   This is the honest answer, not a placeholder: there is nothing in this fleet to cite.
2. **The exact Deno Deploy deploy command and its limits are also unverified.** The host profile cites the
   fleet-measured facts it has (the pinned toolchain, `deno task deploy` from the secrets registry, the
   `deno task check` auto-detect, the build-rate incident, the quota lesson) and marks the CLI specifics
   unverified.
3. **There is no fleet operation that creates a GitHub repo.** `gh auth status` on the hub replies *"You are
   not logged into any GitHub hosts"* (measured 2026-10-11), and `fleet new` only *attaches* to a repo that
   already exists (`wire_integrations`, whose own warning tells you to install the exe.dev GitHub App on it).
   So `fleet scaffold` writes the repo and prints the push command; making the repo, and installing the App
   on it, is a step a human or an authenticated `gh` must do. The founder role files a bead and asks Paul one
   line rather than improvising credentials.
4. **`remote/lanes.sh` cannot spawn the `founder` role yet.** Its role list is a hardcoded regex in four
   places; measured on the hub: `lanes.sh spawn found-probe "" <bead> founder` → `bad role 'founder'`. Filed
   as **`fleet-u8yh`** with the exact lines. Until it lands, the founder can only be started by hand — the
   role file, the template and `fleet scaffold` are all complete and independent of it.
5. **The template cites a standard that was still landing when it was written.** `docs/speed.md` (the
   budgets R1–R14) and the role-file sections that express the same rules were, on 2026-10-11, on
   `fleet/speed-standard` and `fleet/gate-scope` and **not yet on `origin/main`** — a fresh project that
   clones the fleet repo before they land sees a citation to a file that is not there yet. The scaffold's
   `AGENTS.md` §3 says so explicitly and names the fallback (the role files, the `fleet-1ojy.*` beads, and the
   rules written out in full in that section), so nothing is blocked; but the two branches are a genuine
   dependency of this template's *citations*, and the reviewer should check the citations resolve on whatever
   tree is current when this lands.
6. **`fleet new` has not been run end-to-end against a real VM with `--template`** by the lane that wrote
   this: it costs a VM and creates integrations, which is Paul's call (`roles/hub.md`, "Trust boundary"). What
   *is* verified is everything that runs without one — the scaffold, the substitution, both gates on a real
   `deno`, the gate's own suite, the first beads, and the gate-config installation path down to the
   `base64`-and-`grep -c` step. The first real run is the acceptance test, and it should be recorded on
   `fleet-f93i`.

## Rolling it out

```bash
fleet scaffold mything --host deno --set MISSION="..." --set FIRST_MILESTONE="..."
# create owner/mything on GitHub with the exe.dev GitHub App installed, then push
fleet new mything example-org/mything --template new-project --host deno
fleet sh mything 'cd ~/mything && bash tools/first-beads.sh'
fleet send mything coord "first change goes through the review + merger path - see AGENTS.md section 5"
```

Or hand the whole thing to the role: `roles/founder.md` is the interview, the ADRs, the decisions and the
hand-off.
