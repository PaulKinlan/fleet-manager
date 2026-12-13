#!/usr/bin/env python3
"""Resolve a fast gate's declared producer verdict; migrate old cache records explicitly."""
import argparse
import fcntl
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

START = re.compile(r"^=== fleet-check gate started(?: |$)")
GOOD_COVERAGE = {"KNOWN", "PARTIAL", "NONE"}
CERTIFIED_SOURCES = {"producer-line", "producer-line-verified-by-retrospective-log",
                     "producer-manifest", "producer-manifest-verified-by-retrospective-log",
                     "producer-no-work-exempt", "producer-no-work-exempt-verified-by-retrospective-log"}


def contract_id(pass_re, no_work_re, manifest_re="", no_work_policy="unknown"):
    return hashlib.sha256(json.dumps([pass_re, no_work_re, manifest_re, no_work_policy], separators=(",", ":")).encode()).hexdigest()


def verify_log(path, pass_re, no_work_re, manifest_re="", no_work_policy="unknown"):
    result = {"state": "UNKNOWN", "verdict_log": path, "reason": ""}
    if not pass_re and not manifest_re:
        result["reason"] = "no producer verdict contract configured"
        return result
    try:
        if pass_re and manifest_re:
            raise ValueError("declare either a PASS line or a manifest, not both")
        if no_work_policy not in ("unknown", "pass") or (no_work_policy == "pass" and not no_work_re):
            raise ValueError("no-work policy must be unknown or pass, and pass requires CHECK_FAST_NO_WORK_RE")
        passed = re.compile(pass_re) if pass_re else None
        manifest = re.compile(manifest_re) if manifest_re else None
        no_work = re.compile(no_work_re) if no_work_re else None
        if (pass_re and not pass_re.startswith("^")) or (manifest_re and not manifest_re.startswith("^")) or (no_work_re and not no_work_re.startswith("^")):
            raise ValueError("producer verdict patterns must be line-anchored")
    except (re.error, ValueError) as exc:
        result["reason"] = f"invalid producer verdict contract: {exc}"
        return result
    found_start = False
    found_output = False
    found_no_work = False
    no_work_line = ""
    match = None
    last_line = ""
    final_newline = False
    try:
        # Stream even large suite logs; reset all evidence at EVERY start marker so a
        # preempted attempt's PASS cannot certify the final attempt.
        with open(path, "rb") as stream:
            for raw in stream:
                final_newline = raw.endswith(b"\n")
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                if START.match(line):
                    found_start = True
                    found_output = False
                    found_no_work = False
                    no_work_line = ""
                    match = None
                    last_line = ""
                    continue
                if not found_start:
                    continue
                found_output = True
                if line:
                    last_line = line
                if no_work and no_work.search(line):
                    found_no_work = True
                    no_work_line = line[:240]
                if passed and passed.search(line):
                    match = line[:240]
    except (OSError, TypeError) as exc:
        result["reason"] = f"producer log unreadable or missing: {exc}"
        return result
    if not final_newline:
        result["reason"] = "producer log empty or truncated (no final newline)"
    elif not found_start:
        result["reason"] = "producer log has no gate-started marker"
    elif not found_output:
        result["reason"] = "final gate attempt produced no output"
    elif found_no_work:
        if no_work_policy == "pass":
            result.update(state="PASS", producer_line=no_work_line, producer_kind="no-work-exempt",
                          pass_contract=contract_id(pass_re, no_work_re, manifest_re, no_work_policy))
        else:
            result["reason"] = "producer declared nothing to run in final attempt"
    elif manifest:
        # A manifest is a structured terminal receipt, not a line containing a
        # hopeful word. Its complete final line must match the repo declaration.
        fields = last_line.split()
        values = {}
        if fields and fields[0] == "GATE-COVERAGE-MANIFEST":
            for field in fields[1:]:
                key, sep, value = field.partition("=")
                if not sep or (not value and key != "changed") or key in values or not re.fullmatch(r"[a-z][a-z0-9_-]*", key):
                    values = {}
                    break
                values[key] = value
        # `ran` counts selected suites, not executed always-on steps: ran=0 is
        # valid. The repo's full-line regex defines the format; graph names the
        # coverage decision (INCOMPLETE is an escalation, not a failure), while
        # failed=0 is the producer's outcome. Neither SKIPPED nor NOT-RUN is a
        # manifest, and an arbitrary line containing PASS does not satisfy it.
        failed = values.get("failed", "")
        graph = values.get("graph", "")
        if not manifest.fullmatch(last_line) or not graph or not re.fullmatch(r"[0-9]+", failed):
            result["reason"] = "final line is not a well-formed declared manifest with graph and numeric failed outcome"
        elif int(failed) != 0:
            result["reason"] = f"producer manifest reports failed={failed}"
        else:
            result.update(state="PASS", producer_kind="manifest", producer_line=last_line[:240],
                          pass_contract=contract_id(pass_re, no_work_re, manifest_re, no_work_policy))
            if graph == "INCOMPLETE":
                result["escalation"] = "graph-incomplete"
    elif match is None:
        result["reason"] = "no declared producer PASS line in final gate attempt"
    else:
        result.update(state="PASS", producer_line=match, pass_contract=contract_id(pass_re, no_work_re, manifest_re, no_work_policy))
    return result


