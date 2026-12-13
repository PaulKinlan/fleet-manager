#!/usr/bin/env python3
"""Read-only gate log retention plan. No delete/apply path exists in this phase.

Records are durable; this census NEVER runs a gate, fetches a ref or mutates the
check store. An unresolved proof is a protected log, not an age-based candidate.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

LOG = re.compile(r"^(?P<key>.+)\.log(?:\.(?P<rotation>[1-9][0-9]*))?$")
RECORD = re.compile(r"^(?P<key>.+)\.json(?:\.[1-9][0-9]*)?$")
ACTIVE = {"RUNNING", "QUEUED", "WAITING"}


def git(repo, *args):
    try:
        proc = subprocess.run(["git", "-C", repo, *args], capture_output=True,
                              text=True, timeout=3, check=False)
        return proc.returncode, proc.stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return 2, ""


def main_ancestor(record, log_key, memo):
    expected_tree = log_key[:-len(".fast")] if log_key.endswith(".fast") else log_key
    if record.get("tree") != expected_tree:
        return "unknown-tree"
    repo, sha = record.get("repo"), record.get("sha")
    if not isinstance(repo, str) or not os.path.isdir(repo):
        return "unknown-repo"
    if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{7,64}", sha):
        return "unknown-sha"
    key = (repo, sha, expected_tree)
    if key in memo:
        return memo[key]
    rc, main = git(repo, "rev-parse", "--verify", "refs/remotes/origin/main^{commit}")
    if rc or not main:
        memo[key] = "unknown-ref"
        return memo[key]
    rc, commit = git(repo, "rev-parse", "--verify", f"{sha}^{{commit}}")
    if rc or not commit:
        memo[key] = "unknown-sha"
        return memo[key]
    rc, tree = git(repo, "rev-parse", "--verify", f"{commit}^{{tree}}")
    if rc or tree != expected_tree:
        memo[key] = "unknown-tree"
        return memo[key]
    rc, _ = git(repo, "merge-base", "--is-ancestor", commit, main)
    memo[key] = "main-ancestor" if rc == 0 else "superseded" if rc == 1 else "unknown-ref"
    return memo[key]


def locked(checks, key):
    lock = checks / f"{key}.lock"
    if not lock.exists():
        return False  # apply must create and acquire it, then re-evaluate everything
    try:
        fd = os.open(lock, os.O_RDONLY | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return False
        except BlockingIOError:
            return True
        finally:
            os.close(fd)
    except OSError:
        return True  # unknown lock identity/access is NOT a removal proof


def plan(checks, keep_days, idle_check):
    entries = list(checks.iterdir())
    records, cited, bad = {}, set(), False
    for path in entries:
        m = RECORD.fullmatch(path.name)
        if not m:
            continue
        if path.is_symlink():
            bad = True
            continue
        try:
            record = json.loads(path.read_text())
            if not isinstance(record, dict):
                raise ValueError("record is not an object")
            for field in ("log", "verdict_log", "prev_log"):
                value = record.get(field)
                if value is not None:
                    if not isinstance(value, str) or not os.path.isabs(value):
                        bad = True
                    else:
                        cited.add(os.path.normpath(value))
            if path.name == f"{m['key']}.json":
                records[m["key"]] = record
        except (OSError, ValueError):
            bad = True  # cannot prove what a corrupt record might have cited
    now = time.time()
    result = {"mode": "dry-run", "records": len(records), "rotated": 0,
              "would_remove": [], "protected": [], "unresolved_records": bad}
    memo = {}
    for path in sorted(entries):
        m = LOG.fullmatch(path.name)
        if not m:
            continue
        if m["rotation"]:
            result["rotated"] += 1
        reason = None
        if path.is_symlink():
            reason = "symlink"
        elif not path.is_file():
            reason = "unknown-entry"
        elif bad:
            reason = "unknown-provenance"
        else:
            try:
                old = now - path.stat().st_mtime > keep_days * 86400
            except OSError:
                old = False
                reason = "unknown-age"
            if reason is None and not old:
                reason = "recent"
            if reason is None and os.path.normpath(str(path)) in cited:
                reason = "cited"
            record = records.get(m["key"])
            if reason is None and record is None:
                reason = "unknown-record"
            if reason is None and record.get("state") in ACTIVE:
                reason = "active"
            if reason is None and record.get("state") not in {"PASS", "FAIL"}:
                reason = "unknown-state"
            if reason is None and locked(checks, m["key"]):
                reason = "active-lock"
            if reason is None:
                reason = main_ancestor(record, m["key"], memo)
            if reason == "superseded":
                try:
                    idle = subprocess.run([sys.executable, idle_check, str(path)],
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                          timeout=5, check=False)
                    reason = "candidate" if idle.returncode == 0 else "busy-or-uninspectable"
                except (OSError, subprocess.TimeoutExpired):
                    reason = "busy-or-uninspectable"
        if reason == "candidate":
            result["would_remove"].append(str(path))
        else:
            result["protected"].append({"path": str(path), "reason": reason})
    result["logs"] = result["rotated"] + sum(1 for p in entries if LOG.fullmatch(p.name) and not LOG.fullmatch(p.name)["rotation"])
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checks", type=Path, required=True)
    parser.add_argument("--keep-days", type=int, default=7)
    parser.add_argument("--dry-run", action="store_true", required=True)
    args = parser.parse_args()
    if args.keep_days < 1 or not args.checks.is_dir() or args.checks.is_symlink():
        parser.error("keep-days must be positive and checks must be a real directory")
    idle = str(Path(__file__).resolve().parent.parent / "bin" / "fleet-path-idle.py")
    print(json.dumps(plan(args.checks.resolve(), args.keep_days, idle), sort_keys=True))
