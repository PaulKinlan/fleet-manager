# Host profiles — what a host must state, and how to add one

A **host profile** is one file, `templates/hosts/<id>.md`, that says everything about this project that
depends on *where it runs*. The scaffold (`templates/new-project/`) never names a platform; it names
**keys**, and a profile supplies the values. That is the whole extensibility mechanism:

> **Adding a platform, or a new best practice for a platform you already have, is one new file here — and
> zero edits to the template.** If you find yourself editing `templates/new-project/**` to add a host, the
> shape below is wrong; fix the shape instead.

## 1. The five things every profile has

| # | Part | Why it exists |
|---|---|---|
| 1 | A fenced ```yaml block with **every key** from `templates/hosts/required-keys.txt` | the machine-readable half: `fleet scaffold --host <id>` substitutes each one as `{{HOST_<KEY>}}` in the template |
| 2 | `## What actually bites` | the platform's real constraints, each with a provenance tag (below) |
| 3 | `## Lane checks` | the exact commands a lane runs to prove the thing is live — not a status page, the artefact |
| 4 | `## How to add or change this profile` | the self-check a lane runs after editing, so the profile stays true |
| 5 | `## Sources` | one line per claim in part 2. A claim with no source is marked `[unverified]`, not deleted |

The profile is a **claim about a platform**, and a claim nobody has tested is a hypothesis
(`roles/lessons.md` — *"Unreachable because X" is a hypothesis about X until X is tested*). So every
statement carries one of exactly two tags:

- `[fleet: <path or bead>]` — something this fleet measured or wrote down. Cite the file, the bead, or the
  lesson heading. These are the statements a lane may act on without re-checking.
- `[platform-docs, unverified in this fleet]` — true of the platform as far as its documentation says, but
  **no lane in this fleet has tested it here.** A profile may carry these, and a project may not *rely* on
  one until the project has replaced the tag with `[fleet: <bead>]` from its own run. `verified:` in the
  yaml block is where that date and the bead go.

## 2. The keys (`templates/hosts/required-keys.txt` is the definition; this is what each one means)

| key | what the value must state | what it powers in the scaffold |
|---|---|---|
| `id` | the filename stem, lowercase (`deno`, `cloudflare`) | `--host <id>` |
| `runtime` | what executes a request: the mental model, and what is **not** available | `AGENTS.md` §2 |
| `dev` | the exact local dev-loop command a lane types | `AGENTS.md` §2 (surfaced to lanes) |
| `build` | the exact build command | `AGENTS.md` §2 (surfaced to lanes) |
| `static` | the lint/format/type-check command the full gate runs | `tools/gate.conf` `STATIC_CMD` |
| `test_runner` | the command that runs **one suite file**, so the fast gate can pass it a path | `tools/gate.conf` `FAST_GATE_RUNNER` |
| `test` | the full-tier test command (all suites, the deeper tier included) | `tools/gate.conf` `FULL_TIER_CMD` |
| `deploy` | the exact deploy command **and who may run it** | `AGENTS.md` §2 |
| `preview` | what a non-default ref produces (preview URL, or nothing) | `AGENTS.md` §2 |
| `rollback` | the exact way back to the previous version | `AGENTS.md` §2 |
| `ci` | where CI runs and **which refs trigger it** | `.github/workflows/check.yml` comment, `AGENTS.md` §2 |
| `secrets` | how a secret is set so the deployed app sees it — in this fleet, `fleet env set` first | `AGENTS.md` §2 |
| `limits` | the platform's ceilings that actually bite (cold start, request/subrequest counts, CPU ms, bundle bytes, build rate) | `AGENTS.md` §2 |
| `checks` | one command that proves the deployed artefact is serving *this* commit | `AGENTS.md` §2, the first-milestone bead |
| `reporting` | the reporting contract for this artefact kind on this platform: which sink and delivery mode the platform honours, and what is *not* verified here | `AGENTS.md` §2 and §7, `docs/observability.md` |
| `skills` | the installed best-practice skill(s) that apply here | `AGENTS.md` §9 |
| `verified` | ISO date + who verified part 2, or `unverified` | `AGENTS.md` §2 |

Value rules (checked by `tests/project-template.test.sh`): one line, no `"`, no backslash. `<project>` is
literal text meaning the project's name.

## 3. Adding a host — the whole procedure

```bash
cd ~/worktrees/fleet-<lane>
cp templates/hosts/cloudflare.md templates/hosts/<new-id>.md     # start from the closest one
$EDITOR templates/hosts/<new-id>.md                              # every key in required-keys.txt, plus the 5 parts
bash tests/project-template.test.sh                              # every key present, values legal,
                                                                 # every {{HOST_*}} resolves
bash bin/fleet scaffold scratch-probe --template new-project --host <new-id> --dir /tmp/<new-id>-probe
git -C /tmp/<new-id>-probe status --porcelain                    # the scaffold is a real repo
rm -rf /tmp/<new-id>-probe
```

Then a **project on that host must run its own first-milestone check** and file the result, because until
it does, the profile's platform claims are still `[platform-docs, unverified in this fleet]`. A new
profile that lands with every claim unverified and no follow-up bead is a bug in the profile, not a
shortcut.

## 4. Profiles the fleet ships today

| profile | state |
|---|---|
| `deno.md` — Deno / Deno Deploy | Paul's host; several claims `[fleet: ...]` (the VM toolchain pin, the gate command the fleet auto-detects, the build-rate incident). Platform CLI specifics marked unverified. |
| `cloudflare.md` — Cloudflare Workers / Pages | **No Cloudflare source exists anywhere in this fleet** (measured 2026-10-11: `grep -rn -i cloudflare` over `~/fleet` returns nothing but this file). The fleet-sourced rules that apply to *any* push-deployed host are tagged `[fleet: ...]`; everything platform-specific is `[platform-docs, unverified in this fleet]` and the first project on it must verify them. |
