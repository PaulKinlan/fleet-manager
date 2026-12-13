#!/usr/bin/env bash
# tests/fleet-deps.test.sh — test fleet-deps store caching, hit mtime updates, and LRU eviction (fleet-z5v6)
set -euo pipefail

ROOT=$(mktemp -d /tmp/fleet-deps-test.XXXXXX)
cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT

TEST_HOME="$ROOT/home"
mkdir -p "$TEST_HOME/.cache/fleet-deps" "$TEST_HOME/bin"
export HOME="$TEST_HOME"

NPM_CI_CALLS=0
export NPM_LOG="$ROOT/npm.log"

# Stub npm to simulate npm ci without network
cat > "$TEST_HOME/bin/npm" << 'STUB'
#!/usr/bin/env bash
if [ -n "${NPM_LOG:-}" ]; then
  echo "$@" >> "$NPM_LOG"
fi
if [ "${1:-}" = "ci" ]; then
  mkdir -p node_modules/dummy-pkg
  echo 'console.log("dummy");' > node_modules/dummy-pkg/index.js
  exit 0
fi
exit 0
STUB
chmod +x "$TEST_HOME/bin/npm"
export PATH="$TEST_HOME/bin:$PATH"

HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
FLEET_DEPS="$HERE/bin/fleet-deps"

PASS=0
FAIL=0
FAILED_TESTS=()

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }

# Set up test project 1
PROJ1="$ROOT/proj1"
mkdir -p "$PROJ1"
cat > "$PROJ1/package.json" << 'JSON'
{ "name": "proj1", "version": "1.0.0" }
JSON
cat > "$PROJ1/package-lock.json" << 'JSON'
{ "name": "proj1", "version": "1.0.0", "lockfileVersion": 3 }
JSON

echo "1. fleet-deps initial store build on cache miss"
( cd "$PROJ1" && bash "$FLEET_DEPS" )
rc1=$?
[ "$rc1" -eq 0 ] && ok "1a initial fleet-deps exits 0" || bad "1a initial fleet-deps failed" "rc=$rc1"
[ -d "$PROJ1/node_modules/dummy-pkg" ] && ok "1b node_modules created in worktree" || bad "1b node_modules missing" ""
[ -f "$PROJ1/node_modules/.fleet-deps-key" ] && ok "1c .fleet-deps-key created" || bad "1c .fleet-deps-key missing" ""

KEY1=$(cat "$PROJ1/node_modules/.fleet-deps-key")
STORE_ENTRY1="$TEST_HOME/.cache/fleet-deps/$KEY1"
[ -f "$STORE_ENTRY1/.ok" ] && ok "1d store entry .ok created" || bad "1d store .ok missing" ""
grep -q "ci" "$NPM_LOG" && ok "1e npm ci was executed" || bad "1e npm ci not called" ""

echo "2. fleet-deps cache hit in existing worktree updates .ok mtime (fleet-z5v6)"
# Backdate .ok to 4 hours ago (240 minutes)
touch -d "4 hours ago" "$STORE_ENTRY1/.ok"
mmin_old=$(find "$TEST_HOME/.cache/fleet-deps" -maxdepth 2 -name .ok -mmin +180 2>/dev/null)
[ -n "$mmin_old" ] && ok "2a store .ok successfully backdated >180m" || bad "2a backdating failed" ""

# Clear npm log to ensure npm ci is NOT called on cache hit
rm -f "$NPM_LOG"
( cd "$PROJ1" && bash "$FLEET_DEPS" )
rc2=$?
[ "$rc2" -eq 0 ] && ok "2b cache hit exits 0" || bad "2b cache hit failed" "rc=$rc2"
[ ! -f "$NPM_LOG" ] && ok "2c npm ci was NOT called on cache hit" || bad "2c npm ci called on cache hit" ""

# Verify .ok mtime was refreshed to now and is no longer >180m
mmin_stale=$(find "$TEST_HOME/.cache/fleet-deps" -maxdepth 2 -name .ok -mmin +180 2>/dev/null)
[ -z "$mmin_stale" ] && ok "2d store .ok mtime refreshed (not matching -mmin +180)" || bad "2d store .ok mtime not updated" "$mmin_stale"
mmin_fresh=$(find "$TEST_HOME/.cache/fleet-deps" -maxdepth 2 -name .ok -mmin -5 2>/dev/null)
[ -n "$mmin_fresh" ] && ok "2e store .ok mtime is recent (<5m ago)" || bad "2e store .ok mtime not recent" ""

echo "3. LRU eviction preserves actively hit store entry and evicts stale entry (fleet-z5v6)"
# Create an inactive, stale store entry
STALE_KEY="stale_entry_key_12345678"
STALE_ENTRY="$TEST_HOME/.cache/fleet-deps/$STALE_KEY"
mkdir -p "$STALE_ENTRY/node_modules/stale-pkg"
echo "data" > "$STALE_ENTRY/node_modules/stale-pkg/file.js"
touch "$STALE_ENTRY/.ok"
touch -d "5 hours ago" "$STALE_ENTRY/.ok"

