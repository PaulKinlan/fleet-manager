#!/usr/bin/env bash
# tests/project-template.test.sh — regression tests for the new-project path: templates/**, the host-profile
# mechanism, `bin/fleet scaffold`, and roles/founder.md.
#
# Bead: fleet-f93i. Brief: ~/work/new-project-brief.md (2026-10-11).
#
# Self-contained: no VM, no exe.dev API, no network, no real beads DB, no real repo state. It builds
# throwaway repos under `mktemp -d` and stubs `bd`, so it runs on the hub inside the fleet's own gate in a
# few seconds. Run it directly:
#
#   bash tests/project-template.test.sh
#
# Why these cases: this machinery decides the constraints of every FUTURE project, and its failure mode is
# the quiet one — a scaffold that ships a `{{PLACEHOLDER}}` or a gate config that never got installed reads
# as prose to hundreds of agents, and a fast gate that silently selects nothing is a false-green generator
# (fleet-1n0z). So the cases below assert on what was WRITTEN and on EXIT CODES, not only on printed text,
# and the scaffolded repo's gates are actually EXECUTED (on the real pinned deno) rather than inspected.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PASS=0; FAIL=0; FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qE -- "$2" <<<"$1" && bad "$3" "expected NOT to match: $2" || ok "$3"; }
eq()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected '$3', got '$2'"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
# Hermetic HOME: the tests must not read the hub's ~/.fleet/local.conf, must not touch a shared path, and
# must leave nothing behind (docs/speed.md P1: a suite that writes a path the host also owns is red or green
# depending on execution order).
export HOME="$ROOT/home"; mkdir -p "$HOME/bin"
export PATH="$HOME/bin:$PATH"
NICE="nice -n 10"
# NOTE on the idiom used throughout: `grep -q ... <<<"$var"`, never `printf ... | grep -q ...`. With
# `set -o pipefail`, grep -q exits on the first match, the writer takes SIGPIPE, and the pipeline reports
# failure even though the match was found - measured here as a flaky assertion (A5 passed and failed on
# identical inputs). A test that is red or green depending on a race is a defect (docs/speed.md P1/P3).
export FAST_GATE_JOBS=2          # 2 vCPU, one heavy slot: keep the parallel suites bounded

TPL="$HERE/templates"
KEYS="$TPL/hosts/required-keys.txt"
REQ=$(grep -v '^#' "$KEYS" | grep -v '^[[:space:]]*$' | tr -d ' \r')

# --- deps the assertions genuinely need (a missing tool must be LOUD, not skipped) --------------------
command -v deno >/dev/null 2>&1 && ok "0a deno is on PATH (the scaffold's declared test runner)" \
  || bad "0a deno is on PATH" "no deno: every project VM gets it from remote/provision.sh (FLEET_DENO_VERSION);
      without it this suite cannot verify the fast gate at all, which is the point of the suite"
[ -x "$HERE/bin/fleet" ] || bad "0b bin/fleet is executable" "not found or not executable"

echo
echo "A. host profiles: one file per platform, one definition of the keys"

