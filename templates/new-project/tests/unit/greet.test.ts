// tests/unit/greet.test.ts — the FAST tier.
//
// What makes a test fast-tier, and therefore what belongs in this directory (docs/speed.md R5/R7):
//   * pure, in-process logic — no browser, no server, no network, no filesystem;
//   * no shared mutable state: the suite constructs its own fixtures, so two copies can run at once;
//   * order-independent: it passes alone, and it passes in any order next to any other suite;
//   * nothing that asserts on the machine — no wall-clock bounds, no CPU-load assumptions, no
//     reading a file another lane is editing (docs/speed.md §3: P1/P2/P3, each a defect as serious as a
//     wrong test, because each one turns somebody else's change red).
//
// No import from a package registry on purpose: a gate that downloads is a gate that fails offline, and
// every project VM is expected to run its gate with nothing but its own checkout and the pinned toolchain
// (~/fleet/remote/provision.sh).

import { greet } from "../../src/greet.ts";

function assertEqual(actual: unknown, expected: unknown, what: string): void {
  if (actual !== expected) {
    throw new Error(
      `${what}: expected ${JSON.stringify(expected)}, got ${
        JSON.stringify(actual)
      }`,
    );
  }
}

Deno.test("greet returns the greeting for a name", () => {
  assertEqual(greet("fleet"), "hello, fleet", "greet");
});

Deno.test("greet is pure: the same input always gives the same output", () => {
  assertEqual(greet("a"), greet("a"), "repeat call");
});
