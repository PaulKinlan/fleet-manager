// dashboard/v2-views.mjs — Fleet v2 Attention-First Command Center Views (Phase 4B).
//
// Powers:
//   - Live SSE hub event bus (/api/events)
//   - Milestones & Features board (Blueprint Pipeline Pills + native <dialog> creator)
//   - Unified Live Runs view + Slide-Over Run Inspector Drawer (cross-VM steer/abort/restart/logs)
//   - Economics & ROI view (Feature vs Chore ratio, Cost/PR, Model/Runner ROI table)

const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const usd = (x, d = 2) => "$" + (Number(x) || 0).toFixed(d);
const kfmt = (x) => { x = Number(x) || 0; return x >= 1e9 ? (x / 1e9).toFixed(1) + "B" : x >= 1e6 ? (x / 1e6).toFixed(1) + "M" : x >= 1e3 ? (x / 1e3).toFixed(0) + "k" : String(Math.round(x)); };
const ago = (iso) => {
  if (!iso) return "–";
  const m = Math.round((Date.now() - Date.parse(iso)) / 60000);
  return m < 1 ? "now" : m < 60 ? `${m}m` : m < 1440 ? `${Math.round(m / 60)}h` : `${Math.round(m / 1440)}d`;
};

const PIPELINE_STEPS = ["Spec", "Code", "Gate", "Review", "Merge"];

/** Render a compact 5-stage Blueprint Pipeline pill bar for a PR or fleetd run. */
export function pipelineBar(stageIdx, failed = false) {
  return `<span class="pipe" aria-label="Blueprint pipeline">${PIPELINE_STEPS.map((name, i) => {
    const cls = i < stageIdx ? "done" : i === stageIdx ? (failed ? "fail" : "active") : "";
    const mark = i < stageIdx ? "✓" : i === stageIdx ? (failed ? "✖" : "●") : "";
    return `<span class="step ${cls}">${name}${mark ? ` ${mark}` : ""}</span>`;
  }).join("")}</span>`;
}

function stageFromPr(pr) {
  if (pr.merged) return { idx: 5, failed: false };
  if (pr.draft) return { idx: 1, failed: false };
  if (pr.checks === "fail") return { idx: 2, failed: true };
  if (pr.checks === "pending") return { idx: 2, failed: false };
  if (pr.review === "CHANGES_REQUESTED") return { idx: 3, failed: true };
  if (pr.review === "APPROVED") return { idx: 4, failed: false };
  return { idx: 3, failed: false };
}

function stageFromState(st) {
  const map = { QUEUED: 0, PLANNING: 0, IMPLEMENTING: 1, VERIFYING: 2, IN_REVIEW: 3, MERGE_QUEUED: 4, MERGED: 5, NEEDS_OPERATOR: 3, BLOCKED: 1, FAILED: 2 };
  return { idx: map[st] ?? 1, failed: ["FAILED", "BLOCKED", "NEEDS_OPERATOR"].includes(st) };
}

