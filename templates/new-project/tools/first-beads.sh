#!/usr/bin/env bash
# tools/first-beads.sh — the first work items of a new project, filed as beads in THIS project's DB.
#
# Run it from the project checkout, once, on the project VM (`bd` must be initialised there):
#   bash tools/first-beads.sh
#
# Why beads and not a checklist: "findings are work items or they are nothing" — a review or an audit whose
# output is prose produces no `bd ready` work and dies with the session (`~/fleet/docs/reviews.md`, and the
# incident behind it: a complete factory audit's 37 findings became 0 beads, fleet-clou). The same applies to
# a scaffold's TODOs: a TODO in a file is invisible to every board, and `bd ready` is what keeps a lane busy.
#
# IDEMPOTENT: every bead carries the label `first-beads`, and the script refuses to file anything if that
# label already exists. Re-running it is safe and prints what it found.
#
# These beads are deliberately UNASSIGNED: they are the project's backlog for autopilot / the coord to route.
# That is the opposite of the rule for a bead a lane creates for itself ("claim the moment you create a bead",
# `~/fleet/roles/common.md`) — the difference is who the work is for.
#
# Every description below is written in a single-quoted heredoc on purpose. Backticks and `$()` inside a
# double-quoted argument are executed by the shell BEFORE the tool sees them, which silently punches holes in
# prose that describes shell syntax (`roles/lessons.md`, "Backticks execute in ANY double-quoted CLI argument,
# not just a heredoc"; "Send prose in single quotes").
set -uo pipefail

ROOT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
cd "$ROOT" || exit 1

command -v bd >/dev/null 2>&1 || { echo "first-beads: no bd on PATH; run this on the project VM" >&2; exit 1; }

if bd list -l first-beads --status all --json 2>/dev/null | jq -e 'length > 0' >/dev/null 2>&1; then
  echo "first-beads: this project already has its first beads; nothing filed."
  bd list -l first-beads --status all 2>/dev/null | sed 's/^/  /'
  exit 0
fi

file() { # $1 title, $2 priority, $3 labels, stdin = description
  local title=$1 prio=$2 labels=$3 desc id
  desc=$(cat)
  id=$(bd create "$title" -t task -p "$prio" -l "first-beads,$labels" -d "$desc" --silent) \
    || { echo "first-beads: FAILED to file: $title" >&2; return 1; }
  echo "  $id  $title"
}

echo "first-beads: filing the first work items for this project"

# --- 1. the scaffold itself --------------------------------------------------------------------------
file "[scaffold] verify the scaffold on this VM, then replace the placeholder slice" 1 scaffold <<'DESC'
Context: this repo was created by `fleet new --template new-project --host <host-id>`, and every
`TODO(founder):` in it is still open. Track them here, and delete each from its file as it closes.

Do:
  1. `bash tools/fast-gate.test.sh` — the gate's own suite. If that does not pass, the repo IS the defect.
  2. `fleet-check --fast`, then read `~/.fleet/checks/$(git rev-parse 'HEAD^{tree}').fast.json` and check
     `suites`/`unmapped`/`omitted` are what you expect. Both gates must be in `~/.fleet/check.conf`
     (docs/speed.md R3); the fast one must be a strict subset and <= 60 s (R2).
  3. Replace `src/greet.ts` and its two suites with the first real slice (see the slice bead).
  4. Record the first full-gate measurement (R1: <= 300 s) in the LAND-SUMMARY of the change that adds it.

Sources: ~/fleet/docs/speed.md R1-R5, R14; ~/fleet/bin/fleet-check; ~/fleet/roles/lessons.md (fleet-1n0z).
DESC

# --- 2. the deploy pipeline --------------------------------------------------------------------------
file "[deploy-pipeline] deploy to <host-id> from CI, with a rollback and a prove-it-is-live check" 1 deploy <<'DESC'
Read `~/fleet/templates/hosts/<host-id>.md` first: it is the profile this repo's AGENTS.md section 2 was
generated from, and its platform claims stay tagged `[platform-docs, unverified in this fleet]` until
someone runs them.

