// Re-register the hub with chaos-relay after the relay loses its data (e.g. a re-host, 2026-12-12), keeping
// the existing keypair, and re-add the Telegram bot. Prints a pairing code: send it to the bot in Telegram.
// Back up ~/.pi/chaos-relay.json first, then restart the coord lane so its extension reloads the config.
import fs from 'node:fs';
const P = process.env.HOME + '/.pi/chaos-relay.json';
const M = process.env.HOME + '/.pi/agent/npm/node_modules/pi-chaos-relay/relay-client.ts';
const { createJiti } = await import(process.env.HOME + '/.pi/agent/npm/node_modules/jiti/lib/jiti.mjs'); const { registerSessionWithKey, RelayClient } = await createJiti(import.meta.url).import(M);
const cfg = JSON.parse(fs.readFileSync(P, 'utf8'));
const tg = cfg.channels.find(c => c.type === 'telegram');
const reg = await registerSessionWithKey(cfg.relayUrl, { keyPair: cfg.keyPair });
const client = new RelayClient({ relayUrl: cfg.relayUrl, apiKey: reg.apiKey, keyPair: cfg.keyPair });
const ch = await client.registerTelegram({ botToken: tg.botToken, agentId: cfg.agentId });
const out = { ...cfg, apiKey: reg.apiKey, userId: reg.userId, ...(reg.serverPublicKey ? { serverPublicKey: reg.serverPublicKey } : {}),
  channels: cfg.channels.map(c => c === tg ? { ...c, channelId: ch.channelId, createdAt: new Date().toISOString() } : c) };
fs.writeFileSync(P + '.new', JSON.stringify(out, null, 2), { mode: 0o600 });
fs.renameSync(P + '.new', P);
console.log(JSON.stringify({ newUser: reg.userId !== cfg.userId, serverKey: !!reg.serverPublicKey, channelChanged: ch.channelId !== tg.channelId, bot: ch.botUsername, pairingCode: ch.pairingCode }));
