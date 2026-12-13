#!/usr/bin/env python3
"""Narrow, non-executing preflight for fleet-check (fleet-6y3q).

Detect only the observed bad install: a single-line ``bash <literal path>`` or
``sh <literal path>`` with a missing script, plus a missing path-like command
head. Flags, chains, pipes, redirections, newlines, other interpreters and
nonliteral paths proceed UNEVALUATED. This is not a shell parser. In particular
``echo x && bash tools/missing.sh`` is intentionally not caught. A runnable
foreign suite is also outside this guard; per-repo config is fleet-76ge.
"""
from __future__ import annotations

import os
from pathlib import Path
import shlex
import sys


def missing(command: str, root: Path) -> str | None:
    # Checking parts of a shell program caused both spurious refusals and false
    # assurance. The observed incident used one simple interpreter invocation.
    if "\n" in command or "\r" in command or any(c in command for c in ";&|<>"):
        return None
    try:
        words = shlex.split(command)
    except ValueError:
        return None  # ambiguous syntax is for the gate producer, not this guard
    if not words:
        return None
    head = words[0]
    if "$" in head or "`" in head or "*" in head or "?" in head:
        return None
    if "/" in head:
        target = Path(head) if os.path.isabs(head) else root / head
        if not target.exists():
            return head
        return None
    if len(words) == 2 and head in ("bash", "sh"):
        script = words[1]
        if script.startswith("-") or any(c in script for c in "$`*?{}~"):
            return None
        target = Path(script) if os.path.isabs(script) else root / script
        if not target.is_file():
            return script
    return None


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: check-command.py <repo-root> <selected-command>")
    error = missing(sys.argv[2], Path(sys.argv[1]))
    if error:
        print(f"fleet-check: refusing missing literal gate target: {error}", file=sys.stderr)
        sys.exit(2)
