#!/usr/bin/env bash
# tests/dispatch.test.sh - remote/dispatch.mjs (FLEET_MODE=lean) against stubbed gh / lanes.sh / fleet-send.
# Hermetic: a throwaway HOME, no network. DISPATCH_OVERRIDE=<path> tests another revision.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd); SRC=${DISPATCH_OVERRIDE:-$HERE/remote/dispatch.mjs}
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; pass=$((pass+1)); else echo "  FAIL $1: got '$2' want '$3'"; fail=$((fail+1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
H=$T/home; F=$T/fix; mkdir -p "$H/fleet/remote" "$H/fleet/bin" "$H/fleet/roles" "$H/.fleet/lanes" "$H/proj" "$F" "$T/bin"
cp "$SRC" "$H/fleet/remote/dispatch.mjs"; touch "$H/fleet/roles/qa.md"
echo proj > "$H/.fleet/project"; git -C "$H/proj" init -q && git -C "$H/proj" remote add origin https://github.com/o/r.git
cat > "$H/fleet/remote/lanes.sh" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$HOME/lanes.calls"; [ "$1" = spawn ] && echo "started $2"; exit 0
S
cat > "$H/fleet/bin/fleet-send" <<'S'
#!/usr/bin/env bash
echo "$FLEET_LANE>$2: $3" >> "$HOME/send.calls"
S
cat > "$T/bin/gh" <<S
#!/usr/bin/env bash
case "\$*" in
  *"pr list"*"--state open"*) cat $F/prs.json ;;
  *"pr list"*"--state merged"*) echo '[]' ;;
  *"issue list"*) cat $F/issues.json ;;
  "pr view "*) n=\$3; cat $F/view-\$n.json 2>/dev/null || echo '{"reviews":[],"comments":[]}' ;;
esac
S
cat > "$T/bin/curl" <<'S'
#!/usr/bin/env bash
echo '{"hold":{"mode":"off"}}'
S
chmod +x "$H/fleet/remote/lanes.sh" "$H/fleet/bin/fleet-send" "$T/bin/gh" "$T/bin/curl"
lane() { # name role bead busy idle_min
  printf "ROLE=%s\nMODEL=''\nWORKDIR=%s\nBEAD=%s\n" "$2" "$T/none" "$3" > "$H/.fleet/lanes/$1.conf"; touch -d '-2 hours' "$H/.fleet/lanes/$1.conf"
  printf '{"pid":1,"busy":%s,"last_turn_at":"%s","turns":3}' "$4" "$(date -u -d "-$5 min" +%FT%TZ)" > "$H/.fleet/lanes/$1.state.json"; }
lbl() { printf '[%s]' "$(printf '{"name":"%s"},' "$@" | sed 's/,$//')"; }
cat > "$F/issues.json" <<J
[{"number":10,"title":"task","labels":$(lbl task wave-2),"assignees":[]},
 {"number":11,"title":"found","labels":$(lbl found size-S),"assignees":[]},
 {"number":12,"title":"taken","labels":$(lbl task wave-1),"assignees":[{"login":"x"}]},
 {"number":13,"title":"has a PR","labels":$(lbl task wave-1),"assignees":[]},
 {"number":14,"title":"main red","labels":$(lbl main-red bug),"assignees":[]},
 {"number":15,"title":"planned later","labels":$(lbl task wave-1 needs-planning),"assignees":[]},
 {"number":32,"title":"mine","labels":$(lbl task),"assignees":[{"login":"x"}]}]
J
cat > "$F/prs.json" <<J
[{"number":40,"title":"other tool","headRefName":"antigravity/x","headRefOid":"aaaaaaaaaa","isDraft":false,"labels":[],"closingIssuesReferences":[{"number":13}],"body":"","updatedAt":"1"},
 {"number":30,"title":"needs review","headRefName":"fleet/a","headRefOid":"bbbbbbbbbb","isDraft":false,"labels":$(lbl ready),"closingIssuesReferences":[{"number":50}],"body":"","updatedAt":"1"},
 {"number":31,"title":"reviewed","headRefName":"fleet/b","headRefOid":"cccccccccc","isDraft":false,"labels":$(lbl ready),"closingIssuesReferences":[{"number":51}],"body":"","updatedAt":"1"},
 {"number":33,"title":"author","headRefName":"fleet/c","headRefOid":"dddddddddd","isDraft":true,"labels":[],"closingIssuesReferences":[{"number":32}],"body":"","updatedAt":"2"}]
