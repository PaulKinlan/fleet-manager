# {{PROJECT}}

{{MISSION}}

Repo: `{{REPO}}` (owner `{{OWNER}}`).

- **Host:** `{{HOST_ID}}` — the operative facts (dev loop, deploy, rollback, limits, how to prove it is live)
  are in `AGENTS.md` §2, generated from `~/fleet/templates/hosts/{{HOST_ID}}.md`.
- **Artefact kind:** `{{KIND}}` — what this repo carries by construction (a browser reporting contract, or
  only tracing/health) is `AGENTS.md` §7, `docs/observability.md` and `docs/adr/0001`.
- **Start here if you are an agent:** `AGENTS.md`. Then `~/fleet/roles/common.md` (already in your prompt),
  then `docs/adr/`.
- **Gates:**
  ```bash
  fleet-check --fast      # implementers. <= 60 s, a strict subset of the full gate.
  fleet-check             # the MERGER only, on the merged union. <= 300 s.
  bash tools/fast-gate.sh --list    # what the fast tier would run, and nothing else
  bash tools/fast-gate.test.sh      # the gate's own suite
  bash tools/browser-gate.sh        # the browser tier: real browser, real CSP, real report. FULL gate.
  ```
- **Work items:** `bd ready` (the project's beads DB). Nothing is real until it is a bead.

## Layout

```
AGENTS.md                  the project's constraints - read this first
THREAT_MODEL.md            assets, trust boundaries, attacker capabilities (scaffold; fill it in)
docs/adr/                  one file per decision, Context / Decision / Consequences / Alternatives
docs/observability.md      the reporting contract for this kind, the header set, the measured numbers
src/                       the code. TODO(founder): src/greet.ts is a placeholder - replace it
src/obs/                   the observability overlay: id/trace/store/redact/report/health, plus the
                           web-service-only headers/collector/admin composition (see docs/observability.md)
tests/unit/                the FAST tier: pure, in-process, no browser/server/network/machine
tests/integration/         the deeper tier the full gate pays once, on the merged union
tests/browser/             the browser tier: the FULL gate runs it, via tools/browser-gate.sh
tools/fast-gate.sh         affected-only selection from tools/suite-map.tsv; fails loudly on an unmapped file
tools/suite-map.tsv        the ONLY place selection is decided: changed path -> the suites that cover it
tools/full-gate.sh         static checks + every suite + the browser tier. The merger's gate.
tools/browser-gate.sh      runs tests/browser with the flags it needs; SKIPs loudly where it does not apply
tools/gate.conf            the three tier commands, substituted from the host profile
tools/check.conf           installed as ~/.fleet/check.conf on the project VM by `fleet new`
tools/first-beads.sh       files this project's first five work items, once
.github/workflows/check.yml  CI: the full gate, scoped to the default branch and pull requests
```

## Why it looks like this

The shape is the fleet's speed standard, applied at birth rather than retrofitted: test tiers with
affected-only selection and a fail-loud unmapped case, one review per change, batched landings, and a
recorded decision for every choice. See `~/fleet/docs/speed.md` (the budgets and the four levers) and
`~/fleet/docs/new-project.md` (how this repo was created, and how to add a host).

TODO(founder): replace this section with a paragraph a new contributor would actually need — what the thing
does, and the one command that shows it working.
