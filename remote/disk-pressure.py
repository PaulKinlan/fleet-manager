#!/usr/bin/env python3
"""Fleet project maintenance. Read-only unless --apply; never remove a checkout."""
import datetime, fcntl, json, math, os, re, shutil, subprocess, sys, time
from pathlib import Path

home = Path.home()
state = home / '.fleet'
lanes = state / 'lanes'
root = home / 'worktrees'


def usage():
    s = os.statvfs(home)
    used = s.f_blocks - s.f_bfree
    return math.ceil(100 * used / (used + s.f_bavail)), s.f_bavail * s.f_frsize


def git(path, *args):
    return subprocess.check_output(['git', '--no-optional-locks', '-C', path, *args], text=True, timeout=15).strip()


def generated(w, name):
    path = w / name
    return (path.is_dir() and path.resolve() == path and not path.is_mount()
            and not git(w, 'ls-files', '--', name)
            and subprocess.run(['git', '-C', w, 'check-ignore', '-q', '--', name + '/']).returncode == 0)


# Only this read-only probe is elevated. Never run the cleaner as root.
PROBE = """
import os, sys
prefix = sys.argv[1] + '/'
for pid in os.listdir('/proc'):
    if not pid.isdecimal():
        continue
    base = '/proc/' + pid + '/'
    try:
        for entry in ['cwd', 'exe'] + ['fd/' + x for x in os.listdir(base+'fd')]:
            try:
                if (os.readlink(base+entry) + '/').startswith(prefix):
                    print('busy')
                    sys.exit(0)
            except FileNotFoundError:
                continue
    except (FileNotFoundError, ProcessLookupError):
        continue
print('idle')
"""


def busy(w, lane):
    if not lanes.is_dir() or any((lanes / (lane + ext)).exists() for ext in ('.conf', '.sock')):
        return True
    if any(str(w) in f.read_text() for f in lanes.glob('*.conf')):
        return True
    return subprocess.check_output(['/usr/bin/sudo', '-n', '/usr/bin/python3',
                                    '-I', '-S', '-c', PROBE, w], timeout=10) != b'idle\n'


def trim_cache(repo, pct, apply):
    if not generated(repo, '.turbo/cache'):
        return
    groups = {}
    for f in (repo / '.turbo/cache').iterdir():
        m = re.fullmatch(r'([a-f0-9]{16})(?:\.tar\.zst|-(?:manifest|meta)\.json)', f.name)
        if m and not f.is_symlink() and f.is_file():
            groups.setdefault(m[1], []).append(f)
    total = sum(f.stat().st_size for group in groups.values() for f in group)
    limit = (256 if pct >= 80 else 1024 if pct >= 70 else 2048) << 20
    for group in sorted(groups.values(), key=lambda g: max(f.stat().st_mtime for f in g)):
        if total <= limit or any(f.stat().st_mtime > time.time()-1800 for f in group):
            break
        for f in group:
            total -= f.stat().st_size
            if apply:
                f.unlink(missing_ok=True)


def sweep(repo, pct, apply):
    trim_cache(repo, pct, apply)
    if pct < 70 or not lanes.is_dir():
        return
    cutoff = time.time() - (2 if pct >= 80 else 24)*3600
    for item in git(repo, 'worktree', 'list', '--porcelain').split('\n\n'):
        w = Path(item.splitlines()[0].removeprefix('worktree '))
        if w.parent != root or w.resolve() != w or '\nlocked' in item or '\nprunable' in item:
            continue
        if not ('\nbranch refs/heads/fleet/' in item or '\ndetached' in item):
            continue
        lane = w.name.removeprefix(repo.name + '-')
        if lane == w.name or not re.fullmatch(r'(gh|rev)-[0-9]+', lane):
            continue
        deps = w / 'node_modules'
        if not deps.is_dir() or max(w.stat().st_mtime, deps.stat().st_mtime) > cutoff:
            continue
        if apply and usage()[0] < (75 if pct >= 80 else 70):
            break
        with (lanes / (lane + '.spawn.lock')).open('a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
            if not any((deps / marker).is_file() and (w / manifest).is_file() for marker, manifest in
                       [('.modules.yaml','pnpm-lock.yaml'), ('.package-lock.json','package-lock.json')]):
                continue
            if not generated(w, 'node_modules') or git(w, 'status', '--porcelain') not in ('', '?? package-lock.json') or busy(w, lane):
                continue
            if any(str(deps) == p.split()[4] or p.split()[4].startswith(str(deps) + '/')
                   for p in Path('/proc/self/mountinfo').read_text().splitlines()):
                continue
            print('evict' if apply else 'candidate', deps, flush=True)
            if apply:
                shutil.rmtree(deps)


def main():
    project = (state / 'project').read_text().strip()
    if not re.fullmatch('[a-zA-Z0-9][a-zA-Z0-9._-]*', project):
        return
    repo = home / project
    if repo.resolve() != repo or not (repo / '.git').is_dir():
        return
    apply = sys.argv[1:] == ['--apply']
    pct, before = usage()
    sweep(repo, pct, apply)
    after_pct, after = usage()
    print('disk', pct, '->', after_pct, 'free bytes', after)
    if apply:
        dest = state / 'disk-pressure.json'
        old = json.loads(dest.read_text()) if dest.exists() else {}
        delta = max(0, after-before)
        tmp = dest.with_suffix('.tmp')
        tmp.write_text(json.dumps(dict(at=datetime.datetime.now(datetime.timezone.utc).isoformat(),
            reclaimedBytes=delta, totalReclaimedBytes=old.get('totalReclaimedBytes', 0)+delta)))
        tmp.replace(dest)


if __name__ == '__main__':
    with (state / 'disk-pressure.lock').open('a') as guard:
        fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        main()
