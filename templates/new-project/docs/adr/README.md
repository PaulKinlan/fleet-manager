# Architecture Decision Records

One file per decision that a future agent would otherwise have to re-derive: **`NNNN-<slug>.md`**, numbered
in order, never renumbered and never deleted. A decision that changes gets a *superseding* ADR that says so.

## Why this directory exists

A decision that lives in a chat message, a lane's report or a bead comment dies with the session. Hundreds
of agents will work on this repo, and the expensive failure is not a wrong decision — it is a *re-litigated*
one, or worse, a silent second implementation because nobody could find out why the first one exists.

The convention is the fleet's, not this repo's invention: the `architect` role records **an ADR per
decision** — a `decision`-typed bead labelled `adr`, with a body of **Context / Decision / Consequences /
Alternatives considered**, "three paragraphs, not an essay" (`~/fleet/roles/architect.md`). This directory is
the durable half of that record; the bead is the queue, the file is the text.

## The two halves

```bash
# the file (durable, reviewed, in the repo)
cp docs/adr/0000-record-architecture-decisions.md docs/adr/0007-<slug>.md   # then write it, then link it here
# the bead (findable, `bd ready`-able, and what a coord routes)
bd create -t decision -p 3 -l adr --silent "<the decision in one line>" \
  -d "$(printf 'Context: ...\nDecision: ...\nConsequences: ...\nAlternatives: ...\nADR: docs/adr/0007-<slug>.md\n')"
```

An ADR that is only a file is invisible to the board; one that is only a bead is not in the repo the next
agent clones. Do both, and put the other one's id in each.

## The format

Every ADR has these four sections and nothing else. If you cannot fill one in, the decision is not made yet.

| section | what goes in it |
|---|---|
| **Context** | the situation, with the measurement or the incident that forced a decision. "It felt cleaner" is not context. |
| **Decision** | what we will do, in the present tense, in one or two sentences. |
| **Consequences** | what this makes easy, what it makes hard, and what it costs. Include the thing you are knowingly giving up. |
| **Alternatives considered** | what else was on the table and why it lost. This is the section that stops the argument being re-run. |

## Index

| # | decision |
|---|---|
| [0000](0000-record-architecture-decisions.md) | Record architecture decisions as ADRs, in this directory and as `adr` beads |
| [0001](0001-artefact-kind-and-observability.md) | The artefact kind decides whether this repo carries a browser reporting contract |
| TODO(founder): | the founder's own decisions: the host choice, the first milestone, and anything the interview settled |

TODO(founder): add 0001+ as decisions arrive. A decision taken in the founder interview that is NOT written
here did not happen as far as every later lane is concerned.