def verify_record(record, pass_re, no_work_re, manifest_re="", coverage_required=False, no_work_policy="unknown"):
    source = record.get("verdict_source")
    cited = record.get("verdict_log")
    path = record.get("log")
    # A claimed provenance log is load-bearing even when a later attempt left a
    # different, perfectly valid .log behind. Never serve a cached PASS from that
    # other log when the cited evidence has gone missing. This also covers the
    # undeclared/implied branch below, which otherwise never opens either log.
    if source in CERTIFIED_SOURCES and not cited:
        return {"state": "UNKNOWN", "verdict_log": cited,
                "reason": "certified producer verdict has no cited log"}
    if cited is not None:
        if not isinstance(cited, str) or not cited:
            return {"state": "UNKNOWN", "verdict_log": cited,
                    "reason": "cited producer log path is invalid"}
        try:
            with open(cited, "rb") as stream:
                stream.read(1)
        except OSError as exc:
            return {"state": "UNKNOWN", "verdict_log": cited,
                    "reason": f"cited producer log missing or unreadable: {exc}"}
        path = cited
    declared = bool(pass_re or manifest_re)
    if not declared and source not in CERTIFIED_SOURCES:
        # Phase A opt-in: undeclared repos keep their existing rc-derived PASS, visibly
        # labelled as implied rather than receiving a fabricated producer verdict.
        reason = "no producer contract declared"
        if not cited:
            try:
                with open(path, "rb") as stream:
                    stream.read(1)
            except (OSError, TypeError):
                reason += "; log-unavailable (summary-only record, no producer proof)"
        proof = {"state": "PASS", "verdict_log": path,
                 "verdict_source": "implied-from-rc-so-output", "reason": reason}
    else:
        proof = verify_log(path, pass_re, no_work_re, manifest_re, no_work_policy)
    coverage = record.get("coverage")
    # Absent coverage on a pre-policy record is an age signal, not a failed run.
    # Migration stamps this basis so its subsequent reads stay age-aware.
    legacy_absent = ("coverage" not in record and
                     (record.get("verdict_policy") is None or record.get("coverage_basis") == "legacy-absent"))
    if declared and coverage_required and proof.get("producer_kind") != "no-work-exempt" and not legacy_absent and (not isinstance(coverage, dict) or coverage.get("coverage") not in GOOD_COVERAGE):
        proof.update(state="UNKNOWN", reason="declared fast gate requires recognized coverage")
    elif source in CERTIFIED_SOURCES and not declared:
        proof.update(state="UNKNOWN", reason="previously declared producer contract is now absent")
    elif declared and source != "implied-from-rc-so-output" and record.get("verdict_policy") is not None and record.get("pass_contract") != contract_id(pass_re, no_work_re, manifest_re, no_work_policy):
        proof.update(state="UNKNOWN", reason="producer verdict contract changed since this run")
    if proof["state"] == "PASS" and declared:
        if proof.get("producer_kind") == "no-work-exempt":
            retrospective = "producer-no-work-exempt-verified-by-retrospective-log"
        elif proof.get("producer_kind") == "manifest":
            retrospective = "producer-manifest-verified-by-retrospective-log"
        else:
            retrospective = "producer-line-verified-by-retrospective-log"
        proof["verdict_source"] = source if source in CERTIFIED_SOURCES else retrospective
        if legacy_absent:
            proof["coverage_basis"] = "legacy-absent"
    return proof


