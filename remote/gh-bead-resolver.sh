#!/usr/bin/env bash
# gh-bead-resolver.sh — the no-beads answer to lanes.sh's bead check (fleet-<filed>).
#
# WHY: on a FLEET_BEADS=off VM (project-vm) the issue/PR number IS the ledger, and
# roles/overlays/no-beads.md documents `lanes.sh spawn <name> "" gh#<n> <role>`. But lanes.sh resolved the
# argument with `bd show`, bd refuses to run when beads are off, so the spawn was refused as "bead did not
# resolve" — the documented form could never work, and lanes were being spawned UNGUARDED or not at all.
#
# Contract (lanes.sh calls it as: resolver <ref> <repo-dir>): exit 0 if the work item exists, non-zero if not.
# Accepts gh#N, pr#N, issue#N, #N and a bare N. Anything else (a real bead id) is left to bd.
set -uo pipefail
ref=${1:?ref}; repo=${2:-}
export GH_HOST=${GH_HOST:-github.int.exe.xyz}
num=$(printf '%s' "$ref" | sed -nE 's/^(gh|pr|issue)?#?([0-9]+)$/\2/p')
[ -n "$num" ] || exit 2          # not an issue/PR reference: let the caller try bd
slug=${FLEET_GH_SLUG:-}
if [ -z "$slug" ] && [ -n "$repo" ] && [ -d "$repo/.git" ]; then
  slug=$(git -C "$repo" config --get remote.origin.url 2>/dev/null | sed -E 's#^.*github(\.int\.exe\.xyz|\.com)[:/]##; s#\.git$##')
fi
[ -n "$slug" ] || exit 2
timeout 30 gh issue view "$num" -R "$slug" --json number >/dev/null 2>&1 && exit 0
timeout 30 gh pr    view "$num" -R "$slug" --json number >/dev/null 2>&1 && exit 0
exit 1
