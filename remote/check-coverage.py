#!/usr/bin/env python3
# remote/check-coverage.py — extract test suites and unmapped changed files for fast gate coverage reporting
# Used by bin/fleet-check --fast to detect blindness in changed/affected test mappings (fleet-1n0z, fleet-cud4, fleet-xoey).
import sys
import re
import os
import subprocess
import json
import fnmatch
import ast

def resolve_module_file(module_name, current_file, repo_dir):
    parts = module_name.split(".")
    cur_dir = os.path.dirname(current_file)
    for base in (cur_dir, repo_dir):
        if not base:
            continue
        c1 = os.path.join(base, *parts) + ".py"
        if os.path.isfile(c1):
            return c1
        c2 = os.path.join(base, *parts, "__init__.py")
        if os.path.isfile(c2):
            return c2
    return None

def check_class_is_testcase(file_path, class_name, repo_dir=None, seen=None):
    if not os.path.exists(file_path):
        return False
    if seen is None:
        seen = set()
    key = (os.path.normpath(file_path), class_name)
    if key in seen:
        return False
    seen.add(key)

    try:
        with open(file_path, "r", errors="ignore") as f:
            content = f.read()
        tree = ast.parse(content, filename=file_path)
    except Exception:
        return False

    testcase_aliases = set()
    unittest_aliases = set()
    local_classes = {}
    external_base_origins = {}
    module_aliases = {}

    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom):
            if node.module == "unittest":
                for alias in node.names:
                    if alias.name == "TestCase":
                        testcase_aliases.add(alias.asname or alias.name)
            elif node.module:
                for alias in node.names:
                    external_base_origins[alias.asname or alias.name] = (node.module, alias.name)
                    module_aliases[alias.asname or alias.name] = f"{node.module}.{alias.name}"
        elif isinstance(node, ast.Import):
            for alias in node.names:
                if alias.name == "unittest":
                    unittest_aliases.add(alias.asname or alias.name)
                else:
                    module_aliases[alias.asname or alias.name.split(".")[-1]] = alias.name
                    module_aliases[alias.name] = alias.name
        elif isinstance(node, ast.ClassDef):
            local_classes[node.name] = node

    if class_name not in local_classes:
        return False

    cls_node = local_classes[class_name]
    for b in cls_node.bases:
        if isinstance(b, ast.Name):
            if b.id in testcase_aliases:
                return True
            if b.id in local_classes:
                if check_class_is_testcase(file_path, b.id, repo_dir, seen):
                    return True
            if b.id in external_base_origins and repo_dir:
                mod_name, orig_name = external_base_origins[b.id]
                mod_file = resolve_module_file(mod_name, file_path, repo_dir)
                if mod_file and check_class_is_testcase(mod_file, orig_name, repo_dir, seen):
                    return True
        elif isinstance(b, ast.Attribute):
            if isinstance(b.value, ast.Name):
                if b.value.id in unittest_aliases and b.attr == "TestCase":
                    return True
                if b.value.id in module_aliases and repo_dir:
                    target_mod = module_aliases[b.value.id]
                    mod_file = resolve_module_file(target_mod, file_path, repo_dir)
                    if mod_file and check_class_is_testcase(mod_file, b.attr, repo_dir, seen):
                        return True
    return False

def check_class_has_test_methods(file_path, class_name, repo_dir=None, seen=None):
    if seen is None:
        seen = set()
    key = (os.path.normpath(file_path), class_name)
    if key in seen:
        return (False, False)
    seen.add(key)

    try:
        with open(file_path, "r", errors="ignore") as f:
            content = f.read()
        tree = ast.parse(content, filename=file_path)
    except Exception:
        return (False, False)

    local_classes = {}
    external_base_origins = {}
    module_aliases = {}

    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom):
            if node.module:
                for alias in node.names:
                    external_base_origins[alias.asname or alias.name] = (node.module, alias.name)
                    module_aliases[alias.asname or alias.name] = f"{node.module}.{alias.name}"
        elif isinstance(node, ast.Import):
            for alias in node.names:
                module_aliases[alias.asname or alias.name.split(".")[-1]] = alias.name
                module_aliases[alias.name] = alias.name
        elif isinstance(node, ast.ClassDef):
            local_classes[node.name] = node

    if class_name not in local_classes:
        return (False, False)

    cls_node = local_classes[class_name]
    if any(isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)) and item.name.startswith("test") for item in cls_node.body):
        return (True, False)

    has_test_method = False
    has_unresolvable_base = False

    for b in cls_node.bases:
        if isinstance(b, ast.Name):
            if b.id in local_classes:
                sub_has, sub_unk = check_class_has_test_methods(file_path, b.id, repo_dir, seen)
                if sub_has:
                    has_test_method = True
                    break
                if sub_unk:
                    has_unresolvable_base = True
            elif b.id in external_base_origins and repo_dir:
                mod_name, orig_name = external_base_origins[b.id]
                mod_file = resolve_module_file(mod_name, file_path, repo_dir)
                if mod_file:
                    sub_has, sub_unk = check_class_has_test_methods(mod_file, orig_name, repo_dir, seen)
                    if sub_has:
                        has_test_method = True
                        break
                    if sub_unk:
                        has_unresolvable_base = True
                else:
                    has_unresolvable_base = True
            else:
                has_unresolvable_base = True
        elif isinstance(b, ast.Attribute):
            if isinstance(b.value, ast.Name):
                if b.value.id in module_aliases and repo_dir:
                    target_mod = module_aliases[b.value.id]
                    mod_file = resolve_module_file(target_mod, file_path, repo_dir)
                    if mod_file:
                        sub_has, sub_unk = check_class_has_test_methods(mod_file, b.attr, repo_dir, seen)
                        if sub_has:
                            has_test_method = True
                            break
                        if sub_unk:
                            has_unresolvable_base = True
                    else:
                        has_unresolvable_base = True
                elif b.attr != "TestCase":
                    has_unresolvable_base = True
            else:
                has_unresolvable_base = True

    return (has_test_method, has_unresolvable_base)

