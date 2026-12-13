#!/usr/bin/env bash
# skills.sh — fleet-wide agent skills (global, user-level: ~/.agents/skills, read by pi/codex/gemini; symlinked
# for Claude Code). Idempotent; re-run updates. Paul (2026-10-06): Modern Web Guidance everywhere.
set -uo pipefail
[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1
cd "$HOME"
add() { timeout 300 npx -y skills add "$1" -g -y --skill "$2" --agent pi claude-code codex gemini-cli >/dev/null 2>&1 \
  && echo "skill $2: installed/updated" || echo "skill $2: install FAILED"; }
add GoogleChrome/modern-web-guidance modern-web-guidance
