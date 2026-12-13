#!/usr/bin/env bash
# tests/muse-login-flow.test.sh - remote/muse-login-flow.mjs against a fake `muse login` (no network, no real login).
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd); SRC=${MUSE_LOGIN_FLOW_OVERRIDE:-$HERE/remote/muse-login-flow.mjs}
pass=0; fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; pass=$((pass+1)); else echo "  FAIL $1: got '$2' want '$3'"; fail=$((fail+1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/home/.fleet" "$T/live"
cat > "$T/muse" <<'S'
#!/usr/bin/env bash
printf 'Open this page to sign in:\n  https://auth.meta.com/oauth/device/?code=GLFH-SFRD\nconfirm this code matches:\n  GLFH-SFRD\n\nWaiting for approval…\n'
sleep 2
[ "${FAKE_FAIL:-0}" = 1 ] && { echo "error: the device code expired" >&2; exit 1; }
mkdir -p "$XDG_CONFIG_HOME/muse"; echo '{"access_token":"tok-new-0123456789","api_key":"k"}' > "$XDG_CONFIG_HOME/muse/auth.json"
S
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/fresh"; chmod +x "$T/muse" "$T/fresh"
echo '{"access_token":"tok-old"}' > "$T/live/auth.json"
run() { HOME=$T/home MUSE_BIN=$T/muse MUSE_FRESH=$T/fresh MUSE_LIVE_AUTH=$T/live/auth.json node "$SRC" --dir "$T/dir" --total-timeout 30 & }
st() { jq -r "$1" "$T/dir/state.json" 2>/dev/null; }
run; sleep 1.2
echo "1. approval"
check "1a shows the device link" "$(st .url)" "https://auth.meta.com/oauth/device/?code=GLFH-SFRD"
check "1b shows the code" "$(st .user_code)" "GLFH-SFRD"
check "1c state waiting_device" "$(st .state)" waiting_device
check "1d live login untouched while waiting" "$(jq -r .access_token "$T/live/auth.json")" tok-old
wait
check "1e ok after approval + test turn" "$(st .state)" ok
check "1f new login installed" "$(jq -r .access_token "$T/live/auth.json")" tok-new-0123456789
check "1g installed 0600" "$(stat -c %a "$T/live/auth.json")" 600
check "1h previous login backed up" "$(cat "$T/home/.fleet/backup/"muse-auth-*.json | jq -r .access_token)" tok-old
check "1i no token in state.json" "$(grep -c tok- "$T/dir/state.json")" 0
echo "2. failure"
echo '{"access_token":"tok-keep"}' > "$T/live/auth.json"
FAKE_FAIL=1 run; wait
check "2a error state" "$(st .state)" error
check "2b says why" "$(st .detail | grep -c 'device code expired')" 1
check "2c live login kept" "$(jq -r .access_token "$T/live/auth.json")" tok-keep
echo "muse-login-flow: $pass passed, $fail failed"; [ "$fail" -eq 0 ]