def inspect_testcase_inheritance(file_path, repo_dir=None):
    if not os.path.exists(file_path):
        return (False, False)
    try:
        with open(file_path, "r", errors="ignore") as f:
            content = f.read()
        tree = ast.parse(content, filename=file_path)
    except Exception:
        return (False, False)

    # Dynamic discovery override hook load_tests prevents static execution inference
    has_load_tests = any(
        isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)) and item.name == "load_tests"
        for item in tree.body
    )
    if has_load_tests:
        return (False, True)

    has_tc = False
    has_unknown = False

    for node in ast.walk(tree):
        if isinstance(node, ast.ClassDef):
            is_tc = check_class_is_testcase(file_path, node.name, repo_dir)
            if not is_tc:
                continue

            has_methods, has_unresolvable = check_class_has_test_methods(file_path, node.name, repo_dir)
            if has_methods:
                has_tc = True
            elif has_unresolvable:
                has_unknown = True

    return (has_tc, has_unknown)

def is_test_filename(filename):
    base = os.path.basename(filename)
    stem, _ = os.path.splitext(base)
    if stem in ("conftest", "helper", "helpers", "fixture", "fixtures", "setup", "utils", "common", "base"):
        return False
    return stem.startswith("test_") or stem.endswith("_test") or stem.endswith(".test") or stem.endswith(".spec")

def has_import_reference(content, stem):
    # Strip comments to prevent false matching on comments/prose
    content = re.sub(r'/\*.*?\*/', '', content, flags=re.DOTALL)
    content = re.sub(r'""".*?"""', '', content, flags=re.DOTALL)
    content = re.sub(r"'''.*?'''", '', content, flags=re.DOTALL)
    content = re.sub(r'`(?:\\.|[^`\\])*`', '', content, flags=re.DOTALL)
    content = re.sub(r'//.*', '', content)
    content = re.sub(r'#.*', '', content)

    # Patterns strictly bounded to import/require statements, anchored to statement start
    py_pattern = r'^\s*(?:import\s+[^;\n]*?\b' + re.escape(stem) + r'\b|from\s+[^;\n]*?\b' + re.escape(stem) + r'\b)'
    js_pattern = (
        r'^\s*import\b\s*(?:\{[^}]*?\b' + re.escape(stem) + r'\b[^}]*?\}|[a-zA-Z0-9_$]+|\*\s+as\s+[a-zA-Z0-9_$]+)?\s*from\s*["\'][^"\']*?\b' + re.escape(stem) + r'\b'
        r'|^\s*import\b\s*["\'][^"\']*?\b' + re.escape(stem) + r'\b'
        r'|^\s*(?:(?:export\s+)?(?:const|let|var)\s+[^=\n]+=\s*(?:await\s+)?)?import\s*\(\s*["\'][^"\']*?\b' + re.escape(stem) + r'\b'
        r'|^\s*(?:(?:export\s+)?(?:const|let|var)\s+[^=\n]+=\s*)?require\s*\(\s*["\'][^"\']*?\b' + re.escape(stem) + r'\b'
    )
    return bool(re.search(py_pattern, content, re.MULTILINE) or re.search(js_pattern, content, re.MULTILINE))

