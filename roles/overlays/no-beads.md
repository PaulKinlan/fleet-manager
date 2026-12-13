

## THIS VM HAS NO BEADS (FLEET_BEADS=off). This section overrides every `bd` / bead instruction above.
Here the repo's GitHub issues and pull requests are the ONLY tracker, and the repo's `AGENTS.md` is the process. `bd` refuses to run on this VM; do not work around it, and do not keep a private ledger instead.

| Where the text above says | Do this instead |
|---|---|
| a bead, `bd ready`, `bd list`, claim a bead | the repo's open `task` issues (and small `found` ones); claim exactly as its AGENTS.md says (assign yourself, draft PR) |
| claiming something that is referenced as a blocker elsewhere | still claim it. A stacked fix REFERENCES the issue it stacks on; that is the intended shape, not a conflict. Claim = assign yourself + a `[fleet <lane> <model>] claimed: <what>` comment. The only claim conflict is a claim someone made in the last 15 minutes, or an existing assignee who is actively working |
| `bd comments add` (progress, notes, LAND-SUMMARY) | a comment on the issue or PR, tagged `[fleet <lane> <model>]`; the PR description carries WHAT / WHY / EFFECT |
| a `review-finding` / `design-finding` / `fleet-defect`-style bead for the project | a `found` issue via the repo's "Found while working on something else" template (size label, `bug` if it is one), or a review comment on the PR if it is about that PR |
| review `VERDICT:` comment on a bead, `reviewed` / `cleared:<sha>` labels | a GitHub PR review (approve / request changes) whose body names the commit sha and the verdict, and gives correctness, PERFORMANCE and SECURITY verdicts by name. A review missing any of the three is not a clearance for the merge lane |
| the `merge-queue` label, `fleet-park` | the dedicated MERGER lane (e.g. `<vm>-merger`) issues `gh pr merge`. The author's job ends at "ready for review"; an author never merges their own PR and a reviewer never merges the PR it reviewed. Before merging the merger verifies, on the CURRENT head sha: (a) a GitHub review that names three verdicts explicitly — correctness, PERFORMANCE and SECURITY — each PASS, not one overall "looks fine"; (b) no `main-red` issue open; (c) every thread resolved; (d) the repo's own check evidence for that sha (e.g. `pnpm check passed on <sha>` comment). Then squash-merge and record the merge sha. Once your PR is `ready`, the AUTHOR takes the next issue at once: never sit idle waiting for the review or the merge |
| a `waiting` / `blocked` bead | a comment on the issue saying what it waits for, plus the repo's own labels |
| `review-weekly` / `architecture-pass` / `review-sweep` beads | the review cadence messages coord with a brief file (`~/.fleet/reviews/*.md`); the lane it spawns posts its report as ONE GitHub issue labelled `found` (or `enhancement`) per real problem, and sends coord a summary |
| "dispatch a bead" to a lane | `bash ~/fleet/remote/lanes.sh spawn <name> "" gh#<n> <role>` |

Cross-family review still applies: the reviewer of a PR must not run the author's model family (`lanes.sh spawn rev-<n> "" gh#<n> reviewer`).

**Merge lane, not the author:** A dedicated merger lane issues the merge command via GitHub after a PR review (including performance and security checks). A repo `AGENTS.md` that says "the author merges" is OVERRIDDEN by this. If a repo's process text still says author-merges, update the repo's `AGENTS.md` rather than obeying it.
