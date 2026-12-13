#!/usr/bin/env node
// tests/lib/fake-muse-host.mjs — a minimal MSP host, so the fleet's client can be tested against a catalog it
// does not like WITHOUT a 344 MB download or a subscription.
//
// WHY THIS EXISTS (fleet-wgiv): the review's P2 was that `bin/fleet-muse-msp check` exited 0 when the host did not
// carry the model the fleet asks for — the same shape as the sdk-host defect that masked a fleet-wide outage for
// six hours (fleet-2p0x): a green status for a layer that is not there. The fix is only meaningful if a test
// FAILS on the old code, and the old code passed on every real host (a real muse install has the model). So the
// test needs a host that answers the handshake and offers the WRONG catalog, which is what this is.
//
// It implements exactly the methods the client's `check` and `ask` paths use, in the real wire shape (newline-
// delimited JSON-RPC 2.0, one object per line), and nothing else. It is deliberately not a mock library: the
// fleet's tests are plain bash plus throwaway fixtures, and 90 lines of Node is the smaller thing to keep true.
//
// `ask` support (added with the fleet-641m fix): session/start records the modelId it was given and the turn it
// answers echoes it back as `MODELID=<id>`, which is how a test can assert that a provider-qualified request
// (`muse-msp/muse-wonder-full-1.0`) reaches the wire as the bare id the host's catalog is keyed by.
//
// usage: fake-muse-host.mjs [--models id1,id2] [--no-models] [--name muse] [--version 1.4.6]

const args = process.argv.slice(2);
const opt = { models: "muse-wonder-full-1.0,muse-spark-1.3", name: "muse", version: "1.4.6" };
while (args.length) {
  const a = args.shift();
  if (a === "--models") opt.models = args.shift();
  else if (a === "--no-models") opt.models = "";
  else if (a === "--name") opt.name = args.shift();
  else if (a === "--version") opt.version = args.shift();
}
const ids = opt.models ? opt.models.split(",").filter(Boolean) : [];

const send = (msg) => process.stdout.write(`${JSON.stringify(msg)}\n`);
const reply = (id, result) => send({ jsonrpc: "2.0", id, result });
let sessions = 0, turns = 0, startedModelId = null;

let buf = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buf += chunk;
  for (;;) {
    const nl = buf.indexOf("\n");
    if (nl < 0) break;
    const line = buf.slice(0, nl).trim();
    buf = buf.slice(nl + 1);
    if (!line) continue;
    let msg; try { msg = JSON.parse(line); } catch { continue; }
    if (msg.method === "initialize") {
      reply(msg.id, {
        experimentalApi: false, grantedCapabilities: [], museHome: "/tmp/fake-muse-home",
        platformFamily: "unix", platformOs: "linux",
        schema: { version: "1", fingerprint: `sha256:${"0".repeat(64)}` },
        serverInfo: { name: opt.name, version: opt.version },
        sessionDurability: "persistent", userAgent: "fake-muse-host",
      });
    } else if (msg.method === "initialized") {
      // notification: no reply
    } else if (msg.method === "model/list") {
      reply(msg.id, {
        providerId: "meta", profileId: null, source: "bundled_catalog",
        models: ids.map((id, i) => ({
          modelId: id, displayLabel: id, contextLimit: 1000000, outputLimit: 131072,
          cost: null, description: null, isActive: i === 0, isDefault: i === 0,
          profileId: null, providerId: "meta", releaseDate: "2026-10-01",
          variants: ["high"], reasoningEffortVariants: ["high"], defaultReasoningEffort: "high",
        })),
      });
    } else if (msg.method === "session/start") {
      const sessionId = `fake-session-${++sessions}`;
      startedModelId = msg.params?.modelId ?? null;
      reply(msg.id, {
        viewCursor: "1",
        session: {
          sessionId, activeTurnId: null, approvalMode: null, createdAt: new Date().toISOString(),
          forkedFrom: null, kind: "root", modelId: startedModelId, name: null, parentSessionId: null,
          path: `/tmp/fake-muse-home/sessions/${sessionId}`, providerId: msg.params?.providerId ?? "meta",
          status: "idle", turnCount: 0, updatedAt: new Date().toISOString(),
          workspaceRoot: msg.params?.workspaceRoot ?? null,
        },
      });
    } else if (msg.method === "turn/start") {
      const turnId = `fake-turn-${++turns}`;
      const sessionId = msg.params?.sessionId ?? "fake-session-1";
      reply(msg.id, { commandId: msg.params?.commandId, disposition: "started", startedNewTurn: true, status: "accepted", turnId });
      // The view stream for one turn, in the order the real host emits it (docs/muse.md): the agent message as
      // item/started + item/delta + item/completed, then the terminal turn/completed. Write it on the next tick
      // so the client — which offers the turn id only after the ack — sees the same ordering it sees live.
      setImmediate(() => {
        const itemId = `fake-item-${turns}`;
        const text = `MODELID=${startedModelId} PONG`;
        send({ jsonrpc: "2.0", method: "item/started", params: { sessionId, viewCursor: "2", item: { itemId, kind: "agentMessage", revision: 1, text: "" } } });
        send({ jsonrpc: "2.0", method: "item/delta", params: { sessionId, itemId, delta: text, field: "text" } });
        send({ jsonrpc: "2.0", method: "item/completed", params: { sessionId, viewCursor: "3", sourceRange: { from: "1", to: "3" }, item: { itemId, kind: "agentMessage", revision: 2, text } } });
        send({ jsonrpc: "2.0", method: "session/tokenUsage", params: { sessionId, turnId, viewCursor: "4", modelId: startedModelId, promptTokens: 11, outputTokens: 7, totalTokens: 18, cumulative: { promptTokens: 11, outputTokens: 7, totalTokens: 18 } } });
        send({ jsonrpc: "2.0", method: "turn/completed", params: { sessionId, turnId, viewCursor: "5", terminal: "completed", sourceRange: { from: "1", to: "5" } } });
      });
    } else if (msg.id !== undefined) {
      send({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: `method not found: ${msg.method}` } });
    }
  }
});
process.stdin.on("end", () => process.exit(0));
