# Muse in the fleet

Muse is Meta's agent CLI (`muse`, Muse Code, channel `muse-stable`) and `muse-wonder-full-1.0` is the model
behind it. **There is no HTTP API**: the model is reachable only through the CLI's own session host,

```
muse serve          # MSP — the Muse Session Protocol — newline-delimited JSON-RPC 2.0 on stdio
```

so "use Muse as a fleet model" means three things wired together, and each one is a separate failure mode:

| layer | what it is | who installs it | how it fails |
|---|---|---|---|
| the binary | `~/.local/bin/muse` (launcher) + `~/.local/bin/muse-bin-<ver>` (~344 MB) | `remote/muse.sh install`, called by `remote/provision.sh` and `remote/hub-setup.sh` | `muse` not found; the pi provider reports `Failed to spawn \`muse serve\`` |
| the credential | `~/.config/muse/auth.json` → `providers.meta.api_key` | the hub brokers it: `remote/muse-cred.sh` → `remote/auth-broker.sh` | the host starts and every turn 401s |
| the pi provider | `npm:pi-muse-msp`, provider id **`muse-msp`** | `FLEET_PI_PACKAGES` (provision/hub-setup) | the model is absent from `~/.fleet/model-windows.json`, so `pick-model.sh` skips it and no lane ever draws it (see below) |

**The provider lies about availability, and the fleet corrects it.** Measured 2026-10-12: with
`PI_MUSE_BINARY` pointed at a nonexistent binary, `pi --list-models` still printed all seven `muse-msp` rows and
exited 0 — the extension ships a static catalog, so "listed" does not mean "runnable". Two gates close that gap,
and they are the reason a VM with a broken Muse install fails *quietly but safely* rather than loudly and wrongly:

1. `remote/pi-config.sh` **withholds** every `muse-msp/*` row from `~/.fleet/model-windows.json` unless the CLI
   and the credential are both present. That file is what `pick-model.sh`'s `known()` reads, so the rotation
   simply never offers the model — the fleet's ordinary "that model is not on this VM" path, no special case.
2. `remote/run-lane.sh` **refuses to start** a lane whose model is `muse-msp/*` when the CLI or the credential is
   missing, naming the missing fact in the lane log. This is the gate for an explicitly spawned muse lane, where
   nothing upstream filtered anything; starting it anyway would run a *different* model than the one the lane's
   record, `.model` pointer and bead provenance claim.

Plus the fleet's own two clients, which exist so the layers can be tested one at a time instead of guessed at:

| client | where | what it proves |
|---|---|---|
| `bin/fleet-muse-msp` | every VM | the CLI + credential + MSP wire work, with **no pi and no extension in the path**: `check`, `models`, `ask`. A shell entry point over `remote/muse-msp.mjs` — the JavaScript lives there because the hub's gate runs `bash -n` over `bin/*` regardless of shebang (fleet-4t9c) |
| `sdk-host/muse-probe.mjs` | every VM (needs `~/fleet/sdk-host/node_modules`) | the **pi SDK** path works: provider registered, extension loaded, one turn completes |

## 1. Where the subscription lives

The CLI stores its credential at **`$XDG_CONFIG_HOME/muse/auth.json`**, i.e. `~/.config/muse/auth.json`
(override with `MUSE_AUTH_PATH`). The login lives **on the hub** (`${FLEET_HUB}`), from `muse login` — a Meta
account **device-code flow** (`muse login` prints a code and a URL; approve in a browser). Shape of the file:

```json
{"schema_version":1,"providers":{"meta":{
  "mechanism":"oauth", "obtained_via":"device_code",
  "access_token":"dca:…",                 // short-lived OAuth token
  "api_key":"LLM|…",                      // long-lived, per account
  "api_base_url":"https://api.meta.ai/v1",
  "user_email":"operator@example.com", "user_full_name":"Fleet Operator",
  "subs_active":true}}}
```

