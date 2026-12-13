#!/usr/bin/env python3
"""Exit 0 only if no process has a cwd or open FD within a candidate tree.

Fail closed when /proc cannot be inspected; a process may disappear while scanning.
"""
import os
import sys
import time

if len(sys.argv) != 2 or not os.path.lexists(sys.argv[1]):
    sys.exit(2)
target = os.path.realpath(sys.argv[1])
if target == "/":
    sys.exit(2)
prefix = target + os.sep
for pid in os.listdir('/proc'):
    if not pid.isdigit():
        continue
    base = '/proc/' + pid
    try:
        refs = [base + '/cwd'] + [base + '/fd/' + fd for fd in os.listdir(base + '/fd')]
    except (FileNotFoundError, ProcessLookupError):
        continue
    except PermissionError:
        # Other users' processes cannot own our files (script runs as the owning user).
        # Setuid or system-owned helper processes (e.g. systemd pam helpers like (sd-pam))
        # may have base st_uid == getuid() but base/fd owned by root (st_uid == 0), making
        # base/fd unreadable by the user. If base/fd is not owned by our uid, skip it.
        try:
            if os.stat(base).st_uid == os.getuid():
                try:
                    if os.stat(base + '/fd').st_uid != os.getuid():
                        continue
                except (FileNotFoundError, ProcessLookupError, PermissionError):
                    pass
                # Exiting/zombie processes have no open FDs or cwd. A live process
                # with inaccessible descriptors remains a fail-closed condition.
                with open(base + '/stat', encoding='ascii') as stat:
                    state = stat.read().split(') ', 1)[1].split(' ', 1)[0]
                if state not in ('Z', 'X', 'x'):
                    time.sleep(0.02)  # short-lived find/du may exit between /proc reads
                    try:
                        refs = [base + '/cwd'] + [base + '/fd/' + fd for fd in os.listdir(base + '/fd')]
                    except (FileNotFoundError, ProcessLookupError):
                        continue
                    except PermissionError:
                        print(f'uninspectable pid={pid} state={state}', file=sys.stderr)
                        sys.exit(2)
                    # The retried descriptors are checked by the common loop below.
                    for ref in refs:
                        try:
                            path = os.readlink(ref).removesuffix(' (deleted)')
                            if path == target or path.startswith(prefix):
                                print(f'busy pid={pid} ref={ref} path={path}', file=sys.stderr)
                                sys.exit(1)
                        except (FileNotFoundError, ProcessLookupError, PermissionError, OSError):
                            continue
        except (FileNotFoundError, ProcessLookupError):
            pass
        continue
    for ref in refs:
        try:
            path = os.readlink(ref).removesuffix(' (deleted)')
            if path == target or path.startswith(prefix):
                print(f'busy pid={pid} ref={ref} path={path}', file=sys.stderr)
                sys.exit(1)
        except (FileNotFoundError, ProcessLookupError, PermissionError, OSError):
            continue
sys.exit(0)
