#!/usr/bin/env python3
"""Add the fleet role prelude to machine-state hooks, never to tracked hooks.

Run AFTER `bd hooks install`: upstream owns the Beads marker/body, while the
fleet-owned prelude lives before that marker and sources one shared shell guard.
Tracked .beads/hooks copies are committed by their owning repository instead.
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile

MARKER = "# fleet hook role guard (shared shell source)"
PRELUDE = (
    f"{MARKER}\n"
    'if [ -r "$HOME/fleet/bin/fleet-hook-role-guard.sh" ]; then\n'
    '  . "$HOME/fleet/bin/fleet-hook-role-guard.sh"\n'
    "fi\n"
)
BEADS_MARKER = "# --- BEGIN BEADS INTEGRATION"
FLEET_MARKER = "# repo hook ("


def git(repo, *args):
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def install(repo, path):
    # A symlink may point into a tracked repo. Never write through or replace it.
    if path.is_symlink() or not path.is_file() or not os.access(path, os.X_OK):
        return
    content = path.read_text(encoding="utf-8", errors="replace")
    if BEADS_MARKER not in content and FLEET_MARKER not in content:
        return  # project/foreign hooks are not fleet-owned
    try:
        # Resolve the parent as well: core.hooksPath may be a symlink into a
        # tracked source directory, or point outside this repository entirely.
        rel = path.resolve().relative_to(repo)
    except ValueError:
        print(f"fleet hook role guard: external hook {path} is not ours; not modifying it", file=sys.stderr)
        return
    if git(repo, "ls-files", "--error-unmatch", "--", str(rel)).returncode == 0:
        if MARKER not in content:
            print(f"fleet hook role guard: tracked hook {path} needs a committed prelude; not modifying it", file=sys.stderr)
        return
    if MARKER in content:
        return
    lines = content.splitlines(keepends=True)
    insert_at = 1 if lines and lines[0].startswith("#!") else 0
    lines.insert(insert_at, PRELUDE)
    mode = path.stat().st_mode
    fd, tmp = tempfile.mkstemp(prefix=".fleet-hook-role-", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            out.writelines(lines)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: install-hook-role-guard.py <canonical-repo>")
    repo = Path(sys.argv[1]).resolve()
    active = git(repo, "rev-parse", "--git-path", "hooks")
    if active.returncode != 0:
        raise SystemExit("cannot determine active Git hooks path")
    active_dir = Path(active.stdout.strip())
    if not active_dir.is_absolute():
        active_dir = repo / active_dir
    for directory in dict.fromkeys((active_dir, repo / ".git" / "hooks")):
        if directory.is_dir():
            for path in directory.iterdir():
                install(repo, path)


if __name__ == "__main__":
    main()
