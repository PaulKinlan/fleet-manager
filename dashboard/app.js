import * as UX from "/usage-explorer.mjs";
import { STAGES, STAGE_SUB, EMPTY_FOR, stage, isCoordination } from "/lifecycle.mjs";
import { createV2Controller } from "/v2-views.mjs";
const STAGE_LABEL = Object.fromEntries(STAGES.map(([k, l]) => [k, l])), STAGE_HELP = Object.fromEntries(STAGES.map(([k, , h]) => [k, h]));
const $ = (s, r = document) => r.querySelector(s), $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const usd = (x, d = 2) => "$" + (Number(x) || 0).toFixed(d);
const kfmt = (x) => { x = Number(x) || 0; return x >= 1e9 ? (x / 1e9).toFixed(1) + "B" : x >= 1e6 ? (x / 1e6).toFixed(1) + "M" : x >= 1e3 ? (x / 1e3).toFixed(0) + "k" : String(Math.round(x)); };
const day = (t) => new Date(t).toISOString().slice(0, 10);
const ago = (iso) => { const m = Math.round((Date.now() - Date.parse(iso)) / 60000); return m < 1 ? "now" : m < 60 ? m + "m" : m < 1440 ? Math.round(m / 60) + "h" : Math.round(m / 1440) + "d"; };
const HUB = "fleet-manager";
const PALETTE = ["--c0", "--c1", "--c2", "--c3", "--c4", "--c5", "--c6", "--c7"].map((v) => getComputedStyle(document.documentElement).getPropertyValue(v).trim());
const colorFor = (() => { const m = new Map(); return (k) => { if (!m.has(k)) m.set(k, PALETTE[m.size % PALETTE.length]); return m.get(k); }; })();
function toast(msg) { const t = document.createElement("div"); t.className = "toast"; t.textContent = msg; document.body.append(t); setTimeout(() => t.remove(), 4000); }
const api = async (path, body) => (await fetch(path.startsWith("/") ? path : "/" + path, body ? { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {})).json();

// ---------- tiny safe markdown ----------
function md(src) {
  const lines = String(src || "").replace(/\r/g, "").split("\n"); let out = "", i = 0;
  const inline = (s) => esc(s)
    .replace(/`([^`]+)`/g, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/g, "<b>$1</b>")
    .replace(/(^|[\s(])\*([^*\s][^*]*)\*/g, "$1<i>$2</i>")
    .replace(/\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/g, '<a href="$2" target="_blank" rel="noopener">$1</a>')
    .replace(/(^|[\s(])(https?:\/\/[^\s<)]+)/g, '$1<a href="$2" target="_blank" rel="noopener">$2</a>');
  while (i < lines.length) {
    const l = lines[i];
    if (/^```/.test(l)) { const buf = []; i++; while (i < lines.length && !/^```/.test(lines[i])) buf.push(lines[i++]); i++; out += `<pre><code>${esc(buf.join("\n"))}</code></pre>`; continue; }
    if (/^#{1,6}\s/.test(l)) { out += `<h4>${inline(l.replace(/^#+\s*/, ""))}</h4>`; i++; continue; }
    if (/^\s*[-*+]\s/.test(l)) { out += "<ul>"; while (i < lines.length && /^\s*[-*+]\s/.test(lines[i])) out += `<li>${inline(lines[i++].replace(/^\s*[-*+]\s/, ""))}</li>`; out += "</ul>"; continue; }
    if (/^\s*\d+[.)]\s/.test(l)) { out += "<ol>"; while (i < lines.length && /^\s*\d+[.)]\s/.test(lines[i])) out += `<li>${inline(lines[i++].replace(/^\s*\d+[.)]\s/, ""))}</li>`; out += "</ol>"; continue; }
    if (/^>\s?/.test(l)) { const buf = []; while (i < lines.length && /^>\s?/.test(lines[i])) buf.push(lines[i++].replace(/^>\s?/, "")); out += `<blockquote>${inline(buf.join(" "))}</blockquote>`; continue; }
    if (/^\|.*\|\s*$/.test(l)) { const rows = []; while (i < lines.length && /^\|.*\|\s*$/.test(lines[i])) rows.push(lines[i++]);
      const cells = (r) => r.trim().slice(1, -1).split("|").map((c) => c.trim());
      const body = rows.filter((r) => !/^\|[\s:|-]+\|$/.test(r.trim()));
      out += "<table>" + body.map((r, k) => "<tr>" + cells(r).map((c) => k ? `<td>${inline(c)}</td>` : `<th>${inline(c)}</th>`).join("") + "</tr>").join("") + "</table>"; continue; }
    if (!l.trim()) { i++; continue; }
    const buf = []; while (i < lines.length && lines[i].trim() && !/^(```|#{1,6}\s|\s*[-*+]\s|\s*\d+[.)]\s|>|\|)/.test(lines[i])) buf.push(lines[i++]);
    if (!buf.length) buf.push(lines[i++]);
    out += `<p>${inline(buf.join("\n")).replace(/\n/g, "<br>")}</p>`;
  }
  return out;
}

// ---------- router: every view has a stable URL ----------
//   /                       overview            /beads?db=&q=&assignee=&prio=&closed=1   board (filters in the URL)
//   /beads/<db>/<id>         one bead (open as many windows as you like)            /merge-queue
// Plain clicks navigate in place; Ctrl/Cmd/middle-click open a new window (they're real links).
let tab = "overview", route = { page: "overview" };
function parseRoute() {
  const p = location.pathname.replace(/\/+$/, "") || "/", m = p.match(/^\/beads\/([^/]+)\/([^/]+)$/);
  if (location.hash === "#beads" && p === "/") { history.replaceState(null, "", "/beads"); return { page: "beads" }; }
  if (m) return { page: "bead", db: decodeURIComponent(m[1]), id: decodeURIComponent(m[2]) };
  if (p === "/milestones") return { page: "milestones" };
  if (p === "/runs") return { page: "runs" };
  if (p === "/economics") return { page: "economics" };
  if (p === "/beads") return { page: "beads" };
  if (p === "/merge-queue") return { page: "mq" };
  if (p === "/work") return { page: "work" };
  if (p === "/services") return { page: "services" };
  if (p === "/secrets") return { page: "secrets" };
  return { page: "overview" };
}
function go(url, replace = false) { (replace ? history.replaceState : history.pushState).call(history, null, "", url); render(); }
const v2 = createV2Controller({
  $, $$, api, toast, go,
  onRefreshNeeded: () => {
    if (route.page === "overview") loadOverview();
    else if (route.page === "milestones") v2.loadMilestones();
    else if (route.page === "runs") v2.loadRuns();
    else if (route.page === "economics") v2.loadEconomics();
  },
});
document.addEventListener("click", (e) => {
  const a = e.target.closest("a[href]"); if (!a || a.target === "_blank" || e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
  const u = new URL(a.href, location.href); if (u.origin !== location.origin || u.pathname.startsWith("/api/")) return;
  e.preventDefault(); go(u.pathname + u.search);
});
window.addEventListener("popstate", () => render());
function render() {
  route = parseRoute(); tab = route.page;
  const nav = route.page === "bead" ? "beads" : route.page;
  $$("nav.tabs a").forEach((x) => x.setAttribute("aria-selected", x.dataset.nav === nav));
  for (const [id, pg] of [
    ["#tab-overview", "overview"], ["#page-milestones", "milestones"], ["#page-runs", "runs"], ["#page-economics", "economics"],
    ["#tab-beads", "beads"], ["#page-mq", "mq"], ["#page-work", "work"], ["#page-bead", "bead"], ["#page-services", "services"], ["#page-secrets", "secrets"],
  ]) { const el = $(id); if (el) el.classList.toggle("hidden", route.page !== pg); }
  if (route.page === "overview") {
    document.title = "Fleet · Inbox"; loadOverview(); if (!SVC) loadServices().catch(() => {});
    if (!ALL.length) loadBeads(false, true).then(() => renderKpis()).catch((e) => console.warn("overview: beads fetch failed", e));
  }
  else if (route.page === "milestones") { document.title = "Fleet · Milestones"; v2.loadMilestones(); }
  else if (route.page === "runs") { document.title = "Fleet · Live Runs"; v2.loadRuns(); }
  else if (route.page === "economics") { document.title = "Fleet · Economics"; v2.loadEconomics(); }
  else if (route.page === "beads") { document.title = "Fleet · Beads"; filtersFromUrl(); loadBeads(); }
  else if (route.page === "mq") { document.title = "Fleet · Merge Queue"; loadMQ(); }
  else if (route.page === "work") { document.title = "Fleet · Work"; loadWork(); }
  else if (route.page === "services") { document.title = "Fleet · Services"; loadServices(); }
  else if (route.page === "secrets") { document.title = "Fleet · Secrets & Logins"; loadSecrets(); loadLogins(); loadRelay(); }
  else { document.title = `${route.id} · Fleet`; showBeadPage(route.db, route.id); }
}
// windows talk to each other: an edit in one window refreshes every other window showing it
const chan = "BroadcastChannel" in window ? new BroadcastChannel("fleet-beads") : null;
const announce = (db, id) => chan?.postMessage({ db, id });
if (chan) chan.onmessage = (e) => {
  const { db, id } = e.data || {};
  if (route.page === "beads") loadBeads(false, true);
  else if (route.page === "mq") loadMQ();
  else if (route.page === "bead" && route.db === db && route.id === id && !beadDirty()) showBeadPage(db, id, true);
};
$("#theme").onclick = () => window.__setTheme(document.documentElement.getAttribute("data-theme") === "light" ? "black" : "light");
$("#theme").textContent = document.documentElement.getAttribute("data-theme") === "light" ? "☀ white" : "☾ black";
$("#refresh").onclick = () => render();
$("#hours").onchange = () => { if (route.page === "economics") v2.loadEconomics(); else loadOverview(); };

// =================================================================== OVERVIEW
let O = null, W = null, INBOX = null, ECO = null;
async function loadOverview() {
  $("#at").textContent = "loading…";
  const h = $("#hours").value;
  [O, W, INBOX, ECO] = await Promise.all([
    api("api/state?hours=" + h),
    api("api/watchdog"),
    api("api/inbox").catch(() => ({ items: [] })),
    api("api/economics?hours=" + h).catch(() => null),
  ]);
  $("#at").textContent = "updated " + new Date(O.at).toLocaleTimeString();
  renderKpis(); renderAlerts(); renderFleet(); renderChart(); renderByModel(); renderUsage(); renderExe(); renderTrace(); renderWdEvents();
  loadUx();
}
// Beads only Paul can move: parked for his decision, or an alert the watchdog raised. This is the
// reference UI's "Needs you" column, and it is the one number that should never be buried.
function needsYou() {
  const alerts = (W?.latest?.alerts || []).map((a) => ({ kind: "alert", id: a.key, title: a.text, text: a.text }));
  const items = [
    ...alerts,
    ...ALL.filter((i) => isCoordination(i) === false && (i.labels || []).some((l) => /^(needs-[a-z0-9_-]+|[a-z0-9_-]+-decision|parked)$/.test(l)))
      .map((i) => ({ kind: "bead", id: i.id, title: i.title, db: i.db, prio: i.priority })),
    ...(W?.latest?.vms || []).flatMap((v) => (v.hold?.mode && v.hold.mode !== "off") ? [{ kind: "hold", id: v.vm, title: `${v.vm} is on a '${v.hold.mode}' hold until ${(v.hold.until || "").slice(11, 16)}` }] : []),
  ];
  const seen = new Set();
  return items.filter((x) => !seen.has(x.id) && seen.add(x.id));
}
function renderKpis() {
  const L = W?.latest, m = L?.money || {}, exe = O.exe.byModel || {};
  const rows = O.vms.flatMap((v) => v.usage.rows || []);
  const tokens = rows.reduce((s, r) => s + r.input + r.cacheRead + r.cacheWrite + r.output, 0);
  const cost = rows.reduce((s, r) => s + r.cost, 0);
  const inflight = (L?.vms || []).reduce((s, v) => s + (v.in_flight || 0), 0);
  const ready = (L?.vms || []).reduce((s, v) => s + (v.ready || 0), 0);
  const lanes = O.vms.reduce((s, v) => s + (v.health.lanes || []).length, 0);
  const k = (v, l, cls = "", title = "") => `<div class="kpi" title="${esc(title)}"><div class="v ${cls}">${v}</div><div class="l">${l}</div></div>`;
  const ny = needsYou();
  const landed = ALL.filter((i) => (i.labels || []).includes("merged") && i.closed_at && Date.now() - Date.parse(i.closed_at) < 24 * 3600e3).length;
  const moving = ALL.filter((i) => ["working", "review", "to_land"].includes(stage(markBlocked(i)))).length;
  const haveBeads = ALL.length > 0;
  $("#kpis").innerHTML = [
    k(ny.length, ny.length ? "needs you" : "nothing needs you", ny.length ? "warn" : "ok", "Decisions only a human can make: parked beads, watchdog alerts, active holds"),
    k(haveBeads ? landed : "–", "landed in 24h", landed ? "ok" : "", "Beads closed with label merged in the last day"),
    k(haveBeads ? moving : "–", "in flight", "", "Working + in review + ready to land across every database"),
    k(kfmt(tokens), `tokens · last ${$("#hours").selectedOptions[0].text}`),
    k(usd(cost), `pi-estimated spend · last ${$("#hours").selectedOptions[0].text}`, "", "Direct-API models (DeepSeek); plan/subscription models are $0"),
    ...(ECO && ECO.cost_per_merged_pr != null ? [k(usd(ECO.cost_per_merged_pr), "cost / merged PR", "", `Feature share ${ECO.feature_share_pct ?? 100}% · Chore share ${ECO.chore_share_pct ?? 0}%`)] : []),
    k(usd(exe.total_cost_usd), `exe.dev credits · of ${usd(exe.monthly_allowance_usd, 0)}`, (exe.total_cost_usd || 0) > (exe.monthly_allowance_usd || 0) ? "bad" : ""),
    k(m.deepseek ? usd(m.deepseek.balance) : "–", "DeepSeek balance", m.deepseek && m.deepseek.balance < 5 ? "bad" : ""),
    k(`${inflight}<span class="mut" style="font-size:.9rem"> / ${ready} ready</span>`, "beads in flight (fleet)"),
    k(`${lanes}<span class="mut" style="font-size:.9rem"> on ${O.vms.length} VMs</span>`, "pi lanes"),
  ].join("");
}
function renderAlerts() {
  const L = W?.latest;
  if (L) {
    const age = Math.round((Date.now() - Date.parse(L.at)) / 60000);
    $("#hat").innerHTML = `watchdog checked ${age} min ago` + (age > 12 ? ' <b class="bad">— watchdog not running?</b>' : "");
  }
  const m = L?.money || {};
  const logins = [m.claude && `Claude ${Math.round(m.claude.expires_min / 60)}h`, m["openai-codex"] && `Codex ${Math.round(m["openai-codex"].expires_min / 60)}h`].filter(Boolean).join(" · ");
  const items = INBOX?.items || (L?.alerts || []).map((a) => ({ kind: "alert", id: a.key, title: a.text }));
  const badge = $("#nav-badge");
  if (badge) { badge.textContent = String(items.length); badge.classList.toggle("hidden", items.length === 0); }
  const sumEl = $("#inboxsum");
  if (sumEl) sumEl.textContent = items.length ? `${items.length} item(s) awaiting your decision` : `All clear · ${O.vms.length} VM(s) checked`;
  $("#alerts").innerHTML = (items.length ? items.map((it) => {
    if (it.kind === "approval") {
      return `<div class="alert spine warn" style="border-left-width:4px;display:flex;align-items:center;gap:.6rem"><span><b>Tier-2 approval:</b> ${esc(it.title)} <span class="mut small">${esc(it.reason || "")}</span></span><span class="spacer"></span><button class="small primary appr-pr" data-id="${esc(it.id)}" data-repo="${esc(it.repo)}" data-pr="${esc(it.pr)}">Approve PR #${esc(it.pr)}</button></div>`;
    }
    if (it.kind === "hold") {
      return `<div class="alert spine warn" style="border-left-width:4px;display:flex;align-items:center;gap:.6rem"><span><b>Active hold:</b> ${esc(it.title)} <span class="mut small">${esc(it.reason || "")}</span></span><span class="spacer"></span><button class="small lift-hold" data-vm="${esc(it.vm)}">Lift hold</button></div>`;
    }
    return `<div class="alert spine bad" style="border-left-width:4px"><b class="bad">Needs you:</b> ${esc(it.title || it.text)}</div>`;
  }).join("")
      : `<div class="empty">Nothing needs you. ${O.vms.length} VMs checked, no alert or approval pending.</div>`) +
    (logins ? `<div class="mut small" style="margin-top:.4rem">Subscription logins (time left before hub refresh): ${esc(logins)}</div>` : "");

  $$(".appr-pr").forEach((b) => (b.onclick = async () => {
    b.disabled = true;
    const r = await api("api/inbox/approve", { approvalId: b.dataset.id, repo: b.dataset.repo, pr: b.dataset.pr });
    toast(r.ok ? `Approved #${b.dataset.pr}` : "Error: " + (r.reply || r.error || "failed"));
    loadOverview();
  }));
  $$(".lift-hold").forEach((b) => (b.onclick = async () => {
    b.disabled = true;
    const r = await api("api/hold", { vm: b.dataset.vm, mode: "off", reason: "lifted from Decision Inbox" });
    toast(r.error ? "Error: " + r.error : `Hold lifted on ${b.dataset.vm}`);
    loadOverview();
  }));
}
const runHubCmd = async () => {
  const inp = $("#hubcmd"), out = $("#hubcmdout");
  if (!inp || !out || !inp.value.trim()) return;
  const r = await api("api/cmd", { command: inp.value.trim() });
  out.classList.remove("hidden");
  out.textContent = r.reply || r.error || JSON.stringify(r);
};
if ($("#hubcmdrun")) $("#hubcmdrun").onclick = runHubCmd;
if ($("#hubcmd")) $("#hubcmd").onkeydown = (e) => { if (e.key === "Enter") runHubCmd(); };
function laneDot(l) { if (l.stuck) return "bad"; if (!l.running) return "warn"; if (l.busy || (l.intercom && l.intercom !== "idle")) return "busy"; return "ok"; }
// Header help for the fleet table: the sticky header answers "what is this column?" on hover, and the
// "What the columns mean" panel next to the table says the same in full.
const COL_HELP = {
  vm: "One exe.dev VM (the hub coordinates the fleet). Click the name for that VM's own UI.",
  lanes: "pi lanes on this VM: green idle, blue running a command, amber not running, red stuck. The number is minutes since that lane last did anything.",
  mail: "Messages waiting in this VM's inbox that no lane has picked up yet.",
  reaped: "Processes killed by the reaper in the last 24h. Several on one VM means a runaway lane or browser.",
  load: "1-minute load average over vCPUs, plus memory in use. Amber over 45%, red over 75% — above that the reaper kills the biggest job.",
  disk: "Space used on the VM's home filesystem at the last watchdog check. Warns at 90% or more. Cleanup totals appear when available.",
  autopilot: "Autopilot nudges used today / the daily cap. Off means an idle coord is never nudged on this VM.",
  hold: "Explicit hold on this VM: off, no-new-work (landing continues) or full (nothing starts or lands). Hover the select for the reason and expiry.",
};
function diskCell(host) {
  const pct = host?.disk_used_pct;
  const usage = !Number.isFinite(pct) ? '<span class="mut">Unknown</span>'
    : pct >= 90 ? `<strong class="bad">${pct}% full</strong>` : `${pct}%`;
  const cleanup = host?.disk_pressure;
  if (!cleanup) return usage;
  const size = (bytes) => {
    let value = bytes;
    const units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];
    let unit = 0;
    while (value >= 1024 && unit < units.length - 1) { value /= 1024; unit++; }
    return `${Number(value.toFixed(1))} ${units[unit]}`;
  };
  return `${usage}<div class="mut small" title="${esc(`Last cleanup: ${cleanup.at}`)}">${size(cleanup.reclaimedBytes)} reclaimed · ${size(cleanup.totalReclaimedBytes)} total</div>`;
}
function renderFleet() {
  const wd = Object.fromEntries((W?.latest?.vms || []).map((v) => [v.vm, v]));
  const th = (label, cls, help) => `<th class="${cls}" title="${esc(help)}">${esc(label)}</th>`;
  const STAGE_ORDER = ["backlog", "working", "review", "to_land", "blocked", "parked"];
  $("#fleet").innerHTML = `<table><thead><tr>${th("VM", "", COL_HELP.vm)}${th("lanes", "", COL_HELP.lanes)}${STAGE_ORDER.map((k) => th(STAGE_LABEL[k], "n", STAGE_HELP[k])).join("")}${th("mail", "n", COL_HELP.mail)}${th("reaped", "n", COL_HELP.reaped)}${th("load", "", COL_HELP.load)}${th("disk", "", COL_HELP.disk)}${th("autopilot", "", COL_HELP.autopilot)}${th("hold", "", COL_HELP.hold)}</tr></thead><tbody>` +
    O.vms.map((v) => {
      const w = wd[v.vm] || {}, hst = w.host;
      const lanes = (w.lanes || []).map((l) => `<button type="button" class="pill lane-insp" data-vm="${esc(v.vm)}" data-lane="${esc(l.lane)}" title="${esc(`Click to inspect · ${l.intercom || "?"} · idle ${l.last_event_min ?? "?"} min${l.busy ? " · running a command" : ""}${l.stuck ? " · STUCK: " + l.stuck : ""}`)}"><span class="dot ${laneDot(l)}"></span>${esc(l.lane)} <span class="mut">${l.last_event_min ?? "?"}m</span></button>`).join("") || `<span class="bad">unreachable</span>`;
      const loadPct = hst ? Math.min(100, Math.round(100 * hst.load1 / (hst.cpus * 2))) : 0;
      const ap = v.vm === HUB ? '<span class="mut small">hub</span>' : `<label class="small"><input type="checkbox" class="ap" data-vm="${esc(v.vm)}" ${v.autopilot?.autopilot !== "off" ? "checked" : ""}> <span class="mut">${v.autopilot ? `${v.autopilot.picks_today}/${v.autopilot.max_per_day}` : ""}</span></label>`;
      return `<tr><td><a href="https://${esc(v.vm)}.exe.xyz${v.vm === HUB ? ":8001" : ""}/" target="_blank" title="Open this VM's own UI: live lanes, beads, checks">${esc(v.vm)} ↗</a><div class="mut small">${esc(v.status)}</div></td><td>${lanes}</td>
        ${(() => { const st = w.stages || {}, n = (k) => st[k] ?? (w.stages ? 0 : "–"), q = (w.stages ? (st.to_land || 0) + (w.unlanded_branches || 0) : w.merge_queue ?? "–");
          const cell = (k, cls = "") => `<td class="n ${cls}"><a href="/beads?${w.project ? `db=${encodeURIComponent(w.project)}&` : ""}stage=${k}">${n(k)}</a></td>`;
          return cell("backlog") + cell("working") + cell("review")
            + `<td class="n ${q > 3 ? "warn" : ""}"><a href="/merge-queue" title="${w.stages ? `${st.to_land || 0} bead(s) labelled merge-queue + ${w.unlanded_branches || 0} fleet/* branch(es) with unlanded commits and no queued bead` : ""}">${q}</a></td>`
            + cell("blocked", "mut") + cell("parked", "mut"); })()}<td class="n ${v.health.pending ? "warn" : ""}">${v.health.pending ?? "–"}</td><td class="n ${w.reaped_24h ? "warn" : ""}">${w.reaped_24h ?? "–"}</td>
        <td title="${hst ? `load ${hst.load1.toFixed(1)} on ${hst.cpus} CPUs · mem ${hst.mem_used_pct}%` : ""}">${hst ? `<div class="bar"><i style="width:${loadPct}%;background:${loadPct > 75 ? "var(--bad)" : loadPct > 45 ? "var(--warn)" : "var(--ok)"}"></i></div><span class="mut small">${hst.load1.toFixed(1)}/${hst.cpus} · ${hst.mem_used_pct}% mem</span>` : ""}</td><td>${diskCell(hst)}</td><td>${ap}</td><td>${v.vm === HUB ? "" : `<select class="hold" data-vm="${esc(v.vm)}" title="${esc(w.hold?.reason || "")}${w.hold?.until ? " · until " + esc(w.hold.until.slice(11, 16)) : ""}">${["off", "no-new-work", "full"].map((m) => `<option ${((w.hold?.mode) || "off") === m ? "selected" : ""}>${m}</option>`).join("")}</select>`}</td></tr>`;
    }).join("") + "</tbody></table>";
  $$(".lane-insp", $("#fleet")).forEach((b) => (b.onclick = () => v2.openRunInspector(b.dataset.vm, b.dataset.lane)));
  $$(".hold").forEach((sel) => (sel.onchange = async () => {
    const reason = sel.value === "off" ? "" : prompt(`Reason for '${sel.value}' hold on ${sel.dataset.vm} (expires in 8h)?`, "Paused from the dashboard") ?? null;
    if (reason === null) return loadOverview();
    const r = await api("api/hold", { vm: sel.dataset.vm, mode: sel.value, reason, hours: 8 }); toast(`hold ${sel.dataset.vm}: ${r.hold?.mode || r.error}`);
  }));
  $$(".ap").forEach((cb) => (cb.onchange = async () => { const r = await api("api/autopilot", { vm: cb.dataset.vm, on: cb.checked }); toast(`autopilot ${cb.dataset.vm}: ${r.autopilot || r.error}`); }));
}
$("#hrun").onclick = async () => { const b = $("#hrun"); b.disabled = true; b.textContent = "running…"; W = await api("api/watchdog", {}); renderAlerts(); renderFleet(); renderKpis(); renderWdEvents(); b.disabled = false; b.textContent = "Run watchdog now"; };
function renderWdEvents() {
  const ev = W?.events || [];
  $("#wdev").innerHTML = ev.map((e) => `<div class="ev"><span class="mut">${esc(ago(e.at))}</span><div class="body">${e.type === "alert" ? '<b class="bad">alert</b> ' + esc(e.text) : e.type === "reaped" ? `<b class="warn">reaped</b> ${esc(e.vm)}: ${esc(e.what)}` : `<b>fix</b> ${esc(e.vm)}: ${esc(e.what)}`}</div></div>`).join("") || '<p class="mut">Nothing yet.</p>';
}

