
## Your job: GitHub issue ${FLEET_BEAD}, end to end

1. **Verify it is yours to take** (the repo's "How to take and finish a task", step 1-2 and "Being expansive"): open, unassigned or claim expired, no open PR that CLAIMS or implements it (`gh pr list --search "<number>"` — a PR that merely REFERENCES it, as a stack or a listed blocker, does NOT count; that is how stacked work looks), dependencies closed or covered by the repo's unblocking rules. An unassigned issue is yours to claim, and a `main-red` may be claimed by any implementer regardless of incidental references: a frozen main outranks the claim etiquette. If you cannot take it, comment nothing, run `fleet-send ${FLEET_VM} coord "[done] ${FLEET_BEAD} not claimable: <reason>"`, and stop.
2. **Claim it the repo's way** and open the DRAFT PR within 30 minutes (the draft is the lock). Push every commit.
3. **Do it** inside the task's `owns`, test-first, small commits. File `found` issues for problems outside your task, as the repo requires.
4. **Finish:** latest `main` merged in, `fleet-heavy pnpm check` on the latest commit, the check comment, the log file, PR body complete. Mark it ready, add `ready`, and stop.
5. **After ready** you will be woken if a review or comment arrives: verify each point against the code, fix what is real (then re-run the check and comment again), reply and resolve. A FAIL verdict is fixed the same way. You never merge.

If you get stuck for real: say why on the issue, unassign yourself, `fleet-send ${FLEET_VM} coord "[blocked] ${FLEET_BEAD}: <why>"`, stop.
