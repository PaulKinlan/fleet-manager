# 0000 — Record architecture decisions as ADRs

- **Status:** accepted, {{SCAFFOLD_DATE}}
- **Deciders:** the `founder` role (`~/fleet/roles/founder.md`), on {{SCAFFOLD_DATE}}

## Context

This repository was created by `fleet new --template new-project --host {{HOST_ID}}` on {{SCAFFOLD_DATE}},
for hundreds of agents to work in. The fleet's own evidence for why the reasoning has to be written down
rather than remembered:

- A decision recorded only in a session is not recoverable. The fleet's own history has a complete factory
  audit whose 37 findings became **0 beads** — the work existed and nothing could find it
  (`docs/reviews.md`).
- Decisions get re-litigated expensively. Measured on 2026-10-11 over 566 beads: 105 carried a `VERDICT:`
  line and 30 of those carried **three or more**, mean 2.6 rounds, worst 15. Part of that is a lane arguing
  from scratch because the reason for the current shape was not written anywhere
  (`~/fleet/docs/speed.md` R10).
- The consequence of not knowing is worse than a wrong decision: a silent second implementation. The
  architect role's own rule is that *"a design change with no symptom is a preference, and preferences are
  not beads"* — and the reverse also holds: a design decision with no record is a preference with a
  reviewer (`~/fleet/roles/architect.md`).

## Decision

Every load-bearing decision about this repo's shape is recorded as an ADR: a numbered file in
`docs/adr/`, plus a `decision`-typed bead labelled `adr` carrying the same body. The four sections are
Context, Decision, Consequences and Alternatives considered. A decision that supplants an earlier one adds
a new ADR that names the one it supersedes; no ADR is edited and none is deleted.

## Consequences

- The reason for the current shape is readable from a clone, without the beads DB and without any lane's
  memory.
- The interviewer — the `founder` role's host choice, first milestone and audience — is itself an ADR. Those
  are the decisions the rest of the repo is downstream of.
- A change to a settled decision costs a document, which is the point: it makes the easy thing (changing it
  quietly) hard and the right thing (saying why) cheap.
- It adds a file per decision and a bead per file. We accept that cost; the alternative is re-deriving the
  decision in every session.

## Alternatives considered

- **Beads only.** Rejected: the beads DB is a shared, moving ledger, and a lane that wants to know *why* the
  layout is the way it is should not need a running Dolt database to find out.
- **A single `DESIGN.md`.** Rejected: a document everyone edits is where everyone collides
  (`~/fleet/docs/speed.md` R6 — one owner per file). One ADR per decision gives each one a small surface and
  a natural owner.
- **Comments in the code.** Rejected: they answer "what is this line doing", not "why is the system shaped
  this way", and they are invisible when the file is rewritten.
