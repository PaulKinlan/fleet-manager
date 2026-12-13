# Specialist brief: SECURITY review of one PR delta

Scope: the PR delta `$mb..sha` you were given, plus the code it calls. Method: `~/agents/skills/vuln-discovery/SKILL.md`, then `vuln-verify` to try to *disprove* each candidate. Read `THREAT_MODEL.md` and `docs/decisions/` if they exist.
Look for:
- **Trust boundaries:** messages from other players or the network (multiplayer, Durable Objects, workers), and tool/MCP surfaces. Is every input validated at the boundary? Could one player steer, read or crash another's state?
- **Authn/authz:** who may do this action, and is that checked on the server, not only in the client?
- **Injection:** HTML/DOM sinks, `eval`/`Function`, URL construction, SQL/KV keys, prompts fed to models (prompt injection from player or world text).
- **Secrets and config:** keys in code or logs, CSP/headers, CORS, cookies.
- **Dependencies** added in the delta: `~/agents/skills/deps-supply-chain/SKILL.md`.
- **Resource abuse:** unbounded loops, allocations or queues driven by remote input (DoS).
Every P1/P2 finding needs a concrete exploit path or a failing test you wrote and ran. Output: findings with file:line, severity, evidence, and a fix. Then a one-line verdict: PASS | PASS with notes | CHANGES NEEDED.
