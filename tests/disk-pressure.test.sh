#!/bin/bash
set -eu
export HOME=$(mktemp -d)
trap 'rm -rf "$HOME"' EXIT
mkdir -p "$HOME/.fleet/lanes"; echo demo > "$HOME/.fleet/project"
r=$HOME/demo; w=$HOME/worktrees/demo-gh-1
git init -q "$r"; echo node_modules/ > "$r/.gitignore"; touch "$r/pnpm-lock.yaml"
git -C "$r" add .; git -C "$r" -c user.name=test -c user.email=test@example.org commit -qm init
git -C "$r" worktree add -qb fleet/test "$w"
mkdir "$w/node_modules"; touch "$w/node_modules/.modules.yaml" "$w/package-lock.json"
touch -d '4 hours ago' "$w" "$w/node_modules"
python3 -B - <<'PY'
import runpy,sys,subprocess
m=runpy.run_path('remote/disk-pressure.py'); g=m['sweep'].__globals__
r=m['home']/'demo'; w=m['root']/'demo-gh-1'; d=w/'node_modules'
fake=m['home']/'proc'; pid=fake/'123'; (pid/'fd').mkdir(parents=True)
probe=m['PROBE'].replace('/proc',str(fake))
def inspect():
    return subprocess.check_output([sys.executable,'-I','-S','-c',probe,w])
assert inspect()==b'idle\n'
(pid/'cwd').symlink_to(w)
assert inspect()==b'busy\n'
(pid/'cwd').unlink()
(pid/'fd'/'5').symlink_to(d/'.modules.yaml')
assert inspect()==b'busy\n'
g['usage']=lambda:(95, 1024)
conf=m['lanes']/'gh-1.conf'; conf.touch(); m['sweep'](r,95,True); assert d.exists(); conf.unlink()
g['busy']=lambda *_:True
m['sweep'](r,95,True); assert d.exists()
g['busy']=lambda *_:False
m['sweep'](r,70,True); assert d.exists()
(w/'pnpm-lock.yaml').write_text('work'); m['sweep'](r,95,True); assert d.exists()
(w/'pnpm-lock.yaml').write_text(''); m['sweep'](r,95,False); assert d.exists()
m['sweep'](r,95,True); assert not d.exists() and (w/'package-lock.json').exists()
PY
