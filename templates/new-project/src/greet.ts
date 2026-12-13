// src/greet.ts — the SCAFFOLD'S PLACEHOLDER SLICE.
//
// TODO(founder): delete this file, its two suites, and its row in tools/suite-map.tsv, when the first
// real slice replaces it. It exists so that the repo is not born with an empty fast tier (a repo with no
// fast tier is a defect: ~/fleet/docs/speed.md R3), and so that tools/fast-gate.sh has a real module to
// map to a real suite on day one — a selector with nothing to select is a selector nobody has tested.
//
// The shape of this module is itself the template's most transferable lesson: one file, one responsibility,
// a named export, no shared state, nothing that needs the machine. That is what makes a test cheap enough
// to run on every change (docs/speed.md R6/R7).

/** Return a greeting. Pure: no clock, no filesystem, no network, no ambient state. */
export function greet(name: string): string {
  return `hello, ${name}`;
}
