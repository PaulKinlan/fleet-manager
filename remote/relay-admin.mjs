#!/usr/bin/env node
// relay-admin.mjs: chaos-relay sessions and Telegram pairing for the hub, without a pi TUI (Paul, 2026-12-12:
// "a way in the UI to reconnect my existing chaos sessions or to pair to a chat thread in telegram").
// Used by the dashboard (Secrets & logins -> Chat relay); every op prints one JSON object.
//
//   status                          every profile (~/.pi/chaos-relay[.<name>].json): session, channels, webhook
//   reconnect <profile>             re-register the session with its EXISTING keypair (after the relay loses its
//                                   data); re-create Telegram channels the relay no longer has; repair webhooks
//   pair <profile> <channelId>      a pairing code for this bot. An unpaired channel keeps its code. A paired one
//                                   (to link a different chat or group) is REPLACED: new channel, old one deleted
//   add-telegram <profile>          bot token on stdin: register a new bot channel and save it
//   fix-webhook <profile> <channelId>  point the bot's Telegram webhook back at this channel
//   device-link <profile>           one-time link to the relay's admin app (manage channels in the browser)
//
// Things learnt the hard way (2026-12-12): registering the same bot again does NOT reuse the channel. It makes a
// NEW channel and moves the bot's webhook to it, so the old channel goes deaf. Every op here therefore ends with
// one channel per bot, the webhook pointing at it, and the local config naming it. Secrets (apiKey, bot token,
// webhook secret, private key) never leave this process; pairing codes do, because Paul has to type them.
import fs from 'node:fs';
import path from 'node:path';
const HOME = process.env.HOME;
const DIR = process.env.FLEET_RELAY_DIR || path.join(HOME, '.pi');
const MOD = path.join(HOME, '.pi/agent/npm/node_modules/pi-chaos-relay/relay-client.ts');
const out = (o, code = 0) => { process.stdout.write(JSON.stringify(o) + '\n'); process.exit(code); };
const fail = (e) => out({ ok: false, error: String(e?.message || e).slice(0, 400) }, 1);

let RC;
async function lib() {
  if (RC) return RC;
  const { createJiti } = await import(path.join(HOME, '.pi/agent/npm/node_modules/jiti/lib/jiti.mjs'));
  return (RC = await createJiti(import.meta.url).import(MOD));
}
const fileFor = (p) => path.join(DIR, !p || p === 'default' ? 'chaos-relay.json' : `chaos-relay.${p}.json`);
function profiles() {
  return fs.readdirSync(DIR).map((f) => f === 'chaos-relay.json' ? 'default' : (f.match(/^chaos-relay\.([a-z0-9][a-z0-9_-]*)\.json$/i) || [])[1]).filter(Boolean);
}
function load(p) {
  if (!/^[a-z0-9][a-z0-9_-]*$/i.test(p || '')) throw new Error('bad profile name');
  const f = fileFor(p); if (!fs.existsSync(f)) throw new Error(`no profile ${p}`);
  return { f, cfg: JSON.parse(fs.readFileSync(f, 'utf8')) };
}
function save(f, cfg) {
  fs.copyFileSync(f, `${f}.bak.${Date.now()}`);
  fs.writeFileSync(f + '.new', JSON.stringify(cfg, null, 2), { mode: 0o600 }); fs.renameSync(f + '.new', f);
}
async function client(cfg) { const { RelayClient } = await lib(); return new RelayClient({ relayUrl: cfg.relayUrl, apiKey: cfg.apiKey, keyPair: cfg.keyPair }); }
async function tgApi(token, method, body) {
  const r = await fetch(`https://api.telegram.org/bot${token}/${method}`, body ? { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) } : {});
  return r.json();
}
const hookUrl = (cfg, ch) => `${cfg.relayUrl.replace(/\/$/, '')}/telegram/${ch.id}?secret=${encodeURIComponent(ch.metadata.webhookSecret)}`;
async function setHook(cfg, token, ch) {
  const s = ch.metadata?.webhookSecret; if (!s) return { ok: false, error: 'relay returned no webhook secret' };
  const r = await tgApi(token, 'setWebhook', { url: hookUrl(cfg, ch), ...(/^[A-Za-z0-9_-]{1,256}$/.test(s) ? { secret_token: s } : {}) });
  return { ok: !!r.ok, error: r.ok ? undefined : r.description };
}
// The bot's webhook names a channel id; anything else means messages to the bot reach no channel of ours.
async function hookTarget(token) {
  try { const i = await tgApi(token, 'getWebhookInfo'); const u = i.result?.url || '';
    return { channel: (u.match(/\/telegram\/([0-9a-f-]{36})/) || [])[1] || null, error: i.result?.last_error_message || null, pending: i.result?.pending_update_count ?? null };
  } catch (e) { return { channel: null, error: String(e.message || e) }; }
}
// Which lanes use a profile: the hub coord is the default identity; other sessions are in the session->profile map.
function lanesByProfile() {
  const m = {}; let map = {};
  try { map = JSON.parse(fs.readFileSync(path.join(DIR, 'chaos-relay-sessions.json'), 'utf8')); } catch {}
  const LD = path.join(HOME, '.fleet/lanes');
  for (const f of (fs.existsSync(LD) ? fs.readdirSync(LD) : []).filter((x) => x.endsWith('.sid'))) {
    const lane = f.slice(0, -4), sid = fs.readFileSync(path.join(LD, f), 'utf8').trim();
    const p = map[sid] || (lane === 'coord' ? 'default' : null); if (p) (m[p] ||= []).push(lane);
  }
  return m;
}

