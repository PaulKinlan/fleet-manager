// inbox/defect.mjs - file a fleet-tooling defect as a bead, deterministically, without waking a lane.
//
// Paul, 2026-10-15: agents-factory had written 86 patches against ~/fleet and delivered them to the hub
// coord as messages; fleet code had two owners and both sides spent heavily on the hand-over. Now a
// project lane that trips over a fleet tool runs `fleet-defect "<what>" --where <file:line>` and goes
// back to its own work. The hub inbox (POST /defect) files ONE bead per distinct defect in the fleet DB:
// a repeat report adds a one-line +1 comment to the open bead instead of a new bead or a message.

import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";

const norm = (s) => String(s || "").toLowerCase().replace(/[^a-z0-9./:_-]+/g, " ").trim();
/** Same file:line -> same defect; with no location, the same normalised title. */
export const defectKey = ({ where, title }) =>
  createHash("sha1").update(where ? `where:${norm(where)}` : `title:${norm(title)}`).digest("hex").slice(0, 12);

const load = (p) => { try { return JSON.parse(readFileSync(p, "utf8")); } catch { return {}; } };

/**
 * @param d    {title, where?, detail?, reporter}  reporter = "<vm>-<lane>"
 * @param deps {op(o, actor), show(db, id), indexPath, db, perReporterPerDay, now?}
 */
export async function fileDefect(d, deps) {
  const title = String(d.title || "").replace(/\s+/g, " ").trim().slice(0, 160);
  if (!title) return { ok: false, status: 400, error: "title required" };
  const where = String(d.where || "").trim().slice(0, 200);
  const detail = String(d.detail || "").trim().slice(0, 2000);
  const reporter = String(d.reporter || "unknown").slice(0, 80);
  const now = deps.now ?? Date.now();
  const idx = load(deps.indexPath);
  idx._rate ||= {};
  const day = (idx._rate[reporter] || []).filter((t) => now - t < 86400e3);
  if (day.length >= deps.perReporterPerDay) {
    return { ok: false, status: 429, error: `${reporter} has filed ${day.length} fleet defects in 24h; carry on with project work` };
  }
  const key = defectKey({ where, title });
  const known = idx[key];
  if (known) {
    const sh = await deps.show(deps.db, known.id);
    const st = sh?.issue?.status;
    if (st && st !== "closed") {
      const r = await deps.op({ db: deps.db, op: "comment", id: known.id, text: `+1 from ${reporter}${detail ? `: ${detail.slice(0, 300)}` : ""}` }, reporter);
      if (!r.ok) return { ok: false, status: 500, error: r.error };
      known.count = (known.count || 1) + 1; known.last = new Date(now).toISOString();
      day.push(now); idx._rate[reporter] = day; writeFileSync(deps.indexPath, JSON.stringify(idx, null, 1));
      return { ok: true, id: known.id, duplicate: true, count: known.count };
    }
  }
  const description = [
    `Reported by ${reporter} with fleet-defect.`, where ? `Where: ${where}` : "", detail ? `\n${detail}` : "",
    `\ndefect-key: ${key}`,
  ].filter(Boolean).join("\n");
  const r = await deps.op({ db: deps.db, op: "create", title, description, priority: "2", type: "bug", labels: "fleet-defect" }, reporter);
  if (!r.ok) return { ok: false, status: 500, error: r.error };
  idx[key] = { id: r.id, count: 1, first: new Date(now).toISOString(), last: new Date(now).toISOString() };
  day.push(now); idx._rate[reporter] = day; writeFileSync(deps.indexPath, JSON.stringify(idx, null, 1));
  return { ok: true, id: r.id, duplicate: false, count: 1 };
}