PROFILES=()
for f in "$TPL"/hosts/*.md; do
  case $(basename "$f") in README.md) continue ;; esac
  PROFILES+=("$f")
done
[ "${#PROFILES[@]}" -ge 2 ] && ok "A1 the fleet ships more than one host profile (${#PROFILES[@]})" \
  || bad "A1 at least two host profiles" "found ${#PROFILES[@]}: the mechanism is only extensible if a second one exists"

for f in "${PROFILES[@]}"; do
  name=$(basename "$f" .md)
  body=$(cat "$f")
  # the machine-readable half: a fenced yaml block, inside which every required key appears once
  block=$(awk '/^```yaml[ \t]*$/{inb=1;next} /^```[ \t]*$/{inb=0} inb' "$f")
  miss=""
  for k in $REQ; do
    grep -qE "^$k:[ \t]*[^ \t]" <<<"$block" || miss="$miss $k"
  done
  [ -z "$miss" ] && ok "A2 $name declares all $(printf '%s\n' $REQ | wc -l) required keys" \
    || bad "A2 $name declares every required key" "missing:$miss"
  # values are single-line, and contain no character that would break JSON or shell single quotes or a
  # markdown table cell - the scaffold substitutes them into all three
  badkeys=$(printf '%s\n' "$block" | grep -nE '["\\|]' || true)
  [ -z "$badkeys" ] && ok "A3 $name: every value is legal (no quote, backslash or pipe)" \
    || bad "A3 $name: values contain none of \" \\ |" "$badkeys"
  # a profile without a verified: line is a profile whose author never said whether the claims were tested
  grep -qE '^verified:' <<<"$block" && ok "A4 $name states its verified: status" \
    || bad "A4 $name has a verified: key" "no verified: line"
  hmiss=""
  for h in "## What actually bites" "## Lane checks" "## How to add or change this profile" "## Sources"; do
    grep -qF "$h" <<<"$body" || hmiss="$hmiss | $h"
  done
  [ -z "$hmiss" ] && ok "A5 $name has all four mandatory prose parts" \
    || bad "A5 $name has the mandatory prose parts" "missing:$hmiss"
  # provenance: the profile must not present platform claims as fleet facts. The tag vocabulary is what
  # makes a claim checkable, so every profile must use at least one of the two tags.
  grep -qF '[fleet:' <<<"$body" && ok "A6 $name tags at least one statement [fleet: ...]" \
    || bad "A6 $name tags a [fleet: ...] statement" "no provenance tags at all"
done

# the README's key table and required-keys.txt must be the same list: two lists that drift is how a key gets
# documented but never checked (bin/fleet-verdict-words.sh, fleet-fudl)
readme_keys=$(grep -oE '^\| `[a-z_]+`' "$TPL/hosts/README.md" | tr -d '|` ' | sort | tr '\n' ' ')
file_keys=$(printf '%s\n' $REQ | sort | tr '\n' ' ')
eq "A7 templates/hosts/README.md documents exactly the keys required-keys.txt defines" "$readme_keys" "$file_keys"

echo
echo "B. fleet scaffold: a repo that is complete, or nothing at all"

scaffold() { ( cd "$HERE" && bash bin/fleet scaffold "$@" 2>&1 ); }
out=$(scaffold probe --host deno --dir "$ROOT/probe"); rc=$?
eq "B1 scaffold exits 0" "$rc" 0
[ -d "$ROOT/probe/.git" ] && ok "B2 the result is a git repo" || bad "B2 the result is a git repo" "no .git"

ph=$(grep -rlF '{{' "$ROOT/probe" --exclude-dir=.git 2>/dev/null || true)
[ -z "$ph" ] && ok "B3 no unsubstituted {{placeholder}} anywhere in the scaffold" \
  || bad "B3 no unsubstituted placeholders" "found in: $ph"
# Every open marker must be a deliberate, owner-labelled TODO. Two failure shapes, two checks: a bare
# `TODO:` (nobody owns it), and a TODO(owner) with no colon (it does not say what the work is).
nb=$(grep -rhoE 'TODO:' "$ROOT/probe" --exclude-dir=.git 2>/dev/null | wc -l)
nu=$(grep -rhoE 'TODO\([a-z]+\)($|[^:])' "$ROOT/probe" --exclude-dir=.git 2>/dev/null | wc -l)
no=$(grep -rhoE 'TODO\([a-z]+\):' "$ROOT/probe" --exclude-dir=.git 2>/dev/null | wc -l)
[ "$nb" = 0 ] && [ "$nu" = 0 ] && [ "$no" -gt 0 ] && ok "B4 every open marker is TODO(<owner>): ($no of them)" \
  || bad "B4 every open marker is TODO(<owner>):" "bare=$nb unlabelled=$nu owned=$no"
has "$(cat "$ROOT/probe/AGENTS.md")" "TODO(founder): mission" "B5 an unanswered interview question becomes an explicit TODO"

fmiss=""
for f in AGENTS.md README.md THREAT_MODEL.md docs/adr/README.md docs/adr/0000-record-architecture-decisions.md \
         tools/fast-gate.sh tools/full-gate.sh tools/fast-gate.test.sh tools/suite-map.tsv tools/gate.conf \
         tools/verify-kinds.sh tools/verify-kinds.test.sh \
         tools/probe.sh tools/probe.test.sh \
         tools/check.conf tools/first-beads.sh .github/workflows/check.yml; do
  [ -e "$ROOT/probe/$f" ] || fmiss="$fmiss $f"
done
[ -z "$fmiss" ] && ok "B6 every file the scaffold promises exists" || bad "B6 the scaffolded file set" "missing:$fmiss"
ls "$ROOT/probe"/tests/unit/*.test.ts >/dev/null 2>&1 && ls "$ROOT/probe"/tests/integration/*.test.ts >/dev/null 2>&1 \
  && ok "B7 both tiers exist and are non-empty" || bad "B7 both test tiers exist" "unit and/or integration suite missing"

n=$(git -C "$ROOT/probe" rev-list --count HEAD 2>/dev/null); eq "B8 the scaffold is committed (1 commit)" "$n" "1"
st=$(git -C "$ROOT/probe" status --porcelain 2>/dev/null); eq "B9 the scaffold tree is clean" "$st" ""
subj=$(git -C "$ROOT/probe" log -1 --format=%s)
has "$subj" "scaffold:" "B10 the commit subject says what it is (a reader cannot see a diff's intent)"
body=$(git -C "$ROOT/probe" log -1 --format=%B)
has "$body" "docs/speed.md" "B11 the commit body cites the standard it is built to"

# the gates are wired into the VM's check.conf when `fleet new --template` provisions - which we cannot run
# here, so assert the contract that makes it work: both commands present, fast is the smaller window
cc=$(cat "$ROOT/probe/tools/check.conf")
has "$cc" 'CHECK_CMD=' "B12 tools/check.conf sets the full gate"
has "$cc" 'CHECK_FAST_CMD=' "B13 tools/check.conf sets the fast gate (docs/speed.md R3)"
ft=$(grep -oE '^CHECK_TIMEOUT=[0-9]+' "$ROOT/probe/tools/check.conf" | cut -d= -f2)
ff=$(grep -oE '^CHECK_FAST_TIMEOUT=[0-9]+' "$ROOT/probe/tools/check.conf" | cut -d= -f2)
[ -n "$ft" ] && [ -n "$ff" ] && [ "$ff" -lt "$ft" ] && ok "B14 the fast window is smaller than the full one" \
  || bad "B14 fast timeout < full timeout" "CHECK_TIMEOUT=$ft CHECK_FAST_TIMEOUT=$ff"

out=$(scaffold probe --host deno --dir "$ROOT/probe" --if-absent)
has "$out" "already exists" "B15 --if-absent keeps an existing checkout (fleet new --template relies on it)"
out=$(scaffold probe2 --host no-such-host --dir "$ROOT/probe2"); rc=$?
[ "$rc" != 0 ] && [ ! -d "$ROOT/probe2" ] && ok "B16 an unknown host refuses and writes nothing" \
  || bad "B16 unknown host refuses" "rc=$rc dir=$([ -d "$ROOT/probe2" ] && echo exists)"

# every shipped profile must scaffold: this is the assertion that makes "add a host = add one file" true
for f in "${PROFILES[@]}"; do
  n=$(basename "$f" .md)
  d="$ROOT/p-$n"
  out=$(scaffold "p-$n" --host "$n" --dir "$d"); rc=$?
  okfile=1
  [ "$rc" = 0 ] || okfile=0
  grep -rqF '{{' "$d" --exclude-dir=.git 2>/dev/null && okfile=0
  grep -qF -- "$n" "$d/AGENTS.md" || okfile=0
  [ "$okfile" = 1 ] && ok "B17 --host $n scaffolds a complete repo" \
    || bad "B17 --host $n scaffolds a complete repo" "$out"
done

echo
echo "C. the fail-closed rules (a placeholder that ships is worse than no scaffold)"

# A private copy of the tooling, so a deliberately broken template/profile can be tested without touching
# the real ones.
FAKE="$ROOT/fake"; mkdir -p "$FAKE/bin"
cp "$HERE/bin/fleet" "$FAKE/bin/"; cp "$HERE/fleet.conf" "$FAKE/"
cp -r "$TPL" "$FAKE/templates"
fake() { ( cd "$FAKE" && bash bin/fleet scaffold "$@" 2>&1 ); }

printf '{{NOPE}}\n' > "$FAKE/templates/new-project/BROKEN.md"
out=$(fake broken --host deno --dir "$ROOT/broken"); rc=$?
eq "C1 a placeholder nothing supplies is refused (rc)" "$rc" 1
has "$out" "but nothing supplies it" "C2 ... and the message names the placeholder"
[ ! -d "$ROOT/broken" ] && ok "C3 a refused scaffold removes the partial tree" \
  || bad "C3 a refused scaffold removes the partial tree" "$ROOT/broken still exists"

cat > "$FAKE/templates/hosts/short.md" <<'SHORT'
# an intentionally incomplete profile: a yaml block that declares two of the required keys
```yaml
id: short
runtime: x
```
SHORT
out=$(fake broken --host short --dir "$ROOT/broken2"); rc=$?
[ "$rc" != 0 ] && ok "C4 a profile missing required keys is refused" || bad "C4 incomplete profile refused" "$out"
has "$out" "does not declare" "C5 ... and names the missing keys"
[ ! -d "$ROOT/broken2" ] && ok "C6 ... and writes nothing" || bad "C6 writes nothing" "dir exists"

out=$(fake broken --host deno --dir "$ROOT/broken3" --template no-such-template); rc=$?
[ "$rc" != 0 ] && ok "C7 an unknown template is refused" || bad "C7 unknown template refused" "$out"

echo
echo "D. the scaffolded repo's gates actually run (the 'not born defective' proof)"

P="$ROOT/probe"
# One invocation per case: `out=$(run_fast ...); rc=$?` gets both the output and the real exit status, so a
# case never runs the gate twice (the fast gate's whole point is that it is cheap, and this suite should not
# be the thing that makes the fleet's own gate slower).
run_fast()  { ( cd "$P" && $NICE bash tools/fast-gate.sh "$@" 2>&1 ); }

mapfile -t prof_suites < <(run_fast --list --changed src/greet.ts)
has "$(printf '%s\n' "${prof_suites[@]}")" "tests/unit/greet.test.ts" "D1 the map selects the unit suite"
has "$(printf '%s\n' "${prof_suites[@]}")" "tests/integration/greet.integration.test.ts" "D2 ... and the integration suite"

out=$(run_fast --changed src/greet.ts); rc=$?
eq "D3 the fast gate passes on a mapped change (real deno)" "$rc" 0
has "$out" "fast-gate: passed: tests/unit/greet.test.ts" "D4 ... and prints the marker the fleet's record parser reads"

out=$(run_fast --changed src/brand-new-module.ts); rc=$?
has "$out" "fast-gate: unmapped: src/brand-new-module.ts" "D5 an unmapped changed module is named in the record's vocabulary"
[ "$rc" != 0 ] && ok "D6 ... and exits non-zero (fail loud, not fail silent)" || bad "D6 unmapped exits non-zero" "rc=$rc"

out=$(run_fast --changed docs/adr/README.md); rc=$?
eq "D7 an exempt path passes and runs nothing" "$rc" 0
has "$out" "no suites affected" "D8 ... and says so"

# the git path, not just --changed: commit to a branch and let the gate work out the changed set
git -C "$P" checkout -q -b feature
printf '\n// changed by the test\n' >> "$P/src/greet.ts"
git -C "$P" -c user.email=t@t -c user.name=t commit -qam "change greet"
out=$(run_fast); rc=$?
has "$out" "fast-gate: running: tests/unit/greet.test.ts" "D9 without --changed the gate derives the changed set from git"
[ "$rc" = 0 ] && ok "D10 the git-derived run passes" || bad "D10 git-derived run passes" "$out"

out=$(cd "$P" && $NICE bash tools/fast-gate.test.sh 2>&1); rc=$?
eq "D11 the scaffold's own gate suite passes" "$rc" 0
has "$out" "0 failed" "D12 ... and reports zero failures"

out=$(cd "$P" && $NICE bash tools/full-gate.sh 2>&1); rc=$?
eq "D13 the FULL gate passes on the fresh repo" "$rc" 0
has "$out" "full gate: PASS" "D14 ... and says PASS"
has "$out" "browser-gate:" "D14b ... having run the browser tier (tools/browser-gate.sh)"

# The gate's printed markers are a PROTOCOL: the fleet's own record parser reads them. Asserting the
# producer's wording alone would not prove the two agree (bin/fleet-verdict-words.sh / fleet-fudl: the same
# vocabulary written out in two components is how one tool stops seeing what another emits), so drive the
# real parser over the real log.
COV="$HERE/remote/check-coverage.py"
run_fast_log() { ( cd "$P" && $NICE bash tools/fast-gate.sh "$@" ) > "$ROOT/fast.log" 2>&1; }
run_fast_log
sha=$(git -C "$P" rev-parse HEAD)
cov=$(python3 "$COV" "$ROOT/fast.log" "$P" "$sha" 'bash tools/fast-gate.sh' 2>/dev/null)
has "$cov" "tests/unit/greet.test.ts" "D15 the fleet's coverage parser sees the suite the gate executed"
[ "$(jq -r '.unmapped | length' <<<"$cov" 2>/dev/null)" = 0 ] \
  && ok "D16 ... and reports no unmapped change on a fully-mapped diff" \
  || bad "D16 no unmapped change on a mapped diff" "$cov"

( cd "$P" && printf '// a module with no suite\n' > src/orphan.ts && git add src/orphan.ts \
  && git -c user.email=t@t -c user.name=t commit -qm "orphan" )
run_fast_log
cov=$(python3 "$COV" "$ROOT/fast.log" "$P" "$(git -C "$P" rev-parse HEAD)" 'bash tools/fast-gate.sh' 2>/dev/null)
if jq -e '.unmapped | index("src/orphan.ts")' <<<"$cov" >/dev/null 2>&1; then
  ok "D17 ... and the fail-loud case lands in the record as unmapped"
else
  bad "D17 ... and the fail-loud case lands in the record as unmapped" "$cov"
fi

# The generated constraint file is the deliverable, not decoration: spot-check that it carries the rule set
# and the citations, because that file is what every future lane reads first.
ag=$(cat "$P/AGENTS.md")
has "$ag" "one cross-family review" "D18 AGENTS.md states the review rule"
has "$ag" "docs/speed.md" "D19 ... cites the speed standard"
has "$ag" "roles/lessons.md" "D20 ... and the lessons file"
has "$ag" "docs/factory-reviews.md" "D21 ... and the factory's nightly line"
has "$ag" "docs/house-style.md" "D22 ... and the fleet's UI house style"

echo
echo "E. the first beads are filed, idempotently, with sources"

mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/bd" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$BD_LOG"
case "${1:-}" in
  list) printf '%s' "${BD_LIST_JSON:-[]}" ;;
  create) printf 'tk-scaffold-%s\n' "$(grep -c '^create' "$BD_LOG" 2>/dev/null || echo 1)" ;;
  *) : ;;
esac
STUB
chmod +x "$ROOT/bin/bd"
export BD_LOG="$ROOT/bd.log"; : > "$BD_LOG"

out=$(cd "$P" && PATH="$ROOT/bin:$PATH" bash tools/first-beads.sh 2>&1); rc=$?
eq "E1 first-beads exits 0" "$rc" 0
n=$(grep -c '^create' "$BD_LOG"); eq "E2 it files five work items" "$n" "5"
n=$(grep -c -- '-l first-beads,' "$BD_LOG"); eq "E3 every one carries the first-beads label" "$n" "5"

# a bead whose description cites nothing is an opinion with a tracker entry
creates=$(tr '\n' ' ' < "$BD_LOG")
has "$creates" "docs/speed.md" "E4 the bead bodies cite the speed standard"
has "$creates" "roles/lessons.md" "E5 ... and the lessons file"
has "$creates" "sink file" "E6 ... and the sink rule for a lane's own factory station"

: > "$BD_LOG"; export BD_LIST_JSON='[{"id":"tk-scaffold-1","status":"open"}]'
out=$(cd "$P" && PATH="$ROOT/bin:$PATH" bash tools/first-beads.sh 2>&1); rc=$?
eq "E7 a second run exits 0" "$rc" 0
eq "E8 ... and files nothing (idempotent)" "$(grep -c '^create' "$BD_LOG" || true)" "0"

echo
echo "F. roles/founder.md: the role, and what it refuses"

FR="$HERE/roles/founder.md"
[ -f "$FR" ] && ok "F1 roles/founder.md exists" || bad "F1 roles/founder.md exists" "missing"
fb=$(cat "$FR" 2>/dev/null)
has "$fb" "without a host choice and a first milestone" "F2 it refuses to start without a host and a milestone"
has "$fb" "docs/speed.md" "F3 it cites the speed standard"
has "$fb" "roles/hub.md" "F4 it cites the trust boundary that gates \`fleet new\`"
has "$fb" "docs/adr" "F5 it records decisions as ADRs in the repo"
has "$fb" "landing path" "F6 it wires the landing path from the first change"
has "$fb" "unverified in this fleet" "F7 it warns about a host profile's unverified platform claims"
has "$fb" "retire" "F8 it retires itself (a specialist lane must give the CPU back)"

echo
echo "G. the docs that carry the mechanism"

for d in "README.md" "docs/new-project.md"; do
  [ -f "$HERE/templates/$d" ] || [ -f "$HERE/$d" ] && ok "G1 $d exists" || bad "G1 $d exists" "missing"
done
tp=$(cat "$HERE/templates/README.md" 2>/dev/null)
has "$tp" "required-keys.txt" "G2 templates/README.md names the single definition of the host keys"
has "$tp" "fail" "G3 templates/README.md states that the scaffold fails closed"
np=$(cat "$HERE/docs/new-project.md" 2>/dev/null)
has "$np" "unverified in this fleet" "G4 docs/new-project.md names what is NOT sourced rather than inventing it"
has "$np" "fleet-u8yh" "G5 ... including the bead for the one change this needed outside its own files"

echo
echo "H. the artefact kind, --set, and the observability overlay the scaffold carries"

# fleet-bopq: the founder records the artefact KIND before scaffolding, and the kind decides whether the repo
# carries a browser reporting contract at all. fleet-rs5x is the overlay itself. Both are asserted here
# because a scaffold that silently loses either one is invisible until a project is three lanes deep.

# H1-H4: --set actually substitutes. It did NOT before this change - jq's `capture` output was merged with
# `add`, so every --set was dropped and the key fell back to TODO(founder). No test covered it because the
# only keys it was ever used for are TODOABLE.
out=$(scaffold setprobe --host deno --dir "$ROOT/setprobe" \
  --set MISSION="one sentence about the thing" --set FIRST_MILESTONE="the first thing works"); rc=$?
eq "H1 a scaffold with --set exits 0" "$rc" 0
sp=$(cat "$ROOT/setprobe/AGENTS.md")
has "$sp" "one sentence about the thing" "H2 --set substitutes the value (jq add over capture silently dropped it)"
hasnt "$sp" "TODO(founder): mission" "H3 ... so the marker for that key is gone"
has "$sp" "TODO(founder): audience" "H4 ... while an unanswered key is still an explicit TODO"

# H5-H8: the kind is validated at scaffold time and RECORDED IN THE SOURCE, because it is what the run-time
# modules branch on (`src/obs/config.ts`), not a comment.
k=$(cat "$ROOT/probe/src/obs/config.ts")
has "$k" 'ARTEFACT_KIND: string = "web-service"' "H5 --kind defaults to web-service"
out=$(scaffold kprobe --host deno --kind non-web-service --dir "$ROOT/kprobe"); rc=$?
eq "H6 --kind non-web-service scaffolds" "$rc" 0
has "$(cat "$ROOT/kprobe/src/obs/config.ts")" 'ARTEFACT_KIND: string = "non-web-service"' \
  "H7 ... and records it in src/obs/config.ts"
out=$(scaffold kprobe --host deno --kind microservice --dir "$ROOT/kprobe-bad"); rc=$?
[ "$rc" != 0 ] && [ ! -d "$ROOT/kprobe-bad" ] && ok "H8 an unknown kind is refused and writes nothing" \
  || bad "H8 unknown kind refused" "rc=$rc dir=$([ -d "$ROOT/kprobe-bad" ] && echo exists)"

# H9-H11: the overlay is IN the scaffold, in the files the suite map claims.
omiss=""
for f in src/obs/config.ts src/obs/ids.ts src/obs/redact.ts src/obs/store.ts src/obs/trace.ts \
         src/obs/reports.ts src/obs/health.ts src/obs/version.ts src/obs/runtime.ts src/obs/headers.ts \
         src/obs/admin.ts src/obs/service.ts docs/observability.md \
         docs/adr/0001-artefact-kind-and-observability.md \
         tools/browser-gate.sh tools/browser-gate.test.sh tests/browser/obs-browser.test.ts \
         tests/unit/obs-version.test.ts; do
  [ -e "$ROOT/probe/$f" ] || omiss="$omiss $f"
done
[ -z "$omiss" ] && ok "H9 every observability file the scaffold promises exists" \
  || bad "H9 the observability file set" "missing:$omiss"
sm=$(cat "$ROOT/probe/tools/suite-map.tsv")
has "$sm" "src/obs/admin.ts" "H10 the suite map names the overlay's modules (one row per module)"
has "$sm" "!tests/browser/**" "H11 ... and exempts the browser tier from the fast gate"
# H11a: the version module — the one that answers "is my landing actually serving" — is mapped to the suite
# that covers it, or a change to it would run no test at all.
has "$sm" "src/obs/version.ts" "H11a the suite map covers the version/deploy facts"
# H11b: /health is at the ROOT in the composed service. Paul's directive names the path, and a route that moved
# behind a prefix would still pass every other assertion here.
has "$(cat "$ROOT/probe/src/obs/service.ts")" 'url.pathname === "/health"' \
  "H11b the service serves /health at the root"

# H12-H15: the kind guards RESOLVE. A guarded suite that is never run is the failure this pair exists to
# catch: the same acceptance case must be 'ok' for a web service and 'ignored' for a non-web one, and the
# refusal that only a non-web service must have must be the other way round.
web="$ROOT/obsweb"; worker="$ROOT/obsworker"
scaffold obsweb --host deno --kind web-service --dir "$web" >/dev/null
scaffold obsworker --host deno --kind non-web-service --dir "$worker" >/dev/null
# NO_COLOR: deno colourises a test name and its `... ok` suffix separately, so a -F grep for the
# whole line fails on the escape between them. Asserting on the plain text is the point, not on the paint.
webout=$(cd "$web" && NO_COLOR=1 $NICE deno test tests/unit tests/integration 2>&1)
has "$webout" "obs/service: the reporter posts both payload types to one sink, and both are accepted ... ok" \
  "H12 for a web service the web acceptance RUNS"
has "$webout" "0 failed" "H13 ... and nothing fails"
workerout=$(cd "$worker" && NO_COLOR=1 $NICE deno test tests/unit tests/integration 2>&1)
has "$workerout" "obs/service: the reporter posts both payload types to one sink, and both are accepted ... ignored" \
  "H14 for a non-web service the same case is ignored, not silently absent"
has "$workerout" "obs/service: a non-web-service scaffold has no browser composition at all (fleet-bopq) ... ok" \
  "H15 ... and the refusal it must have does run"
# H15b-H15d (fleet-1syg): the skip notice must not OVERSTATE. It used to say every test in the integration file was
# ignored, which is false for a real different kind - the composition and library-hook tests run there ("3 passed,
# 0 failed, 16 ignored"). A banner that overstates a skip is how a reader learns to distrust the honest part of it,
# so the claim is asserted in both directions, from the runs above and from the raw template.
has "$workerout" "The web-service tests in this file are IGNORED; the composition and library-hook tests" \
  "H15b a real different kind is told WHICH tests still run"
hasnt "$workerout" "Every test in this file is IGNORED" \
  "H15c ... and is not told that everything was ignored"
# In the UNSUBSTITUTED template the blunt claim is TRUE, and it must stay: that is the case it was written for.
tplout=$(cd "$HERE/templates/new-project" && NO_COLOR=1 $NICE deno test tests/integration/obs-service.integration.test.ts 2>&1)
has "$tplout" "Every test in this file is IGNORED" "H15d an unscaffolded template still says so plainly"

# H16-H18: the browser gate knows which kind it is looking at, and does not fail where the tier does not apply.
gw=$(cd "$web" && bash tools/browser-gate.sh --list 2>&1)
has "$gw" "tests/browser/obs-browser.test.ts" "H16 --list names the browser suite for a web service"
gw=$(cd "$worker" && bash tools/browser-gate.sh 2>&1); rc=$?
has "$gw" "SKIP kind=non-web-service" "H17 a non-web service SKIPs the browser tier, naming its kind"
[ "$rc" = 0 ] && ok "H18 ... and exits 0 (a gate must not fail outside the diff)" || bad "H18 exits 0" "rc=$rc"

out=$(cd "$web" && $NICE bash tools/browser-gate.test.sh 2>&1); rc=$?
eq "H19 the browser gate's own suite passes" "$rc" 0
has "$out" "0 failed" "H20 ... with zero failures"

# H21-H23: a MACHINE with no browser is a FAILURE for a web service, not a quiet skip. The first version of
# tools/browser-gate.sh exited 0 with "SKIP", so tools/full-gate.sh printed "full gate: PASS" having driven no
# browser at all - certifying exactly the claim the tier exists to make (Paul, 2026-08-14, and a review finding
# on fleet-rs5x). BROWSER_GATE_BROWSERS is the supported way to simulate a VM without a browser: hiding one by
# reordering PATH tests nothing, because a real Chrome sits at /usr/bin.
gw=$(cd "$web" && BROWSER_GATE_BROWSERS=definitely-not-a-browser bash tools/browser-gate.sh 2>&1); rc=$?
[ "$rc" != 0 ] && ok "H21 with no browser the browser tier FAILS instead of passing" \
  || bad "H21 no browser is a failure" "rc=$rc"
has "$gw" "CANNOT RUN" "H22 ... and says why, in the output"
gw=$(cd "$web" && BROWSER_GATE_BROWSERS=definitely-not-a-browser BROWSER_GATE_ALLOW_SKIP=1 bash tools/browser-gate.sh 2>&1); rc=$?
[ "$rc" = 0 ] && ok "H23 ... unless the operator explicitly accepts an unverified run" \
  || bad "H23 explicit skip is allowed" "rc=$rc"
has "$gw" "UNVERIFIED" "H24 ... and the line says the acceptance is unverified, not that it passed"

# H25: the full gate must carry that state into its FINAL line, so a skipped tier cannot read as a plain PASS.
fg=$(cd "$web" && BROWSER_GATE_BROWSERS=definitely-not-a-browser BROWSER_GATE_ALLOW_SKIP=1 $NICE bash tools/full-gate.sh 2>&1); rc=$?
has "$fg" "WITHOUT the browser tier" "H25 the full gate's verdict names a skipped browser tier"
has "$fg" "UNVERIFIED" "H26 ... and calls the acceptance unverified"

# H27-H28: a --set value that contains a NEWLINE survives. It used to be truncated at the newline, and a
# continuation containing '=' invented a second KEY=value pair (review finding, fleet-rs5x).
nl=$(scaffold nlprobe --host deno --dir "$ROOT/nlprobe" --set MISSION=$'line one of the mission\nline two of the mission'); rc=$?
eq "H27 a scaffold with a multi-line --set exits 0" "$rc" 0
has "$(cat "$ROOT/nlprobe/AGENTS.md")" "line two of the mission" "H28 ... and the second line is not truncated"

# H29/H30 (fleet-uoac): the TEMPLATE cannot execute its own kind-gated tiers - the kind is substituted at
# scaffold time - so tools/verify-kinds.sh scaffolds one tree per kind and runs the real thing there. Its suite
# belongs to the TEMPLATE, not to a scaffold (in a scaffold the tool is correctly inert), so it runs from
# templates/new-project here; the scaffolding path itself is opt-in inside that suite (VERIFY_KINDS_REAL=1) and
# says so when it did not run, and B6 already asserts that both files ship into a scaffold.
# Capture the ACTUAL nested run. A union gate has seen H29/H30 red while the same tree passed in
# another run; without its child output and conditions the failed gate cannot identify what failed.
# Log only selected non-secret environment, never the complete environment.
printf '  H29 child context: cmd=%q cwd=%q HOME=%q TMPDIR=%q FAST_GATE_JOBS=%q VERIFY_KINDS_REAL=%q NICE=%q load=%s\n' \
  "$NICE bash tools/verify-kinds.test.sh" \
  "$HERE/templates/new-project" "$HOME" "${TMPDIR:-<unset>}" "${FAST_GATE_JOBS:-<unset>}" \
  "${VERIFY_KINDS_REAL:-<unset>}" "$NICE" "$(cat /proc/loadavg 2>/dev/null || echo unavailable)"
h29_start=$(date +%s%3N)
out=$(cd "$HERE/templates/new-project" && $NICE bash tools/verify-kinds.test.sh 2>&1); rc=$?
printf '  H29 child result: rc=%s elapsed_ms=%s load=%s; captured output follows:\n%s\n  H29 child output ends\n' \
  "$rc" "$(( $(date +%s%3N) - h29_start ))" "$(cat /proc/loadavg 2>/dev/null || echo unavailable)" "$out"
eq "H29 the kind-certification tool's own suite passes against the TEMPLATE" "$rc" 0
has "$out" "0 failed" "H30 ... and reports zero failures"

echo
if [ "$FAIL" -eq 0 ]; then
  echo "project-template: $PASS passed, 0 failed"
  exit 0
fi
echo "project-template: $PASS passed, $FAIL FAILED"
for t in "${FAILED_TESTS[@]}"; do echo "  FAILED: $t"; done
exit 1