# Set up project 2 with a new key to trigger eviction during build/link
PROJ2="$ROOT/proj2"
mkdir -p "$PROJ2"
cat > "$PROJ2/package.json" << 'JSON'
{ "name": "proj2", "version": "2.0.0" }
JSON
cat > "$PROJ2/package-lock.json" << 'JSON'
{ "name": "proj2", "version": "2.0.0", "lockfileVersion": 3 }
JSON

# Run fleet-deps in proj1 first to refresh STORE_ENTRY1
( cd "$PROJ1" && bash "$FLEET_DEPS" )

# Now run fleet-deps in proj2 with FLEET_DEPS_MAX_MB=0 so any entry older than 180m is evicted
( cd "$PROJ2" && FLEET_DEPS_MAX_MB=0 bash "$FLEET_DEPS" )
rc3=$?
[ "$rc3" -eq 0 ] && ok "3a fleet-deps with ceiling exits 0" || bad "3a fleet-deps with ceiling failed" "rc=$rc3"
[ ! -d "$STALE_ENTRY" ] && ok "3b stale entry was evicted" || bad "3b stale entry was not evicted" ""
[ -d "$STORE_ENTRY1" ] && ok "3c active entry was preserved by LRU refresh" || bad "3c active entry was evicted!" ""

echo "4. second worktree links from existing store without running npm ci"
PROJ1_CLONE="$ROOT/proj1_clone"
mkdir -p "$PROJ1_CLONE"
cp "$PROJ1/package.json" "$PROJ1_CLONE/package.json"
cp "$PROJ1/package-lock.json" "$PROJ1_CLONE/package-lock.json"

rm -f "$NPM_LOG"
( cd "$PROJ1_CLONE" && bash "$FLEET_DEPS" )
rc4=$?
[ "$rc4" -eq 0 ] && ok "4a second worktree fleet-deps exits 0" || bad "4a second worktree failed" "rc=$rc4"
[ -d "$PROJ1_CLONE/node_modules/dummy-pkg" ] && ok "4b node_modules linked in second worktree" || bad "4b node_modules missing" ""
[ ! -f "$NPM_LOG" ] && ok "4c npm ci was NOT called for second worktree" || bad "4c npm ci called when store entry existed" ""
[ "$(cat "$PROJ1_CLONE/node_modules/.fleet-deps-key")" = "$KEY1" ] && ok "4d second worktree has matching key" || bad "4d key mismatch" ""

echo "5. fleet-deps --force relinks from store"
echo "corrupted" > "$PROJ1/node_modules/dummy-pkg/corrupt.txt"
( cd "$PROJ1" && bash "$FLEET_DEPS" --force )
rc5=$?
[ "$rc5" -eq 0 ] && ok "5a --force exits 0" || bad "5a --force failed" "rc=$rc5"
[ ! -f "$PROJ1/node_modules/dummy-pkg/corrupt.txt" ] && ok "5b node_modules rebuilt clean" || bad "5b corruption remained" ""

echo "6. unmanaged node_modules is preserved without --force"
PROJ_UNMANAGED="$ROOT/unmanaged"
mkdir -p "$PROJ_UNMANAGED/node_modules/custom"
cat > "$PROJ_UNMANAGED/package.json" << 'JSON'
{ "name": "unmanaged", "version": "1.0.0" }
JSON
cat > "$PROJ_UNMANAGED/package-lock.json" << 'JSON'
{ "name": "unmanaged", "version": "1.0.0", "lockfileVersion": 3 }
JSON
echo "custom" > "$PROJ_UNMANAGED/node_modules/custom/index.js"

( cd "$PROJ_UNMANAGED" && bash "$FLEET_DEPS" )
[ -f "$PROJ_UNMANAGED/node_modules/custom/index.js" ] && ok "6a unmanaged node_modules preserved" || bad "6a unmanaged node_modules removed" ""

echo
if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests ($FAIL):"
  for f in "${FAILED_TESTS[@]}"; do
    echo "  - $f"
  done
fi
mkdir -p "$ROOT/pnpm" "$ROOT/nvm"
touch "$ROOT/pnpm/pnpm-lock.yaml" "$ROOT/pnpm/package-lock.json"
echo '{"packageManager":"pnpm@10.28.0"}' > "$ROOT/pnpm/package.json"
printf '#!/bin/sh\necho "$*" > invoked\n' > "$ROOT/nvm/pnpm"
cp "$ROOT/nvm/pnpm" "$ROOT/nvm/node"
chmod +x "$ROOT/nvm/"*
ln -s "$ROOT/nvm/node" "$TEST_HOME/bin/node"
( cd "$ROOT/pnpm" && bash "$FLEET_DEPS" )
grep -Fxq 'install --frozen-lockfile --prefer-offline' "$ROOT/pnpm/invoked"
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
