// lane-record.mjs - write the records that are AUTHORITATIVE for a lane's model, and report a failure loudly
// (fleet-htlr).
//
// WHY THIS IS A MODULE. lane-host.mjs wrote <lane>.model and state.json inside `try { ... } catch {}` with an
// EMPTY catch, three times. That file's own comment calls those two files authoritative, so a failed write
// leaves the record disagreeing with the model the lane is actually running, and the NEXT start resumes on a
// stale one with nothing anywhere to show it happened. A silent failure on an authoritative record is the same
// class of defect the fleet spent this cycle removing from its gates - and it cannot be tested at all while it is
// inline in a 202-line script whose top level spawns pi.
import { writeFileSync, renameSync } from 'node:fs';
import { join } from 'node:path';

function short(s, n = 120) {
  const t = String(s).replace(/\s+/g, ' ').trim();
  return t.length > n ? `${t.slice(0, n)}...` : t;
}

const lastPointerErrors = new Map();
const lastStateErrors = new Map();

/** Write the lane's current-model pointer. Returns false AND logs if it could not be written. */
export function writePointer(LD, lane, value, log = () => {}) {
  const pfile = join(LD, `${lane}.model`);
  try {
    writeFileSync(pfile, `${value}\n`);
    if (lastPointerErrors.has(pfile)) {
      const prev = lastPointerErrors.get(pfile);
      lastPointerErrors.delete(pfile);
      log(`\u2714 recovered writing ${lane}.model after ${prev.count} failure(s)`);
    }
    return true;
  } catch (e) {
    const errStr = short(String((e && e.message) || e));
    const prev = lastPointerErrors.get(pfile);
    if (!prev || prev.err !== errStr) {
      lastPointerErrors.set(pfile, { err: errStr, count: 1 });
      log(`\u2716 could not write ${lane}.model (${errStr}); the pointer is now STALE, so the next start of this lane will read a model it is no longer running`);
    } else {
      prev.count++;
    }
    return false;
  }
}

/** Write the lane host's state atomically. Returns false AND logs if it could not be written. */
export function writeStateAtomic(STATE, state, log = () => {}) {
  try {
    writeFileSync(`${STATE}.tmp`, JSON.stringify(state));
    renameSync(`${STATE}.tmp`, STATE);
    if (lastStateErrors.has(STATE)) {
      const prev = lastStateErrors.get(STATE);
      lastStateErrors.delete(STATE);
      log(`\u2714 recovered writing ${STATE} after ${prev.count} failure(s)`);
    }
    return true;
  } catch (e) {
    const errStr = short(String((e && e.message) || e));
    const prev = lastStateErrors.get(STATE);
    if (!prev || prev.err !== errStr) {
      lastStateErrors.set(STATE, { err: errStr, count: 1 });
      log(`\u2716 could not write ${STATE} (${errStr}); the lane host's own state is now stale relative to the run`);
    } else {
      prev.count++;
    }
    return false;
  }
}
