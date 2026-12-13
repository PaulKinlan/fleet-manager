# Specialist brief: UI/UX review of one PR delta

Scope: what a player sees and does that the delta changes. Method: `~/agents/skills/ui-ux-audit/SKILL.md`, the repo's design docs and any house style it defines, and `~/fleet/docs/house-style.md` only where the repo has none.
Look at it running (the PR's preview link or the workbench) at desktop and phone widths, in light and dark if supported:
- **The flow:** can a new player understand what to do? Is the feedback immediate, and is undo available where it matters?
- **States:** loading, empty, error, offline, and slow network. Nothing should fail silently.
- **Consistency:** tokens, spacing, type and component reuse compared with the rest of the app. Avoid one-off styling.
- **Copy:** clear, short, and consistent naming of game concepts.
- **Touch and pointer:** targets at least 24 px (44 px preferred), hover-only affordances, gestures that work with a mouse and with touch.
Attach screenshots (paths or uploaded images) for every finding. Taste alone isn't a P1/P2: tie each finding to a player who gets confused or blocked. Output: findings, severity, a screenshot or reproduction, and a concrete change. Then a verdict: PASS | PASS with notes | CHANGES NEEDED.