async function status() {
  const lanes = lanesByProfile(), res = [];
  for (const p of profiles()) {
    let cfg; try { cfg = load(p).cfg; } catch (e) { res.push({ profile: p, error: String(e.message) }); continue; }
    const st = fs.statSync(fileFor(p));
    const row = { profile: p, relay: cfg.relayUrl, user: (cfg.userId || '').slice(0, 8), has_key: !!cfg.keyPair, lanes: lanes[p] || [],
      modified: st.mtime.toISOString(), session: 'unknown', channels: [] };
    let remote = null;
    if (!cfg.apiKey) row.session = 'not set up';
    else try { remote = (await (await client(cfg)).listChannels()).channels; row.session = 'connected'; }
    catch (e) { row.session = /401|unauthor|invalid/i.test(e.message) ? 'lost' : 'error'; row.session_error = String(e.message).slice(0, 200); }
    const seen = new Set();
    for (const c of cfg.channels || []) {
      const r = remote?.find((x) => x.id === c.channelId); seen.add(c.channelId);
      const ch = { id: c.channelId, type: c.type, label: c.label || null, bot: r?.metadata?.botUsername || null, local: true, on_relay: remote ? !!r : null };
      ch.state = !remote ? 'unknown' : !r ? 'missing on relay' : r.enabled === false ? 'disabled' : r.metadata?.pairingCode ? 'awaiting pairing' : 'paired';
      if (r?.metadata?.pairingCode) ch.pairing_code = r.metadata.pairingCode;
      if (c.type === 'telegram' && c.botToken) {
        const h = await hookTarget(c.botToken);
        ch.webhook = h.channel === c.channelId ? 'ok' : h.channel ? 'points at another channel' : 'not set';
        if (h.error) ch.webhook_error = h.error.slice(0, 160);
        ch.can_fix_webhook = ch.webhook !== 'ok' && !!r;
      }
      row.channels.push(ch);
    }
    for (const r of remote || []) if (!seen.has(r.id)) row.channels.push({ id: r.id, type: r.type, bot: r.metadata?.botUsername || null, local: false, on_relay: true,
      state: 'relay only (not in this profile)', ...(r.metadata?.pairingCode ? { pairing_code: r.metadata.pairingCode } : {}) });
    res.push(row);
  }
  out({ ok: true, profiles: res });
}