def origin_identity(repo):
    try:
        url = subprocess.check_output(
            ["git", "-C", repo, "config", "--get", "remote.origin.url"],
            stderr=subprocess.DEVNULL, text=True, timeout=3).strip()
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None
    if url.endswith(".git"):
        url = url[:-4]
    match = re.fullmatch(r"(?:https://github(?:\.int\.exe\.xyz|\.com)/|git@github(?:\.int\.exe\.xyz|\.com):)([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)", url)
    return match.group(1).lower() if match else None


def git_common_dir(repo):
    try:
        return os.path.realpath(subprocess.check_output(
            ["git", "-C", repo, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            stderr=subprocess.DEVNULL, text=True, timeout=3).strip())
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None


def record_identity(record, reader_repo="", owner_git_dir=""):
    """Decision identity, not historical provenance: (matches, basis, refusal)."""
    if not reader_repo and not owner_git_dir:
        return True, "unscoped-test-or-preview", ""
    reader_id = origin_identity(reader_repo) if reader_repo else None
    if not reader_id and owner_git_dir:
        reader_id = origin_identity(os.path.dirname(owner_git_dir))
    stamped = record.get("producer_repo_id")
    if stamped is not None:
        # Never fall back to a live .repo when a stamped claim contradicts it.
        if not isinstance(stamped, str) or not re.fullmatch(r"[a-z0-9_.-]+/[a-z0-9_.-]+", stamped):
            return False, "stamped-origin", "invalid stamped producer repository identity"
        if not reader_id or stamped != reader_id:
            return False, "stamped-origin", "stamped producer repository differs from the reader"
        return True, "stamped-origin", ""
    repo = record.get("repo")
    if not isinstance(repo, str) or not os.path.isdir(repo):
        return False, "legacy-live-path", "legacy producer checkout missing; identity and independence unverified"
    producer_common = git_common_dir(repo)
    if producer_common is None:
        return False, "legacy-live-path", "legacy producer checkout is not a readable Git repository"
    reader_common = git_common_dir(reader_repo) if reader_repo else None
    if (reader_common and reader_common == producer_common) or (owner_git_dir and os.path.realpath(owner_git_dir) == producer_common):
        return True, "legacy-live-path", ""
    if reader_id and reader_id == origin_identity(repo):
        return True, "legacy-live-path", ""
    return False, "legacy-live-path", "legacy producer repository differs from the reader"


def belongs_to_owner(record, owner_git_dir):
    # Migration owns only its declaring repo. It never assigns an identity to
    # historical records it cannot verify, and never rewrites foreign records.
    if not owner_git_dir:
        return True  # preview only; --apply refuses without an owner
    return record_identity(record, owner_git_dir=owner_git_dir)[0]


def migrate(directory, pass_re, no_work_re, manifest_re, coverage_required, no_work_policy, owner_git_dir, apply):
    if apply and not owner_git_dir:
        raise SystemExit("refusing --apply without a declared repository owner")
    proposals = []
    skipped_foreign = 0
    for path in glob.glob(os.path.join(directory, "*.fast.json")):
        try:
            with open(path) as stream:
                record = json.load(stream)
        except (OSError, ValueError):
            continue
        if record.get("state") != "PASS" or record.get("verdict_source") in CERTIFIED_SOURCES:
            continue
        if not belongs_to_owner(record, owner_git_dir):
            skipped_foreign += 1
            continue
        proof = verify_record(record, pass_re, no_work_re, manifest_re, coverage_required, no_work_policy)
        proposals.append((path, proof))
    counts = {"examined": len(proposals), "keep_pass": sum(p["state"] == "PASS" for _, p in proposals),
              "demote_unknown": sum(p["state"] != "PASS" for _, p in proposals),
              "skipped_foreign_or_unattributed": skipped_foreign}
    # The entire preflight is printed before the first write. A concurrent change is rechecked under lock.
    print(json.dumps({"mode": "apply" if apply else "dry-run", **counts}, sort_keys=True), flush=True)
    if not apply:
        return
    changed = 0
    for path, _ in proposals:
        lock = path[:-len(".fast.json")] + ".lock"
        with open(lock, "a+") as lock_file:
            fcntl.flock(lock_file, fcntl.LOCK_EX)
            try:
                with open(path) as stream:
                    record = json.load(stream)
            except (OSError, ValueError):
                continue
            if record.get("state") != "PASS" or record.get("verdict_source") in CERTIFIED_SOURCES or not belongs_to_owner(record, owner_git_dir):
                continue
            proof = verify_record(record, pass_re, no_work_re, manifest_re, coverage_required, no_work_policy)
            record.update(state=proof["state"], verdict_policy=1,
                          verdict_source=proof.get("verdict_source", "unverified"),
                          verdict_log=proof.get("verdict_log"),
                          state_reason=proof.get("reason", ""))
            if proof["state"] == "PASS":
                record.update(pass_contract=proof["pass_contract"], producer_line=proof["producer_line"])
                if proof.get("coverage_basis") == "legacy-absent":
                    record["coverage_basis"] = "legacy-absent"
            fd, tmp = tempfile.mkstemp(prefix=".producer-verdict-", dir=directory)
            try:
                with os.fdopen(fd, "w") as stream:
                    json.dump(record, stream)
                    stream.write("\n")
                os.replace(tmp, path)
                changed += 1
            finally:
                if os.path.exists(tmp):
                    os.unlink(tmp)
    print(json.dumps({"written": changed}, sort_keys=True))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["log", "record", "migrate"])
    parser.add_argument("path")
    parser.add_argument("pass_re")
    parser.add_argument("no_work_re")
    parser.add_argument("manifest_re", nargs="?", default="")
    parser.add_argument("--no-work-policy", choices=["unknown", "pass"], default="unknown")
    parser.add_argument("--owner-git-dir", default="")
    parser.add_argument("--reader-repo", default="")
    parser.add_argument("--coverage-required", action="store_true")
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    if args.mode == "migrate":
        migrate(args.path, args.pass_re, args.no_work_re, args.manifest_re, args.coverage_required, args.no_work_policy, args.owner_git_dir, args.apply)
    elif args.mode == "log":
        print(json.dumps(verify_log(args.path, args.pass_re, args.no_work_re, args.manifest_re, args.no_work_policy)))
    else:
        try:
            with open(args.path) as stream:
                record = json.load(stream)
            matches, basis, refusal = record_identity(record, args.reader_repo, args.owner_git_dir)
            if not matches:
                print(json.dumps({"state": "UNKNOWN", "identity_basis": basis, "reason": refusal}))
            else:
                proof = verify_record(record, args.pass_re, args.no_work_re, args.manifest_re, args.coverage_required, args.no_work_policy)
                proof["identity_basis"] = basis
                print(json.dumps(proof))
        except (OSError, ValueError) as exc:
            print(json.dumps({"state": "UNKNOWN", "reason": f"invalid cached record: {exc}"}))


if __name__ == "__main__":
    main()