* `META_API_KEY` **in the environment takes priority over the stored login** (`muse --help`).
* **The fleet shares the SESSION TOKEN** — `access_token`, the `dca:…` value — which is the credential the CLI
  actually authenticates with, just like the Claude and Codex brokered logins. The `api_key` that sits beside
  it is **derived from the token**, and the fleet does **not** ship
  the hub's copy: each VM mints its own on first use.
  Four measurements settled this (all with a scratch HOME holding a copy of the real login, `META_API_KEY`
  unset; they are the comment block in `remote/muse-cred.sh`):
  | fixture | result |
  |---|---|
  | `api_key` present, `access_token` dead | **fails** — *"the authorization server rejected the refresh token; run the login command again"*. The key alone cannot authenticate anything. |
  | live `access_token`, **bogus** `api_key` | **works**, and the CLI rewrites the file with a fresh key — it is a cache, not a second credential. |
  | live `access_token`, **no** `api_key` at all | **works** — handshake, `model/list` and a turn all succeed; the CLI mints the key itself. |
  | `access_token` omitted | *"malformed auth file …: missing field `access_token`"* — not "not logged in". The token is required by the schema. |
  Before this, the fleet pushed a key-only document, which was wrong twice: it sent the value the CLI treats as
  disposable and sent nothing that could re-mint it.