async function reconnect(p) {
  const { f, cfg } = load(p); if (!cfg.keyPair) throw new Error('profile has no keypair: set it up with /chaos-relay setup');
  const { registerSessionWithKey } = await lib();
  const reg = await registerSessionWithKey(cfg.relayUrl, { keyPair: cfg.keyPair });
  const next = { ...cfg, apiKey: reg.apiKey, userId: reg.userId, ...(reg.serverPublicKey ? { serverPublicKey: reg.serverPublicKey } : {}) };
  const c = await client(next), remote = (await c.listChannels()).channels, actions = [];
  next.channels = [];
  for (const ch of cfg.channels || []) {
    const r = remote.find((x) => x.id === ch.channelId);
    if (r) {
      if (ch.type === 'telegram' && ch.botToken && (await hookTarget(ch.botToken)).channel !== r.id) actions.push({ id: r.id, action: 'webhook repaired', ...(await setHook(next, ch.botToken, r)) });
      next.channels.push(ch); continue;
    }
    if (ch.type !== 'telegram' || !ch.botToken) { actions.push({ id: ch.channelId, type: ch.type, action: 'missing on relay; re-add it from pi (/chaos-relay add)' }); next.channels.push(ch); continue; }
    const t = await c.registerTelegram({ botToken: ch.botToken, agentId: cfg.agentId });
    next.channels.push({ ...ch, channelId: t.channelId, createdAt: new Date().toISOString() });
    actions.push({ id: t.channelId, type: 'telegram', bot: t.botUsername, action: 're-created', pairing_code: t.pairingCode });
  }
  save(f, next);
  out({ ok: true, profile: p, same_user: reg.userId === cfg.userId, actions });
}

async function pair(p, id) {
  const { f, cfg } = load(p); const c = await client(cfg);
  const ch = (cfg.channels || []).find((x) => x.channelId === id); if (!ch) throw new Error('no such channel in this profile');
  if (ch.type !== 'telegram' || !ch.botToken) throw new Error('only Telegram channels pair with a code');
  const r = (await c.listChannels()).channels.find((x) => x.id === id);
  if (r?.metadata?.pairingCode) {
    const fix = (await hookTarget(ch.botToken)).channel !== id ? await setHook(cfg, ch.botToken, r) : null;
    return out({ ok: true, profile: p, channel: id, bot: r.metadata.botUsername, pairing_code: r.metadata.pairingCode, replaced: false, ...(fix ? { webhook_repaired: fix.ok } : {}) });
  }
  // Paired (or gone): a fresh channel for the same bot. It takes over the webhook; then drop the old one.
  const t = await c.registerTelegram({ botToken: ch.botToken, agentId: cfg.agentId });
  if (r) { try { await c.request('DELETE', '/channels/' + id); } catch {} }
  cfg.channels = cfg.channels.map((x) => x === ch ? { ...x, channelId: t.channelId, createdAt: new Date().toISOString() } : x);
  save(f, cfg);
  out({ ok: true, profile: p, channel: t.channelId, bot: t.botUsername, pairing_code: t.pairingCode, replaced: true, old_channel: id });
}

async function addTelegram(p) {
  const token = fs.readFileSync(0, 'utf8').trim(); if (!/^\d+:[A-Za-z0-9_-]{20,}$/.test(token)) throw new Error('that does not look like a bot token (123456:ABC...)');
  const { f, cfg } = load(p); if ((cfg.channels || []).some((x) => x.botToken === token)) throw new Error('this bot is already in the profile: use Pair instead');
  const t = await (await client(cfg)).registerTelegram({ botToken: token, agentId: cfg.agentId });
  cfg.channels = [...(cfg.channels || []), { channelId: t.channelId, type: 'telegram', label: '@' + t.botUsername, createdAt: new Date().toISOString(), botToken: token }];
  save(f, cfg);
  out({ ok: true, profile: p, channel: t.channelId, bot: t.botUsername, pairing_code: t.pairingCode });
}

async function fixWebhook(p, id) {
  const { cfg } = load(p); const ch = (cfg.channels || []).find((x) => x.channelId === id);
  if (!ch?.botToken) throw new Error('no Telegram channel with that id');
  const r = (await (await client(cfg)).listChannels()).channels.find((x) => x.id === id); if (!r) throw new Error('the relay no longer has this channel: Reconnect instead');
  out({ profile: p, channel: id, ...(await setHook(cfg, ch.botToken, r)) });
}

async function deviceLink(p) { const { cfg } = load(p); const d = await (await client(cfg)).deviceLink(); out({ ok: true, url: d.url, expires_in_s: d.expiresInSeconds }); }

const [op, a, b] = process.argv.slice(2);
try {
  if (op === 'status') await status();
  else if (op === 'reconnect') await reconnect(a);
  else if (op === 'pair') await pair(a, b);
  else if (op === 'add-telegram') await addTelegram(a);
  else if (op === 'fix-webhook') await fixWebhook(a, b);
  else if (op === 'device-link') await deviceLink(a);
  else fail('usage: relay-admin.mjs status | reconnect <p> | pair <p> <channelId> | add-telegram <p> < token | fix-webhook <p> <id> | device-link <p>');
} catch (e) { fail(e); }