Do:
  1. Wire the pipeline: `.github/workflows/check.yml` runs the full gate; the deploy runs from the default
     branch only, NEVER on every ref. Measured 2026-10-06: 13+ builds in two hours, 11 from non-default
     pushes, ~69% of the load from Dolt refs — and the recorded fix is config-side
     (roles/lessons.md, "Every ref push triggers a build").
  2. A production deploy is PAUL'S decision, not a lane's (roles/lessons.md, "Hub cannot authorise production
     changes"; roles/hub.md, "Trust boundary"). This bead records how the pipeline is authorised; it does not
     grant it.
  3. Record the exact deploy and rollback commands in an ADR, then MEASURE the host profile's `limits` and
     `checks` claims. Replace their `[platform-docs, unverified in this fleet]` tags with
     `[fleet: <this bead>]` and set `verified:` in `~/fleet/templates/hosts/<host-id>.md` — as its own
     change, because those files are shared by every project on the host.
  4. Prove it is live by DRIVING the deployed artefact, not by reading a build status
     (roles/lessons.md, "Landed is not served; check served bytes").
DESC

# --- 3. the first vertical slice ---------------------------------------------------------------------
file "[slice] first vertical slice: {{FIRST_MILESTONE}}" 1 slice <<'DESC'
The first end-to-end thing a user can do. Define it before writing it: the shape it takes IS the project's
architecture, and docs/speed.md orders the levers — test architecture first, then file layout and ownership,
then componentisation, then build.

Do:
  1. State the slice in one sentence a non-engineer can check, and the one behaviour that proves it.
  2. Lay it out so ONE lane's change touches FEW files, one file has one owner, and each module has a suite
     that maps to it in `tools/suite-map.tsv`. A change that must touch a dozen files is a layout finding:
     file it instead of pressing on (docs/speed.md R6; roles/common.md, "Speed is a design constraint").
  3. Put each test in the right tier: `tests/unit/**` (fast, pure, no browser, no server, no network) or
     `tests/integration/**`. A test that needs the machine cannot run in parallel and cannot be trusted —
     docs/speed.md R5/R7 and the P1/P2/P3 pathologies in section 3.
  4. Land it through the normal path: fast gate, ONE cross-family review with one verdict, `merge-queue`,
     then the merger (docs/speed.md R9-R13).
DESC

# --- 4. the threat model -----------------------------------------------------------------------------
file "[threat-model] bootstrap THREAT_MODEL.md for the first slice" 2 "threat-model,security" <<'DESC'
`THREAT_MODEL.md` exists in this repo as a scaffold: assets, trust boundaries, attacker capabilities and the
untrusted surfaces, with the entries THIS project's first slice creates.

The factory's `threat-model` station ("Bootstrap and maintain THREAT_MODEL.md from code, git history and
issue tracking") runs inside the nightly `project-audit` line on every project VM
(~/fleet/docs/factory-reviews.md). Do not wait for it to discover a surface you already know about, and do
not duplicate its output: read the nightly delta and search existing beads first
(`bd search "<keyword>" --status open --desc-contains`).

Then `vuln-discovery` -> `vuln-verify` -> `vuln-triage` are the stations that consume this file. Keep it
honest: an asset nobody would attack is not an asset, and an inflated model produces noise — and noise is
not output (roles/lessons.md, "Triage noise is not output").
DESC

# --- 5. accessibility and UI/UX ----------------------------------------------------------------------
file "[accessibility] accessibility + ui-ux pass over the first screen" 2 "accessibility,ui" <<'DESC'
Once the first screen exists, run the two stations that own this, against a worktree of the default branch:

    factory run accessibility --target <worktree> --sink file
    factory run ui-ux-audit  --target <worktree> --sink file

`--sink file` is required. On a repo whose AGENTS.md uses bd, the CLI's sink detection picks `beads`, and
every sink other than `file` is a publication boundary (roles/common.md, "Quality gates") — a lane's own gate
must not publish, and the higher-severity bands are dropped on the other sinks. Triage the delta into beads
yourself.

Check against, in this order:
  * the `modern-web-guidance` skill — installed fleet-wide on every project VM by `remote/skills.sh`, from
    GoogleChrome/modern-web-guidance — for the platform's native answer before any workaround;
  * `~/fleet/docs/house-style.md` for the fleet's tokens and do/don't list: measured contrast ratios, the
    3 px `:focus-visible` ring, 24x24 minimum targets, and the states matrix (default, hover, focus-visible,
    active, disabled, loading, empty, error, dark mode).

Every finding cites `file:line` and a measured ratio. An adjective is not a finding.
DESC

echo "first-beads: done. They are unassigned on purpose - \`bd ready\` will offer them to this VM's coord."
bd dolt push >/dev/null 2>&1 || echo "first-beads: (bd dolt push failed or is unsupported here; the coord will push)"