export function createV2Controller({ $, $$, api, toast, go, onRefreshNeeded }) {
  let runsCache = [];
  let inspectTarget = null;
  let inspectTab = "log";
  let hubEs = null;

  // ---- 1. Live SSE Hub Event Stream ----
  function connectHubEvents() {
    if (hubEs) return;
    const pill = $("#sse-pill");
    try {
      hubEs = new EventSource("/api/events");
      hubEs.addEventListener("hello", () => {
        if (pill) { pill.innerHTML = '<span class="dot ok"></span> live'; pill.title = "Connected to hub live SSE stream"; }
      });
      for (const evName of ["milestone.created", "run.updated", "inbox.updated", "cooldown.updated"]) {
        hubEs.addEventListener(evName, () => {
          if (onRefreshNeeded) onRefreshNeeded(evName);
          if (inspectTarget && evName === "run.updated") refreshInspector();
        });
      }
      hubEs.onerror = () => {
        if (pill) { pill.innerHTML = '<span class="dot warn"></span> reconnecting'; pill.title = "Hub SSE reconnecting"; }
      };
    } catch {}
  }

  // ---- 2. Milestones & Features View ----
  async function loadMilestones() {
    const body = $("#msbody"), sum = $("#mssum");
    if (!body) return;
    body.innerHTML = '<p class="mut small">Loading milestones and active feature slices…</p>';
    const d = await api("api/milestones");
    const msList = d.milestones || [];
    const dbRuns = d.runs || [];
    const repos = d.repos || [];

    const totalPrs = repos.reduce((s, r) => s + (r.prs || []).length, 0);
    const totalMerged = repos.reduce((s, r) => s + (r.merged || []).length, 0);
    if (sum) sum.textContent = `${msList.length} milestone(s) · ${totalPrs} open PR(s) · ${totalMerged} merged (72h)`;

    let html = "";
    if (msList.length) {
      html += `<div class="msgrid">${msList.map((m) => {
        const pct = m.total_runs > 0 ? Math.round((100 * m.merged_runs) / m.total_runs) : 0;
        const slices = dbRuns.filter((r) => r.milestone_id === m.id);
        return `<article class="card spine ${pct === 100 && m.total_runs ? "ok" : "busy"}">
          <div class="hd"><b>${esc(m.title)}</b> <span class="pill">${esc(m.repo)}</span><span class="spacer"></span><span class="mut small">${m.merged_runs}/${m.total_runs} slices (${pct}%)</span></div>
          ${m.goal ? `<p class="mut small" style="margin:0 0 .5rem">${esc(m.goal)}</p>` : ""}
          <div class="bar" style="margin-bottom:.6rem"><i style="width:${pct}%;background:var(--ok)"></i></div>
          ${slices.length ? `<div class="scroll"><table>${slices.map((s) => {
            const st = stageFromState(s.state);
            return `<tr><td><span class="id">${esc(s.id)}</span></td><td class="why">${esc(s.title || `#${s.issue_num}`)}<div class="mut small">${esc(s.kind)} · T${s.tier} · ${esc(s.runner)}</div></td><td>${pipelineBar(st.idx, st.failed)}</td><td class="n mut">${usd(s.cost_usd)}</td></tr>`;
          }).join("")}</table></div>` : `<div style="display:flex;align-items:center;gap:.5rem;flex-wrap:wrap"><span class="mut small">No slices tracked yet — run milestone planner to decompose into vertical slices.</span><button type="button" class="small copy-plan-btn" data-cmd="${esc(`lanes.sh spawn plan-${m.id.slice(-4)} milestone-planner "Plan milestone ${m.title}: ${m.goal || m.repo}"`)}">Copy planner command</button></div>`}
        </article>`;
      }).join("")}</div>`;
    } else {
      html += `<div class="empty" style="margin-bottom:1rem">No formal milestones in <code>fleetd.sqlite</code> yet. Click <b>+ New Milestone</b> to track a feature initiative, or view active GitHub PR pipelines below.</div>`;
    }

    if (repos.length) {
      html += repos.map((v) => {
        const gh = (n, k = "pull") => `<a href="https://github.com/${esc(v.repo)}/${k}/${n}" target="_blank" rel="noopener">#${n}</a>`;
        const openRows = (v.prs || []).map((p) => {
          const st = stageFromPr(p);
          return `<tr>
            <td>${gh(p.number)}<div class="mut small">${esc(p.lane || p.author || "")}</div></td>
            <td class="why">${esc(p.title)}</td>
            <td>${pipelineBar(st.idx, st.failed)}</td>
            <td>${p.lane ? `<button class="small insp-btn" data-vm="${esc(v.vm)}" data-lane="${esc(p.lane)}">Inspect</button>` : ""}</td>
            <td class="n mut">${ago(p.updated)}</td>
          </tr>`;
        }).join("");
        const mergedRows = (v.merged || []).slice(0, 10).map((p) =>
          `<tr><td>${gh(p.number)}</td><td class="why">${esc(p.title)}</td><td>${pipelineBar(5, false)}</td><td class="mut small">${esc(p.author || "")}</td><td class="n mut">${ago(p.merged)}</td></tr>`
        ).join("");
        return `<section class="card" style="margin-top:.75rem">
          <div class="hd"><h3>${esc(v.vm)} · ${esc(v.repo)}</h3><span class="spacer"></span><span class="mut small">${(v.prs || []).length} open · ${(v.merged || []).length} merged (72h)</span></div>
          ${openRows ? `<div class="scroll"><table><thead><tr><th>PR</th><th>Feature / Slice</th><th>Blueprint Pipeline</th><th></th><th class="n">Updated</th></tr></thead><tbody>${openRows}</tbody></table></div>` : '<p class="mut small">No open PRs.</p>'}
          ${mergedRows ? `<details style="margin-top:.6rem"><summary class="mut small">Recently merged (${(v.merged || []).length})</summary><div class="scroll" style="margin-top:.4rem"><table><tbody>${mergedRows}</tbody></table></div></details>` : ""}
        </section>`;
      }).join("");
    }
    body.innerHTML = html;
    $$(".insp-btn", body).forEach((b) => (b.onclick = () => openRunInspector(b.dataset.vm, b.dataset.lane)));
    $$(".copy-plan-btn", body).forEach((b) => (b.onclick = async () => {
      try { await navigator.clipboard.writeText(b.dataset.cmd); toast("Copied milestone-planner spawn command"); } catch { toast(b.dataset.cmd); }
    }));
  }

  function initMilestoneModal() {
    const dlg = $("#ms-dialog"), btn = $("#ms-new"), form = $("#ms-form"), cancel = $("#ms-cancel");
    if (!dlg || !btn || !form) return;
    btn.onclick = () => { form.reset(); dlg.showModal(); };
    if (cancel) cancel.onclick = () => dlg.close();
    form.onsubmit = async (e) => {
      e.preventDefault();
      const fd = new FormData(form);
      const r = await api("api/milestones", { repo: fd.get("repo"), title: fd.get("title"), goal: fd.get("goal") });
      if (r.ok) {
        dlg.close();
        toast(`Created milestone "${r.milestone.title}"`);
        loadMilestones();
      } else {
        toast("Error: " + (r.error || "failed"));
      }
    };
  }

  // ---- 3. Unified Live Runs View + Slide-Over Inspector ----
  async function loadRuns() {
    const body = $("#runsbody"), sum = $("#runssum");
    if (!body) return;
    const d = await api("api/runs");
    runsCache = d.runs || [];
    const vmSel = $("#runsvm");
    if (vmSel) {
      const prev = vmSel.value;
      const vms = [...new Set(runsCache.map((r) => r.vm))].sort();
      vmSel.innerHTML = '<option value="">all VMs</option>' + vms.map((v) => `<option value="${esc(v)}">${esc(v)}</option>`).join("");
      vmSel.value = vms.includes(prev) ? prev : "";
    }
    renderRunsTable();
    if (sum) {
      const busy = runsCache.filter((r) => r.busy).length, stuck = runsCache.filter((r) => r.stuck).length;
      sum.textContent = `${runsCache.length} lane(s) across ${new Set(runsCache.map((r) => r.vm)).size} VM(s) · ${busy} working${stuck ? ` · ${stuck} stuck` : ""}`;
    }
  }

  function renderRunsTable() {
    const body = $("#runsbody"); if (!body) return;
    const vmF = $("#runsvm")?.value || "", stF = $("#runsst")?.value || "", q = ($("#runsq")?.value || "").toLowerCase();
    const list = runsCache.filter((r) =>
      (!vmF || r.vm === vmF)
      && (!stF || (stF === "busy" ? r.busy : stF === "stuck" ? r.stuck : !r.busy && !r.stuck))
      && (!q || `${r.vm} ${r.lane} ${r.role} ${r.model} ${r.item} ${r.branch} ${r.pr?.title || ""}`.toLowerCase().includes(q))
    ).sort((a, b) => (b.stuck - a.stuck) || (b.busy - a.busy) || a.vm.localeCompare(b.vm) || a.lane.localeCompare(b.lane));

    if (!list.length) {
      body.innerHTML = '<div class="empty">No matching lanes running.</div>';
      return;
    }
    body.innerHTML = `<div class="scroll ftable"><table>
      <thead><tr><th>State</th><th>VM / Lane</th><th>Role &amp; Model</th><th>Work / PR</th><th>Pipeline</th><th class="n">Idle / Turns</th><th></th></tr></thead>
      <tbody>${list.map((r) => {
        const dot = r.stuck ? "bad" : !r.running ? "warn" : r.busy ? "busy" : "ok";
        const stLabel = r.stuck ? "stuck" : !r.running ? "stopped" : r.busy ? "working" : "idle";
        const pipe = r.pr ? pipelineBar(stageFromPr(r.pr).idx, stageFromPr(r.pr).failed) : '<span class="mut small">–</span>';
        const prLink = r.pr && r.repo ? `<a href="https://github.com/${esc(r.repo)}/pull/${r.pr.number}" target="_blank" rel="noopener">#${r.pr.number}</a> ${esc(r.pr.title || "")}` : esc(r.item || r.branch || "–");
        return `<tr class="run-row" data-vm="${esc(r.vm)}" data-lane="${esc(r.lane)}" style="cursor:pointer">
          <td><span class="pill"><span class="dot ${dot}"></span>${stLabel}</span></td>
          <td><b>${esc(r.vm)}</b> / <code>${esc(r.lane)}</code></td>
          <td>${esc(r.role)}<div class="mut small">${esc((r.model || "").split("/").pop() || "–")}</div></td>
          <td class="why">${prLink}</td>
          <td>${pipe}</td>
          <td class="n mut">${r.idle_min != null ? `${r.idle_min}m` : "–"}${r.turns != null ? ` · ${r.turns}t` : ""}</td>
          <td><button class="small insp-btn" data-vm="${esc(r.vm)}" data-lane="${esc(r.lane)}">Inspect</button></td>
        </tr>`;
      }).join("")}</tbody></table></div>`;
    $$(".insp-btn", body).forEach((b) => (b.onclick = (e) => { e.stopPropagation(); openRunInspector(b.dataset.vm, b.dataset.lane); }));
    $$(".run-row", body).forEach((tr) => (tr.onclick = () => openRunInspector(tr.dataset.vm, tr.dataset.lane)));
  }

  function setInspectorTab(tab) {
    inspectTab = tab;
    const logBtn = $("#rd-tab-log"), diffBtn = $("#rd-tab-diff");
    const logPre = $("#rd-log"), diffPre = $("#rd-diff");
    if (logBtn) { logBtn.classList.toggle("primary", tab === "log"); logBtn.setAttribute("aria-selected", String(tab === "log")); }
    if (diffBtn) { diffBtn.classList.toggle("primary", tab === "diff"); diffBtn.setAttribute("aria-selected", String(tab === "diff")); }
    if (logPre) logPre.classList.toggle("hidden", tab !== "log");
    if (diffPre) diffPre.classList.toggle("hidden", tab !== "diff");
  }

  async function openRunInspector(vm, lane) {
    const dlg = $("#run-drawer");
    if (!dlg) return;
    inspectTarget = { vm, lane };
    setInspectorTab("log");
    $("#rd-title").textContent = `${vm} / ${lane}`;
    $("#rd-meta").innerHTML = '<span class="mut small">Loading live lane state and log tail…</span>';
    $("#rd-log").textContent = "loading…";
    if ($("#rd-diff")) $("#rd-diff").textContent = "";
    if ($("#rd-diff-meta")) $("#rd-diff-meta").textContent = "";
    if (!dlg.open) dlg.showModal();
    await refreshInspector();
  }

  async function refreshInspectorDiff() {
    if (!inspectTarget || !$("#rd-diff")) return;
    const { vm, lane } = inspectTarget;
    $("#rd-diff").textContent = "loading worktree diff…";
    const d = await api(`api/runs/diff?vm=${encodeURIComponent(vm)}&lane=${encodeURIComponent(lane)}`);
    const meta = [d.branch ? `branch: ${d.branch}` : "", d.stat ? d.stat.split("\n").pop() : ""].filter(Boolean).join(" · ");
    if ($("#rd-diff-meta")) $("#rd-diff-meta").textContent = meta;
    $("#rd-diff").textContent = d.error ? `Error loading diff: ${d.error}` : (d.diff || "(no diff)");
  }

  async function refreshInspector() {
    if (!inspectTarget) return;
    const { vm, lane } = inspectTarget;
    const d = await api(`api/runs/detail?vm=${encodeURIComponent(vm)}&lane=${encodeURIComponent(lane)}`);
    const st = d.state || {};
    const dot = st.stuck ? "bad" : st.busy ? "busy" : "ok";
    $("#rd-meta").innerHTML = `
      <span class="pill"><span class="dot ${dot}"></span>${st.stuck ? "stuck" : st.busy ? "working" : "idle"}</span>
      ${st.model || st.model_pick ? `<span class="pill">${esc(st.model || st.model_pick)}</span>` : ""}
      ${st.host ? `<span class="pill">host: ${esc(st.host)}</span>` : ""}
      ${st.turns != null ? `<span class="pill">${st.turns} turns</span>` : ""}
      ${st.since ? `<span class="mut small">up ${ago(st.since)}</span>` : ""}
    `;
    const logText = d.log || "(no recent event log lines)";
    $("#rd-log").textContent = logText;
    $("#rd-log").scrollTop = $("#rd-log").scrollHeight;
    if (inspectTab === "diff") await refreshInspectorDiff();
  }

  function initRunInspector() {
    const dlg = $("#run-drawer");
    if (!dlg) return;
    $("#rd-close").onclick = () => { inspectTarget = null; dlg.close(); };
    $("#rd-refresh").onclick = () => refreshInspector();
    if ($("#rd-tab-log")) $("#rd-tab-log").onclick = () => setInspectorTab("log");
    if ($("#rd-tab-diff")) $("#rd-tab-diff").onclick = () => { setInspectorTab("diff"); refreshInspectorDiff(); };
    dlg.addEventListener("close", () => { inspectTarget = null; });
    $("#rd-steer").onsubmit = async (e) => {
      e.preventDefault();
      if (!inspectTarget) return;
      const inp = $("#rd-steer input[name=text]");
      const text = inp.value.trim(); if (!text) return;
      const r = await api("api/runs/action", { vm: inspectTarget.vm, lane: inspectTarget.lane, action: "steer", text });
      toast(r.ok ? `Steered ${inspectTarget.vm}/${inspectTarget.lane}` : "Error: " + (r.error || "failed"));
      if (r.ok) { inp.value = ""; refreshInspector(); }
    };
    $$(".rd-act", dlg).forEach((b) => (b.onclick = async () => {
      if (!inspectTarget) return;
      const act = b.dataset.act;
      if (act === "retire" && !confirm(`Retire ${inspectTarget.vm}/${inspectTarget.lane}?`)) return;
      b.disabled = true;
      const r = await api("api/runs/action", { vm: inspectTarget.vm, lane: inspectTarget.lane, action: act });
      b.disabled = false;
      toast(r.ok ? `${act} sent to ${inspectTarget.vm}/${inspectTarget.lane}` : "Error: " + (r.error || "failed"));
      refreshInspector();
      loadRuns();
    }));
    for (const id of ["#runsvm", "#runsst", "#runsq"]) {
      const el = $(id);
      if (el) el.addEventListener(id === "#runsq" ? "input" : "change", renderRunsTable);
    }
  }

  // ---- 4. Economics & ROI View ----
  async function loadEconomics() {
    const el = $("#ecobody"); if (!el) return;
    const h = $("#hours")?.value || "24";
    const eco = await api(`api/economics?hours=${h}`);
    const featPct = eco.feature_share_pct;
    const chorePct = eco.chore_share_pct;
    const choreWarn = chorePct != null && chorePct > 15;
    const models = eco.by_model || [];
    const runners = eco.by_runner || [];
    const cooldowns = eco.cooldowns || [];
    const maxTok = Math.max(1, ...models.map((m) => m.tokens || 0));

    el.innerHTML = `
      <div class="kpis" style="margin-bottom:1rem">
        <div class="kpi"><div class="v">${usd(eco.total_cost_usd)}</div><div class="l">Estimated spend (${h}h)</div></div>
        <div class="kpi"><div class="v">${kfmt(eco.total_tokens)}</div><div class="l">Total tokens (${h}h)</div></div>
        <div class="kpi"><div class="v ${eco.cost_per_merged_pr != null ? "ok" : ""}">${eco.cost_per_merged_pr != null ? usd(eco.cost_per_merged_pr) : "–"}</div><div class="l">Cost / merged PR</div></div>
        <div class="kpi"><div class="v ${choreWarn ? "warn" : "ok"}">${featPct != null ? `${featPct}% / ${chorePct}%` : "–"}</div><div class="l">Feature / Chore split</div></div>
      </div>
      ${featPct != null ? `<div class="card" style="margin-bottom:1rem">
        <div class="hd"><h3>Feature vs. Chore Allocation</h3><span class="spacer"></span><span class="small ${choreWarn ? "warn" : "ok"}">${choreWarn ? "⚠ Chore share above 15% cap" : "Within 15% chore cap"}</span></div>
        <div class="splitbar"><i style="width:${featPct}%;background:var(--ok)" title="Features ${featPct}%"></i><i style="width:${chorePct}%;background:var(--warn)" title="Chores ${chorePct}%"></i></div>
      </div>` : ""}
      <div class="grid2" style="margin-bottom:1rem">
        <div class="card">
          <div class="hd"><h3>Agent Harness / Runner ROI</h3><span class="spacer"></span><span class="mut small">fleetd.sqlite</span></div>
          ${runners.length ? `<div class="scroll"><table>
            <thead><tr><th>Runner</th><th class="n">Runs</th><th class="n">Merged</th><th class="n">Est. Cost</th><th class="n">$/PR</th></tr></thead>
            <tbody>${runners.map((r) => `<tr>
              <td><code>${esc(r.runner)}</code></td>
              <td class="n">${r.runs || 0}</td>
              <td class="n">${r.merged || 0}</td>
              <td class="n">${usd(r.cost_usd)}</td>
              <td class="n">${r.merged > 0 ? usd((r.cost_usd || 0) / r.merged) : "–"}</td>
            </tr>`).join("")}</tbody></table></div>` : '<div class="empty">No runner comparison rows recorded yet (populates as multi-harness runs complete).</div>'}
        </div>
        <div class="card">
          <div class="hd"><h3>Fleet-Wide Provider Cooldowns</h3><span class="spacer"></span><span class="mut small">${cooldowns.length} active</span></div>
          ${cooldowns.length ? `<div class="scroll"><table>
            <thead><tr><th>Provider</th><th>Until (UTC)</th><th>Reason</th><th>Reported by</th></tr></thead>
            <tbody>${cooldowns.map((c) => `<tr>
              <td><span class="pill"><span class="dot warn"></span>${esc(c.provider)}</span></td>
              <td class="small">${esc(String(c.until_iso || "").replace("T", " ").slice(0, 19))}Z</td>
              <td class="mut small">${esc(c.reason || "429")}</td>
              <td class="mut small">${esc(c.reported_by_vm || "–")}</td>
            </tr>`).join("")}</tbody></table></div>` : '<div class="empty">All providers healthy — zero active fleet-wide cooldowns.</div>'}
        </div>
      </div>
      <div class="card">
        <div class="hd"><h3>Model &amp; Provider Throughput (${h}h)</h3><span class="spacer"></span><span class="mut small">source: ${esc(eco.source || "rollup")}</span></div>
        ${models.length ? `<div class="scroll"><table>
          <thead><tr><th>Model</th><th class="n">Requests</th><th class="n">Tokens</th><th class="n">Est. Cost</th><th>Share</th></tr></thead>
          <tbody>${models.map((m) => `<tr>
            <td><code>${esc(m.model)}</code></td>
            <td class="n">${m.requests || 0}</td>
            <td class="n">${kfmt(m.tokens)}</td>
            <td class="n">${usd(m.cost_usd)}</td>
            <td style="min-width:120px"><div class="bar"><i style="width:${Math.round((100 * (m.tokens || 0)) / maxTok)}%"></i></div></td>
          </tr>`).join("")}</tbody></table></div>` : '<div class="empty">No token usage recorded in this window.</div>'}
      </div>`;
  }

  // ---- 5. Keyboard Shortcuts (1-4 switch views, / focuses command bar) ----
  function initShortcuts() {
    document.addEventListener("keydown", (e) => {
      if (e.metaKey || e.ctrlKey || e.altKey) return;
      const tag = (document.activeElement?.tagName || "").toLowerCase();
      if (["input", "textarea", "select"].includes(tag) || document.querySelector("dialog[open]")) return;
      if (e.key === "/") {
        const cmd = $("#hubcmd");
        if (cmd) { e.preventDefault(); if (location.pathname !== "/") go("/"); setTimeout(() => cmd.focus(), 20); }
      } else if (e.key === "1") go("/");
      else if (e.key === "2") go("/milestones");
      else if (e.key === "3") go("/runs");
      else if (e.key === "4") go("/economics");
    });
  }

  initMilestoneModal();
  initRunInspector();
  initShortcuts();
  connectHubEvents();

  return { loadMilestones, loadRuns, loadEconomics, openRunInspector };
}
