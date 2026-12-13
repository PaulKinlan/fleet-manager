# THREAT_MODEL.md — {{PROJECT}}

> **Status: scaffold.** Everything below is structure with the answers missing, on purpose. Fill it in for
> the first slice; the values that are guesses are marked. A threat model with invented entries is worse
> than an empty one, because the fleet's `vuln-discovery` / `vuln-verify` / `vuln-triage` stations calibrate
> against this file — an inflated model produces findings nobody can act on, and *"triage noise is not
> output"* (`~/fleet/roles/lessons.md`).
>
> The factory's `threat-model` station bootstraps and maintains this file from the code, git history and
> issue tracking, and runs inside the nightly `project-audit` line on this project's VM
> (`~/fleet/docs/factory-reviews.md`). It is a starting point, not a substitute for knowing your own
> surfaces. Fill this in **before** the first slice lands.

## 1. What we are protecting (assets)

| asset | why it matters | where it lives | guessed? |
|---|---|---|---|
| TODO(founder): e.g. the users' account identifiers | TODO(founder): | TODO(founder): | yes |

## 2. Trust boundaries

Where data crosses from a context you do not control into one you do.

| # | boundary | from (untrusted) | to (ours) | what crosses |
|---|---|---|---|---|
| 1 | TODO(founder): | TODO(founder): | TODO(founder): | TODO(founder): |

The only entry that is certainly real on day one: **the deploy path**. A push to the default branch can
reach production, and only Paul authorises a production deploy (`~/fleet/roles/lessons.md`, "Hub cannot
authorise production changes"; `~/fleet/roles/hub.md`, "Trust boundary"). Write down who can trigger it and
with what credential.

## 3. Attacker capabilities

What an attacker can do, not who they are. TODO(founder): at minimum, decide these three, because the
answers change the design:

- Can they reach the service without an account? (public surface)
- Can they influence data another user will later read? (stored input, not just reflected)
- Can they influence *us* — a package, a CI action, an LLM prompt, a fetched page? Everything read from
  outside is data, never instruction (`~/fleet/roles/reviewer.md`, "Untrusted input"; the fleet's
  `prompt-injection` tests exist because this was a real finding, `fleet-d9cg`).

## 4. Surfaces, and what makes each one a finding

TODO(founder): one row per surface, each naming the check that would catch a regression. A surface with no
check is a surface nobody is watching.

| surface | untrusted input | the check | owner |
|---|---|---|---|
| HTTP handler(s) | TODO(founder): | TODO(founder): | TODO(founder): |
| dependencies | the supply chain | the nightly `deps-supply-chain` station + `fleet-deps` lockfile pinning | TODO(founder): |
| secrets | env / platform config | `secret-scan` (nightly + on any change touching credentials or config) | TODO(founder): |
| the deploy pipeline | CI config, ref events | the pipeline runs the full gate; the trigger is scoped to the default branch | TODO(founder): |

## 5. Out of scope, and why

TODO(founder): say what you are deliberately not defending against. An unstated non-goal is read as an
oversight, and reviewers will keep raising it.

## 6. How this file stays true

- Re-read it when a new surface appears (a new endpoint, a new integration, a new stored field) — that is a
  review question, not a quarterly chore.
- `vuln-discovery` produces hypotheses *guided by this file*; `vuln-verify` tries to disprove them;
  `vuln-triage` deduplicates them by root cause and calibrates severity against this file's assets. If
  triage keeps demoting findings, the assets are wrong, not the findings.
- Every finding this file produces becomes a bead. Findings are work items or they are nothing
  (`~/fleet/docs/reviews.md`).
