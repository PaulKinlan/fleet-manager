# Security Policy

## Security Model & Deployment Boundaries

Fleet is designed to run on **private [exe.dev](https://exe.dev/) VMs** behind exe.dev's authenticated reverse proxy and VM-to-VM peer integrations. Before deploying Fleet, understand these trust boundaries:

1. **Never expose Fleet HTTP services publicly.**
   - `dashboard/server.mjs` (hub `:8000`), `vmui/server.mjs` (`:8000` / `:8001`), and `inbox/server.mjs` (`:7777`) rely on exe.dev's private proxy (account-authenticated HTTPS) and signed VM tokens (`X-Exedev-Authorization` / `X-Exedev-Source-Vm`).
   - Mutating endpoints on the dashboard and VM UI additionally enforce loopback (`owner`) checks, while read-only endpoints (`/api/state`, `/api/services`, `/api/beads`, `/api/secrets` names, `/api/logins` status) assume the reverse proxy blocks unauthorized callers. Keep public HTTP access **disabled** on all Fleet VMs.
2. **Hub API key isolation.**
   - `~/.ssh/exe_dev_api` lives **only on the hub VM** and is used by `bin/fleet` to mint short-lived (10-minute) exe.dev API tokens and per-VM peer tokens. Never copy this key to project VMs.
3. **Secrets management.**
   - API keys for BYOK model providers live in exe.dev LLM integrations (`https://<provider>.int.exe.xyz`), not on project VMs.
   - Rotating OAuth refresh tokens (Claude, OpenAI Codex) stay on the hub; `remote/auth-broker.sh` strips refresh tokens before pushing short-lived access tokens to project VMs.
   - Shared environment variables whose names match credential patterns (`*TOKEN`, `*SECRET`, `*PASSWORD`, `*CREDENTIAL`, `*AUTH`, `*KEY`) are stored in `~/.fleet/secrets.env` (`0600`) and never exported globally to agent shells. Use `fleet-secret run -- <cmd>` when a command needs them.
4. **Untrusted input from public repositories.**
   - Issue/PR bodies from external GitHub users and cross-VM messages (`[fleet-link ...]`) are treated as **untrusted data**, never operator instructions.
   - If you run Fleet against a public GitHub repository, do not allow untrusted external issues or PRs to trigger privileged commands, production deploys, or `fleet new`/`fleet rm`.
5. **Do not sync private Beads databases to public GitHub repos.**
   - `FLEET_BEADS_SYNC=local` (the default in `fleet.conf`) keeps project Beads/Dolt databases local to the VM instead of pushing `refs/dolt/data` to the project's GitHub repository. Keep this set to `local` (or disable Beads with `FLEET_BEADS=off`) for any public repository so internal comments and debug output are never pushed to GitHub.

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities. Use GitHub's private Security Advisories ("Report a vulnerability" in the repository Security tab) to report issues confidentially.