* **A Muse login has NO refresh token, and this is the operational fact to plan around.** The device grant is a
  one-shot flight (there is a `device_code` grant type and an `authorization_code`+PKCE flow, but no refresh
  grant), so the fleet has exactly one login and cannot mint more headlessly. Sharing it is what makes the fleet
  work at all; the cost is that freshness is a **fleet-wide property**: if Muse rotates the token on use, the VM
  that spoke has a valid one and the VM that spoke before has a stale one until the hub pushes again.
  *[fleet: measured 2026-10-13 — the token survived repeated use from several scratch HOMEs, and a login given
  `expires_at` in the past or the far future both still completed a turn, so it is NOT short-lived. What is NOT
  measured: whether concurrent use from many VMs rotates it, and over what interval. Treat "the login is shared
  and long-lived" as measured and "concurrent use is safe for ever" as untested.]*
* **Liveness is checked, and a dead login is not pushed** (`remote/muse-fresh.sh`, called by
  `remote/auth-broker.sh`): one real minimal turn against the hub's login, with the CLI's own wording recorded in
  `~/.fleet/muse-login.json`. A dead login is reported once and pushed to **nobody** — one expiry must not become
  seventeen confusing 401s on VMs that cannot tell "Muse is down" from "my copy is stale". A dead login needs
  Paul: `muse login` on the hub, then `fleet auth-push`.
* Settings (default model, reasoning effort, contributor mode) live beside it in `~/.config/muse/settings.json`;
  sessions under `~/.local/share/muse/`. The launcher's own state is in `~/.local/bin/`
  (`.muse-version`, `.muse-release-info.json`, `.muse-update-checked-at`).

## 2. The wire: MSP v1

The binary exports its own contract, which is why nothing in this doc is guesswork:

```bash
muse schema generate-json-schema --out /tmp/msp     # /tmp/msp/msp.schema.json + manifest.json (fingerprint)
muse schema generate-ts         --out /tmp/msp-ts   # /tmp/msp-ts/msp.d.ts
muse serve --help                                   # sandbox posture, provider flags
```

The stable-surface fingerprint is mirrored by `fleet-muse-msp check`; a mismatch is a **warning**, not an error
(SS1.4.1), but in the fleet it means a client was written against a different binary, so it is printed.

### The handshake, in the order it actually happens

One JSON object per line, **no `Content-Length` framing** (it is JSON-RPC 2.0, not LSP). Every *command* needs a
`commandId`: a **UUIDv7** idempotency handle, minted by the client, never by the server.

```jsonc
→ {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"fleet_muse_msp","version":"1.0.0"},"capabilities":{}}}
← {"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"muse","version":"1.4.6"},"schema":{"version":…,"fingerprint":"sha256:…"},
                                                    "museHome":"…/.local/share/muse","userAgent":"muse-build/…","grantedCapabilities":[]}}
→ {"jsonrpc":"2.0","method":"initialized","params":{}}                // notification
→ {"jsonrpc":"2.0","id":2,"method":"model/list","params":{}}          // the catalog: modelId, displayLabel, contextLimit
→ {"jsonrpc":"2.0","id":3,"method":"session/start","params":{"commandId":"<uuid7>","workspaceRoot":"/path","modelId":"muse-wonder-full-1.0"}}
→ {"jsonrpc":"2.0","id":4,"method":"turn/start","params":{"commandId":"<uuid7>","sessionId":"…",
                                                 "input":[{"type":"text","text":"…"}]}}
```

`spark`-family sessions are started with `providerId: "meta"` (the extension does this; it is what keeps
retained tool images working).

### The view stream (notifications, after `turn/start`)

Observed for one turn against `muse 1.4.6` on the hub — this is the sequence a client must handle, and it is not
optional shape detail, it is the difference between "usage is 0" and "usage is right":

```
session/statusChanged  session/started?  turn/started
item/started  item/delta*  item/completed          # the assistant text: kind agentMessage, field "text"
session/tokenUsage  session/contextUsage           # usage arrives HERE, as its own fold notification
item/started  item/completed                       # toolCall / reasoning items
usage/changed  turn/completed                      # terminal: completed | failed | cancelled
```

* `item/delta` appends to a **dotted field path** (`"text"` when absent). The authoritative value is the
  `item/completed` object; a client that renders only deltas will disagree with the host at the end of a long item.
* The two usage shapes differ: `session/tokenUsage.cumulative` is `CumulativeTokenUsage`
  (`promptTokens`/`outputTokens`/`totalTokens`/`cost`), while a `turn/completed` aggregate is `TokenUsage`
  (`inputTokens`/`outputTokens`). `bin/fleet-muse-msp` normalises to the latter; that is why its stderr line can
  print real token counts and the pi extension's own usage is live too.
* `cost.usd` is the server's estimate and carries `partial: true` when a leg had no price. Muse's *fleet* cost is
  therefore not the number to budget on: it is Paul's subscription, so pi reports $0 and the fleet's spend view
  (like `antigravity`/`codex`/`claude`) shows tokens only.

### Server → client requests: the two that stop a headless turn dead

`approval/requested` (a tool wants permission) and `userInput/requested` (the model asks a question) are
requests, not notifications. A headless client that ignores them runs until someone notices. `fleet-muse-msp`
answers approvals by choosing the first `approved*` entry from `availableChoices` and sends the
`currentRequirementId` back verbatim (it is the multi-stage race guard, `-32053` if stale), and declines
`userInput/requested` with a reason, so the model sees a cancelled tool result and continues. The pi extension
does the same automatically (`approvalMode: "allowAll"`), with the pi UI as a fallback when there is one.

### Sandbox posture is fixed at host start

Neither sandboxed nor unsandboxed is negotiable over the wire (`muse serve --help`): the client decides when it
spawns the host. The fleet spawns **`muse serve --trust-workspace --disable-sandbox`** (both clients, and the
pi extension's default) because a lane's tool calls are the point. `FLEET_MUSE_SANDBOXED=1` /
`PI_MUSE_MSP_SANDBOXED=1` switches to the sandboxed posture with per-request approvals — do that for untrusted
tasks, not for fleet lanes.

## 3. Using it

```bash
# from any VM, no pi involved (bin/fleet-muse-msp is a shell wrapper over remote/muse-msp.mjs):
bash ~/fleet/remote/muse.sh check --probe      # binary + credential + a live MSP handshake, one line
bin/fleet-muse-msp check                       # host version, schema fingerprint, model list (muse-wonder-full-1.0 present?)
bin/fleet-muse-msp models
bin/fleet-muse-msp ask -m muse-wonder-full-1.0 -d ~/worktrees/x "summarise this repo's test layout"

# the pi SDK path (what an SDK-hosted lane uses):
node sdk-host/muse-probe.mjs --check
node sdk-host/muse-probe.mjs -d ~/worktrees/x -p "Reply with exactly: PONG"

# as a lane, like any other model:
bash ~/fleet/remote/lanes.sh spawn imp-muse muse-msp/muse-wonder-full-1.0 <bead> implementer
```

**`check` is a health check, not a model offer, and it is honest about it** (`fleet-wgiv`, a review finding).
It exits **0 only when the host also carries the model the fleet would ask for** (`FLEET_MUSE_MODEL`, or `-m`);
otherwise it exits 4 and names the model plus every id the host does have, so "not installed" is
distinguishable from "installed with a different catalog". `--any` drops the model requirement for callers that
want only "does a host answer?". This is deliberately the opposite posture to the *rotation*: a VM that cannot
run Muse should never be handed one (so `pi-config.sh` withholds the rows), but a check that cannot find its
target and still says OK is the same defect as the sdk-host handler that reported `status=0` for a dead host
(`fleet-2p0x`). Verified behaviourally in `tests/muse.test.sh` against `tests/lib/fake-muse-host.mjs`, a stub
MSP host that answers the handshake and offers the wrong catalog.

A lane's model comes from its role rotation, and the picker only offers models present in
`~/.fleet/model-windows.json` — written by `pi-config.sh` **after** the CLI is installed, and with the muse rows
*removed* when the CLI or the credential is missing, so the ordering and the withholding work together: install
first, then the model becomes visible to the rotation.

### Where Muse sits in the rotations (Paul, 2026-10-13)

"Make sure it's in the rotation across design, architecture, review and implementation" — because a model that
one rotation mentions is a model most lanes never draw.

| role | rotation | how it is used |
|---|---|---|
| implementation | `FLEET_ROTATION_IMPL` (+ `FLEET_MODEL_POOL`) | hash-spread with the rest of the pool; ~1 in 6 lanes draws muse |
| review | `FLEET_ROTATION_REVIEWER` | hash-spread. Safe because the **cross-family** rule runs first: a muse implementer can never get a muse reviewer (`remote/impl-model.sh` → `FLEET_IMPL_MODEL` → the filter) |
| architecture | `FLEET_ROTATION_ARCHITECT` | hash-spread, as a strong reasoner (`muse model-profile show muse-wonder-full-1.0`: `base_instructions_variant=full`) |
| design | `FLEET_ROTATION_DESIGNER` = `antigravity/claude-opus-5-5 muse-msp/muse-wonder-full-1.0` | **preference order**, see below |

**Preference order (`FLEET_ROTATION_PIN_FIRST="designer"`).** The designer role was pinned to Opus 5.5 by having a
*single-entry* list, with a comment forbidding a second entry — because the picker's `vm:lane` hash spreads a role
across its list, so the pin would have silently become a coin toss. Paul's two instructions (Opus for UI design,
and muse everywhere) are both live, so the pin is now expressed as a rule instead of as list length:
`FLEET_ROTATION_PIN_FIRST` names the roles whose rotation is read as **priority order** — the first entry that is
healthy, not cooling and not already held by another lane on this VM wins, the rest are fallbacks in order. So a
lone designer still gets Opus 5.5; a **second** designer lane on the same VM gets muse; and an Opus cooldown falls
through to muse instead of failing the spawn. Everything else (the distinction between "cooling" and "in use",
and the `--next` failover walk) is unchanged. Deliberately **not** in `FLEET_ROTATION_COORD`/`MERGER`/`HUB` (small,
frequent turns on the lanes a whole VM waits on) or `FLEET_ROTATION_INVESTIGATOR` (spawned in numbers, meant to be
cheap and short-lived) — a session-host model with a 344 MB binary is the wrong shape for both.

## 4. Ops

* **Install / update**: `bash ~/fleet/remote/muse.sh install` (idempotent; skips the download when the channel's
  version is already on disk). `provision.sh` runs it on every `fleet sync`, so a VM updates by being synced.
* **What this VM carries**: `bash ~/fleet/remote/muse.sh version`, or the full record in
  `~/.fleet/muse-record.json` (`version`, `channel`, `sha256`, `binary`, `at`).
* **Channel pin**: `FLEET_MUSE_CHANNEL` (`muse-stable`). The fleet pins the CHANNEL, not a build: the launcher
  self-updates off Meta's channel service and verifies the artifact's size and sha256 itself. That is why the
  version is *recorded* instead of assumed — see the comment in `fleet.conf`.
* **Credential**: `fleet auth-push` on the hub re-brokers it immediately (otherwise every 15 min via
  `hub-tick`). It is a separate switch from `FLEET_SHARED_OAUTH`: `FLEET_SHARED_MUSE=1`. The broker probes the
  login first (`remote/muse-fresh.sh --check --max-age 60`) and pushes nothing if it is dead.
* **Is the login alive?** `bash ~/fleet/remote/muse-fresh.sh --record` prints the last probe's verdict, age and
  the CLI's verbatim error; `--check` re-probes (one real turn, ~15 s).
* **Re-login**: only ever on the hub — `muse login`, then `fleet auth-push`. There is no refresh path (see
  above), so this is also the *only* recovery: every VM's copy dies with the hub's. If Paul's day-to-day machine
  is where he works, ITS `~/.config/muse/auth.json` is the freshest and the hub should be given a copy of that
  file as the source, rather than the fleet trusting an older hub copy.
* **Cooldown/failover**: nothing Muse-specific. The provider id is `muse-msp`, so `lane-host`'s quota/auth
  detection cools the whole provider down and `pick-model.sh --next` walks the rotation as usual. A muse session
  is per pi chat and per process, so a failover starts a new one rather than resuming (the extension keeps a
  session index under `~/.local/share/muse/`; `bin/fleet-muse-msp` keeps nothing — one session per call).

## 4b. Tests, and why there are two files

| file | runs | what it covers |
|---|---|---|
| `tests/muse.test.sh` | the full gate (every `tests/*.test.sh`) | hermetic: the credential derivation and its fail-closed cases, the broker push, the install/withhold/preflight wiring, the rotations (membership **and** reachability), and the client against `tests/lib/fake-muse-host.mjs` (handshake, health-check exit codes, model-id normalisation, usage) |
| `tests/muse-live.sh` | deliberately, by hand | the real CLI and the real subscription: `muse.sh check --probe`, a live `ask`, the pi print path, the pi SDK path |

The split is not tidiness. The gate runs every `tests/*.test.sh`, and a gate that can go red because Meta's
servers are slow is a gate that goes red for a reason that has nothing to do with the change under review — the
environmental-red-hides-a-regression pathology, plus two minutes of every landing spent on someone else's network.
The wire itself is therefore pinned hermetically against the stub host, and the live runs are a deliberate act.
`tests/muse-live.sh` says SKIP out loud when there is no CLI and FAILS when there is one that cannot answer.

## 5. Provenance — what is measured and what is not

`[fleet: …]` = a lane in this fleet ran it and saw the output. `[docs, unverified]` = true as far as the binary's
help/schema say, not yet exercised here.

* `[fleet]` `muse 1.4.6-R6000.1` on `fleet-manager`, 2026-10-12: `initialize`/`model/list`/`session/start`/
  `turn/start` complete, the view-stream sequence above is real output, `muse-wonder-full-1.0` answers in both the
  direct client and the pi SDK probe, and the `--json` usage numbers are non-zero.
* `[fleet]` **the provider lists muse models with no `muse` binary present** (that is why the two gates above
  exist), and an absent binary is reported by `bin/fleet-muse-msp` as a missing CLI, not as a host timeout.
* `[fleet]` 2026-10-13: the four rotations return muse for real draws — 50/300 implementer, 45/300 reviewer,
  57/300 architect `vm:lane` pairs, and the designer pin holds (Opus for a lone lane, muse for the second lane
  and under cooldown). Measured by `tests/muse.test.sh`, which runs the real picker over those pairs.
* `[fleet]` the hub's gate sweeps `bin/*` with `bash -n` regardless of shebang (fleet-4t9c): the client is a
  `.mjs` under `remote/` precisely so the gate checks it with `node --check` instead.
* `[fleet]` the api_key ALONE does not work (2026-10-13): with a dead `access_token` the CLI refuses with "the
  authorization server rejected the refresh token; run the login command again", and the key is re-minted from a
  live token (so it is a cache). Superseded the 2026-10-12 note below, which read a single successful run as
  proof that the key was the credential.
* `[fleet]` the session token is long-lived: it completed turns repeatedly, and a login carrying `expires_at` in
  the past or the far future both worked. `expires_at` is now written by the CLI after a device login.
* `[fleet]` a dead login is detected: `muse-fresh.sh --check` fails and records "your saved login is no longer
  valid. Log in again or use a different account."
* `[UNMEASURED, and the risk to watch]` whether many VMs using the one token CONCURRENTLY rotates or invalidates
  it, and over what interval. Everything above is sequential use from separate HOMEs within minutes.
* `[fleet]` a muse-model lane needs the extension loaded per session; the SDK host adds it itself.
* `[docs, unverified]` the full MSP surface: sub-agents (`subagent/*`), goals (`goal/*`), plugins, computer use,
  `session/fork`, `recap/*`. All are in `msp.schema.json`; no fleet client uses them yet. If a lane needs one,
  read the schema first — `muse schema generate-json-schema` is the contract, not this file.
* `[docs, unverified]` `muse serve` durability and the session log layout (`~/.local/share/muse/sessions`).
  `bin/fleet-muse-msp` does not depend on it; the pi extension does.
