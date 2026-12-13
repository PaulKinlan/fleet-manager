# Fleet house style (UI) — v0 draft, 2026-10-09

Owner: the `designer` role (`roles/designer.md`). Authority: this file.
v0 derived from what the fleet already ships**, not a decree.

**Provenance (2026-10-09):** produced by the designer role's first run (Opus 5.5) reviewing the hub dashboard, plus
independent re-measurement of the token ratios; the findings it produced are the `design-finding` beads
(`fleet-769u fleet-nw2k fleet-ys50 fleet-kz8z fleet-nv7e fleet-oqdy fleet-1ked fleet-5zmi fleet-r4tw fleet-9t2p
fleet-2kqd fleet-59a0`) and the run's artefacts are in `docs/role-evidence/`. Every "measured" value below was
taken from `dashboard/index.html` on that date; a value that no longer matches the code is a finding, not a typo. Every value below is either **measured** (with the
file it came from) or marked **proposed**. Nothing here is a taste claim without a reason attached.

Why it exists: hundreds of agents build the fleet's screens. A token set, a component list and a do/don't list are
the cheapest way to make their output consistent, and they are checkable in a review — unlike "make it look good".

## Tokens

The fleet's two own surfaces (hub dashboard `dashboard/index.html`, per-VM UI `vmui/index.html`) already use the
**same 13 tokens**, measured 2026-10-09: `--bg --fg --mut --card --line --soft --acc --acc-soft --ok --warn --bad
--r` in `:root`, with a full dark override in `@media(prefers-color-scheme:dark)`. Keep that shape: semantic
names, one light block, one dark block, `color-scheme: light dark` on `:root`.

| token | role | light (measured) | dark (measured) |
|---|---|---|---|
| `--bg` / `--fg` | page ground / primary text | `#f6f7f9` / `#16181d` (16.57:1) | `#0f1115` / `#e6e8ec` (15.40:1) |
| `--card` / `--line` | raised surface / hairline | `#fff` / `#e4e7ec` | `#171a20` / `#272b33` |
| `--soft` | inset/secondary surface | `#f2f4f7` | `#1e222a` |
| `--mut` | secondary text | `#667085` (4.64:1 on `--bg`, 4.97:1 on `--card`) | `#98a2b3` (7.34:1 / 6.77:1) |
| `--acc` / `--acc-soft` | action + its tint | `#2563eb` / `#e8efff` | `#6ea0ff` / `#1c2740` |
| `--ok` / `--warn` / `--bad` | state text | `#16a34a` / `#b45309` / `#dc2626` | `#4ade80` / `#fbbf24` / `#f87171` |
| `--r` | corner radius | `10px` | `10px` |

**Proposed additions (not in the code yet), because the measured values are too weak for the jobs they do:**
- `--focus` — a dedicated focus colour. Today there is **no `:focus-visible` rule at all** in `dashboard/index.html`
  or `vmui/index.html` (0 occurrences, 2026-10-09): keyboard focus is invisible, which is WCAG 2.4.7 and the
  single cheapest accessibility win the fleet has. Use the corpus's value (`--focus:#087cbe`, 3px ring,
  `outline-offset: 3px`) or `--acc` at 3px if you would rather not add a token.
- `--ok` used as TEXT on `--soft` measures **2.99:1** (light) — under the 4.5:1 needed for body text and even
  under 3:1 for large text. Either darken `--ok` for text use or keep `--ok` for fills/dots only.
- `--line` on `--bg` is **1.16:1** (light). Fine for a decorative hairline, NOT fine for the only boundary of an
  interactive control (WCAG 1.4.11 wants 3:1 for UI component boundaries): give inputs and toggles a
  `--control-line` equivalent (the corpus uses `#687985`).
- Spacing scale (proposed, 4px base): `4 8 12 16 24 32 48`; type scale (proposed): `12 13 14 16 20 24`. The
  dashboards use 14px body today and no spacing tokens at all — that is drift waiting to happen, not a finding
  on its own.

Use semantic tokens consistently, give `:focus-visible` a clear 3px ring, and define explicit `success/error/warning` tints for both light and dark color schemes.

## Components (what exists; use it, don't invent a fourth)

| component | current shape | rule |
|---|---|---|
| panel / card | `--card` on `--bg`, 1px `--line`, `--r` radius | one heading level (`h3` uppercase muted) per panel |
| tabs / nav | pill row on `--soft`, active = `--card` + `[aria-selected=true]` | the active tab must be conveyed by ARIA, not only colour |
| status pill / badge | `--ok/--warn/--bad` on a tint | text or shape as well as colour; never colour alone |
| table | `--line` row separators, `--mut` headers, tabular numerals for numbers | a table that needs horizontal scroll at 390px is a finding |
| long table | header pinned while the body scrolls (`.ftable`), `title` on every header, and a "what the columns mean" panel | a column whose meaning is only in the reader's memory is a finding — a sticky header inside a capped box needs `overscroll-behavior: contain`, or the page scrolls the header out from under the top bar |
| KPI tile | big number + muted label + unit | thousands separators; `--mut` for the label, not the number |
| drawer / dialog | right-side panel | needs `role="dialog"`, `aria-modal`, Escape to close, focus moved in and returned |
| empty state | one sentence + the next action | "No data" alone is never enough |
| loading state | text today | a skeleton for anything slower than ~300 ms, `aria-busy` on the region |
| error state | inline text, no retry in some panels | actionable message (what failed, what to try), no raw stack traces |

## States: the matrix every screen is reviewed against

Default · hover · `:focus-visible` · active/pressed · disabled · loading · empty · error · offline/stale ·
dark mode. A screen that has not been looked at in at least the italicised ones is unreviewed, whatever its
screenshots show.

## Do / don't

| do | don't | why |
|---|---|---|
| use a token (`--mut`, `--soft`) | hard-code `#667085` | one change repaints every surface; magic values rot |
| `light-dark()`/semantic tokens + `color-scheme` | a second stylesheet or an inverted filter | inverting breaks images, shadows and state colours |
| measure contrast and write the ratio in the bead | say "low contrast" | a ratio is checkable; an adjective is an argument |
| 3px `:focus-visible` ring with `outline-offset` | `outline: none` anywhere | keyboard users must see where they are |
| 24×24 px minimum target, 44×44 preferred | 16px icon buttons in a row | touch/motor access; WCAG 2.5.8 |
| `prefers-reduced-motion` around any animation | animation as the only feedback | motion sensitivity, and reduced-motion users must still get the signal |
| one primary action per screen, visibly first | twelve equally weighted buttons | a screen with no hierarchy has no answer to "what now?" |
| truncate with a fixed layout + `overflow-wrap: anywhere` | a long token blowing out the grid | real IDs and URLs are long; the layout must survive them |

## Reviewing against this file

A designer review (`roles/designer.md`) cites this file for every finding (`docs/house-style.md` §Tokens /
§States), with `file:line`, a screenshot, and a contrast ratio. When a landing contradicts this file, **one of the
two is wrong**: file the bead that says which, and update this file in the same branch as the change if the file
is the wrong one. A house style nobody updates is worse than none, because it makes stale advice look authoritative.
