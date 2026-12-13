// Pool autoscaler (Paul, 2026-12-12: "let's see what we can do to optimize the costs").
//
// On exe.dev Work, a pool is billed for its CONFIGURED size every hour, used or not ($0.105 per 2 vCPU / 4 GiB
// unit-hour above the 2 vCPU the plan includes; docs/pools). A VM inside a pool can have its vCPUs changed
// UP live (`resize <vm> --cpu=N`, restart_required:false, measured on project-vm); a pool shrinks immediately
// (`pool resize`) and caps its VMs even when their own vCPU decrease is still pending a restart. So the cheap shape is: hold each managed pool at FLEET_SCALE_MIN_CPUS, grow it to
// FLEET_SCALE_MAX_CPUS the moment a VM in it has a gate running or a hot CPU, and shrink back after
// FLEET_SCALE_IDLE_MIN quiet minutes.
//
// Memory does NOT scale: shrinking a VM's memory needs a restart, which kills every lane's turn. A VM's memory
// therefore sets the pool floor (2 GiB per vCPU on Work) and the scaler never goes below it.
//
// Inputs: the per-VM /status the watchdog already fetched (host.load1, host.cpus, host.heavy_held).
// Kill switch: FLEET_SCALE_POOLS="" (nothing is managed). --dry-run (watchdog's) prints decisions only.
const GiB = 1 << 30;
const UNIT_USD_H = 0.105;   // per 2 vCPU / 4 GiB unit-hour (exe.dev docs/pools, 2026-12-12)

export function decide({ pool, vms, hosts, st, now, T }) {
  // pool: {name, cpus}; vms: [{vm_name, allocated_cpus, memory_capacity_bytes}]; hosts: {vm: host|undefined}
  const floorMem = Math.max(0, ...vms.map((v) => Math.ceil((v.memory_capacity_bytes || 0) / (2 * GiB))));
  let min = Math.max(T.min, floorMem); if (min % 2) min++;
  const max = Math.max(T.max, min);
  if (vms.some((v) => !hosts[v.vm_name])) return { act: "none", why: "a VM did not report status", min, max };
  const hot = vms.filter((v) => { const h = hosts[v.vm_name]; return (h.heavy_held || 0) > 0 || h.load1 >= T.upLoad * Math.max(1, h.cpus); });
  const quiet = vms.every((v) => { const h = hosts[v.vm_name]; return !(h.heavy_held > 0) && h.load1 < T.downLoad; });
  if (hot.length) st.lastBusy = now;
  if (hot.length && pool.cpus < max) return { act: "up", to: max, min, max, why: hot.map((v) => `${v.vm_name}: load ${hosts[v.vm_name].load1.toFixed(1)}/${hosts[v.vm_name].cpus}, ${hosts[v.vm_name].heavy_held ?? "?"} heavy job(s)`).join("; ") };
  const idleMin = (now - (st.lastBusy || 0)) / 60000, sinceChange = (now - (st.lastChange || 0)) / 60000;
  if (!hot.length && quiet && pool.cpus > min && idleMin >= T.idleMin && sinceChange >= T.idleMin) return { act: "down", to: min, min, max, why: st.lastBusy ? `quiet for ${Math.round(idleMin)} min` : "quiet since the scaler started" };
  return { act: "none", why: hot.length ? "busy, already at max" : quiet ? (pool.cpus > min ? `quiet ${Math.round(idleMin)} min, waiting for ${T.idleMin}` : "at floor") : "warm (not quiet, not hot)", min, max };
}

export async function scalePools({ api, results, state, dry, conf, actions, notes }) {
  const names = String(conf.FLEET_SCALE_POOLS ?? "").split(/[\s,]+/).filter(Boolean);
  if (!names.length) return;
  const T = {
    min: Number(conf.FLEET_SCALE_MIN_CPUS || 4), max: Number(conf.FLEET_SCALE_MAX_CPUS || 8),
    idleMin: Number(conf.FLEET_SCALE_IDLE_MIN || 20), upLoad: Number(conf.FLEET_SCALE_UP_LOAD || 0.75), downLoad: Number(conf.FLEET_SCALE_DOWN_LOAD || 1.5),
  };
  const pl = await api("pool list --json"), ls = await api("ls --json");
  if (!pl || !ls) { notes.push("pool-scale: exe.dev API unavailable, no change"); return; }
  const hosts = Object.fromEntries(results.filter((r) => r && r.vm).map((r) => [r.vm, r.host || undefined]));
  const now = Date.now(); state.scale = state.scale || {};
  for (const pool of (pl.pools || []).filter((p) => names.includes(p.name) && p.status === "active")) {
    const st = state.scale[pool.name] = state.scale[pool.name] || {};
    // unit-hours actually reserved, for the cost line on the dashboard / in notes
    if (st.lastSeen) { st.unitHours = (st.unitHours || 0) + (st.lastCpus || pool.cpus) / 2 * (now - st.lastSeen) / 3600e3; }
    st.lastSeen = now; st.lastCpus = pool.cpus;
    const vms = (ls.vms || []).filter((v) => v.pool_name === pool.name);
    if (!vms.length) { notes.push(`pool-scale: ${pool.name} has no VMs (still billed at ${pool.cpus} vCPU)`); continue; }
    const d = decide({ pool, vms, hosts, st, now, T });
    st.last = { at: new Date(now).toISOString(), cpus: pool.cpus, ...d };
    if (d.act === "none") continue;
    const what = `pool ${pool.name} ${pool.cpus} -> ${d.to} vCPU (${d.why}); ${(d.to / 2 * UNIT_USD_H).toFixed(3)} $/h reserved`;
    if (dry) { notes.push(`pool-scale [dry-run]: would ${what}`); continue; }
    let ok = true;
    // Order matters both ways: a pool cannot be smaller than its biggest VM, and a VM cannot outgrow its pool.
    if (d.act === "up") {
      ok = !!(await api(`pool resize ${pool.name} --cpus=${d.to} --json`));
      for (const v of vms) if (ok && v.allocated_cpus < d.to) { const r = await api(`resize ${v.vm_name} --cpu=${d.to} --json`); if (!r) ok = false; }
    } else {
      for (const v of vms) {
        if (!ok || v.allocated_cpus <= d.to) continue;
        const r = await api(`resize ${v.vm_name} --cpu=${d.to} --json`);
        if (!r) ok = false;
        // Measured 2026-12-12: a vCPU DECREASE reports restart_required:true and only records the new size, but the
        // pool shrink then succeeds and caps the running VM (the pool is the cgroup that is billed). So no restart is
        // needed: the VM keeps its threads, the pool limits and bills 4. Growing back later is live.
        else if (r.restart_required) notes.push(`pool-scale: ${v.vm_name} cpu ${d.to} recorded (applies at its next restart); the pool caps it now`);
      }
      if (ok) ok = !!(await api(`pool resize ${pool.name} --cpus=${d.to} --json`));
    }
    st.lastChange = now;
    actions.push({ at: new Date(now).toISOString(), vm: vms.map((v) => v.vm_name).join(","), what: `${ok ? "" : "FAILED: "}${what}` });
  }
}
