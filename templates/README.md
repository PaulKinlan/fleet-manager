# templates/ — how a new fleet project is born

Two things live here, and they are deliberately separate:

- **`new-project/`** — a real repo tree, not prose. It is what `fleet new --template new-project` writes
  into a new repo, and what `fleet scaffold` writes for a dry run.
- **`hosts/`** — one file per platform. A profile is the machine-readable answer to "where does this run",
  and it is the only thing that changes when a new platform (or a new best practice for an existing one)
  turns up.

## The mechanism, in five lines

1. `templates/new-project/**` contains `{{PLACEHOLDER}}`s and **never names a platform**.
2. `templates/hosts/<id>.md` has a fenced ```yaml block whose keys supply `{{HOST_<KEY>}}`
   (`test_runner` → `{{HOST_TEST_RUNNER}}`, and so on).
3. `templates/hosts/required-keys.txt` is the single definition of the keys a profile must declare. It is
   read by `bin/fleet` (the substitution), by `tests/project-template.test.sh` (the checks) and by
   `templates/hosts/README.md` (the prose) — the same *define the vocabulary once* rule as
   `bin/fleet-verdict-words.sh` after `fleet-fudl`, where the same word list written out in three places
   made `HOLDS` and `APPROVE` invisible to one tool while another accepted them.
4. Everything else (`{{PROJECT}}`, `{{REPO}}`, `{{OWNER}}`, `{{SCAFFOLD_DATE}}`, `{{DEFAULT_BRANCH}}`) comes
   from the invocation; `MISSION`, `AUDIENCE` and `FIRST_MILESTONE` are the only keys allowed to stay open,
   and they become **`TODO(founder): <key>`** — a grep-able, reviewable marker, never a bare placeholder.
5. **Fail-closed.** A profile missing a key, a `{{HOST_*}}` the profile does not supply, a placeholder
   nothing supplies, or a `{{` surviving substitution all abort the scaffold **and delete the partial tree**.
   A placeholder that ships is read as prose by hundreds of agents, which is worse than no scaffold.

## Adding a platform, or a best practice for one

**One new file in `hosts/`, and nothing else changes.** If you find yourself editing `new-project/**` to
add a host, the shape is wrong — fix the shape. The full procedure, the key list and the provenance rules
are in **`templates/hosts/README.md`**; read that before you write a profile.

## Using it

```bash
# a whole new project: scaffold, install both gates on the VM, provision, start lanes
fleet new mything example-org/mything --template new-project --host deno --kind web-service

# just the repo, no VM and no API call (this is how you test a host profile)
fleet scaffold mything --host deno --dir /tmp/probe
fleet scaffold mything --host deno --set MISSION="one sentence" --set FIRST_MILESTONE="..." --dir /tmp/probe

# --kind is the ARTEFACT KIND (`fleet-bopq`): web-service (default), non-web-service or library. It decides
# what the repo carries by construction - the browser reporting contract, or only tracing and health.
fleet scaffold myworker --host deno --kind non-web-service --dir /tmp/probe
```

The scaffold's `--set KEY=value` (and `--kind`) flow into the template's placeholders; a key nothing supplies,
and a `{{…}}` surviving substitution, both abort the scaffold **and delete the partial tree**.

`fleet new --template` writes the repo locally at `~/work/<project>` **before** it touches the VM: creating
the GitHub repo and pushing is a separate, deliberate step (the exe.dev GitHub App has to be installed on
it — `wire_integrations` says so if it is missing), and a scaffold failure must cost a message rather than
half a VM. What `fleet new` *does* do on the VM is install the repo's `tools/check.conf` as
`~/.fleet/check.conf`, so the day-one repo has both gates — a repo with no fast tier is a defect
(`docs/speed.md` R3), and `fleet-check` never auto-detects one.

## The docs that go with it

- `docs/new-project.md` — the operator's view: what Paul says, what the `founder` role does, what is
  verified and what is not.
- `roles/founder.md` — the role that runs this, and what it refuses to do.
- `tests/project-template.test.sh` — proves a scaffold is complete (no placeholders, both gates, the first
  beads filed, the host profiles complete) in a temporary directory with no VM and no network.
