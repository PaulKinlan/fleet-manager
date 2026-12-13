#!/usr/bin/env bash
# tests/pi-login-flow.test.sh — remote/pi-login-flow.mjs (dashboard renewal of openai-codex / antigravity logins).
# Hermetic: fake pi modules under a temp FLEET_PI_NM, no network. Checks the state machine the dashboard reads,
# that a pasted code/URL never lands in state.json, and that success is judged by what auth.json now holds.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FLOW=${PI_LOGIN_FLOW_OVERRIDE:-$HERE/remote/pi-login-flow.mjs}
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
T=$(mktemp -d); trap 'pkill -f "$T" 2>/dev/null; rm -rf "$T"' EXIT
NM="$T/nm"; O="$NM/@earendil-works/pi-coding-agent/node_modules/@earendil-works/pi-ai/dist/auth/oauth"
mkdir -p "$O" "$NM/@earendil-works/pi-coding-agent/dist/core"
cat > "$O/openai-codex.js" <<'JS'
export const openaiCodexOAuth = { async login(i) {
  const m = await i.prompt({ type: "select", options: [] });
  if (m === "device_code" && process.env.FAKE_NO_DEVICE) throw new Error("device code login is not enabled");
  if (m === "device_code") { i.notify({ type: "device_code", userCode: "ABCD-EFGH", verificationUri: "https://example/device", expiresInSeconds: 900 }); await new Promise(r => setTimeout(r, 300)); return { access: "ACC", refresh: "RT-NEW", expires: Date.now() + 3600e3, accountId: "x" }; }
  i.notify({ type: "auth_url", url: "https://example/auth" });
  const got = await i.prompt({ type: "manual_code", message: "paste" });
  if (!got.includes("code=")) throw new Error("Missing authorization code");
  return { access: "ACC2", refresh: "RT-BROWSER", expires: Date.now() + 3600e3 };
} };
JS
cat > "$NM/@earendil-works/pi-coding-agent/dist/core/auth-storage.js" <<'JS'
import fs from "node:fs";
export class AuthStorage { static create(p) { const s = new AuthStorage(); s.p = p; return s; }
  async modify(k, fn) { const d = fs.existsSync(this.p) ? JSON.parse(fs.readFileSync(this.p)) : {}; d[k] = await fn(d[k]); fs.writeFileSync(this.p, JSON.stringify(d)); } }
JS
run() { FLEET_PI_NM="$NM" FLEET_PI_AUTH="$T/auth.json" node "$FLOW" --provider openai-codex --dir "$T/d" "$@"; }

node --check "$FLOW" && ok "syntax" || bad "syntax"
node "$FLOW" --provider bogus --dir "$T/x" >/dev/null 2>&1; [ $? = 2 ] && ok "unknown provider refused" || bad "unknown provider refused"

echo '{"antigravity":{"type":"oauth","refresh":"KEEP"}}' > "$T/auth.json"
run >/dev/null 2>&1; rc=$?
[ $rc = 0 ] && ok "device flow exits 0" || bad "device flow exits 0 (rc=$rc)"
[ "$(jq -r .state "$T/d/state.json")" = ok ] && ok "device flow ends ok" || bad "device flow ends ok"
[ "$(jq -r '."openai-codex".refresh' "$T/auth.json")" = RT-NEW ] && ok "new credential saved" || bad "new credential saved"
[ "$(jq -r '.antigravity.refresh' "$T/auth.json")" = KEEP ] && ok "other providers untouched" || bad "other providers untouched"
[ "$(stat -c %a "$T/d/state.json")" = 600 ] && ok "state.json is 0600" || bad "state.json is 0600"

# browser fallback with a paste: the pasted URL must never reach state.json
rm -rf "$T/d"; FAKE_NO_DEVICE=1 run >/dev/null 2>&1 & pid=$!
for _ in $(seq 40); do [ "$(jq -r .state "$T/d/state.json" 2>/dev/null)" = waiting_code ] && break; sleep 0.25; done
[ "$(jq -r .state "$T/d/state.json")" = waiting_code ] && ok "falls back to browser and waits for a paste" || bad "falls back to browser"
echo "http://localhost:1455/auth/callback?code=SECRETCODE123456&state=s" > "$T/d/code.txt"
wait $pid
[ "$(jq -r .state "$T/d/state.json")" = ok ] && ok "browser flow ends ok" || bad "browser flow ends ok"
grep -q SECRETCODE "$T/d/state.json" && bad "pasted code leaked into state.json" || ok "pasted code not in state.json"
[ ! -e "$T/d/code.txt" ] && ok "code file deleted after use" || bad "code file deleted after use"

# a provider that returns no refresh token is NOT a success
sed -i 's/refresh: "RT-NEW"/refresh: "hub-brokered"/' "$O/openai-codex.js"; rm -rf "$T/d"
run >/dev/null 2>&1; [ "$(jq -r .state "$T/d/state.json")" = error ] && ok "placeholder refresh token is reported as an error" || bad "placeholder refresh token accepted"

echo "pi login flow: $PASS/$((PASS+FAIL)) passed"; [ $FAIL = 0 ]