J
echo '{"reviews":[{"id":"r1","body":"[fleet rev-31 m] VERDICT: PASS on head ccccccc","state":"COMMENTED"}],"comments":[]}' > "$F/view-31.json"
echo '{"reviews":[{"id":"r9","body":"[fleet rev-33 m] VERDICT: FAIL on head ddddddd - fix x.ts:3","state":"COMMENTED"}],"comments":[]}' > "$F/view-33.json"
echo '{"seen":{"33":["old"]}}' > "$H/.fleet/dispatch.json"
lane gh-20 implementer 'gh#20' false 30      # issue closed, no PR -> retired
lane gh-32 implementer 'gh#32' false 5       # its draft PR #33 got a FAIL -> woken
lane merger merger '' false 5
lane qa qa '' false 5                        # standing role lane -> stopped (becomes a scheduled pass)
run() { HOME=$H PATH="$T/bin:$PATH" FLEET_VM=vm FLEET_LEAN_WORKERS=3 FLEET_MAX_LANES=10 FLEET_LEAN_SWEEPS="qa:24" node "$H/fleet/remote/dispatch.mjs" "$@"; }
run >/dev/null 2>"$T/err"
calls=$(cat "$H/lanes.calls" 2>/dev/null); sends=$(cat "$H/send.calls" 2>/dev/null)
echo "1. one run"
check "1a main-red first, then tasks (workers 3, one busy author)" "$(grep -oE '^spawn gh-[0-9]+' <<<"$calls" | tr '\n' ' ')" "spawn gh-14 spawn gh-10 "
check "1b never an assigned issue, one another PR references, or needs-planning" "$(grep -cE 'gh-(12|13|15) ' <<<"$calls")" 0
check "1c ready fleet PR without a verdict gets a reviewer" "$(grep -c '^spawn rev-30 .*pr#30 reviewer' <<<"$calls")" 1
check "1d no reviewer when the head already has a verdict" "$(grep -c 'rev-31' <<<"$calls")" 0
check "1e other tools' PRs are not reviewed" "$(grep -c 'rev-40' <<<"$calls")" 0
check "1f lane whose issue closed is retired" "$(grep -c '^retire gh-20' <<<"$calls")" 1
check "1g author is woken by a FAIL on its PR" "$(grep -c '^dispatch>gh-32: \[review\] New feedback on your PR #33' <<<"$sends")" 1
check "1h' the wake carries the reviewer's words" "$(grep -c 'VERDICT: FAIL on head ddddddd' <<<"$sends")" 1
check "1h merger is woken for the PASS-on-head PR" "$(grep -c '^dispatch>merger: \[merge\].*#31' <<<"$sends")" 1
check "1i standing qa lane is stopped (sweep schedule)" "$(grep -c '^stop qa' <<<"$calls")" 1
: > "$H/lanes.calls"; : > "$H/send.calls"
run >/dev/null 2>&1
echo "2. second run, nothing changed on GitHub"
check "2a the same FAIL does not wake the author twice" "$(grep -c 'gh-32' "$H/send.calls")" 0
check "2b merger is not re-woken for the same head" "$(grep -c merger "$H/send.calls")" 0
check "2c issues already tried are not offered again" "$(grep -cE 'spawn gh-(14|10)' "$H/lanes.calls")" 0
echo "3. --dry-run changes nothing"
cp "$H/.fleet/dispatch.json" "$T/st"; : > "$H/lanes.calls"; rm -f "$H/.fleet/dispatch.json"
out=$(run --dry-run 2>&1)
check "3a dry run calls no lanes.sh" "$(wc -l < "$H/lanes.calls")" 0
check "3b dry run says what it would do" "$(grep -c '(dry) lanes.sh spawn gh-14' <<<"$out")" 1
echo "dispatch: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
