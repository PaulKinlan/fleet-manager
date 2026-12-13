// tests/integration/greet.integration.test.ts — the DEEPER tier.
//
// The split is not "unit = small, integration = big". It is "the fast tier covers what a change can
// affect, cheaply; this tier is what the MERGER pays once per landing, on the merged union"
// (docs/speed.md R1/R2/R5). Something belongs here when it is true at the boundary rather than in the
// function: serialisation, a contract with another module, a real process, a template's rendered output.
//
// Keep it honest: if you cannot say what this tier would catch that the fast tier cannot, it is a fast-tier
// test in the wrong directory — and a slow tier that catches nothing is worse than no tier, because it
// spends the fleet's scarcest resource (docs/speed.md R11/R14).
//
// TODO(founder): this suite is a placeholder alongside src/greet.ts. Replace it with a real boundary test
// for the first slice - the exact string a user sees, the shape of a document the project emits, or the
// contract between two of its own modules.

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

Deno.test("greet composes with itself across two calls (boundary shape)", () => {
  const once = greet("fleet");
  const twice = greet(once);
  assertEqual(twice, "hello, hello, fleet", "nested greet");
});
