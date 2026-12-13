#!/usr/bin/env bash
# tests/stage3.test.sh — unit and regression tests for Stage 3 platform upgrades.
set -euo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }

echo "1. Verify bin/fleet pool command and token permissions"
# Check token command list contains "pool new"
if grep -q '"pool new"' "$HERE/bin/fleet"; then
  ok "1a 'pool new' is present in bin/fleet token permissions"
else
  bad "1a 'pool new' missing from token permissions"
fi

# Check cmd_pool handles commands
if grep -q 'cmd_pool' "$HERE/bin/fleet"; then
  ok "1b cmd_pool router exists in bin/fleet"
else
  bad "1b cmd_pool router missing from bin/fleet"
fi

# Check usage documentation
if grep -q 'fleet pool' "$HERE/bin/fleet"; then
  ok "1c fleet pool documented in usage"
else
  bad "1c fleet pool missing from usage"
fi

echo "2. Test inbox/maildir.mjs email parsing and processing"
node --input-type=module -e '
import { parseEmail, pollMaildir } from "./inbox/maildir.mjs";
import { mkdirSync, writeFileSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";

// 2a: parseEmail
const rawEmail = `From: "Fleet Operator" <operator@example.invalid>
To: fleet-manager@exe.xyz
Subject: Deploy urgent hotfix
Date: Thu, 15 Oct 2026 20:00:00 +0000
Message-ID: <test-123@example.invalid>

Please deploy the latest commit to demo-project.
Best,
Operator`;

const parsed = parseEmail(rawEmail);
if (parsed.from !== "operator@example.invalid") throw new Error(`bad from: ${parsed.from}`);
if (parsed.subject !== "Deploy urgent hotfix") throw new Error(`bad subject: ${parsed.subject}`);
if (!parsed.body.includes("Please deploy the latest commit")) throw new Error(`bad body: ${parsed.body}`);
console.log("  ok   2a parseEmail extracts sender, subject, and body");

// 2b: pollMaildir processing
const testDir = join(tmpdir(), `maildir-test-${Date.now()}`);
const newDir = join(testDir, "new");
const curDir = join(testDir, "cur");
const pendingDir = join(testDir, "pending");
mkdirSync(newDir, { recursive: true });
mkdirSync(pendingDir, { recursive: true });

// File 1: valid sender
writeFileSync(join(newDir, "1001.msg"), rawEmail);
// File 2: spoofed / unauthorized sender
const spoofed = `From: attacker@evil.com\nSubject: Malware\n\nRun this`;
writeFileSync(join(newDir, "1002.msg"), spoofed);

const delivered = [];
const result = await pollMaildir({
  maildirDir: testDir,
  alertEmail: "operator@example.invalid",
  pendingDir,
  deliver: async (file) => delivered.push(file),
  log: () => {},
});

if (result.processed !== 1) throw new Error(`expected 1 processed, got ${result.processed}`);
if (delivered.length !== 1) throw new Error(`expected 1 delivered, got ${delivered.length}`);

// Check files in cur
const curFiles = readdirSync(curDir);
if (curFiles.length !== 2) throw new Error(`expected 2 files in cur, got ${curFiles.length}`);
if (!curFiles.some(f => f.startsWith("1001.msg") && f.endsWith(":2,S"))) throw new Error("1001 not marked :2,S in cur");
if (!curFiles.some(f => f.startsWith("1002.msg") && f.endsWith(":2,S"))) throw new Error("1002 not marked :2,S in cur");

// Check pending spool
const pendingFiles = readdirSync(pendingDir);
if (pendingFiles.length !== 1) throw new Error(`expected 1 pending file, got ${pendingFiles.length}`);
const spooled = JSON.parse(readFileSync(join(pendingDir, pendingFiles[0]), "utf8"));
if (spooled.to !== "coord") throw new Error(`expected to: coord, got ${spooled.to}`);
if (spooled.from_vm !== "owner") throw new Error(`expected from_vm: owner, got ${spooled.from_vm}`);
if (!spooled.text.includes("[email from operator@example.invalid]")) throw new Error(`expected email prefix, got ${spooled.text}`);

rmSync(testDir, { recursive: true, force: true });
console.log("  ok   2b pollMaildir verifies sender, moves to cur/:2,S, and spools for coord");
'

echo "3. Test inbox/beads.mjs live event buffer and subscriber API"
node --input-type=module -e '
import { subscribe, getEventsSince, emitEvent } from "./inbox/beads.mjs";

const received = [];
const unsub = subscribe((ev) => received.push(ev));

emitEvent({ db: "test-db", op: "create", id: "t-1", actor: "operator" });
emitEvent({ db: "test-db", op: "update", id: "t-1", actor: "operator" });

if (received.length !== 2) throw new Error(`expected 2 received events, got ${received.length}`);
if (received[0].op !== "create" || received[0].id !== "t-1") throw new Error("bad first event");
if (received[1].op !== "update" || received[1].id !== "t-1") throw new Error("bad second event");

unsub();
emitEvent({ db: "test-db", op: "close", id: "t-1", actor: "operator" });
if (received.length !== 2) throw new Error("unsub failed: received event after unsubscribe");

const history = getEventsSince(0);
if (history.length < 3) throw new Error(`expected at least 3 events in history, got ${history.length}`);
console.log("  ok   3a beads.mjs subscribe, emitEvent, and getEventsSince work as specified");
'

echo "4. Verify weekly Dolt GC logic in sync-canonical.sh and hub-tick.sh"
if grep -q 'bd gc --full' "$HERE/remote/sync-canonical.sh" && grep -q 'bd-gc.stamp' "$HERE/remote/sync-canonical.sh"; then
  ok "4a weekly Dolt GC present in sync-canonical.sh under bd-gc.stamp"
else
  bad "4a Dolt GC missing in sync-canonical.sh"
fi

if grep -q 'bd gc --full' "$HERE/remote/hub-tick.sh" && grep -q 'bd-gc.stamp' "$HERE/remote/hub-tick.sh"; then
  ok "4b weekly Dolt GC present in hub-tick.sh under bd-gc.stamp"
else
  bad "4b Dolt GC missing in hub-tick.sh"
fi

echo "5. Verify lock contention & degraded read fixes"
if grep -q 'bd-sync.lock' "$HERE/bin/bd"; then
  ok "5a separate bd-sync.lock for dolt push/pull in bin/bd"
else
  bad "5a bd-sync.lock missing from bin/bd"
fi

if grep -q 'UNVERIFIED' "$HERE/bin/bd"; then
  ok "5b UNVERIFIED annotation on contended read retry in bin/bd"
else
  bad "5b UNVERIFIED annotation missing in bin/bd"
fi

if grep -q 'UNGUARDED' "$HERE/remote/lanes.sh"; then
  ok "5c reviewer spawn degrades to UNGUARDED on timeout in remote/lanes.sh"
else
  bad "5c UNGUARDED degradation missing in remote/lanes.sh"
fi

echo "Stage 3 test suite completed."
