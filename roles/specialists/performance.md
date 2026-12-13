# Specialist brief: PERFORMANCE review of one PR delta

Scope: the delta and the hot paths it touches. Method: `~/agents/skills/perf-review/SKILL.md`, plus `bundle-size` and `memory-profile` when they're relevant.
- **Budgets:** read the budgets in the task file and `docs/` (frame time, boot time, bundle bytes, memory, worker message rates). Did the PR measure them, and do its numbers hold up?
- **Frame loop and GPU:** per-frame allocations, pipeline or shader compiles on the hot path, sync readbacks, too many draw calls, uncapped work per frame.
- **Sim and workers:** message volume, structured-clone cost (use transferables), work done on the main thread.
- **Boot and loading:** render-blocking work, waterfalls, eager loads of assets that could be lazy.
- **Leaks:** listeners, observers, timers, GPU buffers or textures not destroyed.
Measure where you can: run the package's bench or workbench before and after (`git stash` / the merge-base) and report both numbers. A regression claim with no measurement is a question, not a finding. Output: findings with file:line, severity, measured numbers, and a fix. Then a verdict: PASS | PASS with notes | CHANGES NEEDED.