// ---- chart: stacked bars over time ----
function renderChart() {
  const metric = $("#cmetric").value, group = $("#cgroup").value;
  // Live VMs, plus the history of VMs that have since been deleted (O.archived, from archive/usage/).
  // Archived series are pre-bucketed at the same width as the live ones so they stack in one bar.
  const srcs = (O.vms || []).map((v) => ({ vm: v.vm, usage: v.usage, gone: false }));
  for (const a of O.archived?.vms || []) srcs.push({ vm: a.vm, usage: { series: a.series, bucket_ms: O.archived.bucket_ms }, gone: true });
  const buckets = new Map(); const keys = new Set(); let B = O.archived?.bucket_ms || 3600e3;
  for (const v of srcs) {
    B = v.usage.bucket_ms || B;
    for (const p of v.usage.series || []) {
      const b = buckets.get(p.t) || {}; buckets.set(p.t, b);
      if (group === "vm") { const k = v.gone ? v.vm + " ⧗" : v.vm; const val = metric === "tokens" ? p.tokens : metric === "cost" ? p.cost : p.requests; b[k] = (b[k] || 0) + val; keys.add(k); }
      else for (const [mk, tok] of Object.entries(p.byModel || {})) { const val = metric === "tokens" ? tok : metric === "cost" ? (p.tokens ? p.cost * tok / p.tokens : 0) : (p.tokens ? p.requests * tok / p.tokens : 0); b[mk] = (b[mk] || 0) + val; keys.add(mk); }
    }
  }
  const hours = +$("#hours").value, end = Math.floor(Date.now() / B) * B, n = Math.max(1, Math.min(Math.ceil(hours * 3600e3 / B), 60));
  const ts = Array.from({ length: n }, (_, i) => end - (n - 1 - i) * B);
  const K = [...keys].sort((a, b) => sum(b) - sum(a)); function sum(k) { let s = 0; for (const b of buckets.values()) s += b[k] || 0; return s; }
  const totals = ts.map((t) => K.reduce((s, k) => s + ((buckets.get(t) || {})[k] || 0), 0));
  const max = Math.max(1e-9, ...totals);
  const svg = $("#chart"), W_ = svg.clientWidth || 700, H = 220, pl = 48, pb = 22, pt = 8, cw = (W_ - pl - 8) / n;
  const fmt = (x) => metric === "cost" ? usd(x, x < 1 ? 3 : 2) : kfmt(x);
  let g = "";
  for (let i = 0; i <= 4; i++) { const y = pt + (H - pt - pb) * (1 - i / 4); g += `<line x1="${pl}" x2="${W_ - 8}" y1="${y}" y2="${y}" stroke="currentColor" opacity=".08"/><text x="${pl - 6}" y="${y + 4}" text-anchor="end">${fmt(max * i / 4)}</text>`; }
  ts.forEach((t, i) => {
    let y = H - pb; const b = buckets.get(t) || {};
    const tip = [new Date(t).toLocaleString([], B >= 86400e3 ? { month: "short", day: "numeric" } : { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" }), ...K.filter((k) => b[k]).map((k) => `${k}: ${fmt(b[k])}`), `total: ${fmt(totals[i])}`].join("\n");
    for (const k of K) { const v = b[k] || 0; if (!v) continue; const hgt = (H - pt - pb) * v / max; y -= hgt; g += `<rect x="${pl + i * cw + 1}" y="${y}" width="${Math.max(1, cw - 2)}" height="${hgt}" fill="${colorFor(k)}" rx="1.5"/>`; }
    g += `<rect x="${pl + i * cw}" y="${pt}" width="${cw}" height="${H - pt - pb}" fill="transparent" data-tip="${esc(tip)}"/>`;
    const every = Math.ceil(n / 8);
    if (i % every === 0) g += `<text x="${pl + i * cw + cw / 2}" y="${H - 6}" text-anchor="middle">${esc(new Date(t).toLocaleString([], B >= 86400e3 ? { month: "short", day: "numeric" } : { hour: "2-digit", minute: "2-digit" }))}</text>`;
  });
  svg.setAttribute("viewBox", `0 0 ${W_} ${H}`); svg.innerHTML = g;
  $("#clegend").innerHTML = K.slice(0, 12).map((k) => `<span title="${esc(k.endsWith(" ⧗") ? k.slice(0, -2) + " — deleted VM, from the usage archive" : k)}"><i style="background:${colorFor(k)}"></i>${esc(k)}</span>`).join("") || '<span>No usage in this window.</span>';
  renderArchNote(ts[0], ts[ts.length - 1] + B);
}
// What the archive adds (and does not) to the charts: which VMs are gone and which days are covered.
function renderArchNote(from, to) {
  const a = O?.archived, el = $("#carch"); if (!el) return;
  const cov = a?.coverage || [];
  if (!cov.length) { el.innerHTML = a?.error ? `<span class="bad">usage archive unreadable: ${esc(a.error)}</span>` : ""; return; }
  const aFrom = Math.min(...cov.map((c) => c.from)), aTo = Math.max(...cov.map((c) => c.to));
  const shown = aFrom < to && aTo >= from;
  el.innerHTML = `⧗ ${cov.length} deleted project VM${cov.length === 1 ? "" : "s"} (${esc(cov.slice(0, 4).map((c) => c.vm).join(", "))}${cov.length > 4 ? ", …" : ""}) come from the hub's usage archive, `
    + `${esc(day(aFrom))} → ${esc(day(aTo))}, ${kfmt(cov.reduce((s, c) => s + c.tokens, 0))} tokens`
    + (shown ? ". Marks match the live VMs' series." : ` — none of it is inside this window; pick 31d or the Usage explorer's \u201call time\u201d.`)
    + ` <span class="mut">Each snapshot covers only the window it was taken in.</span>`;
}
$("#cmetric").onchange = renderChart; $("#cgroup").onchange = renderChart;
window.addEventListener("resize", () => O && tab === "overview" && renderChart());
document.addEventListener("mousemove", (e) => {
  const t = e.target.closest?.("[data-tip]"), tip = $("#tip");
  if (!t) { tip.classList.add("hidden"); return; }
  tip.textContent = t.dataset.tip; tip.classList.remove("hidden");
  tip.style.left = Math.min(e.clientX + 14, innerWidth - tip.offsetWidth - 8) + "px"; tip.style.top = Math.min(e.clientY + 14, innerHeight - tip.offsetHeight - 8) + "px";
});
// ---- usage explorer: filters + per hour/day/week/month/total pivots over all-time rollups ----
// (Paul, 2026-10-15). Data: /api/usage-agg (dashboard/server.mjs), maths: /usage-explorer.mjs.
const UXK = "fleet.ux.v1", UXC = ["uxrange", "uxbucket", "uxgroup", "uxmetric", "uxfvm", "uxfprov", "uxfmodel", "uxflane"];
const uxSaved = (() => { try { return JSON.parse(localStorage.getItem(UXK)) || {}; } catch { return {}; } })();
for (const id of ["uxrange", "uxbucket", "uxgroup", "uxmetric", "uxflane"]) if (uxSaved[id] != null) $("#" + id).value = uxSaved[id];
const UXH = { "24h": 24, "48h": 48, "7d": 168, "30d": 720, "90d": 2160, "365d": 8760, all: 0 };
let UXD = null, uxSeq = 0;
const uxSave = () => localStorage.setItem(UXK, JSON.stringify(Object.fromEntries(UXC.map((id) => [id, $("#" + id).value]))));
function uxGrain() { // hour data only for short ranges; longer ranges come at day grain
  const h = UXH[$("#uxrange").value], hourOk = h && h <= 168;
  $("#uxbucket option[value=hour]").disabled = !hourOk;
  if (!hourOk && $("#uxbucket").value === "hour") $("#uxbucket").value = "day";
  return $("#uxbucket").value === "hour" ? "hour" : "day";
}
async function loadUx() {
  const seq = ++uxSeq, range = $("#uxrange").value, grain = uxGrain();
  $("#ux").setAttribute("aria-busy", "true"); $("#uxat").textContent = "loading…";
  let d; try { d = await api(`api/usage-agg?range=${range}&bucket=${grain}`); } catch (e) { d = { error: String(e) }; }
  if (seq !== uxSeq) return;
  $("#ux").setAttribute("aria-busy", "false");
  if (d.error || !d.rows) { $("#uxat").textContent = ""; $("#uxtable").innerHTML = `<p class="bad">Could not load usage (${esc(d.error || "no data")}). Press ↻ Refresh to try again.</p>`; return; }
  UXD = d;
  const archVm = new Set((d.archived?.vms || []).map((c) => c.vm));
  const o = UX.options(d.rows), fill = (id, xs, key, mark) => { const cur = $("#" + id).value || uxSaved[key] || ""; $("#" + id).innerHTML = `<option value="">all</option>` + xs.map((x) => `<option value="${esc(x)}"${x === cur ? " selected" : ""}>${esc(x)}${mark && mark.has(x) ? " ⧗" : ""}</option>`).join(""); if (cur && !xs.includes(cur)) $("#" + id).insertAdjacentHTML("beforeend", `<option selected value="${esc(cur)}">${esc(cur)}</option>`); delete uxSaved[key]; };
  fill("uxfvm", o.vm, "uxfvm", archVm); fill("uxfprov", o.provider, "uxfprov"); fill("uxfmodel", o.model, "uxfmodel");
  const warm = d.vms.filter((v) => v.warming).map((v) => v.vm), bad = d.vms.filter((v) => v.error).map((v) => v.vm);
  const acov = d.archived?.vms || [];
  const archTip = acov.map((c) => `${c.vm}: ${day(c.from)} → ${day(c.to)}, ${kfmt(c.tokens)} tokens, ${usd(c.cost)}`).join("\n");
  const arch = acov.length
    ? ` · <span title="${esc(archTip)}">⧗ includes ${acov.length} deleted VM${acov.length === 1 ? "" : "s"} from the usage archive</span>`
    : d.archived?.error ? ` · <span class="bad">archive unreadable</span>` : "";
  $("#uxat").innerHTML = `as of ${esc(new Date(d.at).toLocaleTimeString())}` + (warm.length ? ` · <span class="warn" title="${esc(warm.join(", "))}">still indexing history on ${warm.length} VM(s) — totals will grow</span>` : "") + (bad.length ? ` · <span class="bad" title="${esc(bad.join(", "))}">no data from ${bad.length} VM(s)</span>` : "") + arch;
  renderUx();
}
function uxState() {
  const h = UXH[$("#uxrange").value], now = Date.now();
  return { bucket: $("#uxbucket").value, group: $("#uxgroup").value, metric: $("#uxmetric").value, now,
    since: h ? Math.floor((now - h * 3600e3) / 3600e3) * 3600e3 : 0,
    filter: { vm: $("#uxfvm").value, provider: $("#uxfprov").value, model: $("#uxfmodel").value, lane: $("#uxflane").value.trim() } };
}
const uxLabel = (bucket) => (t) => bucket === "hour" ? new Date(t).toLocaleString([], { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" })
  : bucket === "day" ? new Date(t).toLocaleDateString([], { timeZone: "UTC", weekday: "short", month: "short", day: "numeric" })
  : bucket === "week" ? "wk of " + new Date(t).toLocaleDateString([], { timeZone: "UTC", month: "short", day: "numeric" })
  : bucket === "month" ? new Date(t).toLocaleDateString([], { timeZone: "UTC", month: "short", year: "numeric" }) : "total";
function renderUx() {
  if (!UXD) return;
  const st = uxState(), a = UX.aggregate(UXD.rows, st), fmt = (x) => st.metric === "cost" ? usd(x, x && x < 1 ? 3 : 2) : kfmt(x), lab = uxLabel(st.bucket);
  const days = Math.max(1, ((st.now - (st.since || a.first || st.now)) / 86400e3));
  const k = (v, l, t = "") => `<div class="kpi" title="${esc(t)}"><div class="v">${v}</div><div class="l">${esc(l)}</div></div>`;
  $("#uxkpis").innerHTML = k(kfmt(a.detail.tokens), "tokens", `${a.detail.input.toLocaleString()} input · ${a.detail.output.toLocaleString()} output · ${a.detail.cacheRead.toLocaleString()} cache read · ${a.detail.cacheWrite.toLocaleString()} cache write`)
    + k(usd(a.detail.cost), "pi-estimated cost") + k(a.detail.requests.toLocaleString(), "requests")
    + k(fmt(a.grand / days), `${st.metric} per day (avg)`, a.first ? `since ${new Date(st.since || a.first).toLocaleString()}` : "")
    + k(String(a.groups.length), `${$("#uxgroup").selectedOptions[0].text}${a.groups.length === 1 ? "" : "s"}`);
  const empty = '<p class="mut">No usage matches these filters in this range. Widen the range or press “clear filters”.</p>';
  // chart: top 9 groups + "other", stacked per bucket
  const svg = $("#uxchart");
  if (st.bucket === "total" || !a.groups.length) { svg.style.display = "none"; $("#uxlegend").innerHTML = ""; }
  else {
    svg.style.display = "";
    const top = a.groups.slice(0, 9), rest = a.groups.slice(9), n = a.buckets.length;
    const series = [...top.map((g) => [g.key, g.cells]), ...(rest.length ? [["other (" + rest.length + ")", new Map(a.buckets.map((t) => [t, rest.reduce((s, g) => s + (g.cells.get(t) || 0), 0)]))]] : [])];
    const max = Math.max(1e-9, ...a.buckets.map((t) => a.totals.get(t) || 0));
    const W_ = svg.clientWidth || 900, H = 220, pl = 52, pb = 22, pt = 8, cw = (W_ - pl - 8) / n; let g = "";
    for (let i = 0; i <= 4; i++) { const y = pt + (H - pt - pb) * (1 - i / 4); g += `<line x1="${pl}" x2="${W_ - 8}" y1="${y}" y2="${y}" stroke="currentColor" opacity=".08"/><text x="${pl - 6}" y="${y + 4}" text-anchor="end">${fmt(max * i / 4)}</text>`; }
    a.buckets.forEach((t, i) => {
      let y = H - pb;
      for (const [key, cells] of series) { const v = cells.get(t) || 0; if (!v) continue; const hgt = (H - pt - pb) * v / max; y -= hgt; g += `<rect x="${pl + i * cw + (cw > 3 ? 1 : 0)}" y="${y}" width="${Math.max(1, cw - (cw > 3 ? 2 : 0))}" height="${hgt}" fill="${colorFor(key)}" rx="1.5"/>`; }
      const tip = [lab(t), ...series.filter(([, c]) => c.get(t)).map(([key, c]) => `${key}: ${fmt(c.get(t))}`), `total: ${fmt(a.totals.get(t) || 0)}`].join("\n");
      g += `<rect x="${pl + i * cw}" y="${pt}" width="${cw}" height="${H - pt - pb}" fill="transparent" data-tip="${esc(tip)}"/>`;
      if (i % Math.ceil(n / 8) === 0) g += `<text x="${pl + i * cw + cw / 2}" y="${H - 6}" text-anchor="middle">${esc(st.bucket === "hour" ? new Date(t).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }) : lab(t).replace(/^\w{3}, /, ""))}</text>`;
    });
    svg.setAttribute("viewBox", `0 0 ${W_} ${H}`); svg.innerHTML = g;
    $("#uxlegend").innerHTML = series.map(([key]) => `<span><i style="background:${colorFor(key)}"></i>${esc(key)}</span>`).join("");
  }
  if (!a.groups.length) { $("#uxtable").innerHTML = empty; return; }
  const gname = $("#uxgroup").selectedOptions[0].text, pct = (x) => a.grand ? (100 * x / a.grand).toFixed(1) + "%" : "–";
  const cell0 = (g) => `<td class="g" data-key="${esc(g.key)}" title="filter to ${esc(g.key)}" style="max-width:320px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap"><i style="display:inline-block;width:9px;height:9px;border-radius:2px;margin-right:.35rem;background:${colorFor(g.key)}"></i>${esc(g.key)}</td>`;
  if (st.bucket === "total") {
    const cols = [["requests", "req", "model calls"], ["input", "input", "uncached input tokens"], ["output", "output", "output tokens"], ["cacheRead", "cache read", "input tokens served from the provider's prompt cache"], ["cacheWrite", "cache write", "tokens written to the prompt cache"], ["tokens", "tokens", "all four token kinds"], ["cost", "cost", "pi's estimate; plan/subscription models are $0"]];
    $("#uxtable").innerHTML = `<table><thead><tr><th title="${esc(gname)}">${esc(gname)}</th>${cols.map(([, l, t]) => `<th class=n title="${esc(t)}">${l}</th>`).join("")}<th class=n title="share of the ${esc(st.metric)} total">share</th></tr></thead><tbody>`
      + a.groups.map((g) => `<tr>${cell0(g)}${cols.map(([f]) => `<td class=n>${f === "cost" ? usd(g.detail.cost) : f === "requests" ? g.detail.requests.toLocaleString() : kfmt(g.detail[f])}</td>`).join("")}<td class="n mut">${pct(g.total)}</td></tr>`).join("")
      + `<tr class="tot"><td>total</td>${cols.map(([f]) => `<td class=n>${f === "cost" ? usd(a.detail.cost) : f === "requests" ? a.detail.requests.toLocaleString() : kfmt(a.detail[f])}</td>`).join("")}<td class=n>100%</td></tr></tbody></table>`;
  } else {
    const MAXC = 72, bs = a.buckets.slice(-MAXC).reverse(), cut = a.buckets.length - bs.length;
    $("#uxtable").innerHTML = (cut ? `<p class="mut small">Showing the latest ${MAXC} of ${a.buckets.length} ${st.bucket}s; totals and the CSV cover all of them.</p>` : "")
      + `<table><thead><tr><th title="${esc(gname)}">${esc(gname)}</th><th class=n title="total ${esc(st.metric)} over the whole range">total</th><th class=n title="share of the range total">share</th>${bs.map((t) => `<th class=n title="${esc(lab(t))}" style="white-space:nowrap">${esc(st.bucket === "hour" ? new Date(t).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" }) : lab(t).replace(/^\w{3}, /, ""))}</th>`).join("")}</tr></thead><tbody>`
      + a.groups.map((g) => `<tr>${cell0(g)}<td class="n tot">${fmt(g.total)}</td><td class="n mut">${pct(g.total)}</td>${bs.map((t) => `<td class="n${g.cells.get(t) ? "" : " mut"}">${g.cells.get(t) ? fmt(g.cells.get(t)) : "·"}</td>`).join("")}</tr>`).join("")
      + `<tr class="tot"><td>total</td><td class=n>${fmt(a.grand)}</td><td class=n>100%</td>${bs.map((t) => `<td class=n>${fmt(a.totals.get(t) || 0)}</td>`).join("")}</tr></tbody></table>`;
  }
}
$("#uxrange").onchange = () => { uxSave(); loadUx(); };
$("#uxbucket").onchange = () => { uxSave(); const g = uxGrain(); if (UXD && UXD.bucket !== g) loadUx(); else renderUx(); };
for (const id of ["uxgroup", "uxmetric", "uxfvm", "uxfprov", "uxfmodel"]) $("#" + id).onchange = () => { uxSave(); renderUx(); };
$("#uxflane").oninput = () => { uxSave(); renderUx(); };
$("#uxclear").onclick = () => { for (const id of ["uxfvm", "uxfprov", "uxfmodel", "uxflane"]) $("#" + id).value = ""; uxSave(); renderUx(); };
$("#uxtable").onclick = (e) => {
  const td = e.target.closest("td.g"); if (!td) return;
  const k = td.dataset.key, grp = $("#uxgroup").value, [l, r] = k.split(" › ");
  if (grp === "model") $("#uxfmodel").value = k; else if (grp === "vm") $("#uxfvm").value = k; else if (grp === "provider") $("#uxfprov").value = k;
  else if (grp === "vmmodel") { $("#uxfvm").value = l; $("#uxfmodel").value = r; } else if (grp === "lane") { $("#uxfvm").value = l; $("#uxflane").value = r; }
  else if (grp === "role") $("#uxflane").value = k.startsWith("sub-agent: ") ? "(sub-agent) " + k.slice(11) : "";
  uxSave(); renderUx();
};
$("#uxcsv").onclick = () => {
  if (!UXD) return;
  const st = uxState(), csv = UX.toCsv(UX.aggregate(UXD.rows, st), { bucket: st.bucket, metric: st.metric, label: (t) => new Date(t).toISOString() });
  const a = document.createElement("a"); a.href = URL.createObjectURL(new Blob([csv], { type: "text/csv" }));
  a.download = `fleet-usage-${$("#uxrange").value}-${st.bucket}-by-${st.group}.csv`; a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 1000);
};
window.addEventListener("resize", () => UXD && renderUx());
function renderByModel() {
  const m = new Map();
  for (const v of O.vms) for (const r of v.usage.rows || []) { const k = `${r.provider}/${r.model}`; const x = m.get(k) || { tok: 0, cost: 0, req: 0 }; x.tok += r.input + r.cacheRead + r.cacheWrite + r.output; x.cost += r.cost; x.req += r.requests; m.set(k, x); }
  const rows = [...m.entries()].sort((a, b) => b[1].tok - a[1].tok), max = Math.max(1, ...rows.map((r) => r[1].tok));
  $("#tbm").textContent = `last ${$("#hours").selectedOptions[0].text}`;
  $("#bymodel").innerHTML = rows.length ? `<div class="hbar">` + rows.slice(0, 12).map(([k, x]) => `<span class="lbl ${k.startsWith("exe-dev") ? "warn" : ""}" title="${esc(k)} · ${x.req} requests · ${usd(x.cost)}">${esc(k)}</span><span class="n mut" style="white-space:nowrap">${kfmt(x.tok)}${x.cost ? " · " + usd(x.cost) : ""}</span><div class="track"><i style="width:${100 * x.tok / max}%;background:${colorFor(k)}"></i></div>`).join("") + `</div>` : '<p class="mut">No usage in this window.</p>';
}
function renderUsage() {
  $("#win").textContent = `last ${$("#hours").selectedOptions[0].text}`;
  const rows = O.vms.flatMap((v) => (v.usage.rows || []).map((r) => ({ vm: v.vm, ...r }))).sort((a, b) => b.cost - a.cost || (b.input + b.output) - (a.input + a.output));
  $("#usage").innerHTML = rows.length ? `<table><tr><th>VM</th><th>lane / sub-agent</th><th>model</th><th class=n>req</th><th class=n>tokens</th><th class=n>cost</th><th class=n>last</th></tr>` + rows.slice(0, 40).map((r) =>
    `<tr><td>${esc(r.vm)}</td><td title="${esc(r.lane)}" style="max-width:260px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(r.lane)}</td><td class="${String(r.provider).startsWith("exe-dev") ? "warn" : ""}" style="white-space:nowrap">${esc(r.provider)}/${esc(r.model)}</td><td class=n>${r.requests}</td><td class=n>${kfmt(r.input + r.cacheRead + r.cacheWrite + r.output)}</td><td class=n>${usd(r.cost)}</td><td class="n mut">${esc(ago(r.last))}</td></tr>`).join("") + "</table>" : '<p class="mut">No usage in this window.</p>';
}
function renderExe() {
  const m = O.exe.byModel || {}, b = O.exe.byBox || {}, d = O.exe.byDay || {};
  const over = (m.total_cost_usd || 0) > (m.monthly_allowance_usd || 0);
  const days = (d.groups || []).slice().sort((a, b) => a.key.localeCompare(b.key)), dmax = Math.max(0.01, ...days.map((x) => x.cost_usd));
  $("#exe").innerHTML = `<div class="kpi" style="border:0;padding:0 0 .5rem"><div class="v ${over ? "bad" : ""}">${usd(m.total_cost_usd)}</div><div class="l">of ${usd(m.monthly_allowance_usd, 0)} allowance${m.extra_spend_usd ? ` · <span class="bad">${usd(m.extra_spend_usd)} extra</span>` : ""}</div></div>
    ${days.length ? `<div style="display:flex;align-items:flex-end;gap:3px;height:70px;margin:.25rem 0 .75rem">${days.map((x) => `<div data-tip="${esc(x.key)}: ${usd(x.cost_usd)} · ${x.requests} req" style="flex:1;min-width:6px;height:${Math.max(3, 100 * x.cost_usd / dmax)}%;background:var(--acc);border-radius:2px 2px 0 0"></div>`).join("")}</div>` : ""}
    <table>${(m.groups || []).slice(0, 8).map((g) => `<tr><td style="overflow-wrap:anywhere">${esc(g.provider)}/${esc(g.key)}</td><td class="n mut">${g.requests}</td><td class=n>${usd(g.cost_usd)}</td></tr>`).join("")}</table>
    <p class="mut small">By VM: ${(b.groups || []).map((g) => esc(g.key) + " " + usd(g.cost_usd)).join(" · ") || "–"}. Shelley chats on a VM bill here too.</p>`;
}
function renderTrace() {
  const sel = $("#tvm"), cur = sel.value;
  sel.innerHTML = '<option value="">all VMs</option>' + O.vms.map((v) => `<option ${v.vm === cur ? "selected" : ""}>${esc(v.vm)}</option>`).join("");
  const q = $("#tq").value.toLowerCase();
  const ev = O.vms.filter((v) => !sel.value || v.vm === sel.value).flatMap((v) => (v.trace.events || []).map((e) => ({ vm: v.vm, ...e })))
    .filter((e) => !q || JSON.stringify(e).toLowerCase().includes(q)).sort((a, b) => b.ts.localeCompare(a.ts)).slice(0, 200);
  $("#trace").innerHTML = ev.map((e) => `<div class="ev"><span class="mut">${esc(e.ts.slice(11, 19))}</span><div><div><span class="dot" style="background:${colorFor(e.vm)}"></span> <span class="who">${esc(e.vm)}</span> <span class="mut">${esc(String(e.who).replace(e.vm + "-", "").slice(0, 48))} · ${esc(e.model || "?")}</span></div>
    <div class="body">${e.parts.map((p) => p.kind === "tool" ? `⚙ <b>${esc(p.tool)}</b> <code>${esc(p.text)}</code>` : esc(p.text)).join("\n")}</div></div></div>`).join("") || '<p class="mut">No activity.</p>';
}
$("#tvm").onchange = renderTrace; $("#tq").oninput = () => O && renderTrace();

// =================================================================== BEADS
let B = { vms: [] }, ALL = [], LANES = [], READY = new Set();
// bd list does not say whether an open bead's dependencies are met; `bd ready` does (see inbox/beads.mjs).
const markBlocked = (i) => (i.status === "open" && i.dependency_count > 0 && !READY.has(i.id) ? { ...i, blocked: true } : i);
const STATUS = ["open", "in_progress", "blocked", "deferred", "closed"];   // bd's raw statuses (the edit form)
const SLABEL = { open: "Open", in_progress: "In progress", blocked: "Blocked", deferred: "Deferred", closed: "Closed" };
async function loadBeads(fresh = false, quiet = false) {
  if (!quiet) $("#bcount").textContent = "loading…";
  B = await api(`api/beads?all=${$("#bclosed").checked ? 1 : 0}&fresh=${fresh ? 1 : 0}`);
  READY = new Set(B.vms.flatMap((v) => v.dbs.flatMap((d) => d.ready || [])));
  ALL = B.vms.flatMap((v) => v.dbs.flatMap((d) => (d.issues || []).map((i) => ({ ...i, vm: v.vm, db: d.db }))));
  LANES = [...new Set(B.vms.flatMap((v) => v.lanes))].sort();
  const srcs = [...new Set(B.vms.flatMap((v) => v.dbs.map((d) => d.db)))].sort(), cur = $("#bsrc").dataset.want ?? $("#bsrc").value; delete $("#bsrc").dataset.want;
  $("#bsrc").innerHTML = '<option value="">All databases</option>' + srcs.map((x) => `<option ${x === cur ? "selected" : ""}>${esc(x)}</option>`).join("");
  renderBoard(); $("#at").textContent = "beads updated " + new Date(B.at).toLocaleTimeString();
  if (route.page === "overview") renderKpis();   // bead-derived KPIs follow the payload, not the render order
}
const isFleet = (a) => a && LANES.includes(a);
const beadUrl = (db, id) => `/beads/${encodeURIComponent(db)}/${encodeURIComponent(id)}`;
function renderBoard() {
  const q = $("#bq").value.toLowerCase(), src = $("#bsrc").value, as = $("#bassignee").value, pr = $("#bprio").value;
  const rows = ALL.filter((i) => !isCoordination(i)).map((i) => ({ ...i, _stage: stage(markBlocked(i)) })).filter((i) => (!src || i.db === src) && (!q || `${i.id} ${i.title} ${i.assignee || ""}`.toLowerCase().includes(q))
    && (!pr || i.priority <= +pr) && (!as || (as === "__none" ? !i.assignee : as === "__fleet" ? isFleet(i.assignee) : as === "__other" ? i.assignee && !isFleet(i.assignee) : i.assignee === as)));

  const want = $("#bstage").value;
  const cols = STAGES.map(([k]) => k).filter((k) => (k !== "landed" && k !== "closed") || $("#bclosed").checked).filter((k) => !want || k === want);
  $("#bcount").textContent = `${rows.filter((r) => cols.includes(r._stage)).length} beads`;
  $("#board").innerHTML = cols.map((s) => {
    const rs = rows.filter((r) => r._stage === s).sort((a, b) => a.priority - b.priority || (b.updated_at || "").localeCompare(a.updated_at || ""));
    const attn = s === "review" || s === "to_land";
    return `<div class="col${attn && rs.length ? " attn" : ""}"><div class="colhead" title="${esc(STAGE_HELP[s])}"><h3 style="display:flex;justify-content:space-between"><span class="t">${esc(STAGE_LABEL[s] || s)}</span><span>${rs.length}</span></h3><div class="sub">${esc(STAGE_SUB[s] || "")}</div></div><div class="list">${rs.slice(0, 300).map(card).join("") || `<div class="empty">${esc(EMPTY_FOR[s] || "Nothing here.")}</div>`}</div></div>`;
  }).join("");
}
function card(r) {
  const short = r.id.replace(r.db + "-", "").replace(/^.*-beads-/, "");
  return `<a class="bead s-${esc(r._stage || "backlog")}" href="${beadUrl(r.db, r.id)}" title="${esc(r.title)}"><div class="t">${esc(r.title)}</div>
    <div class="m"><span class="prio P${r.priority}">P${r.priority}</span><span class="id">${esc(short)}</span><span class="mut">${esc(r.db)}</span>
    ${r.assignee ? `<span title="${esc(r.assignee)}">→ ${esc(r.assignee)}</span>` : '<span class="warn">unassigned</span>'}${r.comment_count ? `<span title="${r.comment_count} comment(s)">💬 ${r.comment_count}</span>` : ""}<span title="${esc(r.updated_at)}">${esc(ago(r.updated_at || r.created_at))}</span></div></a>`;
}
function filtersFromUrl() {
  const q = new URLSearchParams(location.search);
  $("#bstage").value = q.get("stage") || ""; $("#bq").value = q.get("q") || ""; $("#bassignee").value = q.get("assignee") || ""; $("#bprio").value = q.get("prio") || ""; $("#bclosed").checked = q.get("closed") === "1";
  $("#bsrc").dataset.want = q.get("db") || "";
}
function filtersToUrl() {
  const q = new URLSearchParams(); const set = (k, v) => v && q.set(k, v);
  set("db", $("#bsrc").value); set("stage", $("#bstage").value); set("q", $("#bq").value); set("assignee", $("#bassignee").value); set("prio", $("#bprio").value); if ($("#bclosed").checked) q.set("closed", "1");
  history.replaceState(null, "", "/beads" + (q.toString() ? "?" + q : ""));
}
["#bq", "#bsrc", "#bassignee", "#bprio", "#bstage"].forEach((s) => ($(s).oninput = () => { filtersToUrl(); renderBoard(); }));
$("#bclosed").onchange = () => { filtersToUrl(); loadBeads(); }; $("#bsync").onclick = () => loadBeads(true);

// --- Live Beads Events (SSE) (PaulKinlan/beads-ui#1) ---
let liveReloadTimer = null;
function scheduleBeadsReload(ms = 800) {
  clearTimeout(liveReloadTimer);
  liveReloadTimer = setTimeout(() => {
    if (route.page === "beads") loadBeads(false, true);
    else if (route.page === "overview") renderKpis();
    else if (route.page === "mq") loadMQ();
  }, ms);
}

function handleBeadEvent(ev) {
  if (!ev) return;
  if (route.page === "bead" && route.db === ev.db && route.id === ev.id && !beadDirty()) {
    showBeadPage(route.db, route.id, true);
  }

  if (ev.op === "delete" && ev.id) {
    ALL = ALL.filter((i) => !(i.db === ev.db && i.id === ev.id));
    READY.delete(ev.id);
    if (route.page === "beads") renderBoard();
    if (route.page === "overview") renderKpis();
    return;
  }

  if (ev.issue && ev.id) {
    const s = { ...ev.issue, db: ev.db };
    const idx = ALL.findIndex((i) => i.db === ev.db && i.id === ev.id);
    const shouldKeep = $("#bclosed")?.checked || s.status !== "closed";
    if (idx !== -1) {
      if (shouldKeep) ALL[idx] = { ...ALL[idx], ...s };
      else ALL.splice(idx, 1);
    } else if (shouldKeep) {
      ALL.unshift(s);
    }

    if (s.status === "open" && !ev.is_blocked) {
      READY.add(s.id);
    } else {
      READY.delete(s.id);
    }

    if (route.page === "beads") renderBoard();
    if (route.page === "overview") renderKpis();
  } else {
    scheduleBeadsReload(800);
  }
}

function initBeadsEvents() {
  if (typeof EventSource === "undefined") return;
  try {
    const es = new EventSource("/api/beads/events");
    const onEv = (e) => {
      try { handleBeadEvent(JSON.parse(e.data)); } catch {}
    };
    es.addEventListener("bead", onEv);
    es.onmessage = onEv;
  } catch (err) {
    console.warn("EventSource /api/beads/events failed", err);
  }
}
initBeadsEvents();
// Work in progress (beads off on project-vm): lanes, open PRs, claimed issues and the last 72 h of
// merges, straight from GitHub via each VM's /work (inbox/work.mjs). "no PR" / "PR behind" is the public-record gap.
async function loadWork(fresh = false) {
  const d = await api("api/work" + (fresh ? "?fresh=1" : ""));
  let nl = 0, npr = 0, nun = 0;
  const gh = (repo, n, kind = "issues") => `<a href="https://github.com/${esc(repo)}/${kind}/${n}" target="_blank" rel="noopener">#${n}</a>`;
  const item = (repo, it) => { const m = /^(gh|pr)#(\d+)$/.exec(it || ""); return m ? gh(repo, m[2], m[1] === "pr" ? "pull" : "issues") : esc(it || ""); };
  const pub = { current: '<span class="pill ok" title="the PR shows every commit">PR current</span>', behind: '<span class="pill bad" title="local commits not pushed to the PR">PR behind</span>', "no-pr": '<span class="pill bad" title="commits that no pull request shows">no PR</span>', none: "" };
  const html = (d.vms || []).filter((v) => v.repo).map((v) => {
    const R = v.repo, byNum = new Map((v.prs || []).map((p) => [p.number, p]));
    const lanes = (v.lanes || []).filter((l) => !l.parked && (l.busy || l.item || l.ahead)).sort((a, b) => (b.busy - a.busy) || a.lane.localeCompare(b.lane));
    nl += lanes.filter((l) => l.busy).length; npr += (v.prs || []).length; nun += (v.unpublished || []).length;
    const laneRows = lanes.map((l) => { const p = l.pr && byNum.get(l.pr);
      return `<tr><td><span class="pill ${l.busy ? "ok" : ""}">${l.busy ? "working" : "idle"}</span></td><td><b>${esc(l.lane)}</b><div class="mut small">${esc(l.role)} · ${esc((l.model || "").split("/").pop())}</div></td><td>${item(R, l.item)}${l.pr && !String(l.item).includes(l.pr) ? ` → ${gh(R, l.pr, "pull")}` : ""}</td><td class="why">${p ? esc(p.title) : l.branch && l.branch !== "HEAD" ? `<code>${esc(l.branch)}</code>` : ""}</td><td>${pub[l.publish] || ""}${l.ahead ? ` <span class="mut small" title="commits ahead of ${esc(v.default_branch)} / not pushed">+${l.ahead}${l.unpushed ? ` (${l.unpushed} unpushed)` : ""}</span>` : ""}</td></tr>`; }).join("");
    const prRows = (v.prs || []).map((p) => `<tr><td><span class="pill ${p.draft ? "" : "ok"}">${p.draft ? "draft" : "ready"}</span></td><td>${gh(R, p.number, "pull")}<div class="mut small">${esc(p.lane || p.author)}</div></td><td class="why">${esc(p.title)}${p.fixes.length ? ` <span class="mut small">fixes ${p.fixes.map((n) => gh(R, n)).join(" ")}</span>` : ""}</td><td><span class="pill ${p.checks === "pass" ? "ok" : p.checks === "fail" ? "bad" : p.checks === "pending" ? "warn" : ""}" title="CI checks">${esc(p.checks)}</span>${p.review ? ` <span class="pill ${p.review === "APPROVED" ? "ok" : p.review === "CHANGES_REQUESTED" ? "bad" : ""}">${esc(p.review.toLowerCase().replace(/_/g, " "))}</span>` : ""}</td><td class="n mut">${esc(ago(p.updated))}</td></tr>`).join("");
    const isRows = (v.issues || []).map((i) => `<tr><td>${gh(R, i.number)}</td><td class="why">${esc(i.title)}</td><td class="mut">${esc(i.lane || i.assignees.join(", "))}</td><td>${i.pr ? gh(R, i.pr, "pull") : '<span class="mut small">no PR</span>'}</td><td class="n mut">${esc(ago(i.updated))}</td></tr>`).join("");
    const mRows = (v.merged || []).slice(0, 25).map((p) => `<tr><td>${gh(R, p.number, "pull")}</td><td class="why">${esc(p.title)}</td><td class="mut">${esc(p.author)}</td><td class="n mut">${esc(ago(p.merged))}</td></tr>`).join("");
    const t = (h, rows, empty) => `<h4>${h}</h4>${rows ? `<div class="scroll"><table>${rows}</table></div>` : `<p class="mut small">${empty}</p>`}`;
    return `<div class="work" style="margin:.25rem 0 1rem"><h3>${esc(v.vm)} <span class="mut small">· <a href="https://github.com/${esc(R)}" target="_blank" rel="noopener">${esc(R)}</a>${v.github_ok === false ? ' · <span class="bad">GitHub unreachable</span>' : ""}</span></h3>
      ${(v.unpublished || []).length ? `<p class="bad small">⚠ ${v.unpublished.length} lane(s) hold commits no PR shows: ${v.unpublished.map((u) => esc(u.lane)).join(", ")}. gh-watch tells them to push and open a draft PR.</p>` : ""}
      ${t("Lanes", laneRows, "No lane is working on anything.")}
      ${t(`Open pull requests (${(v.prs || []).length})`, prRows, "No open PRs.")}
      ${t(`Claimed issues (${(v.issues || []).length})`, isRows, "No task/found issue is assigned or has a PR.")}
      ${t(`Merged in the last 72 h (${(v.merged || []).length})`, mRows, "Nothing merged.")}</div>`;
  }).join("");
  $("#worksum").textContent = `${nl} lane(s) working · ${npr} open PR(s) · ${nun} lane(s) with unpublished commits`;
  $("#workbody").innerHTML = html || '<p class="mut">No VM tracks a GitHub repo.</p>';
}
$("#workfresh").onclick = () => loadWork(true);
async function loadMQ() {
  const d = await api("api/mergequeue"); let nq = 0, nb = 0, np = 0;
  const html = d.vms.map((v) => (v.queues || []).map((q) => {
    nq += q.queued.length; nb += q.branches.length; const pk = q.parked || []; np += pk.length; if (!q.queued.length && !q.branches.length && !pk.length) return "";
    return `<div style="margin:.25rem 0 .75rem"><h3>${esc(v.vm)}</h3><div class="scroll"><table>
      ${q.queued.map((i) => {
        let statusPill = `<span class="pill">queued</span>`;
        if (i.sync_state === "cleared" && i.cleared_sha) {
          if (i.rebased) {
            statusPill = `<span class="pill ok" title="Clearance preserved: branch rebased with byte-identical delta to reviewed ${esc(i.cleared_sha)}">rebased:${esc(i.cleared_sha.slice(0, 7))}</span>`;
          } else {
            statusPill = `<span class="pill ok" title="Clearance pinned to commit ${esc(i.cleared_sha)}">cleared:${esc(i.cleared_sha.slice(0, 7))}</span>`;
          }
        } else if (i.sync_state === "review_failed") {
          statusPill = `<span class="pill bad" title="Review failed for commit ${esc(i.cleared_sha || "")}">review failed</span>`;
        } else if (i.sync_state === "unknown") {
          const reason = !q.fetch_ok ? "Failed to refresh remote tracking refs from origin; branch status unknown" : (i.cleared_sha ? `Reviewed commit ${esc(i.cleared_sha)} cannot be resolved to verify delta; clearance unverified` : "Branch status unknown");
          statusPill = `<span class="pill warn" title="${reason}">unknown (unverified)</span>`;
        } else if (i.sync_state === "stale") {
          statusPill = `<span class="pill bad" title="Branch tip ${esc(i.branch_sha || "")} moved after review for ${esc(i.cleared_sha || "")}">stale (tip moved)</span>`;
        } else if (i.sync_state === "no_branch") {
          statusPill = `<span class="pill bad" title="No unmerged branch found on origin matching this bead">no branch</span>`;
        } else if (i.sync_state === "unpinned") {
          statusPill = `<span class="pill warn" title="No cleared commit SHA recorded on bead">queued (unpinned)</span>`;
        } else if (i.sync_state === "unreviewed") {
          statusPill = `<span class="pill warn" title="Bead has not passed independent review">queued (unreviewed)</span>`;
        }
        const branchNote = i.branch ? `<div class="mut small"><code>${esc(i.branch)}</code>${i.branch_sha ? ` @ ${esc(i.branch_sha.slice(0, 7))}` : ""}</div>` : "";
        return `<tr><td>${statusPill}</td><td><a href="${beadUrl(q.db, i.id)}">${esc(i.id)}</a>${branchNote}</td><td class="why">${esc(i.title)}</td><td class="mut">${esc(i.assignee || "")}</td><td class="n mut">${esc(ago(i.updated_at))}</td></tr>`;
      }).join("")}
      ${q.branches.map((b) => `<tr><td><span class="pill">branch</span></td><td><code>${esc(b.branch)}</code>${b.bead ? `<div class="mut small">${esc(b.bead)}</div>` : '<div class="warn small">no bead</div>'}</td><td class="why">${esc(b.subject)}</td><td class="mut" title="unique commits not yet in main / commits behind main">+${b.ahead} / <span class="${b.behind > 20 ? "warn" : ""}">−${b.behind}</span></td><td class="n ${b.age_min > 120 ? "bad" : "mut"}">${esc(ago(b.date))}</td><td><button class="small park" data-vm="${esc(v.vm)}" data-b="${esc(b.branch)}" data-bead="${esc(b.bead || "")}" title="Record a decision not to land this yet (keeps the branch)">Park</button></td></tr>`).join("")}
      ${pk.map((x) => `<tr style="opacity:.65"><td><span class="pill">parked</span></td><td><code>${esc(x.key)}</code>${x.for_bead ? `<div class="mut small">for ${esc(x.for_bead)}</div>` : ""}</td><td class="why">${esc(x.reason)}${x.by ? ` <span class="mut small">· ${esc(x.by)} ${esc(ago(x.at))}</span>` : ""}</td><td></td><td></td><td>${x.kind === "branch" && x.by ? `<button class="small unpark" data-vm="${esc(v.vm)}" data-b="${esc(x.key)}">Unpark</button>` : ""}</td></tr>`).join("")}</table></div></div>`;
  }).join("")).join("");
  $("#mqsum").textContent = `${nq} queued bead(s) · ${nb} fleet/* branch(es) with unlanded commits · ${np} parked (fully-landed branches are pruned hourly; the watchdog tells idle mergers to land items older than 45 min)`; $("#mqbody").innerHTML = html || '<p class="mut">Nothing waiting to merge.</p>';

  $$(".park").forEach((b) => (b.onclick = async () => { const reason = prompt(`Why should ${b.dataset.b} not land yet? (recorded; removes it from the queue and the watchdog's nudges)`); if (!reason) return;
    const r = await api("api/park", { vm: b.dataset.vm, branch: b.dataset.b, reason, bead: b.dataset.bead }); toast(r.ok ? `parked ${b.dataset.b}` : "Error: " + r.error); loadMQ(); }));
  $$(".unpark").forEach((b) => (b.onclick = async () => { const r = await api("api/park", { vm: b.dataset.vm, branch: b.dataset.b, unpark: true }); toast(r.ok ? `unparked ${b.dataset.b}` : "Error: " + r.error); loadMQ(); }));
}
// Bead edits go to a VM over the network, then bd writes, then dolt pushes: 1-3 s. Paul, 2026-10-08:
// "updating a bead takes way too long, some of this can be done async I think. Or give some visual
// feedback in the UI." The request is fired without blocking the page, and it is visibly in flight.
function busy(on, what) {
  const el = $("#dsave"); if (!el) return;
  el.innerHTML = on ? `<span class="spin"></span> ${esc(what || "saving")}…` : "";
  el.dataset.busy = on ? "1" : "";
}
async function op(body, label) {
  const t0 = Date.now(); const what = label || body.op;
  busy(true, what);
  let r;
  try { r = await api("api/beads/op", body); } catch (e) { r = { ok: false, error: String(e) }; }
  const secs = ((Date.now() - t0) / 1000).toFixed(1);
  busy(false);
  const el = $("#dsave"); if (el) el.innerHTML = r.ok ? `<span class="ok">${esc(what)} ✓ ${secs}s</span>` : `<span class="bad">${esc(what)} failed: ${esc(r.error || "")}</span>`;
  if (r.ok) setTimeout(() => { const e2 = $("#dsave"); if (e2 && e2.textContent.includes("✓")) e2.innerHTML = ""; }, 4000);
  toast(r.ok ? `${what} ${r.id || ""} ✓ ${secs}s${r.notified ? " · lane notified" : ""}` : "Error: " + (r.error || "failed"));
  if (r.ok) announce(body.db, r.id || body.id);
  return r;
}
const assigneeOptions = () => [...new Set([...LANES, ...ALL.map((i) => i.assignee).filter(Boolean)])].sort().map((l) => `<option value="${esc(l)}">`).join("");

// ---- bead page ----
document.addEventListener("keydown", (e) => { if (e.key === "Escape") $("#modal").classList.add("hidden"); });
// unsaved input on the bead page? then don't overwrite it with a refresh
const beadDirty = () => !!($("#fcm textarea")?.value.trim()) || document.activeElement?.closest?.("#page-bead form");
async function showBeadPage(db, id, quiet = false) {
  const w = await api(`api/beads/where?db=${encodeURIComponent(db)}`);
  if (!w.vm) { $("#dsub").textContent = db; $("#dtitle").textContent = id; $("#dmain").innerHTML = `<div class="alert">${esc(w.error || "unknown database")}</div>`; $("#dside").innerHTML = ""; return; }
  if (!LANES.length) api("api/beads?all=0").then((b) => { LANES = [...new Set((b.vms || []).flatMap((v) => v.lanes))].sort(); });
  return openBead(w.vm, db, id, quiet);
}
$("#dcopy").onclick = () => { navigator.clipboard?.writeText(location.href); toast("link copied"); };
const saveSlot = () => '<span id="dsave" class="small" aria-live="polite"></span>';
// one place builds the bead page's subtitle: db · id · VM [· stage] [save indicator]
function subLine(db, id, vm, stg) {
  const pill = stg ? ` · <span class="pill" title="${esc(STAGE_HELP[stg])}">${esc(STAGE_LABEL[stg])}</span>` : "";
  $("#dsub").innerHTML = `${esc(db)} · ${esc(id)} · ${esc(vm)}${pill} ${saveSlot()}`;
}
async function openBead(vm, db, id, quiet = false) {
  $("#dnew").href = beadUrl(db, id); subLine(db, id, vm, null);
  if (!quiet) { $("#dtitle").textContent = "loading…"; $("#dmain").innerHTML = '<p class="mut">loading…</p>'; $("#dside").innerHTML = ""; }
  const d = await api(`api/beads/show?vm=${encodeURIComponent(vm)}&db=${encodeURIComponent(db)}&id=${encodeURIComponent(id)}`);
  const i = d.issue || {};
  $("#dtitle").textContent = i.title || id; const stg = d.issue ? stage(markBlocked(i)) : null;
  if (stg) subLine(db, id, vm, stg); if (route.page === "bead") document.title = `${id} · ${i.title || ""}`;
  const long = (s) => String(s || "").length > 2500;
  const sec = (title, body, collapse) => body ? `<div class="section"><h3>${title}</h3><div class="md ${collapse ? "collapsed" : ""}">${body}</div>${collapse ? '<button class="more small" style="margin-top:.35rem">Show all</button>' : ""}</div>` : "";
  const comments = d.comments || [];
  $("#dmain").innerHTML =
    (d.error && !d.issue ? `<div class="alert">${esc(d.error)}</div>` : "") +
    sec("Description", md(i.description), long(i.description)) + sec("Notes", md(i.notes), long(i.notes)) +
    (i.close_reason ? sec("Closed", md(i.close_reason)) : "") +
    `<div class="section"><h3>Activity · ${comments.length} comment${comments.length === 1 ? "" : "s"}</h3>
      <form id="fcm" style="display:grid;gap:.4rem;margin-bottom:.75rem"><textarea name="text" rows="3" placeholder="Add a comment (markdown)…"></textarea><div><button class="primary">Comment</button></div></form>
      <div class="thread">${comments.slice().reverse().map((c) => `<div class="comment"><div class="a"><b>${esc(c.author)}</b><span>${esc((c.created_at || "").slice(0, 16).replace("T", " "))}</span></div><div class="md ${long(c.text) ? "collapsed" : ""}">${md(c.text)}</div>${long(c.text) ? '<button class="more small" style="margin-top:.35rem">Show all</button>' : ""}</div>`).join("") || '<p class="mut">No comments yet.</p>'}</div></div>`;
  $$("#dmain .more").forEach((b) => (b.onclick = () => { b.previousElementSibling.classList.remove("collapsed"); b.remove(); }));
  const canStart = ["open", "blocked", "deferred"].includes(i.status), canRestart = ["in_progress", "blocked"].includes(i.status);
  $("#dside").innerHTML = `
    <div class="box"><h3>Run on the fleet</h3>
      <form id="fdisp" class="box"><input name="note" placeholder="Note for the fleet (optional)">
      ${canStart ? '<button class="primary" name="mode" value="start" title="Wake this project&#39;s coordinator and start it now (creates the project VM if needed)">▶ Start on fleet</button>' : ""}
      ${canRestart ? '<button class="primary" name="mode" value="restart" title="Check the holder; reclaim and re-dispatch if stuck or lost">↻ Restart on fleet</button>' : ""}
      ${!canStart && !canRestart ? '<span class="mut small">Closed beads can\'t be dispatched. Reopen it first.</span>' : ""}</form></div>
    <div class="box"><h3>Edit</h3>
      <form id="fupd" class="box">
        <label>Status<select name="status">${STATUS.map((s) => `<option value="${s}" ${s === i.status ? "selected" : ""}>${SLABEL[s]}</option>`).join("")}</select></label>
        <label>Priority<select name="priority">${[0, 1, 2, 3, 4].map((p) => `<option value="${p}" ${p === i.priority ? "selected" : ""}>P${p}</option>`).join("")}</select></label>
        <label>Assignee<input name="assignee" list="lanes" value="${esc(i.assignee || "")}" placeholder="lane (e.g. myproject-coord) or name"><datalist id="lanes">${assigneeOptions()}</datalist></label>
        <button>Save changes</button></form></div>
    <div class="box"><h3>Details</h3><dl class="meta">
      <dt>ID</dt><dd><code>${esc(id)}</code></dd><dt>Database</dt><dd>${esc(db)}${vm !== db ? ` <span class="mut">on ${esc(vm)}</span>` : ""}</dd>
      <dt>Type</dt><dd>${esc(i.issue_type || "–")}</dd><dt>Created</dt><dd>${esc((i.created_at || "").slice(0, 16).replace("T", " "))} by ${esc(i.created_by || "?")}</dd>
      <dt>Updated</dt><dd>${esc((i.updated_at || "").slice(0, 16).replace("T", " "))}</dd>
      ${i.labels?.length ? `<dt>Labels</dt><dd>${i.labels.map((l) => `<span class="pill">${esc(l)}</span>`).join("")}</dd>` : ""}
      ${i.dependency_count || i.dependent_count ? `<dt>Deps</dt><dd>${i.dependency_count || 0} blocking · ${i.dependent_count || 0} dependent</dd>` : ""}</dl></div>`;
  $("#fdisp").onsubmit = async (e) => {
    e.preventDefault(); const mode = e.submitter?.value; if (!mode) return;
    if (i.assignee && !LANES.includes(i.assignee) && !confirm(`${id} is held by "${i.assignee}" (not a VM-fleet lane, maybe your tmux fleet). Hand it to the fleet anyway?`)) return;
    e.submitter.disabled = true;
    const r = await api("api/beads/dispatch", { vm, db, id, mode, note: new FormData(e.target).get("note") });
    toast(!r.ok ? "Error: " + (r.error || "failed") : r.creating_vm ? `No VM for ${r.creating_vm} yet — creating ${r.creating_vm}.exe.xyz; the work starts there in ~5 min` : `${mode} sent to ${(r.routed_to || vm) === HUB ? "hub" : r.routed_to || vm} coord${r.delivered ? " ✓" : " (queued, will retry)"}`);
    if (r.ok) { announce(db, id); openBead(vm, db, id); } else e.submitter.disabled = false;
  };
  $("#fupd").onsubmit = async (e) => {
    e.preventDefault(); const f = new FormData(e.target), b = { vm, db, id, op: "update" };
    if (f.get("status") !== i.status) b.status = f.get("status"); if (+f.get("priority") !== i.priority) b.priority = f.get("priority");
    if ((f.get("assignee") || "") !== (i.assignee || "")) b.assignee = f.get("assignee");
    if (Object.keys(b).length === 4) return toast("No changes");
    // Show the new stage at once; the write is a background round trip.
    const optimistic = { ...i, ...(b.status ? { status: b.status } : {}), ...(b.priority !== undefined ? { priority: +b.priority } : {}), ...(b.assignee !== undefined ? { assignee: b.assignee } : {}) };
    const pill = () => { const g = stage(optimistic); return `<span class="pill" title="${esc(STAGE_HELP[g])}">${esc(STAGE_LABEL[g])}</span>`; };
    const render = () => { $("#dsub").innerHTML = `${esc(db)} · ${esc(id)} · ${esc(vm)} · ${pill()} ${saveSlot()}`; };
    render(); busy(true, "saving");
    let ok = true;
    if (b.status === "closed") { delete b.status; ok = (await op({ vm, db, id, op: "close", reason: "closed by Paul (dashboard)" })).ok; }
    else if (i.status === "closed" && b.status) { ok = (await op({ vm, db, id, op: "reopen" })).ok; if (b.status === "open") delete b.status; }
    if (ok && Object.keys(b).length > 4) ok = (await op(b)).ok;
    if (!ok) openBead(vm, db, id);            // failed: put the truth back
    else if (document.activeElement?.tagName !== "TEXTAREA") openBead(vm, db, id, true);
  };
  $("#fcm").onsubmit = async (e) => {
    e.preventDefault(); const t = new FormData(e.target).get("text"); if (!t.trim()) return;
    const ta = e.target.querySelector("textarea");
    // Optimistic: the comment appears immediately and the form is usable again; the server's copy
    // replaces it on the next quiet refresh. Nothing is lost on failure (the text stays in the box).
    const node = document.createElement("div"); node.className = "comment"; node.dataset.pending = "1";
    node.innerHTML = `<div class="a"><b>you</b><span>${esc(new Date().toISOString().slice(0, 16).replace("T", " "))} · sending…</span></div><div class="md">${md(t)}</div>`;
    const thread = $(".thread"); if (thread) thread.prepend(node);
    ta.value = "";
    const r = await op({ vm, db, id, op: "comment", text: t }, "comment");
    if (r.ok) { node.dataset.pending = ""; openBead(vm, db, id, true); } else { node.remove(); ta.value = t; }
  };
}

// ---- logins (the hub's subscription leases; Claude renewal is a two-step OAuth) ----
// Paul, 2026-10-09: "make sure the UI to renew the lease via Claude login is built". Before this, the only
// way back from an expired Claude login was an interactive `claude auth login` over ssh, and an abandoned
// attempt was still sitting in a tmux session four hours later.
let LOG = null, logTimer = null;
async function loadLogins() {
  LOG = await api("api/logins");
  renderLogins();
}
function renderLogins() {
  if (!LOG) return;
  const p = LOG.providers || {};
  const order = ["claude", "openai-codex", "muse"];   // antigravity removed 2026-11-14 (account disabled); muse added 2026-12-13
  const badge = (v) => !v || !v.present ? '<span class="dot"></span> <span class="mut">not logged in</span>'
    : v.expires_min == null && v.ok ? `<span class="dot ok"></span> <span class="ok">live</span> <span class="mut small">no expiry</span>`
    : v.expires_min == null && v.checked_min != null ? `<span class="dot bad"></span> <span class="bad">failing</span>`
    : v.expires_min == null ? `<span class="dot warn"></span> <span class="warn">no expiry recorded</span>`
    : v.ok ? `<span class="dot ok"></span> <span class="ok">live</span> <span class="mut small">${v.expires_min} min left</span>`
    : `<span class="dot bad"></span> <span class="bad">expired</span> <span class="mut small">${Math.abs(v.expires_min)} min ago</span>`;
  const rows = order.map((k) => {
    const v = p[k] || {};
    const when = v.refresh_expires_min != null ? `<span class="mut small">refresh token: ${v.refresh_expires_min > 0 ? v.refresh_expires_min + " min left" : "expired"}</span>` : "";
    // Every login can be renewed here (Codex + Antigravity since 2026-10-14). Highlight the ones that need it.
    const act = `<button class="small logrenew${v.needs_login ? " primary" : ""}" data-p="${esc(k)}">${v.present === false || v.has_token === false ? "Log in" : "Renew login"}</button>`;
    return `<tr><td><span class="id">${esc(k)}</span>${v.subscription ? ` <span class="pill">${esc(v.subscription)}</span>` : ""}</td>
      <td>${badge(v)}</td><td class="mut small">${esc(v.detail || "")} ${when}</td><td>${act}</td></tr>`;
  }).join("");
  $("#logsum").textContent = Object.values(p).filter((v) => v && v.ok).length + " of " + order.length + " live";
  $("#logbody").innerHTML = `<div class="scroll"><table><thead><tr><th>Provider</th><th>State</th><th></th><th></th></tr></thead><tbody>${rows}</tbody></table></div>`;
  $$(".logrenew").forEach((b) => (b.onclick = () => startLogin(b.dataset.p)));
  const f = LOG.flow || { state: "idle" };
  const live = ["starting", "waiting_code", "waiting_device", "exchanging"].includes(f.state);
  setFlowCopy(f.provider || "claude", f.state);
  $("#claudeflow").classList.toggle("hidden", !live && f.state !== "ok" && f.state !== "error");
  if (f.state === "waiting_device") {
    $("#clurl").textContent = f.url || "";
    $("#clurl").href = f.url || "#";
    $("#clucode").textContent = f.user_code || "";
    $("#clnote").innerHTML = `<span class="mut">${esc(f.detail || "Enter the code at the link; this finishes by itself.")}</span>`;
  } else if (f.state === "waiting_code" || f.state === "starting") {
    $("#clurl").textContent = f.url || "waiting for the CLI to print the URL…";
    $("#clurl").href = f.url || "#";
    $("#clnote").innerHTML = f.detail ? `<span class="${/^Invalid|not accepted/.test(f.detail) ? "warn" : "mut"}">${esc(f.detail)}</span>` : `Waiting for the code. This link is valid for a few minutes — if it expires, cancel and start again.`;
  } else if (f.state === "exchanging") {
    $("#clurl").textContent = "code submitted — exchanging it for a token…";
    $("#clurl").href = f.url || "#";
    $("#clnote").innerHTML = `<span class="mut">${esc(f.detail || "exchanging the code for a token")}</span>`;
  } else if (f.state === "ok") {
    $("#clnote").innerHTML = `<span class="ok">Login renewed.</span> <span class="mut">Pushing to the VMs…</span>`;
  } else if (f.state === "error" || f.state === "expired") {
    $("#clnote").innerHTML = `<span class="bad">${esc(f.state)}</span> <span class="mut">${esc((f.detail || "").slice(0, 300))}</span>`;
  }
  // Poll only while something is happening; a settled flow needs no timer.
  clearTimeout(logTimer);
  if (live) logTimer = setTimeout(async () => { await loadLogins(); if (LOG.flow?.state === "ok") pushLogins(); }, 2500);
}
const LOGIN_COPY = {
  claude: { name: "Claude", steps: ["Open the link below — it signs in as <b>you</b>, in your browser.", "After approving, the page shows a code. Paste it here."], paste: "paste the code from the browser" },
  "openai-codex": { name: "ChatGPT (Codex)", device: ["Open the link below and sign in to ChatGPT as <b>you</b>.", "Enter the code shown here. Nothing to paste back — this finishes by itself."],
    steps: ["Open the link below and sign in to ChatGPT as <b>you</b>.", "Your browser then fails to load a <code>http://localhost:1455/…</code> page. That is expected: copy that whole address and paste it here."], paste: "paste the http://localhost:1455/auth/callback?… address" },
  muse: { name: "Muse (Meta)", device: ["Open the link below and sign in with your <b>Meta</b> account.", "Check the code matches the one shown here and approve it. Nothing to paste back — this page saves the login, runs a test turn and shares it with the VMs."],
    steps: ["Waiting for the Muse CLI to print the login link…"], paste: "" },
  antigravity: { name: "Antigravity (Google)", steps: ["Open the link below and sign in with Google as <b>you</b>; allow offline access.", "Your browser then fails to load a <code>http://localhost:51121/…</code> page. That is expected: copy that whole address and paste it here."], paste: "paste the http://localhost:51121/oauth-callback?… address" },
};
function setFlowCopy(p, st) {
  const c = LOGIN_COPY[p] || LOGIN_COPY.claude, device = st === "waiting_device";
  $("#cltitle").textContent = `Renew the ${c.name} login`;
  $("#clsteps").innerHTML = (device ? c.device : c.steps).map((t) => `<li>${t}</li>`).join("");
  $("#cldevice").classList.toggle("hidden", !device);
  $("#clcode").classList.toggle("hidden", device);
  $("#clcode input").placeholder = c.paste;
}
async function startLogin(provider = "claude") {
  $("#claudeflow").classList.remove("hidden");
  setFlowCopy(provider, "starting");
  $("#clurl").textContent = "waiting for the login link…"; $("#clurl").href = "#";
  $("#clnote").textContent = "starting the login…";
  const r = await api("api/logins", { op: "start", provider });
  if (!r.ok) { $("#clnote").innerHTML = `<span class="bad">could not start: ${esc(r.error || "")}</span>`; return; }
  loadLogins();
}
async function pushLogins() {
  const r = await api("api/logins", { op: "broker" });
  const n = (r.out || []).filter((l) => /pushed/.test(l)).length;
  $("#clnote").innerHTML = `<span class="ok">Login renewed and pushed to ${n} VM(s).</span> <span class="mut">Lanes already running keep the token they started with.</span>`;
  LOG = null; loadLogins();
}
$("#clcopycode").onclick = () => { const c = $("#clucode").textContent; if (c) { navigator.clipboard?.writeText(c); toast("code copied"); } };
$("#clcopy").onclick = () => { const u = $("#clurl").href; if (u && u !== location.href + "#") { navigator.clipboard?.writeText(u); toast("link copied"); } };
$("#clcancel").onclick = async () => { await api("api/logins", { op: "cancel" }); clearTimeout(logTimer); LOG = null; loadLogins(); };
$("#clcode").onsubmit = async (e) => {
  e.preventDefault(); const code = new FormData(e.target).get("code");
  if (!code || !code.trim()) return;
  const r = await api("api/logins", { op: "code", code });
  e.target.reset();
  if (!r.ok) { $("#clnote").innerHTML = `<span class="bad">${esc(r.error || "not accepted")}</span>`; return; }
  loadLogins();
};
$("#logpush").onclick = () => { $("#logpush").disabled = true; pushLogins().finally(() => { $("#logpush").disabled = false; }); };

// ---- chat relay (chaos-relay sessions + Telegram pairing; Paul, 2026-12-12) ----
// Profiles with channels are what matters; sessions with none (old per-session leftovers) fold into one line.
let REL = null;
async function loadRelay(fresh = false) {
  REL = await api("api/relay" + (fresh ? "?fresh=1" : ""));
  renderRelay();
}
function renderRelay() {
  if (!REL) return;
  if (REL.ok === false) { $("#relbody").innerHTML = `<p class="bad small">${esc(REL.error || "relay check failed")}</p>`; return; }
  const ps = REL.profiles || [], used = ps.filter((p) => p.channels.length || p.lanes.length), idle = ps.filter((p) => !used.includes(p));
  const sess = (p) => p.session === "connected" ? '<span class="dot ok"></span> <span class="ok">connected</span>'
    : p.session === "lost" ? '<span class="dot bad"></span> <span class="bad">session lost</span>'
    : `<span class="dot warn"></span> <span class="warn">${esc(p.session)}</span>`;
  const chState = (c) => c.state === "paired" ? '<span class="ok">paired</span>'
    : c.state === "awaiting pairing" ? `<span class="warn">waiting for pairing</span> — send <code style="user-select:all;font-size:1.15em">${esc(c.pairing_code || "")}</code> to <b>@${esc(c.bot || "the bot")}</b>`
    : `<span class="bad">${esc(c.state)}</span>`;
  const hook = (c) => c.webhook == null ? "" : c.webhook === "ok" ? '<span class="mut small">webhook ok</span>'
    : `<span class="bad small">webhook ${esc(c.webhook)}</span>${c.webhook_error ? ` <span class="mut small">(${esc(c.webhook_error)})</span>` : ""}`;
  const rows = used.map((p) => {
    const chans = p.channels.length ? p.channels.map((c) => `<tr><td></td><td><span class="pill">${esc(c.type)}</span> ${c.bot ? "@" + esc(c.bot) : esc(c.label || "")} <span class="mut small">${esc((c.id || "").slice(0, 8))}</span></td>
      <td>${chState(c)} ${hook(c)}</td>
      <td>${c.local && c.type === "telegram" && c.on_relay !== false ? `<button class="small relpair${c.state === "awaiting pairing" ? " primary" : ""}" data-p="${esc(p.profile)}" data-c="${esc(c.id)}" data-paired="${c.state === "paired" ? 1 : 0}">${c.state === "paired" ? "Pair a different chat" : "Show pairing code"}</button>` : ""}
        ${c.can_fix_webhook ? `<button class="small relhook primary" data-p="${esc(p.profile)}" data-c="${esc(c.id)}">Fix webhook</button>` : ""}</td></tr>`).join("")
      : `<tr><td></td><td colspan="3" class="mut small">no channels in this profile</td></tr>`;
    return `<tr><td><span class="id">${esc(p.profile)}</span> <span class="mut small">${p.lanes.length ? "used by " + esc(p.lanes.join(", ")) : "no lane uses it"}</span></td>
      <td class="mut small">${esc(p.relay || "")}</td><td>${sess(p)}${p.session_error ? ` <span class="mut small">${esc(p.session_error.slice(0, 80))}</span>` : ""}</td>
      <td><button class="small relrecon${p.session === "connected" ? "" : " primary"}" data-p="${esc(p.profile)}">Reconnect</button> <button class="small rellink" data-p="${esc(p.profile)}" title="One-time link to the relay's own admin app, to see and manage every channel on this session">Open relay admin ↗</button></td></tr>${chans}`;
  }).join("");
  const lost = idle.filter((p) => p.session !== "connected").length;
  $("#relsum").textContent = used.map((p) => `${p.profile}: ${p.session}`).join(" · ");
  $("#relbody").innerHTML = `<div class="scroll"><table><thead><tr><th>Profile</th><th>Relay</th><th>State</th><th></th></tr></thead><tbody>${rows || '<tr><td colspan="4" class="mut">no relay profile on the hub</td></tr>'}</tbody></table></div>`
    + (idle.length ? `<p class="mut small">${idle.length} other session(s) with no channels and no lane (${lost} no longer known to the relay): leftovers of per-session profiles, safe to ignore.</p>` : "");
  $("#reladd select").innerHTML = used.map((p) => `<option>${esc(p.profile)}</option>`).join("");
  const note = (h) => ($("#relnote").innerHTML = h);
  const after = (r, what) => {
    if (!r.ok) return note(`<span class="bad">${esc(what)} failed: ${esc(r.error || "")}</span>`);
    const code = r.pairing_code || (r.actions || []).map((a) => a.pairing_code).filter(Boolean)[0];
    note(`<span class="ok">${esc(what)} done.</span> ${code ? `Send <code style="user-select:all;font-size:1.3em">${esc(code)}</code> to <b>@${esc(r.bot || (r.actions || [])[0]?.bot || "the bot")}</b> from the chat you want linked (a group works too: add the bot, then send the code there).` : ""}
      ${(r.restarted || []).length ? `<span class="mut">Restarted ${esc(r.restarted.join(", "))} so it picks up the change.</span>` : ""}`);
    loadRelay(true);
  };
  $$(".relrecon").forEach((b) => (b.onclick = async () => { b.disabled = true; note("reconnecting…"); after(await api("api/relay", { op: "reconnect", profile: b.dataset.p }), "Reconnect"); }));
  $$(".relhook").forEach((b) => (b.onclick = async () => { b.disabled = true; after(await api("api/relay", { op: "fix-webhook", profile: b.dataset.p, channel: b.dataset.c }), "Webhook fix"); }));
  $$(".relpair").forEach((b) => (b.onclick = async () => {
    if (b.dataset.paired === "1" && !confirm("This bot is paired with a chat already. Pairing again replaces that link: the current chat stops receiving the hub's messages until it is paired again. Continue?")) return;
    b.disabled = true; after(await api("api/relay", { op: "pair", profile: b.dataset.p, channel: b.dataset.c }), "Pairing");
  }));
  $$(".rellink").forEach((b) => (b.onclick = async () => {
    const r = await api("api/relay", { op: "device-link", profile: b.dataset.p });
    if (!r.ok) return note(`<span class="bad">${esc(r.error || "no link")}</span>`);
    window.open(r.url, "_blank", "noopener"); note(`<span class="mut">Opened the relay admin (link valid ${Math.round((r.expires_in_s || 0) / 60)} min).</span>`);
  }));
}
$("#relrefresh").onclick = () => { $("#relbody").innerHTML = '<p class="mut small">checking the relay…</p>'; loadRelay(true); };
$("#reladd").onsubmit = async (e) => {
  e.preventDefault(); const f = new FormData(e.target);
  const r = await api("api/relay", { op: "add-telegram", profile: f.get("profile"), token: f.get("token") });
  e.target.reset();
  $("#relnote").innerHTML = r.ok ? `<span class="ok">Added @${esc(r.bot)}.</span> Send <code style="user-select:all;font-size:1.3em">${esc(r.pairing_code)}</code> to it from the chat you want linked.` : `<span class="bad">${esc(r.error || "failed")}</span>`;
  loadRelay(true);
};

// ---- secrets & tokens ----
const HUBVM = () => (SEC?.vms || [])[0];
// Every fleet VM, one row each, with every token's state on it (Paul, 2026-10-19: the page did not show the
// full list of fleet machines; the per-token rows only ever named the VMs a token was MISSING from).
function renderSecretVms(vms, vars) {
  const el = $("#secvms"); if (!el) return;
  const cell = (vm, v) => {
    const i = (SEC.per || {})[vm] || {};
    if (!v.vms.includes(vm)) return `<td class="mut small" title="out of scope">—</td>`;
    if (i.error || i.names === undefined) return `<td title="${esc(i.error || "no answer")}"><span class="dot warn"></span></td>`;
    return i.applied?.includes(v.name) ? `<td title="applied"><span class="dot ok"></span></td>` : `<td title="not applied: push, then check the VM"><span class="dot bad"></span></td>`;
  };
  const rows = vms.map((vm) => {
    const i = (SEC.per || {})[vm] || {};
    const n = vars.filter((v) => v.vms.includes(vm)).length, got = vars.filter((v) => v.vms.includes(vm) && i.applied?.includes(v.name)).length;
    return `<tr><td><span class="id">${esc(vm)}</span></td>${vars.map((v) => cell(vm, v)).join("")}
      <td class="small ${i.error ? "warn" : got === n ? "ok" : "bad"}">${i.error ? "not reporting" : `${got}/${n}`}</td>
      <td><button class="small secpushvm" data-vm="${esc(vm)}">Push</button></td></tr>`;
  }).join("");
  el.innerHTML = `<h3 style="margin:1rem 0 .4rem">By machine <span class="mut small">${vms.length} fleet VMs</span></h3>
    <div class="scroll"><table><thead><tr><th>VM</th>${vars.map((v) => `<th title="${esc(v.desc || v.name)}" class="small">${esc(v.name)}</th>`).join("")}<th>Applied</th><th></th></tr></thead><tbody>${rows}</tbody></table></div>`;
  $$(".secpushvm").forEach((b) => (b.onclick = async () => {
    b.disabled = true; b.textContent = "pushing…";
    const r = await api("api/secrets", { op: "push", vms: [b.dataset.vm] });
    toast(r.ok ? `pushed to ${b.dataset.vm}` : "Error: " + r.error); SEC = null; loadSecrets();
  }));
}
// Paul, 2026-10-09. Names, scope and per-VM truth only; a value never comes back to the browser.
let SEC = null;
async function loadSecrets() {
  if (!SEC) $("#secbody").innerHTML = '<p class="mut small">loading…</p>';
  SEC = await api("api/secrets");
  renderSecrets();
}
function renderSecrets() {
  if (!SEC) return;
  const vms = SEC.vms || [];
  const vars = SEC.vars || [];
  const scopeSel = $("#fsec")?.scope;
  // Rebuilt on every render (keeping the selection): it used to be filled once per page load, so a VM created
  // while the page was open, or a first load that only knew the hub, never reached the list (2026-10-19).
  if (scopeSel) {
    const keep = scopeSel.value || "all";
    const want = ["all", ...vms];
    if ([...scopeSel.options].map((o) => o.value).join() !== want.join()) {
      scopeSel.innerHTML = `<option value="all">all ${vms.length} fleet VMs</option>` + vms.map((v) => `<option value="${esc(v)}">only ${esc(v)}</option>`).join("");
      scopeSel.value = want.includes(keep) ? keep : "all";
    }
  }
  const cat = $("#seccat");
  if (cat && !cat.children.length) cat.innerHTML = (SEC.catalogue || []).map((c) => `<option value="${esc(c.name)}">${esc(c.desc)}</option>`).join("");
  const known = $("#secknown");
  if (known) known.innerHTML = (SEC.catalogue || []).map((c) => `<span class="pill" title="${esc(c.desc)}">${esc(c.name)}</span>`).join("");
  $("#secsum").textContent = vars.length ? `${vars.length} token${vars.length === 1 ? "" : "s"} recorded` : "nothing recorded yet";
  if (!vars.length) {
    $("#secbody").innerHTML = `<div class="empty">No shared tokens yet. Add one above — start with <code>NPM_TOKEN</code> if you publish packages.</div>`;
    $("#secvms").innerHTML = "";
    return;
  }
  const total = vms.length;
  const rows = vars.map((v) => {
    const info = (vm) => (SEC.per || {})[vm] || {};
    // Three states, because "we could not look" is not "it is missing": a VM that does not answer is
    // unverified, and saying so is the whole point of asking the VM rather than trusting the push.
    const unknown = v.vms.filter((vm) => info(vm).error || info(vm).names === undefined);
    const on = v.vms.filter((vm) => !unknown.includes(vm) && info(vm).applied?.includes(v.name));
    // Not applied is one state, whatever the VM calls it: "restarts needed" used to be shown for a name the VM
    // never received, which is a missing token, not a stale lane.
    const pending = [];
    const missing = v.vms.filter((vm) => !unknown.includes(vm) && !on.includes(vm));
    const state =
      unknown.length === v.vms.length ? `<span class="mut">recorded on the hub · VMs not reporting</span>`
      : missing.length === 0 && pending.length === 0 && unknown.length === 0 ? `<span class="ok">on all ${on.length}</span>`
      : `<span class="${missing.length ? "bad" : "warn"}">${on.length}/${v.vms.length} applied</span>${pending.length ? ` <span class="mut small">· restarts needed</span>` : ""}${unknown.length ? ` <span class="mut small">· ${unknown.length} unverified</span>` : ""}`;
    return `<tr>
      <td><span class="id">${esc(v.name)}</span>${(SEC.per?.[HUBVM()]?.secret || []).includes(v.name) ? ` <span class="pill" title="Not exported to lanes; read on the VM with: fleet-secret ${esc(v.name)}">secret</span>` : ""}</td>
      <td>${esc(v.desc || "") || '<span class="mut">—</span>'}</td>
      <td>${v.scope === "all" ? `<span class="pill">all VMs</span>` : esc(v.vms.join(", "))}</td>
      <td>${state}</td>
      <td class="mut small">${v.at ? esc(ago(v.at)) : "—"}</td>
      <td><button class="small secrot" data-n="${esc(v.name)}" data-d="${esc(v.desc || "")}" data-s="${esc(v.scope === "all" ? "all" : v.vms.join(","))}">Rotate</button>
          <button class="small danger secdel" data-n="${esc(v.name)}">Remove</button></td></tr>
      ${missing.length ? `<tr><td></td><td colspan="5" class="mut small">not yet applied on ${esc(missing.join(", "))} — push, and check the VM is reachable</td></tr>` : ""}
      ${unknown.length && unknown.length < v.vms.length ? `<tr><td></td><td colspan="5" class="mut small">could not verify on ${esc(unknown.join(", "))}</td></tr>` : ""}`;
  }).join("");
  $("#secbody").innerHTML = `<div class="scroll"><table><thead><tr><th>Name</th><th>Purpose</th><th>Scope</th><th>State</th><th>Updated</th><th></th></tr></thead><tbody>${rows}</tbody></table></div>
    <p class="mut small" style="margin:.6rem 0 0"><b>Applied</b> means the VM's own inbox reports the name in its <code>~/.fleet/env</code> — not that a push succeeded. Tokens marked <b>secret</b> are not exported to lanes (fleet-eyb3); read one on a VM with <code>fleet-secret NAME</code>.</p>`;
  renderSecretVms(vms, vars);
  $$(".secrot").forEach((b) => (b.onclick = () => {
    const f = $("#fsec"); f.name.value = b.dataset.n; f.desc.value = b.dataset.d; f.scope.value = b.dataset.s?.includes(",") ? "all" : b.dataset.s;
    f.value.value = ""; f.value.focus();
    $("#secformtitle").textContent = `Rotate ${b.dataset.n}`; $("#secreset").classList.remove("hidden");
    $("#secnote").textContent = "paste the new value; the old one is replaced everywhere in scope";
  }));
  $$(".secdel").forEach((b) => (b.onclick = async () => {
    if (!confirm(`Remove ${b.dataset.n} from the hub record and from every VM in its scope?`)) return;
    const r = await api("api/secrets", { op: "unset", name: b.dataset.n });
    toast(r.ok ? `${b.dataset.n} removed` : "Error: " + r.error); SEC = null; loadSecrets();
  }));
}
$("#secreset").onclick = () => { const f = $("#fsec"); f.reset(); $("#secformtitle").textContent = "Add or rotate a token"; $("#secreset").classList.add("hidden"); $("#secnote").textContent = ""; };
$("#secpush").onclick = async () => { $("#secnote").textContent = "pushing…"; const r = await api("api/secrets", { op: "push" }); $("#secnote").textContent = r.ok ? "pushed" : "failed: " + r.error; SEC = null; loadSecrets(); };
$("#fsec").onsubmit = async (e) => {
  e.preventDefault(); const f = Object.fromEntries(new FormData(e.target));
  if (!f.name || !f.value) return;
  $("#secnote").textContent = "sending…";
  const r = await api("api/secrets", { op: "set", name: f.name, value: f.value, desc: f.desc, scope: f.scope });
  $("#secnote").textContent = r.ok ? `${r.name}: pushed to ${Object.keys(r.pushed || {}).length} VM(s)` : "Error: " + (r.error || "failed");
  toast(r.ok ? `${r.name} saved` : "Error: " + r.error);
  if (r.ok) { e.target.reset(); $("#secformtitle").textContent = "Add or rotate a token"; $("#secreset").classList.add("hidden"); SEC = null; loadSecrets(); }
};

// ---- services ----
// Paul, 2026-10-08: "quick access to all the services that are exposed by all of the fleet". Each VM's UI
// answers /api/services (its own registry + what is actually listening); this is the union, one click away.
let SVC = null;
async function loadServices() {
  if (!SVC) $("#svcbody").innerHTML = '<p class="mut">loading…</p>';
  SVC = await api("api/services");
  renderServices();
}
function renderServices() {
  if (!SVC) return;
  const vms = SVC.vms || [];
  const all = vms.flatMap((v) => (v.services || []).filter((x) => x.name !== "fleet inbox").map((x) => ({ ...x, vm: v.vm })));
  const down = vms.filter((v) => !(v.services || []).length);
  const primary = all.filter((x) => !/^VM UI/.test(x.name));
  const uis = all.filter((x) => /^VM UI/.test(x.name));
  const card = (x) => `<a class="bead" href="${esc(x.url)}" target="_blank" rel="noopener"><div class="t">${esc(x.name)} <span class="mut small">· ${esc(x.vm)}${x.port === 8000 ? "" : ":" + x.port}</span></div>${x.desc ? `<div class="m mut">${esc(x.desc)}</div>` : ""}<div class="m"><code>${esc(x.url)}</code></div></a>`;
  $("#svcbody").innerHTML = `<p class="mut small">${all.length} service(s) across ${vms.length} VMs${down.length ? ` · no answer from ${down.map((v) => esc(v.vm)).join(", ")}` : ""} · refreshes every minute</p>` +
    `<h3>Services</h3><div class="board">${primary.map(card).join("") || '<p class="mut small">nothing registered yet — add services/&lt;project&gt;.json to the fleet repo</p>'}</div>` +
    `<h3 style="margin-top:1rem">Every VM's own UI</h3><div class="board">${uis.map(card).join("")}</div>`;
  $("#svcsum").textContent = `${all.length} services`;
  const quick = $("#svcquick");
  if (quick) quick.innerHTML = all.filter((x) => x.listening !== false).map((x) => `<a class="pill" href="${esc(x.url)}" target="_blank" rel="noopener" title="${esc(x.desc || x.url)}">${esc(x.name)} <span class="mut">${esc(x.vm)}</span></a>`).join("") || '<span class="mut small">none answered</span>';
}
$("#svcrefresh").onclick = () => { SVC = null; loadServices(); };

// ---- new bead modal ----
$("#bnew").onclick = () => {
  const srcs = B.vms.flatMap((v) => v.dbs.map((d) => ({ vm: v.vm, db: d.db })));
  const m = $("#modal"); m.classList.remove("hidden");
  m.innerHTML = `<form id="fnew"><div style="display:flex;justify-content:space-between;align-items:center"><h2>New bead</h2><button type="button" id="mclose">✕</button></div>
    <label>Database<select name="where">${srcs.map((s) => `<option value="${esc(s.vm)}|${esc(s.db)}" ${s.db === $("#bsrc").value ? "selected" : ""}>${esc(s.db)}${s.vm !== HUB || s.db === "journal" || s.db === "fleet" ? "" : " (no VM yet)"}</option>`).join("")}</select></label>
    <label>Title<input name="title" required></label>
    <label>Description (markdown)<textarea name="description" rows="7"></textarea></label>
    <div class="row"><label>Type<select name="type">${["task", "feature", "bug", "chore", "epic", "spike", "decision"].map((t) => `<option>${t}</option>`).join("")}</select></label>
      <label>Priority<select name="priority">${[0, 1, 2, 3, 4].map((p) => `<option value="${p}" ${p === 2 ? "selected" : ""}>P${p}</option>`).join("")}</select></label>
      <label>Assignee<input name="assignee" list="lanes2" placeholder="optional"><datalist id="lanes2">${assigneeOptions()}</datalist></label></div>
    <label class="small" style="display:flex;gap:.4rem;align-items:center"><input type="checkbox" name="start"> Start it on the fleet right away</label>
    <p class="mut small">Put project work in that project's DB. Cross-project work goes in <code>journal</code> (the hub routes it).</p>
    <div><button class="primary">Create</button></div></form>`;
  $("#mclose").onclick = () => m.classList.add("hidden"); m.onclick = (e) => { if (e.target === m) m.classList.add("hidden"); };
  $("#fnew").onsubmit = async (e) => {
    e.preventDefault(); const f = Object.fromEntries(new FormData(e.target)); const [vm, db] = f.where.split("|"); const start = !!f.start; delete f.where; delete f.start;
    const r = await op({ vm, db, op: "create", ...f }); if (!r.ok) return;
    m.classList.add("hidden");
    if (start) { const d = await api("api/beads/dispatch", { vm, db, id: r.id, mode: "start" }); toast(d.ok ? (d.creating_vm ? `Creating ${d.creating_vm}.exe.xyz; ${r.id} starts there in ~5 min` : `${r.id} started on the fleet`) : "Dispatch failed: " + d.error); }
    loadBeads(true);
  };
};

// ---------- boot ----------
render();
setInterval(() => { if (document.hidden) return; if (tab === "beads") loadBeads(false, true); else if (tab === "overview") loadOverview(); else if (tab === "mq") loadMQ(); else if (tab === "work") loadWork(); else if (tab === "services") loadServices(); else if (tab === "secrets") { loadSecrets(); loadLogins(); loadRelay(); } else if (tab === "bead" && !beadDirty()) showBeadPage(route.db, route.id, true); }, 60000);
