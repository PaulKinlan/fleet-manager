#!/usr/bin/env bash
# tests/hub-cmd.test.sh — hermetic tests for remote/hub-cmd.mjs deterministic slash commands.
set -euo pipefail
cd "$(dirname "$0")/.."

node --input-type=module -e '
import assert from "node:assert/strict";
import { parseHubCommand, executeHubCommand } from "./remote/hub-cmd.mjs";

assert.equal(parseHubCommand("hello world"), null);
assert.deepEqual(parseHubCommand("/status@mybot proj"), { cmd: "status", args: ["proj"], raw: "/status@mybot proj" });

const mockFetch = async (path) => {
  if (path.startsWith("/api/state")) {
    return {
      vms: [{ vm: "proj", health: { lanes: ["coord", "gh-1"] }, status: { hold: { mode: "off" } }, usage: { rows: [{ input: 1000, output: 500, cacheRead: 0, cacheWrite: 0, cost: 0.42 }] } }],
    };
  }
  if (path === "/api/watchdog") return { latest: { alerts: [] } };
  if (path === "/api/work") return { vms: [{ vm: "proj", repo: "org/proj", lanes: [{ busy: true }], prs: [{ number: 5 }], merged: [{ number: 4 }] }] };
  throw new Error("unexpected path " + path);
};

const nonSlash = await executeHubCommand("can you plan milestone 2?", { fetchJson: mockFetch });
assert.equal(nonSlash.handled, false);

const st = await executeHubCommand("/status", { fetchJson: mockFetch });
assert.equal(st.handled, true);
assert.equal(st.ok, true);
assert.ok(st.reply.includes("proj: 2 lane(s)"));

const cost = await executeHubCommand("/cost 24h", { fetchJson: mockFetch });
assert.equal(cost.ok, true);
assert.ok(cost.reply.includes("$0.42"));

const work = await executeHubCommand("/work", { fetchJson: mockFetch });
assert.equal(work.ok, true);
assert.ok(work.reply.includes("org/proj"));

const fleetCalls = [];
const hold = await executeHubCommand("/hold proj no-new-work 4 testing", { fetchJson: mockFetch, runFleet: (a) => { fleetCalls.push(a); return "ok"; } });
assert.equal(hold.ok, true);
assert.deepEqual(fleetCalls[0], ["hold", "proj", "no-new-work", "4", "testing"]);

const ghCalls = [];
const appr = await executeHubCommand("/approve proj #42", { fetchJson: mockFetch, runGh: (a) => { ghCalls.push(a); return ""; } });
assert.equal(appr.ok, true);
assert.deepEqual(ghCalls[0], ["pr", "edit", "42", "-R", "org/proj", "--add-label", "operator-approved"]);

const badHold = await executeHubCommand("/hold ../evil full", { fetchJson: mockFetch, runFleet: () => { throw new Error("must not run"); } });
assert.equal(badHold.ok, false);

console.log("hub-cmd: all assertions passed");
'