def extract_coverage(log_path, repo_dir, commit_sha, cmd_str=""):
    suites = set()
    explicit_unmapped = set()
    suites_indeterminate = False
    discovery_in_scope = set()
    is_quiet_discover = False
    runner_evidence = False   # a test runner reported executing something (fleet-agch)
    gate_unknown = False      # the gate emitted its explicit unknown-coverage marker (fleet-agch)
    gate_unknown_reason = ""
    coverage_source = "heuristic"
    manifest_certifiable = None

    # Derive execution strictly from runner execution evidence in log_path
    if log_path and os.path.exists(log_path):
        try:
            with open(log_path, "r", errors="replace") as f:
                log_content = f.read()
            # fleet-tooling: a gate log may carry colour; strip SGR sequences BEFORE any
            # pattern match, or every marker fails to match and a passing gate is reported as
            # having attributed nothing (all files unmapped, all suites omitted).
            log_content = re.sub(r"\x1b\[[0-9;:?]*[ -/]*[@-~]", "", log_content)

            # Check for fast-gate manifest: {JSON}
            # fleet-1v7aq: Where a manifest exists, the 'ran' set comes FROM THE MANIFEST ALONE
            # and nothing may be added to it from log text (fleet-gb78b). A suite places a changed
            # path ONLY when there is positive evidence it executed: absent executed, executed:0,
            # or pre-execution failure (certifiable:false) places nothing (fleet-4ssk3, fleet-q8uhn).
            m_manifest = None
            for line in log_content.splitlines():
                m = re.match(r"^fast-gate:\s*manifest:\s*(\{.*\})$", line)
                if m:
                    m_manifest = m

            # Unmapped and unknown markers (these always hold across all gates)
            for line in log_content.splitlines():
                m_unm = re.search(r"^fast-gate:\s*unmapped:\s*(.*)$", line)
                if m_unm:
                    for raw in m_unm.group(1).split():
                        item = raw.strip("\"',;()[]{}")
                        if item:
                            explicit_unmapped.add(item)
                m_unknown = re.search(r"^fast-gate:\s*unknown:\s*(.*)$", line)
                if m_unknown:
                    gate_unknown = True
                    gate_unknown_reason = m_unknown.group(1).strip() or "the gate marked coverage unknown"

            if m_manifest:
                coverage_source = "manifest"
                try:
                    mdata = json.loads(m_manifest.group(1))
                    executed = mdata.get("executed", None)
                    manifest_certifiable = mdata.get("certifiable", None)
                    # A suite places a changed path ONLY when there is positive evidence it executed.
                    # Absent executed count, executed <= 0, or unparseable counts place strictly nothing.
                    if not isinstance(executed, int) or executed <= 0:
                        raw_suites = []
                    elif mdata.get("executed_suites") is not None:
                        raw_suites = mdata["executed_suites"]
                    else:
                        skipped = set()
                        for m_skip in re.finditer(r"^fast-gate:\s*SKIP\s+(\S+)", log_content, re.MULTILINE):
                            skipped.add(m_skip.group(1))
                        raw_suites = [s for s in mdata.get("selected", []) if s not in skipped]
                        if len(raw_suites) > executed:
                            raw_suites = raw_suites[:executed]

                    for s in raw_suites:
                        if s:
                            suites.add(s)
                            if not s.startswith("tests/") and not s.endswith(".test.sh"):
                                suites.add(f"tests/{s}.test.sh")

                    if suites:
                        runner_evidence = True
                except Exception:
                    pass
            else:
                # No manifest present: fall back to gate-level markers or runner heuristics
                gate_suites = set()
                runner_suites = set()
                in_hub_suite = None

                for line in log_content.splitlines():
                    if line.startswith("fleet-check:"):
                        continue

                    m_hub_start = re.match(r"^==\s+(tests/\S+)$", line)
                    if m_hub_start:
                        if not in_hub_suite:
                            in_hub_suite = m_hub_start.group(1)
                            gate_suites.add(m_hub_start.group(1))
                        continue

                    m_hub_done = re.match(r"^--\s+(\S+)\s+finished in\s+\d+s$", line)
                    if m_hub_done:
                        if in_hub_suite:
                            gate_suites.add("tests/" + m_hub_done.group(1) + ".test.sh")
                            in_hub_suite = None
                        continue

                    # Outside any running hub suite, check fast-gate suite markers
                    if not in_hub_suite:
                        m_pass = re.search(r"^fast-gate:\s*(?:running|ran|passed|completed|failed):\s*(.*)$", line)
                        if m_pass:
                            runner_evidence = True
                            for raw in m_pass.group(1).split():
                                item = raw.strip("\"',;()[]{}")
                                if item and not item.startswith("-"):
                                    gate_suites.add(item)
                            continue

                        # Test runner output heuristics (only outside running hub suites)
                        m_deno = re.search(r"running\s+([1-9]\d*)\s+tests?\s+from\s+(?:\./)?([^\s:]+)", line)
                        if m_deno:
                            runner_evidence = True
                            runner_suites.add(m_deno.group(2))
                        m_jest = re.search(r"(?:PASS|FAIL|[✓✔ℹ✖])\s+([^\s:]+\.(?:test|spec)\.[a-z]+|[^\s:]*(?:/test_[^/\s:]+|/tests?/[^/\s:]+)\.[a-z]+)", line)
                        if m_jest:
                            runner_evidence = True
                            runner_suites.add(m_jest.group(1))
                        m_node = re.search(r"[✓✔ℹ✖]\s+.*?\((tests?/[^\)]+)\)", line)
                        if m_node:
                            runner_evidence = True
                            runner_suites.add(m_node.group(1))
                        m_pytest = re.search(r"([^\s:]+\.py)::[\w.:]+\s+(?:PASSED|FAILED)", line)
                        if m_pytest:
                            runner_evidence = True
                            runner_suites.add(m_pytest.group(1))
                        m_py = re.search(r"\(([a-zA-Z0-9_.]*test[a-zA-Z0-9_.]*)\)\s+\.\.\.\s+(?:ok|FAIL|ERROR)", line)
                        if m_py:
                            target = m_py.group(1)
                            parts = target.split(".")
                            mod_parts = []
                            for p in parts:
                                if p and p[0].isupper():
                                    break
                                mod_parts.append(p)
                            mod = ".".join(mod_parts) if mod_parts else target
                            runner_evidence = True
                            runner_suites.add(mod)

                # Quiet unittest support (fleet-xoey, fleet-sisk): Ran X tests in ... OK/FAILED (must be positive test count)
                m_ran = re.search(r"Ran\s+([1-9]\d*)\s+tests?\s+in[^\n]+\n\s*(?:OK|FAILED)", log_content)
                if m_ran:
                    runner_evidence = True
                    if cmd_str and re.search(r"\bunittest\b.*?\bdiscover\b", cmd_str):
                        # Quiet unittest discovery: report discovery coverage as indeterminate if no per-suite runner logs
                        if not (gate_suites or runner_suites):
                            is_quiet_discover = True
                            suites_indeterminate = True

                        # Extract failed import modules to exclude from discovery_in_scope
                        failed_modules = set()
                        for m in re.finditer(r"(?:Failed to import test module:\s*([a-zA-Z0-9_.]+)|ERROR:\s*([a-zA-Z0-9_.]+)\s+\(unittest\.loader\._FailedTest)", log_content):
                            mod = m.group(1) or m.group(2)
                            if mod:
                                failed_modules.add(mod)
                                failed_modules.add(mod.split(".")[-1])

                        m_s = re.search(r'-s\s+["\']?([^"\'\s]+)', cmd_str)
                        start_dir = m_s.group(1).strip('"\'') if m_s else "."
                        start_dirs = [start_dir]

                        m_p = re.search(r'-p\s+["\']?([^"\'\s]+)', cmd_str)
                        pattern = m_p.group(1).strip('"\'') if m_p else "test*.py"

                        skip_dirs = {"node_modules", ".git", "__pycache__", ".venv", "venv", "dist", "build"}
                        for s_dir in start_dirs:
                            full_sdir = os.path.join(repo_dir, s_dir) if repo_dir else s_dir
                            if os.path.isdir(full_sdir):
                                for root, dirs, files in os.walk(full_sdir):
                                    dirs[:] = [d for d in dirs if not d.startswith(".") and d not in skip_dirs and os.path.isfile(os.path.join(root, d, "__init__.py"))]
                                    for f in files:
                                        if f.endswith(".py") and fnmatch.fnmatch(f, pattern):
                                            f_stem = os.path.splitext(f)[0]
                                            if f in failed_modules or f_stem in failed_modules:
                                                # Test module failed to import; exclude from discovery_in_scope
                                                continue
                                            full_f = os.path.join(root, f)
                                            has_tc, has_unknown = inspect_testcase_inheritance(full_f, repo_dir)
                                            if has_tc:
                                                rel_path = os.path.relpath(full_f, repo_dir) if repo_dir else full_f
                                                discovery_in_scope.add(rel_path)
                                            elif has_unknown:
                                                # Leave execution indeterminate rather than marking covered
                                                suites_indeterminate = True

                        if is_quiet_discover and not discovery_in_scope:
                            suites_indeterminate = True
                    elif cmd_str:
                        m_cmd = re.search(r"(?:python3?|unittest)(?:\s+-[a-zA-Z0-9_-]+)*\s+(?:-m\s+unittest(?:\s+-[a-zA-Z0-9_-]+)*\s+)?([a-zA-Z0-9_./\s-]+)", cmd_str)
                        if m_cmd:
                            subcommands = {"discover", "run", "test", "python", "python3", "unittest"}
                            for token in m_cmd.group(1).split():
                                if not token.startswith("-") and token not in subcommands:
                                    runner_suites.add(token)

                # A runner that reports executing ZERO tests is still EVIDENCE THAT THE RUN HAPPENED: it says
                # the harness ran and selected nothing. Without this, a zero-test discovery run is
                # indistinguishable from a log carrying no information at all, and the UNKNOWN state below
                # would refuse to report a changed file as uncovered when the run had in fact told us it
                # covered nothing (fleet-gate-check 14ao, caught by the integration suite). Evidence of an
                # EMPTY run is still evidence, and the honest report for it is "not covered", not "unknown".
                # (m_ran above deliberately requires a positive count, so zero needed its own marker.)
                if re.search(r"Ran\s+0\s+tests?\s+in[^\n]+", log_content):
                    runner_evidence = True

                # fleet-1v7aq: In the absence of a manifest, gate suite markers take precedence over runner heuristics.
                if gate_suites:
                    suites = gate_suites
                    coverage_source = "gate-markers"
                    runner_evidence = True
                else:
                    suites = runner_suites
                    coverage_source = "heuristic"

                # Pytest quiet summary (e.g. 1 passed in 0.05s - must be positive count)
                m_pytest_summary = re.search(r"([1-9]\d*)\s+passed(?:\s*,\s*\d+\s+warning)?\s+in\s+[\d.]+s", log_content)
                if m_pytest_summary and not suites:
                    suites_indeterminate = True

            # Pytest quiet summary (e.g. 1 passed in 0.05s - must be positive count)
            m_pytest_summary = re.search(r"([1-9]\d*)\s+passed(?:\s*,\s*\d+\s+warning)?\s+in\s+[\d.]+s", log_content)
            if m_pytest_summary and not suites:
                suites_indeterminate = True

        except Exception:
            pass

    suites_list = sorted(list(suites))

    # Get changed files from git
    changed_files = []
    if os.path.isdir(repo_dir) and commit_sha:
        found_base = False
        try:
            commit_sha_full = subprocess.check_output(
                ["git", "-C", repo_dir, "rev-parse", commit_sha],
                stderr=subprocess.DEVNULL, text=True
            ).strip()
            base_ref = ""
            for b in ("origin/main", "main"):
                try:
                    out = subprocess.check_output(
                        ["git", "-C", repo_dir, "merge-base", b, commit_sha_full],
                        stderr=subprocess.DEVNULL, text=True
                    ).strip()
                    if out:
                        base_ref = out
                        break
                except Exception:
                    pass
            if base_ref and base_ref != commit_sha_full:
                found_base = True
                out = subprocess.check_output(
                    ["git", "-C", repo_dir, "diff", "--name-only", f"{base_ref}...{commit_sha_full}"],
                    stderr=subprocess.DEVNULL, text=True
                )
                changed_files = [l.strip() for l in out.splitlines() if l.strip()]
            elif base_ref and base_ref == commit_sha_full:
                # Commit is already merged into base; valid empty branch diff
                found_base = True
                changed_files = []

            # Only fall back to single-commit diff when no base branch ref was determinable
            if not found_base:
                out = subprocess.check_output(
                    ["git", "-C", repo_dir, "diff-tree", "--root", "--no-commit-id", "--name-only", "-r", "-m", commit_sha_full],
                    stderr=subprocess.DEVNULL, text=True
                )
                changed_files = [l.strip() for l in out.splitlines() if l.strip()]
        except Exception:
            pass

    # fleet-agch: WHEN COVERAGE CANNOT BE DETERMINED, SAY SO - do not imply zero. A gate that never
    # reached its harness, or that decided there was nothing to run, leaves no suite evidence in its log;
    # publishing the changed files as "unmapped" then asserts something the log never said, and it is the
    # confident-nonsense failure mode a reader cannot detect without reconstructing the log. Coverage is
    # KNOWN only with positive evidence of what ran (a gate marker, runner output, or the gate's own
    # unmapped marker); otherwise it is UNKNOWN and the changed files are reported as NOT DEMONSTRATED.
    coverage_state = "KNOWN"
    unknown_reason = ""
    partial_reason = ""
    if gate_unknown:
        coverage_state = "UNKNOWN"
        unknown_reason = gate_unknown_reason or "the gate marked coverage unknown"
    elif changed_files and not suites and not explicit_unmapped and not suites_indeterminate and not runner_evidence:
        coverage_state = "UNKNOWN"
        unknown_reason = ("the gate log names no executed suite (no fast-gate marker and no runner evidence): "
                          "coverage cannot be determined from this run")
    elif not changed_files:
        coverage_state = "NONE"
        unknown_reason = "no changed files to cover"

    code_exts = {".py", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".rs", ".go", ".c", ".cpp", ".sh"}
    exempt_prefixes = ("docs/", ".fleet/", ".beads/", ".github/", "systemd/")
    exempt_exts = {".md", ".json", ".yml", ".yaml", ".toml", ".conf", ".lock", ".txt", ".png", ".jpg", ".svg"}

    m_s = re.search(r'-s\s+["\']?([^"\'\s]+)', cmd_str) if cmd_str else None
    discovery_start_dir = m_s.group(1).strip('"\'') if m_s else ""

    def are_extensions_compatible(ext1, ext2):
        js_ts = {".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs"}
        c_cpp = {".c", ".cpp", ".cc", ".h", ".hpp"}
        if ext1 in js_ts and ext2 in js_ts:
            return True
        if ext1 in c_cpp and ext2 in c_cpp:
            return True
        return ext1 == ext2

    # Helper: check if a candidate test suite is executed in suites_list
    def is_suite_executed(candidate_path):
        if is_quiet_discover:
            cand_norm = os.path.normpath(candidate_path)
            for d in discovery_in_scope:
                if cand_norm == os.path.normpath(d):
                    return True

        c_norm = os.path.normpath(candidate_path)
        c_base = os.path.basename(candidate_path)
        c_stem = os.path.splitext(c_base)[0]
        _, c_ext = os.path.splitext(candidate_path)
        c_mod = candidate_path.replace("/", ".").replace("\\", ".")
        for ext in code_exts:
            if c_mod.endswith(ext):
                c_mod = c_mod[:-len(ext)]

        for s in suites_list:
            s_norm = os.path.normpath(s)
            s_ext = ""
            for ext in code_exts:
                if s.endswith(ext):
                    s_ext = ext
                    break

            # Extension compatibility:
            # If suite specifies a known file extension, candidate must have the same extension
            if s_ext and s_ext != c_ext:
                continue
            # If suite specifies NO file extension (e.g. python module name test_findings or tests.test_findings),
            # only match Python candidate files (.py)
            if not s_ext and c_ext != ".py":
                continue

            # 1. Path match: when s specifies a path with directory components
            if os.path.dirname(s_norm):
                if c_norm == s_norm or c_norm.endswith(os.sep + s_norm):
                    return True
                continue
            # 2. Dotted module match: when s specifies dotted module name
            if "." in s and not s_ext:
                if c_mod == s or c_mod.endswith(f".{s}"):
                    return True
                continue
            # 3. Bare stem / module: match by stem
            # fleet-hlfy: '-' and '_' compare as equal separators - scripts/fast-check.ts is conventionally
            # tested by tests/fast_check_test.ts, and the bare-stem log form can spell it either way
            if s == c_stem or s == c_base or s.replace("-", "_") == c_stem.replace("-", "_"):
                if discovery_start_dir:
                    if c_norm.startswith(os.path.normpath(discovery_start_dir) + os.sep) or c_norm == os.path.normpath(discovery_start_dir):
                        return True
                    continue
                # A bare module or stem without directory components only targets root-level tests
                if os.path.dirname(c_norm) == "":
                    return True
                continue
        return False

    # Helper: discover candidate test files covering a changed source file (independent oracle, fleet-cud4)
    def find_candidate_tests_for_file(file_path):
        base = os.path.basename(file_path)
        stem = os.path.splitext(base)[0]
        pkg_dir = os.path.basename(os.path.dirname(file_path))
        target_stem = pkg_dir if base == "__init__.py" and pkg_dir else stem
        _, src_ext = os.path.splitext(file_path)
        candidates = set()
        skip_dirs = {"node_modules", "dist", "build", "target", "vendor"}

        # Independent coverage/contract mapping check (fleet-1n0z mode b, lessons.md:1741-1748)
        contract_files = [
            os.path.join(repo_dir, ".fleet", "coverage-contract.json"),
            os.path.join(repo_dir, ".fleet", "coverage-mapping.json"),
            os.path.join(repo_dir, ".fleet", "contracts.json"),
            os.path.join(repo_dir, "tests", "contracts.json"),
            os.path.join(repo_dir, "tests", "coverage-contract.json"),
        ]
        for cf in contract_files:
            if os.path.isfile(cf):
                try:
                    with open(cf, "r", errors="ignore") as cfp:
                        cdata = json.load(cfp)
                    if isinstance(cdata, dict):
                        norm_fp = os.path.normpath(file_path)
                        for pattern, required_suites in cdata.items():
                            norm_pat = os.path.normpath(pattern)
                            if (norm_fp == norm_pat or 
                                norm_fp.endswith(os.sep + norm_pat) or 
                                fnmatch.fnmatch(norm_fp, pattern) or 
                                fnmatch.fnmatch(os.path.basename(file_path), pattern) or
                                stem == pattern):
                                if isinstance(required_suites, list):
                                    for req in required_suites:
                                        candidates.add(os.path.normpath(req))
                                elif isinstance(required_suites, str):
                                    candidates.add(os.path.normpath(required_suites))
                except Exception:
                    pass

        for root, dirs, files in os.walk(repo_dir):
            dirs[:] = [d for d in dirs if not d.startswith(".") and d not in skip_dirs]
            for f in files:
                _, ext = os.path.splitext(f)
                if ext not in code_exts:
                    continue
                if not is_test_filename(f):
                    continue
                rel = os.path.relpath(os.path.join(root, f), repo_dir)
                # Exclude the source file itself
                if os.path.normpath(rel) == os.path.normpath(file_path):
                    continue

                f_stem = os.path.splitext(f)[0]
                f_core = re.sub(r"\.(?:test|spec)$", "", f_stem)
                valid_stems = {target_stem, f"test_{target_stem}", f"{target_stem}_test", f"{target_stem}.test", f"{target_stem}.spec"}
                if stem != target_stem:
                    valid_stems.update({stem, f"test_{stem}", f"{stem}_test", f"{stem}.test", f"{stem}.spec"})
                # fleet-hlfy: hyphen and underscore are the same separator by convention - a hyphenated
                # source (fast-check.ts) is tested by an underscored test (fast_check_test.ts), and the
                # stem sets above never equated them. Normalized comparison only; identity for stems
                # without hyphens, so non-hyphenated repos behave exactly as before.
                valid_stems_norm = {v.replace("-", "_") for v in valid_stems}
                if ((f_stem in valid_stems or f_core in valid_stems
                     or f_stem.replace("-", "_") in valid_stems_norm
                     or f_core.replace("-", "_") in valid_stems_norm)) and are_extensions_compatible(src_ext, ext):
                    candidates.add(rel)
                    continue

                # Candidate by import/require reference (language compatible)
                if are_extensions_compatible(src_ext, ext):
                    if base == "__init__.py":
                        try:
                            with open(os.path.join(root, f), "r", errors="ignore") as fp:
                                content = fp.read()
                            tree = ast.parse(content)
                            pkg_full_dir = os.path.join(repo_dir, os.path.dirname(file_path)) if repo_dir else os.path.dirname(file_path)
                            has_pkg_import = False
                            for node in ast.walk(tree):
                                if isinstance(node, ast.Import):
                                    for alias in node.names:
                                        if alias.name == target_stem:
                                            has_pkg_import = True
                                            break
                                elif isinstance(node, ast.ImportFrom):
                                    if node.module == target_stem:
                                        for alias in node.names:
                                            submod_path = os.path.join(pkg_full_dir, f"{alias.name}.py")
                                            submod_dir = os.path.join(pkg_full_dir, alias.name)
                                            if not os.path.isfile(submod_path) and not os.path.isdir(submod_dir):
                                                has_pkg_import = True
                                                break
                                if has_pkg_import:
                                    break
                            if has_pkg_import:
                                candidates.add(rel)
                        except Exception:
                            pass
                    elif len(stem) >= 4:
                        try:
                            with open(os.path.join(root, f), "r", errors="ignore") as fp:
                                content = fp.read()
                                if has_import_reference(content, stem):
                                    candidates.add(rel)
                        except Exception:
                            pass

                # Check explicit subprocess/CLI execution within invocation arguments, independent of stem length
                try:
                    with open(os.path.join(root, f), "r", errors="ignore") as fp:
                        content = fp.read()
                    cleaned = re.sub(r'/\*.*?\*/', '', content, flags=re.DOTALL)
                    cleaned = re.sub(r'""".*?"""', '', cleaned, flags=re.DOTALL)
                    cleaned = re.sub(r"'''.*?'''", '', cleaned, flags=re.DOTALL)
                    cleaned = re.sub(r'`(?:\\.|[^`\\])*`', '', cleaned, flags=re.DOTALL)
                    cleaned = re.sub(r'//.*', '', cleaned)
                    cleaned = re.sub(r'#.*', '', cleaned)
                    subp_pattern = (
                        r'(?:subprocess|Popen|exec|spawn|run|fork|call|check_output|system)\s*\([^)]*?'
                        r'(?:' + re.escape(file_path) + r'|' + re.escape(base) + r'|\b' + re.escape(stem) + r'(?:\.[a-z]+)?\b)'
                    )
                    if re.search(subp_pattern, cleaned, re.DOTALL):
                        candidates.add(rel)
                except Exception:
                    pass
        return sorted(list(candidates))

    unmapped = list(explicit_unmapped)
    omitted_suites = set()
    partially_placed = []

    for f in (changed_files if coverage_state == "KNOWN" else []):
        if f in unmapped or f.startswith(exempt_prefixes):
            continue
        _, ext = os.path.splitext(f)
        if ext in exempt_exts or ext not in code_exts:
            continue

        base = os.path.basename(f)
        stem = os.path.splitext(base)[0]
        if stem == "conftest":
            continue
        if base == "__init__.py":
            # Exempt empty package markers (whitespace, comments, or docstrings only)
            # Assess non-empty package initializers containing real code as source files
            full_init_path = os.path.join(repo_dir, f) if repo_dir else f
            is_empty_marker = True
            if os.path.isfile(full_init_path):
                try:
                    with open(full_init_path, "r", errors="ignore") as fp:
                        content = fp.read()
                        no_comments = re.sub(r'#.*', '', content)
                        no_docstrings = re.sub(r'""".*?"""|\'\'\'.*?\'\'\'', '', no_comments, flags=re.DOTALL)
                        if no_docstrings.strip():
                            is_empty_marker = False
                except Exception:
                    pass
            if is_empty_marker:
                continue

        # Test files covering themselves if executed
        # Apply helper exclusion to changed test-file classification (fleet-sisk, P2 finding)
        if is_test_filename(f):
            if not is_suite_executed(f):
                unmapped.append(f)
            continue

        # Source files: query candidate test files (independent oracle for mode (b) partial mapping)
        candidate_tests = find_candidate_tests_for_file(f) if os.path.isdir(repo_dir) else []
        if candidate_tests:
            executed_c = [c for c in candidate_tests if is_suite_executed(c)]
            omitted_c = [c for c in candidate_tests if not is_suite_executed(c)]
            if omitted_c and executed_c:
                # Mode (b) PARTIAL mapping: some candidate suites ran and some did not - the path IS placed, by
                # the suites that ran, and it is not unmapped. fleet-rfny2 (audio-feed dp30, pinned by
                # fast_check_test.ts:1503): unmapped means the path was not placed at all, and this is the
                # different state of being only partly placed. Reporting it as unmapped inflated "N unmapped
                # changed file(s)", a headline on every gate of every project, so every lane, reviewer and
                # landing summary quoted a count that over-stated unattributed files. The suites that did not
                # run stay in the omitted list, and the path makes the run PARTIAL by name below.
                partially_placed.append(f)
                for om in omitted_c:
                    omitted_suites.add(om)
            elif not executed_c:
                # NOTHING that covers this path ran, so it is not placed at all: a run that selected nothing
                # for a path that has candidates is evidence of no coverage, not silence (fleet-84wna case
                # 6f: a zero-test run must still flag the changed file, and it must stay unmapped rather
                # than become UNKNOWN). The candidate that should have run is named as omitted.
                unmapped.append(f)
                for om in omitted_c:
                    omitted_suites.add(om)
        else:
            # Fall back to standard naming correspondence against executed suites
            pkg_dir = os.path.basename(os.path.dirname(f))
            target_stem = pkg_dir if base == "__init__.py" and pkg_dir else stem
            valid_test_names = {
                target_stem,
                f"test_{target_stem}",
                f"{target_stem}_test",
                f"{target_stem}.test",
                f"{target_stem}.spec"
            }
            if stem != target_stem:
                valid_test_names.update({
                    stem,
                    f"test_{stem}",
                    f"{stem}_test",
                    f"{stem}.test",
                    f"{stem}.spec"
                })
            # fleet-hlfy: same separator normalization as the candidate oracle - hyphenated source,
            # underscored test
            valid_test_names_norm = {v.replace("-", "_") for v in valid_test_names}
            covered = False
            for s in suites_list:
                s_base = os.path.basename(s) if ("/" in s or "." in s) else s
                s_stem, s_ext = os.path.splitext(s_base)
                if not s_ext:
                    s_stem = s_base
                s_core = re.sub(r"\.(?:test|spec)$", "", s_stem)
                if s_ext and not are_extensions_compatible(ext, s_ext):
                    continue
                if not s_ext and ext != ".py":
                    continue
                if (s_stem in valid_test_names or s_core in valid_test_names or s_base in valid_test_names
                        or s_stem.replace("-", "_") in valid_test_names_norm
                        or s_core.replace("-", "_") in valid_test_names_norm):
                    covered = True
                    break
            if not covered:
                unmapped.append(f)

    unmapped = sorted(list(set(unmapped)))
    omitted_list = sorted(list(omitted_suites))
    partially_placed = sorted(list(set(partially_placed)))

    if coverage_state == "UNKNOWN":
        # An absence of evidence must not be reported as a zero: keep the changed list for context in the
        # note, but publish no unmapped list, and mark the run non-conclusive for coverage.
        unmapped = []
        omitted_list = []
        suites_indeterminate = True
    elif unmapped or partially_placed:
        # fleet-84wna: a record may not claim coverage=KNOWN while carrying a non-empty unmapped list. KNOWN is the
        # field a reviewer reads to decide whether to reproduce a change, so "KNOWN with a footnote" tells them the
        # work was covered when this very record says it was not - a claim about an object that is not derived from
        # the object. The pair 6f/6g in tests/check-coverage.test.sh asserted both halves in two consecutive lines.
        # The run happened (so this is not UNKNOWN) and some changed paths were not placed (so it is not KNOWN):
        # PARTIAL is the honest word. The names, not just the count, are in the reason and in the lists the caller
        # prints. fleet-rfny2: both states are named, because a partially placed path used to be reported here as
        # unmapped and must not become unmentioned just because it is no longer called the wrong thing.
        coverage_state = "PARTIAL"
        parts = []
        if unmapped:
            parts.append("%d changed path(s) were not placed by any executed suite: %s"
                         % (len(unmapped), ", ".join(unmapped[:8])))
        if partially_placed:
            parts.append("%d changed path(s) are only partially placed (candidate suites exist but did not "
                         "run): %s" % (len(partially_placed), ", ".join(partially_placed[:8])))
        partial_reason = "; ".join(parts)

    # If the manifest explicitly marked certifiable: false, the gate certified that it cannot certify
    # this run (e.g. pre-execution refusal, check-map error, skipped suite, or gate failure).
    # Coverage must never be reported as KNOWN when the manifest is certifiable: false (fleet-q8uhn).
    if manifest_certifiable is False and coverage_state == "KNOWN":
        coverage_state = "PARTIAL"
        if not partial_reason:
            partial_reason = "the gate manifest marked certifiable false"

    return {
        "suites": suites_list,
        "unmapped": unmapped,
        "omitted": omitted_list,
        "changed": changed_files,
        "indeterminate": suites_indeterminate,
        "coverage": coverage_state,
        "unknown_reason": unknown_reason,
        "partial_reason": partial_reason,
        "coverage_source": coverage_source
    }

if __name__ == "__main__":
    log_arg = sys.argv[1] if len(sys.argv) > 1 else ""
    dir_arg = sys.argv[2] if len(sys.argv) > 2 else ""
    sha_arg = sys.argv[3] if len(sys.argv) > 3 else ""
    cmd_arg = sys.argv[4] if len(sys.argv) > 4 else ""
    cov = extract_coverage(log_arg, dir_arg, sha_arg, cmd_arg)
    print(json.dumps(cov))
