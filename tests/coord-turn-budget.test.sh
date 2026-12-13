#!/usr/bin/env bash
# A coordinator's long turn makes the fleet unreachable; the watchdog must STEER it to yield, not tell it.
#
# WHY (Paul, 2026-10-12, urgent: "The coords role is to delegate instantly. Why is it in a 30 minute turn?"):
# the hub coord ran a 30-minute, 100+ call turn doing bead analysis and gate-record reading - all work that
# exists to be delegated. Three symptoms came from that one cause: the relay looked DEAD (inbound delivery
# waits for the turn to end, so a `followUp` becomes a LATER turn), a "flapping" alert fired (a turn longer than
# the restart threshold reads as a stall), and replies to Paul arrived 20+ minutes late. The existing
# unbounded-command rule cannot catch it: the coord is not stuck on one command, it is doing hundreds of short
# ones, so `busy` is true and every call is individually bounded.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }
W="$HERE/watchdog/watchdog.mjs"; I="$HERE/inbox/server.mjs"; C="$HERE/roles/coord.md"

# 1. The rule exists and keys on turn AGE, which is what the status payload already exposes.
grep -q "turn_age_min" "$W" && pass "the watchdog reads turn_age_min" || fail "no turn-age rule"
grep -q "coordTurnMin" "$W" && pass "there is a configurable bound (T.coordTurnMin)" || fail "no bound configured"
grep -q "FLEET_WD_COORD_TURN_MIN" "$W" && pass "and it is overridable via FLEET_WD_COORD_TURN_MIN" || fail "not overridable"

# 2. IT MUST BE SCOPED TO THE COORD. A blanket turn cap would interrupt real work: a merger legitimately waits
#    on a 25-45 minute gate and an implementer legitimately runs a long suite.
grep -q '(x.role === "coord" || x.role === "hub")' "$W" && pass "the rule applies to coordinators only (project coord + hub coord)" || fail "the rule is not role-scoped or misses the hub coord"
grep -qE 'lanes\.filter\(\(x\) => x\.role === "merger"' "$W" && fail "the rule also targets the merger, which must wait on gates" \
  || pass "the merger is not subject to it (it must be able to wait on a gate)"

# 3. IT MUST STEER, NOT TELL. A `tell` is a follow-up that waits for the turn to end, so it would arrive exactly
#    too late - the correction is about a turn that is still running.
grep -q "const steer = " "$W" && pass "the watchdog has a steer helper" || fail "no steer helper"
grep -q 'mode: "steer"' "$W" && pass "and it requests a steer from the inbox" || fail "the steer helper does not ask for a steer"
# The rule sends via steerRaw (the caller logs the action once), so assert the STEER REQUEST, not the helper
# name: the first version of this assertion pinned `steer(vm, l.lane,` and failed when the call was refactored to
# avoid double-logging - an assertion on an implementation detail rather than the behaviour.
grep -q 'steerRaw(vm, l.lane,' "$W" && pass "the coord rule steers (via steerRaw, so it logs one action)" \
  || fail "the coord rule does not steer, so the correction would queue behind the turn"
grep -q 'mode === "steer"' "$I" && pass "and the inbox honours an explicit steer request" || fail "the inbox ignores mode=steer"

# 4. It must not nag: a cooldown, or it steers every sweep.
grep -q 'cool(`coordturn:' "$W" && pass "the rule has a cooldown" || fail "no cooldown: it would steer every 5 minutes"

# 5. The message must say WHAT TO DO, not merely that it is too long: dispatch, yield, and do not investigate.
grep -q "DISPATCH, not to work" "$W" && pass "the steer says the turn is a dispatch" || fail "the steer does not state the rule"
grep -q "END THE TURN" "$W" && pass "and tells it to end the turn" || fail "the steer does not say to yield"
# Assert the phrase that is actually in the message: my first version grepped for "DELEGATE" in caps, which is
# not there, so it failed on correct code - an assertion for text I had not verified existed.
# Assert a CONTIGUOUS run of the source. The message is assembled from several JS string literals, so a phrase
# like "thing to delegate" is split across a `+` in the file and a grep for it fails on correct code - the same
# mistake as the earlier prose assertions, and the reason this one quotes a whole literal.
# "delegate (a scout sub-agent or a lane)" is on ONE source line; the words before it are the end of the
# previous literal. Verified against the file rather than assumed, because the two previous attempts at this
# assertion both failed on correct code by quoting text that spans a `+`.
grep -q "delegate (a scout sub-agent or a lane)" "$W" \
  && pass "and points at delegation, naming the mechanism (a scout sub-agent or a lane)" \
  || fail "the steer does not point at delegation"

# 6. The ROLE carries the budget in words too, because the watchdog is a backstop, not the mechanism.
grep -q "YOUR TURN IS A DISPATCH" "$C" && pass "roles/coord.md states the turn budget in its own heading" \
  || fail "the role does not state a turn budget where it cannot be missed"
grep -q "about 2 minutes" "$C" && pass "and gives it a number" || fail "the budget has no number"
grep -q "NEVER WAIT INSIDE A TURN" "$C" && pass "and forbids waiting inside a turn" || fail "the role does not forbid waiting"
grep -q "NEVER INVESTIGATE INSIDE A TURN" "$C" && pass "and forbids investigating inside a turn" || fail "the role does not forbid investigating"

# 7. A DRY RUN MUST NOT ARM THE COOLDOWN. `cool()` arms it on the same path as a real action, and the
#    consequence is not cosmetic: measured 2026-10-12, `--dry-run` reported "steer coord to yield: turn 9 min
#    old" and, by arming the 20-minute cooldown, made the NEXT REAL RUN SKIP the same coord - the diagnostic
#    suppressed the correction it was previewing.
grep -q "if (!DRY) state.cooldown" "$W" && pass "the cooldown is not armed on a dry run" \
  || fail "a dry run arms the cooldown, so previewing an action suppresses it"
grep -q "const DRY = process.argv.includes" "$W" && pass "and the flag it tests is the real one (DRY, not an invented name)" \
  || fail "the dry-run guard does not test the actual flag"

echo
printf 'coord turn budget: %s passed, %s failed\n' "$((16-fails))" "$fails"
[ "$fails" -eq 0 ]
