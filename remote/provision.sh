#!/usr/bin/env bash
# provision.sh <project> <owner/repo>
# Idempotent set-up of a project VM. Safe to re-run (that is how `fleet sync` updates a VM).
set -uo pipefail
P=${1:?project}; REPO=${2:-}
# The project name is a NAME, not a path. It is persisted into state that OUTLIVES this run: ~/.fleet/project,
# ~/.fleet/project-dir, FLEET_VM/FLEET_PROJECT/FLEET_PROJECT_DIR in ~/.fleet/env (which every lane SOURCES), the
# checkout ~/$P, and every lane worktree ~/worktrees/$P-<lane>. So a deploy that passes its own temporary
# directory here writes a path that outlives it - and, because that env file is sourced, a value carrying a
# command substitution is EVALUATED on every source rather than merely stored. Four incidents, one missing
# check, so anything that is not a plain name is refused BEFORE the first write below:
#   fleet-1djm  a lane's .git pointed at a checkout (the deploy's temp root) that had been deleted
#   fleet-l891  a temp FLEET_VM broke run-lane.sh's relay guard; the hub had no inbound channel for nine hours
#   fleet-osjw  split-brain beads DB from a worktree linked to a temporary fixture checkout
#   fleet-xkvx  a value carrying $(...) was evaluated by every lane that sourced that file (P0)
if ! [[ $P =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  # A refusal is EVIDENCE, not noise: it means something upstream is still producing a deploy-loop path, and a
  # silent refusal would make this guard quietly absorb the very condition it exists to detect. So the attempt is
  # recorded - but the refused name is hostile text, so it is written with %q and never evaluated. Nothing ever
  # sources this log; if it ever did, that would be its own bead.
  mkdir -p "$HOME/.fleet" 2>/dev/null || true
  printf '%s refused entry=%q caller=%q\n' "$(date -u +%FT%TZ)" "$P" "${FLEET_PROVISION_CALLER:-$0}" \
    >> "$HOME/.fleet/provision-calls.log" 2>/dev/null || true
  {
    printf 'provision: refusing project name %q\n' "$P"
    echo "A project name is a NAME, not a path - and this one is persisted well beyond this run:"
    echo "  ~/.fleet/project and ~/.fleet/project-dir"
    echo "  FLEET_VM/FLEET_PROJECT in ~/.fleet/env, sourced by every lane (a value carrying a command"
    echo "  substitution is EVALUATED there, not merely stored)"
    echo "  the checkout ~/$P, and every lane worktree ~/worktrees/\$P-<lane>"
    echo "Pass the VM/project name (a provisioned VM records it in ~/.fleet/project), not the directory this"
    echo "deploy is running from."
    echo "History: fleet-1djm deleted checkout in a lane's .git; fleet-l891 nine hours with no inbound channel;"
    echo "fleet-osjw split-brain beads DB from fixture worktree; fleet-xkvx a value carrying a command substitution was evaluated on every source."
  } >&2
  exit 2
fi
mkdir -p "$HOME/.fleet" "$HOME/worktrees" "$HOME/.local/bin"

# Capture caller identity for auditing and loop detection (fleet-tscz).
CALLER_LOG="$HOME/.fleet/provision-calls.log"
caller_ppid=${PPID:-0}
caller_cmd=""
if [ "$caller_ppid" -gt 0 ] && [ -r "/proc/$caller_ppid/cmdline" ]; then
  caller_cmd=$(tr '\0' ' ' < "/proc/$caller_ppid/cmdline" 2>/dev/null | sed 's/ *$//' || true)
fi
caller_name="${FLEET_PROVISION_CALLER:-${caller_cmd:-ppid:$caller_ppid}}"
ssh_info="${SSH_CLIENT:-${SSH_CONNECTION:-local}}"
call_time=$(date -u +%FT%TZ)
echo "$call_time start caller=\"$caller_name\" ppid=$caller_ppid cmd=\"$caller_cmd\" ssh=\"$ssh_info\" entry=\"$0 $*\"" >> "$CALLER_LOG"

# Concurrency guard: avoid overlapping parallel provisioning runs on the same VM (fleet-tscz).
exec 8>> "$HOME/.fleet/provision.lock"
if ! flock -n 8; then
  other_pid=$(head -n 1 "$HOME/.fleet/provision.lock" 2>/dev/null || echo unknown)
  echo "$(date -u +%FT%TZ) skipped: another provision is already running (pid $other_pid); caller=\"$caller_name\"" >> "$CALLER_LOG"
  echo "another provision is already running (pid $other_pid); skipping concurrent run"
  exit 0
fi
echo $$ > "$HOME/.fleet/provision.lock"

# Redirect output to ~/.fleet/provision.log only AFTER acquiring the lock (fleet-tscz).
# This ensures that skipped concurrent runs do not truncate the running provision's log.
if [ "${FLEET_PROVISION_NO_LOG_REDIRECT:-0}" != "1" ]; then
  exec > "$HOME/.fleet/provision.log" 2>&1
fi

provision_cleanup() {
  local rc=$?
  local end_time=$(date -u +%FT%TZ)
  echo "$end_time finish rc=$rc caller=\"$caller_name\" ppid=$caller_ppid" >> "$CALLER_LOG"
}
trap provision_cleanup EXIT

source "$HOME/fleet/fleet.conf"; [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"
export PATH="$HOME/.local/bin:$PATH" BD_NON_INTERACTIVE=1 GIT_TERMINAL_PROMPT=0
echo "$P" > "$HOME/.fleet/project"
is_hub=0; { [ "$P" = "$FLEET_HUB" ] || [ "$P" = "fleet-manager" ]; } && is_hub=1
# The hub's project checkout is ~/fleet (its own repo), not ~/$P: it was provisioned with no repo of its own,
# so ~/$P never existed and nothing could be spawned there (fleet-u3rn). Project VMs are unchanged.
if [ "$P" = "$FLEET_HUB" ] && [ ! -s "$HOME/.fleet/repo" ]; then
  hub_repo="${FLEET_REPO:-$(git -C "$HOME/fleet" remote get-url origin 2>/dev/null | sed -E 's#^(https?://[^/]+/|git@[^:]+:)##; s#\.git$##')}"
  [ -n "$hub_repo" ] && echo "$hub_repo" > "$HOME/.fleet/repo"
fi
[ -n "$REPO" ] && echo "$REPO" > "$HOME/.fleet/repo"
PROJDIR="$HOME/$P"; [ "$P" = "$FLEET_HUB" ] && [ -d "$HOME/fleet/.git" ] && PROJDIR="$HOME/fleet"
echo "$PROJDIR" > "$HOME/.fleet/project-dir"
REPO=${REPO:-$(cat "$HOME/.fleet/repo" 2>/dev/null)}
rm -f "$HOME/.fleet/provision-warnings"
step() { echo; echo "=== $(date -u +%H:%M:%S) $*"; }
warn() { echo "WARN: $*"; echo "$(date -u +%FT%TZ) $*" >> "$HOME/.fleet/provision-warnings"; }
say()  { echo "$*"; }
# fleet-8l2el: the toolchain guard FAILS through this. An earlier attempt at this work deleted this definition
# and kept the call, so the guard's failure path was `fail: command not found` - the run's rc was swallowed by
# `assert_toolchain || true`, provisioning continued, and ~/.fleet/provision-warnings WAS NEVER WRITTEN, so the
# hub was told nothing. A guard whose failure path logs nothing is not a guard. Record, do not exit: the
# caller decides, and provision.sh is `set -uo pipefail` with no -e.
fail() { echo "FAIL: $*"; echo "$(date -u +%FT%TZ) FAIL: $*" >> "$HOME/.fleet/provision-warnings"; }

step "fleet env"
# Serialize env file writes with an exclusive lock against concurrent push-env (fleet-hhrd)
exec 9>> "$HOME/.fleet/env.lock"
flock 9

BEGIN="# --- fleet env vars (hub-managed; edit with: fleet env set NAME=value) ---"
END="# --- end fleet env vars ---"
existing_vars_block=""
custom_lines=""
if [ -f "$HOME/.fleet/env" ]; then
  existing_vars_block=$(awk -v b="$BEGIN" -v e="$END" '$0==b{p=1} p{print} $0==e{p=0}' "$HOME/.fleet/env")
  custom_lines=$(awk -v b="$BEGIN" -v e="$END" '
    $0==b{skip=1;next} $0==e{skip=0;next}
    skip {next}
    /^export FLEET_VM=/ || /^export GH_HOST=/ || /^export NVM_DIR=/ || /^export GIT_EDITOR=/ || /^export PATH=/ {next}
    NF {print}
  ' "$HOME/.fleet/env")
fi
if [ -z "$existing_vars_block" ] && [ -f "$HOME/.fleet/env-vars.json" ] && jq -e 'type == "object" and length > 0' "$HOME/.fleet/env-vars.json" >/dev/null 2>&1; then
  existing_vars_block=$(printf '%s\n' "$BEGIN"; jq -r 'to_entries[] | "export \(.key)=\(.value|@sh)"' "$HOME/.fleet/env-vars.json"; printf '%s' "$END")
fi

{
cat <<EOF
export FLEET_VM=$P FLEET_PROJECT=$P FLEET_PROJECT_DIR=$PROJDIR FLEET_REPO_DIR=$PROJDIR FLEET_HUB=$FLEET_HUB
export GH_HOST=github.int.exe.xyz BD_NON_INTERACTIVE=1 BD_NO_REMOTE_ADOPT=1   # fleet-zhu
export NVM_DIR=\$HOME/.nvm; [ -s \$NVM_DIR/nvm.sh ] && . \$NVM_DIR/nvm.sh >/dev/null 2>&1
export GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true GIT_MERGE_AUTOEDIT=no GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat PAGER=cat EDITOR=true VISUAL=true
export PATH=\$HOME/fleet/bin:\$HOME/.local/bin:\$PATH
EOF
if [ -n "$custom_lines" ]; then
  printf '\n%s\n' "$custom_lines"
fi
if [ -n "$existing_vars_block" ]; then
  printf '\n%s\n' "$existing_vars_block"
fi
} > "$HOME/.fleet/env.tmp"
chmod 600 "$HOME/.fleet/env.tmp"
mv "$HOME/.fleet/env.tmp" "$HOME/.fleet/env"
exec 9>&-   # release env.lock immediately after atomic file update
# Re-apply the hub record through push-env so secrets land in ~/.fleet/secrets.env, never exported (fleet-eyb3).
# This also migrates a VM whose block still exports them from before that split.
if [ -f "$HOME/.fleet/env-vars.json" ] && jq -e 'type == "object"' "$HOME/.fleet/env-vars.json" >/dev/null 2>&1; then
  bash "$HOME/fleet/remote/push-env.sh" < "$HOME/.fleet/env-vars.json" >/dev/null || echo "provision: push-env re-apply failed" >&2
fi
grep -q '.fleet/env' "$HOME/.bashrc" || echo '[ -f ~/.fleet/env ] && . ~/.fleet/env' >> "$HOME/.bashrc"
source "$HOME/.fleet/env"
git config --global user.name >/dev/null || git config --global user.name "${FLEET_GIT_USER_NAME:-Fleet ($P)}"
git config --global user.email >/dev/null || git config --global user.email "${FLEET_GIT_USER_EMAIL:-fleet@exe.dev}"
# fleet-i8vc: the two lines above DEFER to an identity that already exists ("|| set it"), which is
# correct for a host that has none and WRONG for a worktree that inherited a canonical one - the
# voicebox report of 13 detached worktrees sharing one identity, and the reason a branch's commits
# could not be mapped to a lane. So verify what is now EFFECTIVE, fail-closed and read-only: if the
# effective identity is not this VM's fleet lane, refuse rather than let unattributable commits out.
# fleet-trq1 + fleet-b5a1: the identity check was REMOVED from this path. Two independent reasons,
# both measured by the review against the previous tip:
#   trq1 - this script has no HERE. Grepping the file shows the only occurrences were the two on the
#          removed lines, so "$HERE/identity-check.sh" expanded to "/identity-check.sh", -x was false,
#          and the guard never ran; under an unset-variable shell it aborts provisioning outright.
#          I introduced that by wiring the check to a variable this script never defines.
#   b5a1 - even with a correct path, this is the wrong SUBJECT. Everything above is `git config --global`,
#          so the check would validate the GLOBAL identity, while the commits that need attributing are
#          made in a PROJECT WORKTREE, which can carry its own `--local` identity that overrides it.
#          Provision also runs before any worktree exists, so it cannot validate one.
# This is the same shape as fleet-c7rv: the check is right and its PLACEMENT is wrong. A guard that
# validates a different repository than the one that commits is worse than no guard, because it reads as
# protection. remote/identity-check.sh KEEPS its teeth - the review reproduced both refusals against it
# (--email fleet@exe.dev refuses, omitting --email refuses) - it simply must be invoked by the caller that
# owns the worktree being checked, not by provisioning. Follow-up filed rather than fixed here.
git config --global core.editor true; git config --global core.pager cat; git config --global merge.autoEdit false 2>/dev/null; git config --global pull.rebase true; git config --global rerere.enabled true; git config --global fetch.prune true

step "node + npm (nvm)"
if [ ! -s "$HOME/.nvm/nvm.sh" ]; then
  curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | PROFILE=/dev/null bash >/dev/null || warn "nvm install failed"
fi
source "$HOME/.fleet/env"
command -v npm >/dev/null || { nvm install --lts >/dev/null && nvm alias default 'lts/*' >/dev/null; } || warn "node install failed"
source "$HOME/.fleet/env"; echo "node $(node --version) npm $(npm --version)"

step "beads (bd)"
# Check the REAL binary: ~/fleet/bin/bd is only a locking shim in front of ~/.local/bin/bd, so
# `command -v bd` finds the shim and skipped the install on new VMs (fleet-zcs, audio-feed 2026-10-06).
if [ ! -x "$HOME/.local/bin/bd" ]; then
  curl -fsSL https://raw.githubusercontent.com/gastownhall/beads/main/scripts/install.sh | bash || warn "bd install failed"
fi
# ~/fleet/bin/bd is a deliberate locking shim in front of ~/.local/bin/bd (fleet-tm5/e10).
# Filter the false-alarm warning bd version emits when it finds both in PATH (fleet-tpy3).
bd version 2>&1 | grep -v -E "Warning: multiple 'bd' binaries|The first one is being used|/fleet/bin/bd|/\.local/bin/bd" || true

# install_git_hooks: install repo-provided and beads git hooks into .git/hooks (fleet-03i)
# Canonical checkout and worktrees run git hooks on commit (version bump, CHANGELOG, dolt push).
install_git_hooks() {
  # install_git_hooks is extracted and run on its own by tests and by review harnesses, so the diagnostic must
  # not depend on `warn` existing; the real caller's warn also appends to ~/.fleet/provision-warnings (fleet-jdu7f).
  hook_note() { if command -v warn >/dev/null 2>&1; then warn "$*"; else echo "WARN: $*"; fi; }
  local pdir="${1:-}"
  [ -n "$pdir" ] && [ -d "$pdir/.git" ] || return 0
  local active_hdir
  active_hdir="$(git -C "$pdir" rev-parse --git-path hooks 2>/dev/null || echo ".git/hooks")"
  case "$active_hdir" in
    /*) ;;
    *) active_hdir="$pdir/$active_hdir" ;;
  esac

  local target_dirs=("$active_hdir")
  if [ "$active_hdir" != "$pdir/.git/hooks" ]; then
    target_dirs+=("$pdir/.git/hooks")
  fi

  for d in "${target_dirs[@]}"; do
    mkdir -p "$d" 2>/dev/null || true
  done

  # 1. Run repo-provided hook installer if present
  if [ -f "$pdir/scripts/install-hooks.mjs" ] && command -v node >/dev/null 2>&1; then
    ( cd "$pdir" && node scripts/install-hooks.mjs >/dev/null 2>&1 ) || true
  elif [ -x "$pdir/scripts/install-hooks.sh" ]; then
    ( cd "$pdir" && bash scripts/install-hooks.sh >/dev/null 2>&1 ) || true
  elif [ -x "$pdir/install-hooks.sh" ]; then
    ( cd "$pdir" && bash install-hooks.sh >/dev/null 2>&1 ) || true
  fi

  # 2. Check candidate hook source directories in the repository
  local src_dir=""
  for cand in "$pdir/scripts/git-hooks" "$pdir/.githooks" "$pdir/.git-hooks" "$pdir/scripts/hooks"; do
    if [ -d "$cand" ]; then
      src_dir="$cand"
      break
    fi
  done

  # core.hooksPath comes from Git config, not source selection. Inspect OUR active
  # wrappers for every hook name, even when a different candidate wins. Real hooks
  # lack our marker; working wrappers are preserved by the per-hook check below.
  local hook_sources=() active_hook active_name
  [ -n "$src_dir" ] && hook_sources=("$src_dir"/*)
  if [ "$src_dir" != "$active_hdir" ]; then
    for active_hook in "$active_hdir"/*; do
      [ -f "$active_hook" ] || continue
      active_name=$(basename "$active_hook")
      if grep -qF "# repo hook ($active_name) installed by provision.sh" "$active_hook"; then
        hook_sources+=("$active_hook")
      fi
    done
  fi
  if [ "${#hook_sources[@]}" -gt 0 ]; then
    # The inner loop can name the same target twice (dirname(src) is often the active dir), and a duplicate
    # provisioning warning is noise - so each target is reported once (fleet-jdu7f).
    local prev_hook_note=""
    for src in "${hook_sources[@]}"; do
      [ -f "$src" ] || continue
      local hname
      hname=$(basename "$src")
      # Inspect our old wrapper at the SOURCE first. Repair it if active; if hooksPath moved,
      # neutralise the obsolete executable before installing elsewhere (fleet-758vk).
      for hdir in "$(dirname "$src")" "${target_dirs[@]}"; do
        local target="$hdir/$hname"
        local prc=0
      python3 -c '
import sys, os, re

src = sys.argv[1]
target = sys.argv[2]
pdir = sys.argv[3]
hname = sys.argv[4]
active_hdir = sys.argv[5]

is_symlink = os.path.islink(target)
real_target = os.path.realpath(target) if is_symlink else target
real_src = os.path.realpath(src)

try:
    src_content = open(src, "r", encoding="utf-8", errors="replace").read().strip()
    target_content = open(target, "r", encoding="utf-8", errors="replace").read() if os.path.exists(target) else ""
except Exception:
    sys.exit(0)

rel_src = os.path.relpath(src, pdir)

# A repo may set core.hooksPath to its own .githooks directory. In that case src == target;
# an older generated wrapper there must be repaired, not treated as already installed (fleet-758vk).
same_file = os.path.realpath(target) == real_src
marker_repo = f"# repo hook ({hname}) installed by provision.sh"
is_our_wrapper = marker_repo in target_content
source_is_wrapper = marker_repo in src_content

def carries_marker(rel):
    # A delegate must be a GATE, not merely a file that exists: the runtime guard refuses any
    # delegate carrying this marker, so a wrapper written with one refuses EVERY push in the repo
    # and runs no gate at all (fleet-jdu7f). An unreadable candidate counts as a wrapper, because
    # a delegate we cannot inspect is not a gate we know.
    p = os.path.join(pdir, rel)
    if not os.path.isfile(p):
        return False
    try:
        return marker_repo in open(p, "r", encoding="utf-8", errors="replace").read()
    except Exception:
        return True

def wrapper_delegate(content):
    # The delegate an INSTALLED wrapper points at, read from the assignment the generator wrote.
    for line in content.splitlines():
        # NO quote character on this line or below: this program is embedded in the shell as a
        # single-quoted python3 -c argument, so a quote inside it CLOSES that shell string and silently
        # mangles the arguments - every call then exits 1 with no message, while a direct run of the same
        # text works (measured, fleet-ej3w5).  NB this comment must also avoid the character. 
        m = re.match(r"\s*hook_path=\"\$(repo_root|canonical_root)/(.+?)\"\s*$", line)
        if m:
            return m.group(2)
    return None

# An installed wrapper is only WORKING if the delegate it points at is a gate. A wrapper whose delegate is
# itself a provisioned wrapper is refused by its own guard on every push, so it must be REPAIRED and not
# preserved - and the exits below were written for wrappers that work (fleet-ej3w5: on a VM the old installer
# had already rewritten, re-provisioning left the armed wrapper alone and every push stayed refused).
# is_our_wrapper is required for the read to mean anything: an arbitrary hook that happens to contain a
# hook_path= line is not ours to judge.
target_delegate = wrapper_delegate(target_content) if is_our_wrapper else None
armed_delegate = bool(target_delegate) and carries_marker(target_delegate)
# Provenance alone is insufficient: an already-working wrapper must not be replaced.
# Older provisioned wrappers contain a literal reference to their own repo path.
def delegates_to_self(content, path):
    rel = os.path.relpath(path, pdir)
    return f"$repo_root/{rel}" in content or f"$canonical_root/{rel}" in content

source_self_ref = delegates_to_self(src_content, src)
target_self_ref = delegates_to_self(target_content, target)
# If this is an active wrapper that already delegates elsewhere, leave its genuine
# project gate intact, including when it lives in the tracked Beads hook directory - but NOT when the
# delegate is itself a provisioned wrapper, because then the wrapper refuses every push (fleet-ej3w5).
if source_is_wrapper and not source_self_ref and os.path.realpath(src) == os.path.realpath(os.path.join(active_hdir, hname)):
    if not armed_delegate:
        sys.exit(0)
# If hooksPath moved, a previous install is armed material even when currently inactive.
# Keep the tracked file for provenance but remove its executable bit; never copy it into .custom.
if same_file and is_our_wrapper and os.path.realpath(active_hdir) != os.path.realpath(os.path.dirname(src)):
    os.chmod(target, os.stat(target).st_mode & 0o666)
    sys.exit(11)
# Real project hooks and working installed wrappers already run correctly. "Working" excludes a wrapper
# armed against a provisioned delegate, which the delegate selection below repairs (fleet-ej3w5).
if same_file and not armed_delegate and (not is_our_wrapper or not target_self_ref):
    sys.exit(0)
# When core.hooksPath points at the tracked Beads directory, the hook already there IS
# the active gate. Never replace it with a wrapper that delegates to another directory.
tracked_hook = os.path.join(pdir, ".beads", "hooks", hname)
if not same_file and os.path.realpath(target) == os.path.realpath(tracked_hook) and os.path.isfile(target):
    sys.exit(0)
marker_isocan = "added by scripts/install-hooks.mjs"
chains_rel_src = (not same_file) and (
    (is_our_wrapper and not target_self_ref and not source_is_wrapper)
    or (is_symlink and real_target == real_src)
    or (marker_isocan in target_content and rel_src in target_content)
    or f"/{rel_src}\"" in target_content
    or f"/{rel_src} " in target_content
)
if chains_rel_src:
    sys.exit(0)

# If target is a foreign symlink, unlink it so we never write through or overwrite its destination
if is_symlink:
    try:
        os.unlink(target)
    except Exception:
        pass

marker_beads = "# --- BEGIN BEADS INTEGRATION"
has_beads = marker_beads in target_content
pre_beads = target_content.split(marker_beads, 1)[0].strip() if has_beads else target_content.strip()
beads_block = (marker_beads + target_content.split(marker_beads, 1)[1]) if has_beads else ""

shebangs = ["#!/bin/sh", "#!/bin/bash", "#!/usr/bin/env sh", "#!/usr/bin/env bash"]
is_bare_shebang = pre_beads in shebangs or pre_beads == ""
is_exact_copy = (pre_beads == src_content) or (is_symlink and real_target == real_src)

hdir = os.path.dirname(target)
custom_hook = os.path.join(hdir, f"{hname}.custom")
diag = 0

if not is_bare_shebang and not is_exact_copy and not is_our_wrapper and not os.path.exists(custom_hook):
    with open(custom_hook, "w", encoding="utf-8") as f:
        f.write(pre_beads + "\n")
    try:
        os.chmod(custom_hook, 0o755)
    except Exception:
        pass
    # The genuine hook was moved aside rather than replaced. Signalled at the END, not with an exit
    # here: exiting would skip writing the wrapper and leave the hook unwrapped (fleet-jdu7f).
    diag = 8

pdir_esc = pdir.replace("\\", "\\\\").replace("\"", "\\\"").replace("$", "\\$").replace("`", "\\`")
rel_esc = rel_src.replace("\\", "\\\\").replace("\"", "\\\"").replace("$", "\\$").replace("`", "\\`")
# A generated wrapper must never delegate to an older wrapper at its source. When
# available, the tracked Beads hook is the real gate (equivalent to pointing
# core.hooksPath at .beads/hooks); otherwise the runtime self-guard fails closed.
beads_rel = os.path.join(".beads", "hooks", hname)

delegate_rel = beads_rel if (same_file or source_is_wrapper) and os.path.isfile(os.path.join(pdir, beads_rel)) else rel_src
# With no distinct safe target, disable the marker-proven recursive hook. A no-op
# executable wrapper would silently skip a gate; a self-target would recurse/fail.
same_target = same_file and os.path.realpath(os.path.join(pdir, delegate_rel)) == os.path.realpath(target)
if carries_marker(delegate_rel) or same_target:
    # Never write the wrapper the runtime guard would refuse. Disable a marker-proven hook, because it
    # is the recursive/obsolete artifact this code exists to neutralise; leave a genuine hook alone,
    # because it is already a working gate. Either way the shell turns the exit code into a warning,
    # so a hook is never disabled silently (fleet-jdu7f).
    if is_our_wrapper:
        os.chmod(target, os.stat(target).st_mode & 0o666)
        sys.exit(9 if carries_marker(delegate_rel) else 10)
    sys.exit(0)
delegate_esc = delegate_rel.replace("\\", "\\\\").replace("\"", "\\\"").replace("$", "\\$").replace("`", "\\`")
hname_esc = hname.replace("\\", "\\\\").replace("\"", "\\\"").replace("$", "\\$").replace("`", "\\`")

wrapper_lines = [
    "#!/bin/sh",
    marker_repo,
    "hook_dir=\"$(cd \"$(dirname \"$0\")\" && pwd)\"",
    f"canonical_root=\"{pdir_esc}\"",
    "repo_root=\"$(git rev-parse --show-toplevel 2>/dev/null || echo \"$canonical_root\")\"",
    f"if [ -x \"$hook_dir/{hname_esc}.custom\" ]; then",
    f"  \"$hook_dir/{hname_esc}.custom\" \"$@\" || exit $?",
    "fi",
    f"hook_path=\"$repo_root/{delegate_esc}\"",
    f"[ -x \"$hook_path\" ] || hook_path=\"$canonical_root/{delegate_esc}\"",
    "if [ -x \"$hook_path\" ]; then",
    "  self_path=$(readlink -f \"$0\")",
    "  target_path=$(readlink -f \"$hook_path\")",
    "  if [ -z \"$self_path\" ] || [ -z \"$target_path\" ] || [ \"$self_path\" = \"$target_path\" ]; then",
    "    echo git-hook-wrapper-refused-self-execution >&2; exit 1",
    "  fi",
    f"  if grep -qF \"{marker_repo}\" \"$hook_path\"; then",
    "    echo git-hook-wrapper-refused-provisioned-delegate >&2; exit 1",
    "  fi",
    "  \"$hook_path\" \"$@\" || exit $?",
    "fi",
]
if beads_block:
    wrapper_lines.append("")
    wrapper_lines.append(beads_block.strip())

with open(target, "w", encoding="utf-8") as f:
    f.write("\n".join(wrapper_lines) + "\n")
try:
    os.chmod(target, 0o755)
except Exception:
    pass
if diag:
    sys.exit(diag)
' "$src" "$target" "$pdir" "$hname" "$active_hdir" 2>/dev/null || prc=$?
        if [ "$prc" != 0 ] && [ "$target" != "$prev_hook_note" ]; then
          case "$prc" in
            8)  hook_note "git hook wrapped: the genuine $target was kept as $target.custom and the installed wrapper runs it first";;
            9)  hook_note "git hook DISABLED: $target delegated to a provisioned wrapper, so a wrapper would refuse every push and no gate would run - its executable bit was cleared; restore the real hook (git show HEAD:<hook>) and re-provision";;
            10) hook_note "git hook DISABLED: $target was a self-delegating wrapper with no distinct safe target - its executable bit was cleared and no gate runs there; restore the real hook (git show HEAD:<hook>) and re-provision";;
          11) hook_note "git hook disarmed: $target is a provisioned hook at a path core.hooksPath no longer points at, so it was left as provenance with its executable bit cleared (it cannot run as a gate there)";;
          esac
          prev_hook_note="$target"
        fi
      done
    done
  fi

  # 3. Beads git hooks in canonical checkout (keeps .beads/issues.jsonl exported, etc.).
  # Tracked active hooks are REPO CONTENT: bd hooks install may rewrite them on
  # upgrade, dirtying the canonical checkout. Commit those hooks in their repo
  # instead; provisioning may only generate the machine-state layout.
  local active_rel=""
  case "$active_hdir" in "$pdir"/*) active_rel="${active_hdir#"$pdir"/}" ;; esac
  if [ "${FLEET_BEADS:-on}" != off ] && [ -d "$pdir/.beads" ] && command -v bd >/dev/null 2>&1; then
    if [ -z "$active_rel" ] || [ -z "$(git -C "$pdir" ls-files -- "$active_rel" 2>/dev/null)" ]; then
      ( cd "$pdir" && timeout 30 bd hooks install >/dev/null 2>&1 ) || true
    fi
  fi
  # fleet-zbr3a: upstream writes the Beads block above; fleet owns only the
  # prelude before it. Do this AFTER bd install so both raw and wrapped hooks
  # skip their write path for reviewers. Never rewrite tracked .beads/hooks.
  if [ -f "$HOME/fleet/remote/install-hook-role-guard.py" ]; then
    python3 "$HOME/fleet/remote/install-hook-role-guard.py" "$pdir" || hook_note "git hook role guard could not be installed for $pdir"
  else
    hook_note "git hook role guard installer missing from ~/fleet/remote"
  fi
}

# git hooks in the canonical checkout (repo hooks + beads export; fleet-03i, fleet-m1el)
[ -n "$P" ] && install_git_hooks "$HOME/$P"

step "agent skills (modern-web-guidance, ...)"
bash "$HOME/fleet/remote/skills.sh" || warn "skills install failed"

step "pi + packages"
repair_pi() {
  local sdk_cli=""
  for candidate in \
    "$HOME/.pi/agent/npm/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" \
    "$HOME/fleet/sdk-host/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"; do
    if [ -f "$candidate" ]; then sdk_cli="$candidate"; break; fi
  done
  if [ -z "$sdk_cli" ] && [ -d "$HOME/fleet/sdk-host" ]; then
    ( cd "$HOME/fleet/sdk-host" && npm ci --omit=dev --silent 2>/dev/null ) || true
    [ -f "$HOME/fleet/sdk-host/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" ] && \
      sdk_cli="$HOME/fleet/sdk-host/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"
  fi
  if [ -n "$sdk_cli" ]; then
    mkdir -p "$HOME/.local/pi" "$HOME/.local/bin"
    if [ -f "$HOME/.local/pi/pi" ]; then
      mv -f "$HOME/.local/pi/pi" "$HOME/.local/pi/pi.broken.$(date +%s)"
    fi
    cat > "$HOME/.local/pi/pi" << 'EOF'
#!/usr/bin/env bash
# Wrapper around pi-coding-agent npm CLI when standalone ELF is absent or broken (fleet-2315)
NODE_BIN=$(builtin type -P node 2>/dev/null || echo /usr/bin/node)
[ -x "$NODE_BIN" ] || NODE_BIN=/usr/bin/node
CLI_PATH=""
for p in \
  "$HOME/fleet/sdk-host/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" \
  "$HOME/.pi/agent/npm/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"; do
  if [ -f "$p" ]; then CLI_PATH="$p"; break; fi
done
[ -n "$CLI_PATH" ] || { echo "pi: runtime CLI bundle not found" >&2; exit 1; }
exec "$NODE_BIN" "$CLI_PATH" "$@"
EOF
    chmod +x "$HOME/.local/pi/pi"
    ln -sf "$HOME/.local/pi/pi" "$HOME/.local/bin/pi"
    say "pi: repaired via wrapper around $sdk_cli"
  else
    warn "pi is not functional and npm cli.js fallback not found"
  fi
}

step "muse (Meta's agent CLI — the model muse-wonder-full-1.0 IS this binary)"
# WHY THIS IS BEFORE pi-config.sh AND NOT AFTER THE TOOLCHAIN STEP (fleet-msp, 2026-10-12):
#   * pi-config.sh writes ~/.fleet/model-windows.json from `pi --list-models`, and remote/pick-model.sh only
#     offers a model that appears in that file (`known()`). So the muse models have to exist when pi-config runs,
#     or they are invisible to every rotation until the NEXT provision - a model that was installed and is still
#     "not available", which is the kind of thing that gets diagnosed as a broken rotation.
#   * the credential comes first too: the hub pushes it before provisioning (bin/fleet sync -> auth-broker.sh),
#     and the download is authenticated. muse.sh installs nothing and explains itself when the credential is
#     missing (that is a provisioning gap to report, not a reason to fail the VM).
# The script owns all of its own policy (channel, auth check, record); provision.sh only calls it and reports.
if [ -x "$HOME/fleet/remote/muse.sh" ]; then
  if bash "$HOME/fleet/remote/muse.sh" install; then :; else warn "muse install failed (see above); muse-msp models stay unavailable on this VM"; fi
else
  warn "remote/muse.sh missing from this bundle; muse not installed"
fi

pi_ver=$(pi --version 2>/dev/null || true)
# ONE pi version per VM (2026-12-12, pi 0.87.1 -> 1.10.0 for openai-codex/gpt-6.3-astra): sdk-host/package.json is
# the pin. The SDK host, the `pi` CLI (pi-config.sh reads model windows from `pi --list-models`) and the
# pi-subagents runner must agree, or a model the lanes can run is "unknown" to the rotation (or vice versa).
# The image's standalone ELF is replaced by the wrapper around the pinned npm bundle when they differ.
pi_pin=$(jq -r '.dependencies["@earendil-works/pi-coding-agent"] // empty' "$HOME/fleet/sdk-host/package.json" 2>/dev/null)
if [ -n "$pi_pin" ]; then
  sdk_pkg="$HOME/fleet/sdk-host/node_modules/@earendil-works/pi-coding-agent/package.json"
  if [ "$(jq -r .version "$sdk_pkg" 2>/dev/null)" != "$pi_pin" ]; then
    ( cd "$HOME/fleet/sdk-host" && npm ci --omit=dev --no-audit --no-fund --silent 2>/dev/null || npm install --omit=dev --no-audit --no-fund --silent ) || warn "sdk-host npm install failed"
  fi
fi
if [[ ! "$pi_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || { [ -n "$pi_pin" ] && [ "$pi_ver" != "$pi_pin" ]; }; then
  [ -n "$pi_pin" ] && say "pi: CLI is '${pi_ver:-none}', pin is $pi_pin -> wrapper around the pinned bundle"
  repair_pi
  pi_ver=$(pi --version 2>/dev/null || true)
fi

pi_bin=$(builtin type -P pi 2>/dev/null || true)
if [ -n "$pi_bin" ] && [[ "$pi_ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
  pi_real=$(readlink -f "$pi_bin" 2>/dev/null || echo "$pi_bin")
  pi_size=$(stat -c %s "$pi_real" 2>/dev/null || echo 0)
  pi_type="elf"
  grep -qi "script" <<<"$(file "$pi_real" 2>/dev/null)" && pi_type="wrapper"
  say "pi: $pi_ver ($pi_type, $pi_size bytes, path: $pi_bin -> $pi_real)"
else
  warn "pi is not functional (ver='${pi_ver}', path='${pi_bin:-missing}')"
fi
for pkg in $FLEET_PI_PACKAGES; do
  grep -q "\"$pkg\"" "$HOME/.pi/agent/settings.json" 2>/dev/null && continue
  timeout 300 pi install "$pkg" </dev/null || warn "pi install $pkg failed"
done
bash "$HOME/fleet/remote/pi-config.sh" || warn "pi config failed"
grep -q extended-keys "$HOME/.tmux.conf" 2>/dev/null || printf 'set -g extended-keys on\nset -g history-limit 50000\nset -g mouse on\n' >> "$HOME/.tmux.conf"
mkdir -p "$HOME/.pi/agent/intercom"
[ -f "$HOME/.pi/agent/intercom/config.json" ] || cat > "$HOME/.pi/agent/intercom/config.json" <<'EOF'
{ "enabled": true, "inboundTrigger": "always", "busyDelivery": "steer", "confirmSend": false, "replyHint": true }
EOF
# pi-subagents children must start from the journal too (see roles/common.md)

step "mcp configuration (chrome-devtools-mcp)"
# Link node, npm, and npx into /usr/bin so sandboxed gates and non-nvm system PATH contexts can find them (fleet-1rm0, fleet-xgm0, fleet-wj4s, fleet-h27i, fleet-lqta)
link_node_npx() {
  local node_raw; node_raw="$(builtin type -P node 2>/dev/null || true)"
  local node_bin=""
  if [ -n "$node_raw" ] && [ -x "$node_raw" ]; then
    node_bin="$(readlink -f "$node_raw" 2>/dev/null || true)"
  fi
  if [ -n "$node_bin" ] && [ -f "$node_bin" ] && [ -x "$node_bin" ]; then
    case "$node_bin" in
      "$HOME"/.nvm/versions/node/v[0-9]*/bin/*|/usr/bin/*|/usr/local/bin/*|/bin/*|/opt/*)
        case "$node_bin" in
          */node)
            local node_ver; node_ver="$("$node_bin" -v 2>/dev/null || true)"
            if [[ ! "$node_ver" =~ ^v[0-9]+\.[0-9]+ ]]; then
              warn "node binary '$node_bin' failed behavioural version check (output: '$node_ver'); skipping /usr/bin/node link"
            elif [ "$(readlink -f /usr/bin/node 2>/dev/null)" != "$node_bin" ]; then
              sudo ln -sf "$node_bin" /usr/bin/node || warn "could not link node into /usr/bin"
            fi ;;
          *)
            warn "node binary '$node_bin' basename is not 'node'; skipping /usr/bin/node link" ;;
        esac ;;
      *)
        warn "node binary '$node_bin' is outside trusted locations; skipping /usr/bin/node link" ;;
    esac
  else
    warn "node binary could not be resolved; skipping /usr/bin/node link"
  fi
  local npm_raw; npm_raw="$(builtin type -P npm 2>/dev/null || true)"
  local npm_bin=""
  if [ -n "$npm_raw" ] && [ -x "$npm_raw" ]; then
    npm_bin="$(readlink -f "$npm_raw" 2>/dev/null || true)"
  fi
  if [ -n "$npm_bin" ] && [ -f "$npm_bin" ] && [ -x "$npm_bin" ]; then
    case "$npm_bin" in
      "$HOME"/.nvm/versions/node/v[0-9]*/bin/*|"$HOME"/.nvm/versions/node/v[0-9]*/lib/node_modules/npm/bin/*|/usr/bin/*|/usr/local/bin/*|/bin/*|/opt/*)
        case "$npm_bin" in
          */npm|*/npm-cli.js)
            local npm_ver; npm_ver="$("$npm_bin" -v 2>/dev/null || true)"
            if [[ ! "$npm_ver" =~ ^[0-9]+\.[0-9]+ ]]; then
              warn "npm binary '$npm_bin' failed behavioural version check (output: '$npm_ver'); skipping /usr/bin/npm link"
            elif [ "$(readlink -f /usr/bin/npm 2>/dev/null)" != "$npm_bin" ]; then
              sudo ln -sf "$npm_bin" /usr/bin/npm || warn "could not link npm into /usr/bin"
            fi ;;
          *)
            warn "npm binary '$npm_bin' basename is not 'npm'; skipping /usr/bin/npm link" ;;
        esac ;;
      *)
        warn "npm binary '$npm_bin' is outside trusted locations; skipping /usr/bin/npm link" ;;
    esac
  else
    warn "npm binary could not be resolved; skipping /usr/bin/npm link"
  fi
  local npx_raw; npx_raw="$(builtin type -P npx 2>/dev/null || true)"
  local npx_bin=""
  if [ -n "$npx_raw" ] && [ -x "$npx_raw" ]; then
    npx_bin="$(readlink -f "$npx_raw" 2>/dev/null || true)"
  fi
  if [ -n "$npx_bin" ] && [ -f "$npx_bin" ] && [ -x "$npx_bin" ]; then
    case "$npx_bin" in
      "$HOME"/.nvm/versions/node/v[0-9]*/bin/*|"$HOME"/.nvm/versions/node/v[0-9]*/lib/node_modules/npm/bin/*|/usr/bin/*|/usr/local/bin/*|/bin/*|/opt/*)
        case "$npx_bin" in
          */npx|*/npx-cli.js)
            local npx_ver; npx_ver="$("$npx_bin" -v 2>/dev/null || true)"
            if [[ ! "$npx_ver" =~ ^[0-9]+\.[0-9]+ ]]; then
              warn "npx binary '$npx_bin' failed behavioural version check (output: '$npx_ver'); skipping /usr/bin/npx link"
            elif [ "$(readlink -f /usr/bin/npx 2>/dev/null)" != "$npx_bin" ]; then
              sudo ln -sf "$npx_bin" /usr/bin/npx || warn "could not link npx into /usr/bin"
            fi ;;
          *)
            warn "npx binary '$npx_bin' basename is not 'npx'; skipping /usr/bin/npx link" ;;
        esac ;;
      *)
        warn "npx binary '$npx_bin' is outside trusted locations; skipping /usr/bin/npx link" ;;
    esac
  else
    warn "npx binary could not be resolved; skipping /usr/bin/npx link"
  fi
}
link_node_npx
# >>> TOOLCHAIN GUARD (tests/toolchain-set.test.sh extracts this block; keep the markers)
# THE TOOLCHAIN IS A SET, NOT THREE INDEPENDENT LINKS (fleet-4v0z). node, npm and npx were linked in three
# independent branches that each warn-and-continue, so a partial link - node and npx present, npm missing -
# provisioned "successfully" behind one line of warning, and stayed hidden for a day: only gates, nightlies
# and installs touch npm, so a broken toolchain is indistinguishable from an idle VM.
__toolchain_usrbin() { printf '%s' "${FLEET_USRBIN:-/usr/bin}"; }

# What a lane, gate or nightly would actually find: existence, then the CLEAN-CONTEXT question, then whether
# the tools work together.
__toolchain_state() {
  local t r u nd node_v cand cand_v
  TOOLCHAIN_MISSING=""; TOOLCHAIN_UNLINKED=""; TOOLCHAIN_INCOHERENT=0
  u="$(__toolchain_usrbin)"
  for t in node npm npx git bd; do
    command -v "$t" >/dev/null 2>&1 || TOOLCHAIN_MISSING="$TOOLCHAIN_MISSING $t"
  done
  # CLEAN CONTEXT: node/npm/npx reachable from /usr/bin, which is exactly what link_node_npx is for - a
  # sandboxed gate or nightly with NO nvm on its PATH. This is the check whose absence hid the incident:
  # "is npm available?" answered yes, because npm resolved through nvm for a human and not at all for a gate.
  for t in node npm npx; do
    r="$(readlink -f "$u/$t" 2>/dev/null || true)"
    { [ -n "$r" ] && [ -x "$r" ]; } || TOOLCHAIN_UNLINKED="$TOOLCHAIN_UNLINKED $t"
  done
  # COHERENCE: are they from the same node? Version, not path prefix - measured on voicebox, /usr/bin/node is a
  # real v24.21.0 binary while npm/npx link into nvm v24.21.0, and npm runs fine in a clean PATH. A prefix rule
  # calls that broken and rewrites a working VM; what breaks gates is npm from a DIFFERENT node version.
  nd="$(readlink -f "$(command -v node 2>/dev/null || echo "$u/node")" 2>/dev/null || true)"
  if [ -n "$nd" ] && [ -x "$nd" ]; then
    node_v="$("$nd" -v 2>/dev/null || true)"
    if [ -n "$node_v" ]; then
      for t in npm npx; do
        cand="$(readlink -f "$u/$t" 2>/dev/null || echo "$u/$t")"
        cand_v="$(printf '%s' "$cand" | sed -n 's#.*/versions/node/\(v[0-9][0-9.]*\)/.*#\1#p')"
        [ -n "$cand_v" ] && [ "$cand_v" != "$node_v" ] && TOOLCHAIN_INCOHERENT=1
      done
    fi
  fi
  [ -z "$TOOLCHAIN_MISSING" ] && [ -z "$TOOLCHAIN_UNLINKED" ] && [ "$TOOLCHAIN_INCOHERENT" -eq 0 ]
}

assert_toolchain() {
  local u t nd cand
  u="$(__toolchain_usrbin)"
  nd="$(readlink -f "$(command -v node 2>/dev/null || echo "$u/node")" 2>/dev/null || true)"
  if __toolchain_state; then
    say "  toolchain coherent: node $(command -v node)"
    return 0
  fi
  # REPAIR by relinking the WHOLE set from the node that did resolve - never a subset, since linking part of a
  # set is the defect being fixed.
  if [ -n "$nd" ] && [ -x "$nd" ]; then
    local src; src="$(dirname "$(readlink -f "$nd" 2>/dev/null || echo "$nd")")"
    for t in node npm npx; do
      cand="$src/$t"
      # NEVER link a path onto itself (fleet-661p2, measured): for a REAL binary in /usr/bin the protection is
      # not what saves you - GNU ln refuses a same-file relink by itself, exits 1, leaves the file untouched, and
      # the old loop swallowed that stderr. The reachable self-link is a DESTINATION that is a symlink whose
      # resolution stays inside $u (or is already broken): ln -sf unlinks and recreates it, so $u/node becomes a
      # symlink to $u/node. This check is what covers that shape, and it is the reason a repair cannot turn a
      # working tool into a self-link. A repair that breaks what worked is worse than the fault it was fixing.
      [ -e "$cand" ] || continue
      if [ "$(readlink -f "$cand" 2>/dev/null || echo "$cand")" = "$(readlink -f "$u/$t" 2>/dev/null || echo "$u/$t")" ]; then continue; fi
      [ -x "$cand" ] && { sudo ln -sf "$cand" "$u/$t" 2>/dev/null || true; }
    done
  fi
  # Re-check the WHOLE post-condition, coherence included: a repair that only restores three symlinks can leave
  # a mismatched set behind, report success, and hide the fault again - the same mistake in a new place.
  if __toolchain_state; then
    say "  toolchain REPAIRED: relinked node/npm/npx from $nd"
    return 0
  fi
  # ADVICE MUST MATCH THE FAULT. Telling a reader to relink when the tools come from different node versions
  # produces a symlink pointing at itself - the repair that breaks what worked. So the relink recipe is printed
  # only when relinking is the fix.
  # why and adv are BOTH initialised: `local why adv=""` declares why as local-and-UNSET, and provision.sh
  # runs under `set -u`, so the failure message aborted with "why: unbound variable" instead of reporting the
  # fault - the one path that must never fail is the one that tells you something is wrong. Caught by
  # tests/toolchain-set.test.sh, which runs under the same `set -u` as production; the manual harness that had
  # verified the message did not, which is why a harness must match the shell options of the thing it tests.
  local why="" adv=""
  if [ "$TOOLCHAIN_INCOHERENT" -eq 1 ]; then
    why=" The three tools are from DIFFERENT node versions: node $(command -v node) -v = $("$(command -v node)" -v 2>/dev/null || echo '?') while npm/npx resolve into another node. Do NOT relink: the npm in $u comes from the other node, and linking it to itself breaks it. Reinstall npm/npx for the node in use."
  else
    adv=" Fix on the VM: for t in node npm npx; do ln -sf \"\$(dirname \$(readlink -f \$(command -v node)))/\$t\" /usr/bin/\$t; done"
  fi
  fail "TOOLCHAIN INCOMPLETE (missing:${TOOLCHAIN_MISSING:-none} unlinked:${TOOLCHAIN_UNLINKED:-none} incoherent:${TOOLCHAIN_INCOHERENT}) node=$(command -v node) npm=$(readlink -f "$u/npm" 2>/dev/null) npx=$(readlink -f "$u/npx" 2>/dev/null).$why A VM with no npm looks IDLE rather than broken until a gate, nightly or install touches it (fleet-4v0z).$adv"
  return 1
}
# <<< TOOLCHAIN GUARD
assert_toolchain || true

# Provision chrome-devtools MCP server idempotently without clobbering existing configs (fleet-1t5m)
command -v jq >/dev/null || sudo exeuntu install jq 2>/dev/null || sudo apt-get install -y -qq jq 2>/dev/null || warn "jq missing; mcp configuration skipped"
if command -v jq >/dev/null; then
  merge_mcp_server() {
    local target_file=$1
    local tmp="${target_file}.tmp.$$"
    mkdir -p "$(dirname "$target_file")"
    if [ -f "$target_file" ]; then
      if jq '.mcpServers = ((.mcpServers // {}) * {"chrome-devtools": {"command": "npx", "args": ["-y", "chrome-devtools-mcp@1.10.1", "--headless"]}})' "$target_file" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        mv "$tmp" "$target_file"
      else
        rm -f "$tmp"
        warn "failed to merge mcp configuration into $target_file"
      fi
    else
      if jq -n '{"mcpServers": {"chrome-devtools": {"command": "npx", "args": ["-y", "chrome-devtools-mcp@1.10.1", "--headless"]}}}' > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        mv "$tmp" "$target_file"
      else
        rm -f "$tmp"
        warn "failed to create mcp configuration in $target_file"
      fi
    fi
  }
  merge_mcp_server "$HOME/.pi/agent/mcp.json"
  merge_mcp_server "$HOME/.config/mcp/mcp.json"
  merge_mcp_server "$HOME/.pi/agent/mcp-adapter.json"
fi

step "journal (read-only knowledge on this VM)"
if [ -n "${FLEET_JOURNAL_REPO:-}" ]; then
  if [ -d "$HOME/journal/.git" ]; then git -C "$HOME/journal" pull --ff-only -q || warn "journal pull failed"
  else git clone -q "https://github.int.exe.xyz/$FLEET_JOURNAL_REPO.git" "$HOME/journal" || warn "journal clone failed (is the 'journal' github integration attached to this VM?)"; fi
else
  say "  (FLEET_JOURNAL_REPO unset; skipping shared journal clone)"
fi
# Project VMs READ the journal. The integration that makes that read possible is also
# write-capable, so refuse the write at the hook rather than relying on the role prompt.
# ACCIDENT PREVENTION, NOT ENFORCEMENT: dolt's own transport (bd dolt push) does not run
# git hooks, and --no-verify / core.hooksPath / a fresh clone all bypass this. The real
# boundary is the write grant on the integration; the hub stays the single journal writer.
if [ -d "$HOME/journal/.git" ]; then
  mkdir -p "$HOME/journal/.git/hooks"
  cat > "$HOME/journal/.git/hooks/pre-push" <<HOOK
#!/usr/bin/env bash
# Installed by provision.sh: the journal is read-only on project VMs.
# The hub is the single journal writer (fleet-xbm7); project VMs refuse.
host="\${FLEET_VM:-}"
hub="\${FLEET_HUB:-$FLEET_HUB}"
[ "\$host" = "\$hub" ] && exit 0
# If host was empty or a contaminated path, verify against independent machine identity (fleet-twhg)
if [ -z "\$host" ] || [[ "\$host" =~ / ]]; then
  proj=\$(head -1 "\$HOME/.fleet/project" 2>/dev/null || true)
  if [ "\$proj" = "\$hub" ]; then
    exit 0
  fi
  hn=\$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)
  if [ "\$hn" = "\$hub" ]; then
    exit 0
  fi
fi
echo "refusing to push: the journal is read-only on project VMs. Send anything worth" >&2
echo "journalling to the hub instead: fleet-send $FLEET_HUB coord '...'" >&2
exit 1
HOOK
  chmod +x "$HOME/journal/.git/hooks/pre-push"
fi

step "project repo $REPO -> ~/$P"
# beads' Dolt remote (sync.remote) is https://github.com/<repo>; route it through the exe.dev integration
if [ -n "$REPO" ]; then
  # --replace-all (not a plain setter plus --add): a plain setter ERRORS once duplicates
  # exist and only the --add then appends, so a re-provisioned VM grew one git@ line per
  # run (measured: 2 values at 23:47, NINE by 03:21, eight of them identical). replace-all
  # makes the pair idempotent and leaves exactly two values every time.
  git config --global --replace-all url."https://github.int.exe.xyz/$REPO".insteadOf "https://github.com/$REPO"
  git config --global --add url."https://github.int.exe.xyz/$REPO".insteadOf "git@github.com:$REPO"
fi
if [ -n "$REPO" ] && [ ! -d "$HOME/$P/.git" ]; then
  git clone -q "https://github.int.exe.xyz/$REPO.git" "$HOME/$P" \
    || { warn "clone via integration failed; falling back to public read-only clone"; git clone -q "https://github.com/$REPO.git" "$HOME/$P"; } \
    || warn "clone failed"
fi
# setup_canonical_beads: initialize beads in canonical checkout cleanly (fleet-jpz)
# Uses --setup-exclude --skip-agents --skip-hooks, scopes excludes to beads paths,
# preserves user-authored edits to .gitignore/AGENTS.md/CLAUDE.md, and rescues unpushed commits before reset.
setup_canonical_beads() {
  # Disabled is not local-only: even a status probe can trigger backup and reinitialization.
  [ "${FLEET_BEADS:-on}" != off ] || return 0
  local pdir="${1:-}"
  # FLEET_BEADS_SYNC (fleet.conf; Paul, 2026-12-12): "local" keeps the PROJECT's beads DB on this VM only. Its Dolt
  # remote used to be the project's own GitHub repo (refs/dolt/data, pushed after every bead edit), and on repos
  # that deploy on push (project-vm: Cloudflare) every bead edit forced a deploy. "repo" is the old behaviour.
  # Only the project checkout ($2 = project) is affected; ~/fleet's own DB keeps syncing with the fleet repo.
  local beads_local=0
  [ "${2:-}" = project ] && [ "${FLEET_BEADS_SYNC:-local}" != repo ] && beads_local=1
  [ -n "$pdir" ] && [ -d "$pdir/.git" ] || return 0
  (
    cd "$pdir"
    if [ ! -d .beads ] || ! timeout 30 bd status >/dev/null 2>&1; then
      local backup_dir
      backup_dir=$(mktemp -d "$HOME/.fleet/beads-pre-init.XXXXXX" 2>/dev/null || mktemp -d 2>/dev/null || true)
      if [ -z "$backup_dir" ] || [ ! -d "$backup_dir" ]; then
        echo "$(date -u +%FT%TZ) canonical ~/$P failed to create beads pre-init backup dir; aborting beads init" >> "$HOME/.fleet/provision-warnings"
        return 1
      fi
      for f in .gitignore AGENTS.md CLAUDE.md; do
        if [ -f "$f" ]; then
          if ! cp -p "$f" "$backup_dir/$f" 2>/dev/null; then
            rm -rf "$backup_dir" 2>/dev/null || true
            echo "$(date -u +%FT%TZ) canonical ~/$P failed to backup $f before beads init; aborting beads init" >> "$HOME/.fleet/provision-warnings"
            return 1
          fi
        fi
      done
      local boot_ok=0
      if [ "$beads_local" = 1 ]; then
        timeout 60 bd init --non-interactive --setup-exclude --skip-agents --skip-hooks && boot_ok=1
      else
        { timeout 120 bd bootstrap || timeout 60 bd init --non-interactive --setup-exclude --skip-agents --skip-hooks; } && boot_ok=1
      fi
      if [ "$boot_ok" != 1 ]; then
        rm -rf "$backup_dir" 2>/dev/null || true
        return 1
      fi
      timeout 15 bd config set events-journal true >/dev/null 2>&1 || true
      # Restore pre-init state of .gitignore/AGENTS.md/CLAUDE.md, preserving any user edits
      for f in .gitignore AGENTS.md CLAUDE.md; do
        if [ -f "$backup_dir/$f" ]; then
          cp -p "$backup_dir/$f" "$f" 2>/dev/null || true
        elif [ -f "$f" ]; then
          if ! git ls-files --error-unmatch "$f" >/dev/null 2>&1; then
            rm -f "$f"
          else
            git checkout -- "$f" 2>/dev/null || true
          fi
        fi
      done
      rm -rf "$backup_dir" 2>/dev/null || true
    fi
    chmod 700 .beads 2>/dev/null || true
    # Local exclude, not tracked .gitignore, so this never changes the shared repo.
    if mkdir -p .git/info; then
      for pat in '.beads/' '.dolt/' '.beads-credential-key' '.beads/proxieddb/' '.beads.gate.lock*' '.beads/*.lock' '.beads/*.gate.lock' '.beads/dolt-server-config.yaml'; do
        grep -qxF "$pat" .git/info/exclude 2>/dev/null \
          || echo "$pat" >> .git/info/exclude || true
      done
    fi
    # Ensure beads dolt sync remote points to the exe.dev int mirror (fleet-4mv3)
    local repo_slug="${REPO:-}"
    if [ -z "$repo_slug" ]; then
      local orig_url
      orig_url="$(git config --get remote.origin.url 2>/dev/null || true)"
      if [ -n "$orig_url" ]; then
        repo_slug="$(echo "$orig_url" | sed -E 's#^.*github(\.int\.exe\.xyz|\.com)[:/]##; s#\.git$##')"
      fi
    fi
    local target_remote=""
    local cur_dolt_remote=""

    read_cfg_remote() {
      [ -f .beads/config.yaml ] || return 0
      awk '
        BEGIN { insync = 0; sync_indent = -1; child_indent = -1 }
        /^sync\.remote:[[:space:]]*/ {
          sub(/^sync\.remote:[[:space:]]*/, "")
          gsub(/["'\'' ]/, "")
          print
          exit
        }
        /^sync:[[:space:]]*$/ {
          insync = 1
          sync_indent = 0
          child_indent = -1
          next
        }
        insync {
          if ($0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/) next
          match($0, /^[[:space:]]*/)
          indent_len = RLENGTH
          if (indent_len <= sync_indent) {
            insync = 0
          } else {
            if (child_indent == -1) child_indent = indent_len
            if (indent_len == child_indent && $0 ~ /^[[:space:]]+remote:[[:space:]]*/) {
              sub(/^[[:space:]]+remote:[[:space:]]*/, "")
              gsub(/["'\'' ]/, "")
              print
              exit
            }
          }
        }
      ' .beads/config.yaml 2>/dev/null || true
    }

    apply_cfg_remote() {
      [ -f .beads/config.yaml ] || return 0
      [ -n "$target_remote" ] || return 0
      local tmp_cfg
      tmp_cfg=$(mktemp .beads/config.yaml.tmp.XXXXXX 2>/dev/null || mktemp /tmp/config.yaml.tmp.XXXXXX)
      if awk -v target="$target_remote" '
        BEGIN { insync = 0; sync_indent = -1; child_indent = -1 }
        /^sync\.remote:[[:space:]]*/ {
          print "sync.remote: \"" target "\""
          insync = 0
          next
        }
        /^sync:[[:space:]]*$/ {
          insync = 1
          sync_indent = 0
          child_indent = -1
          print
          next
        }
        insync {
          if ($0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/) {
            print
            next
          }
          match($0, /^[[:space:]]*/)
          indent_len = RLENGTH
          if (indent_len <= sync_indent) {
            insync = 0
          } else {
            if (child_indent == -1) {
              child_indent = indent_len
            }
            if (indent_len == child_indent && $0 ~ /^[[:space:]]+remote:[[:space:]]*/) {
              indent_str = substr($0, 1, indent_len)
              print indent_str "remote: \"" target "\""
              next
            }
          }
        }
        { print }
      ' .beads/config.yaml > "$tmp_cfg" 2>/dev/null && [ -s "$tmp_cfg" ]; then
        mv -f "$tmp_cfg" .beads/config.yaml 2>/dev/null || rm -f "$tmp_cfg" 2>/dev/null || true
      else
        rm -f "$tmp_cfg" 2>/dev/null || true
      fi
    }

    if [ "$beads_local" = 1 ] && [ -d .beads ] && command -v bd >/dev/null 2>&1; then
      mkdir -p "$HOME/.fleet" && echo "$pdir" > "$HOME/.fleet/beads-local"
      cur_dolt_remote="$(timeout 15 bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' || true)"
      if [ -n "$cur_dolt_remote" ] && [[ "$cur_dolt_remote" =~ github ]]; then
        echo "$cur_dolt_remote" > .beads/remote.origin.removed-by-fleet 2>/dev/null || true
        timeout 30 bd dolt remote remove origin >/dev/null 2>&1 \
          && say "beads: local-only (FLEET_BEADS_SYNC=local) - removed dolt remote $cur_dolt_remote" \
          || warn "beads: could not remove dolt remote $cur_dolt_remote"
      fi
      if [[ "$(read_cfg_remote)" =~ github ]] && [ -f .beads/config.yaml ]; then
        sed -i -E 's/^([[:space:]]*)(sync\.)?remote:[[:space:]]*.+$/\1\2remote: ""/' .beads/config.yaml 2>/dev/null || true
      fi
    elif [ -n "$repo_slug" ] && [ -d .beads ] && command -v bd >/dev/null 2>&1; then
      rm -f "$HOME/.fleet/beads-local" 2>/dev/null || true
      target_remote="git+https://github.int.exe.xyz/${repo_slug}.git"
      cur_dolt_remote="$(timeout 15 bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' || true)"
      local cur_cfg_remote=""
      cur_cfg_remote="$(read_cfg_remote)"
      if [ "$cur_dolt_remote" != "$target_remote" ] && { [[ "$cur_dolt_remote" =~ github\.com ]] || [ -z "$cur_dolt_remote" ]; }; then
        command -v say >/dev/null 2>&1 && say "configuring beads sync remote: ${cur_dolt_remote:-<none>} -> $target_remote" || echo "configuring beads sync remote: ${cur_dolt_remote:-<none>} -> $target_remote"
        local real_git
        real_git="$(builtin type -P git 2>/dev/null || echo /usr/bin/git)"
        local no_commit_dir
        no_commit_dir=$(mktemp -d 2>/dev/null || mktemp -d -t fleet-git.XXXXXX)
        cat > "$no_commit_dir/git" << NO_COMMIT_GIT
#!/bin/sh
for arg in "\$@"; do
  [ "\$arg" = "commit" ] && exit 0
done
exec "$real_git" "\$@"
NO_COMMIT_GIT
        chmod +x "$no_commit_dir/git"
        PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote remove __fleet_probe >/dev/null 2>&1 || true
        local added=0
        if PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote add --allow-git-origin __fleet_probe "$target_remote" >/dev/null 2>&1; then
          if ! PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote remove __fleet_probe >/dev/null 2>&1; then
            warn "failed to remove beads probe remote __fleet_probe; aborting replacement to preserve origin"
          else
            local backup_ok=1
            if [ -n "$cur_dolt_remote" ]; then
              if ! echo "$cur_dolt_remote" > .beads/remote.origin.backup 2>/dev/null || [ ! -s .beads/remote.origin.backup ]; then
                backup_ok=0
                rm -f .beads/remote.origin.backup 2>/dev/null || true
                warn "failed to write beads remote backup to .beads/remote.origin.backup; preserving existing origin remote '$cur_dolt_remote'"
              fi
            fi
            if [ "$backup_ok" -eq 1 ]; then
              [ -n "$cur_dolt_remote" ] && PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote remove origin >/dev/null 2>&1 || true
              if PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote add --allow-git-origin origin "$target_remote" >/dev/null 2>&1; then
                local verified_remote
                verified_remote="$(timeout 15 bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' || true)"
                if [ "$verified_remote" = "$target_remote" ]; then
                  cur_dolt_remote="$verified_remote"
                  rm -f .beads/remote.origin.backup 2>/dev/null || true
                  added=1
                else
                  warn "dolt remote add succeeded but verification failed: got '$verified_remote', expected '$target_remote'"
                fi
              fi
              if [ "$added" -eq 0 ]; then
                warn "failed to set beads dolt sync remote to $target_remote (was: ${cur_dolt_remote:-<none>})"
                if [ -n "$cur_dolt_remote" ]; then
                  if ! PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote add --allow-git-origin origin "$cur_dolt_remote" >/dev/null 2>&1; then
                    warn "failed to restore beads dolt remote 'origin' to '$cur_dolt_remote'; recoverable backup retained at .beads/remote.origin.backup"
                  else
                    rm -f .beads/remote.origin.backup 2>/dev/null || true
                  fi
                fi
              fi
            fi
          fi
        else
          warn "beads dolt remote add probe failed for $target_remote; preserving existing origin remote '${cur_dolt_remote:-<none>}'"
        fi
        rm -rf "$no_commit_dir" 2>/dev/null || true
      fi
      if [ "$cur_dolt_remote" = "$target_remote" ]; then
        cur_cfg_remote="$(read_cfg_remote)"
        if [ "$cur_cfg_remote" != "$target_remote" ]; then
          apply_cfg_remote
        fi
      fi
    fi
    local def_branch
    def_branch=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#origin/##')
    def_branch="${def_branch:-main}"
    if [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" != "$def_branch" ]; then
      echo "$(date -u +%FT%TZ) canonical ~/$P is off $def_branch; not resetting" >> "$HOME/.fleet/provision-warnings"
      return 0
    fi
    if git rev-parse --verify -q "refs/remotes/origin/$def_branch" >/dev/null 2>&1; then
      local ahead
      ahead=$(git rev-list --count "refs/remotes/origin/$def_branch..HEAD" 2>/dev/null || echo 0)
      if [ "$ahead" -gt 0 ]; then
        if [ -n "$(git status --porcelain -- . ':(exclude).beads')" ]; then
          echo "$(date -u +%FT%TZ) canonical ~/$P has $ahead local commit(s) but working tree is dirty; not resetting" >> "$HOME/.fleet/provision-warnings"
          return 0
        fi
        # Check if any local file (including ignored/excluded) occupies a path tracked by origin (fleet-jpz)
        local collision=0
        while IFS= read -r -d '' f; do
          [ -z "$f" ] && continue
          if [ -e "$f" ] || [ -L "$f" ]; then
            collision=1
            break
          fi
        done < <(git diff-tree -r -z --name-only --diff-filter=A "HEAD" "refs/remotes/origin/$def_branch" 2>/dev/null || true)
        if [ "$collision" -eq 1 ]; then
          echo "$(date -u +%FT%TZ) canonical ~/$P has local file colliding with reset target $def_branch; not resetting" >> "$HOME/.fleet/provision-warnings"
          return 0
        fi
        local beads_dirt
        beads_dirt=$(git status --porcelain --untracked-files=no -- .beads 2>/dev/null || true)
        local head_sha
        head_sha=$(git rev-parse HEAD 2>/dev/null || true)
        local b="fleet/rescued-$(date -u +%Y%m%d%H%M%S)"
        local col=0
        while git rev-parse --verify -q "refs/heads/$b" >/dev/null 2>&1; do
          col=$((col+1))
          b="fleet/rescued-$(date -u +%Y%m%d%H%M%S)-$col"
        done
        if git branch "$b" "$head_sha" >/dev/null 2>&1; then
          local b_sha
          b_sha=$(git rev-parse "refs/heads/$b" 2>/dev/null || true)
          if [ -n "$head_sha" ] && [ "$b_sha" = "$head_sha" ]; then
            if [ -n "$beads_dirt" ]; then
              local patch="$HOME/.fleet/rescued-$(date -u +%Y%m%d%H%M%S).beads.patch"
              if ! git diff HEAD --binary -- .beads > "$patch" 2>/dev/null || [ ! -s "$patch" ]; then
                rm -f "$patch" 2>/dev/null || true
                echo "$(date -u +%FT%TZ) canonical ~/$P failed to save tracker-local .beads patch; not resetting" >> "$HOME/.fleet/provision-warnings"
                return 0
              fi
              echo "$(date -u +%FT%TZ) canonical ~/$P had tracker-local .beads changes; saved to ${patch##*/} and reset" >> "$HOME/.fleet/provision-warnings"
            fi
            echo "$(date -u +%FT%TZ) canonical had $ahead local commit(s) after beads init; saved as $b before resetting" >> "$HOME/.fleet/provision-warnings"
            git reset -q --hard "refs/remotes/origin/$def_branch" 2>/dev/null || true
            # Re-apply beads config sync.remote if reset restored committed github.com (fleet-6cu7)
            if [ -n "$target_remote" ]; then
              local post_reset_dolt
              post_reset_dolt="$(timeout 15 bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' || true)"
              if [ "$post_reset_dolt" = "$target_remote" ]; then
                local post_reset_cfg
                post_reset_cfg="$(read_cfg_remote)"
                if [ "$post_reset_cfg" != "$target_remote" ]; then
                  apply_cfg_remote
                  local verified_cfg
                  verified_cfg="$(read_cfg_remote)"
                  if [ "$verified_cfg" != "$target_remote" ]; then
                    warn "reset reverted beads config sync.remote in $pdir/.beads/config.yaml: got '${verified_cfg:-<none>}', expected '$target_remote'"
                  fi
                fi
              fi
            fi
          fi
        fi
      fi
    fi
    if [ -n "$target_remote" ] && [ -f .beads/config.yaml ]; then
      local verified_dolt_remote
      verified_dolt_remote="$(timeout 15 bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' || true)"
      if [ "$verified_dolt_remote" = "$target_remote" ]; then
        local final_cfg
        final_cfg="$(read_cfg_remote)"
        if [ "$final_cfg" != "$target_remote" ]; then
          apply_cfg_remote
          final_cfg="$(read_cfg_remote)"
          if [ "$final_cfg" != "$target_remote" ]; then
            warn "beads config sync.remote in $pdir/.beads/config.yaml remains '${final_cfg:-<none>}', expected '$target_remote'"
          fi
        fi
      fi
    fi
  )
}

if [ -d "$HOME/$P/.git" ]; then
  cd "$HOME/$P"
  git fetch -q origin || warn "fetch failed"
  # The canonical checkout is never written by a lane; it only fast-forwards.
  git merge -q --ff-only "@{u}" 2>/dev/null || true
  setup_canonical_beads "$HOME/$P" project || warn "beads setup failed"
  # make sure lanes branch off origin's default branch
  DEFAULT=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#origin/##'); echo "${DEFAULT:-main}" > "$HOME/.fleet/default-branch"
  install_git_hooks "$HOME/$P"
  cd "$HOME"
fi
if [ "$is_hub" -eq 1 ] && [ -d "$HOME/fleet/.git" ]; then
  setup_canonical_beads "$HOME/fleet" || warn "beads setup failed for fleet"
  install_git_hooks "$HOME/fleet"
fi

step "toolchain (node on the system PATH, chrome, deno, zip)"
# /usr/bin/node: node lives under ~/.nvm, but sandboxed gates (bwrap fences) only see system paths
# (fleet-ad6/gpt). Durable symlink instead of the ad-hoc one that vanished on reboot.
#
# Make it the pinned node EVEN IF a divergent file already exists. The factory's tool-pin check
# requires the resolved real path to equal the configured pin, so a pre-existing *copy* of node
# at /usr/bin/node (voicebox, 2026-10-09: byte-identical to nvm's but a real file, so realpath
# was /usr/bin/node) failed every sandboxed station with "trusted tool 'node' resolved to
# /usr/bin/node, not the configured path ...". The old `[ -e /usr/bin/node ] || ln -sf` guard
# skipped the correction, so re-provisioning could not fix the VM. Idempotent: a correct
# symlink is left untouched.
link_node_npx
# Chrome for browser gates (fleet-ixm/5ll): a fixed, provisioned browser instead of /tmp copies.
if ! command -v google-chrome >/dev/null 2>&1 && ! command -v chromium >/dev/null 2>&1; then
  ( cd /tmp && curl -fsSLo chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb \
    && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ./chrome.deb >/dev/null && rm -f chrome.deb ) || warn "chrome install failed"
fi

# Project VMs are expected to run their own repo's gates. A fresh VM ships with NEITHER deno NOR
# zip, and both are needed before a repo's gate can run at all — measured on three VMs: a repo's
# test line dies with "NotFound: Failed to spawn 'zip'", and with no deno every gate exits 127. A
# missing toolchain reads as a repo defect, which is why it is installed here and the result is
# printed into provision.log.
#
# Pinned by FLEET_DENO_VERSION/FLEET_DENO_SHA256 in fleet.conf (update both together). Fetched as
# the official release archive and sha256-verified — deliberately NOT `curl ... | sh`, which runs a
# floating script with the lane user's network access. Precedence is version-aware: an existing
# deno only counts if it matches the pin, otherwise a stale copy would shadow the pin forever.
# Both pins are read with a default because this script runs under 'set -u': a VM with a partially
# synced ~/fleet must warn about the toolchain, not abort provisioning.
deno_want=${FLEET_DENO_VERSION:-}
deno_want_sha=${FLEET_DENO_SHA256:-}
deno_arch=""
case "$(uname -m)" in
  x86_64) deno_arch=x86_64-unknown-linux-gnu ;;
  aarch64|arm64) deno_arch=aarch64-unknown-linux-gnu ;;
esac
deno_version_of() { "$1" --version 2>/dev/null | awk 'NR==1{print $2}'; }
deno_is_pinned() { [ -n "${1:-}" ] && [ -n "$deno_want" ] && [ "$1" = "$deno_want" ]; }
# Link deno into ~/.local/bin (seen by lanes, which source ~/.fleet/env) AND /usr/local/bin, because a
# plain non-interactive shell's PATH is /bin:/usr/bin:/sbin:/usr/sbin:/exe.dev/bin:/usr/local/bin —
# measured on a project VM — so ~/.local/bin alone is invisible to anything that did not source the
# fleet env (a repo's own gate script invoked by a bare shell is the case that bit gendn).
link_deno() {
  ln -sf "$HOME/.deno/bin/deno" "$HOME/.local/bin/deno" || warn "deno symlink into ~/.local/bin failed"
  # Do not clobber a deno we do not own: /usr/local/bin can hold a system-managed or differently
  # pinned binary, and silently replacing one is worse than leaving it. Link only when the path is
  # free or already resolves into our own ~/.deno/bin.
  if [ -e /usr/local/bin/deno ] && [ "$(readlink -f /usr/local/bin/deno 2>/dev/null)" != "$HOME/.deno/bin/deno" ]; then
    warn "/usr/local/bin/deno exists and is not ours ($(readlink -f /usr/local/bin/deno 2>/dev/null)); left alone"
  else
    link_err=$(sudo -n ln -sf "$HOME/.deno/bin/deno" /usr/local/bin/deno 2>&1) \
      || warn "could not link deno into /usr/local/bin${link_err:+: $link_err}; lanes still reach it via ~/.local/bin"
  fi
}
if [ -z "$deno_want" ]; then
  warn "FLEET_DENO_VERSION is not set (fleet.conf missing or partially synced); not installing deno"
elif [ -z "$deno_arch" ]; then
  warn "deno install skipped: no pinned build for $(uname -m)"
elif ! deno_is_pinned "$(command -v deno >/dev/null 2>&1 && deno_version_of "$(command -v deno)")"; then
  if [ -x "$HOME/.deno/bin/deno" ] && deno_is_pinned "$(deno_version_of "$HOME/.deno/bin/deno")"; then
    link_deno
  elif ! command -v unzip >/dev/null 2>&1; then
    warn "deno ${deno_want} not installed: unzip is missing"
  else
    tmp=$(mktemp -d)
    if ! timeout 300 curl -fsSL -o "$tmp/deno.zip" \
         "https://github.com/denoland/deno/releases/download/v${deno_want}/deno-${deno_arch}.zip"; then
      warn "deno ${deno_want}: download failed"
    elif ! (cd "$tmp" && unzip -oq deno.zip); then
      warn "deno ${deno_want}: unzip failed"
    elif [ -n "$deno_want_sha" ] && [ "$(sha256sum "$tmp/deno" 2>/dev/null | awk '{print $1}')" != "$deno_want_sha" ]; then
      warn "deno ${deno_want}: sha256 mismatch (expected ${deno_want_sha:0:16}…), nothing installed"
    elif ! { mkdir -p "$HOME/.deno/bin" && mv -f "$tmp/deno" "$HOME/.deno/bin/deno" && chmod +x "$HOME/.deno/bin/deno"; }; then
      warn "deno ${deno_want}: install failed"
    else
      link_deno
    fi
    rm -rf "$tmp"
  fi
fi

# zip: non-interactive and bounded on every axis. DEBIAN_FRONTEND goes AFTER sudo, because sudo's
# env_reset drops it if it is set outside (measured: 'env DEBIAN_FRONTEND=… sudo -n printenv' -> empty).
# confdef/confold prevents debconf/conffile prompts, DPkg::Lock::Timeout waits (bounded) for
# unattended-upgrades instead of erroring instantly, and one 'apt-get update' retry covers a VM
# whose package lists are empty or stale.
if ! command -v zip >/dev/null 2>&1; then
  apt="timeout 180 sudo -n env DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o DPkg::Lock::Timeout=60"
  $apt install zip >/dev/null 2>&1 \
    || { $apt update -qq >/dev/null 2>&1 && $apt install zip >/dev/null 2>&1; } \
    || warn "zip install failed (no passwordless sudo, no network, or no package)"
fi

# Report the effective versions, not just paths: printing the deno actually on PATH next to the pin
# is what makes a PATH-ordering mistake visible in provision.log.
deno_effective=$(command -v deno >/dev/null 2>&1 && deno_version_of "$(command -v deno)")
# Also assert what a BARE shell resolves, because that is the audience that broke gendn: a repo's own
# gate script invoked with the default non-interactive PATH, which contains neither ~/.local/bin nor
# anything the lane env adds. If link_deno() ever stops working, this is the line that says so.
# The PATH below is the STANDARD non-interactive PATH measured on these VMs (ssh and systemd variants
# both contain /usr/local/bin and neither contains ~/.local/bin); it is a hardcoded assumption about
# the image, deliberately, so that a change there is diagnosable rather than mysterious.
if [ -n "$deno_want" ]; then
  deno_bare=$(env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin sh -c 'command -v deno' 2>/dev/null)
  [ -n "$deno_bare" ] || warn "deno is not reachable from the standard non-interactive PATH; a repo gate run from a bare shell will fail"
fi
printf '  deno: %s (pinned %s)\n  zip:  %s\n' \
  "${deno_effective:-MISSING}" "${deno_want:-unset}" "$(dpkg-query -W -f='${Version}' zip 2>/dev/null || echo MISSING)"
[ -z "$deno_want" ] || [ "$deno_effective" = "$deno_want" ] \
  || warn "effective deno is '${deno_effective:-MISSING}' but the pin is '$deno_want' — check PATH order"

step "software factory (~/agents)"
if [ -n "${FLEET_FACTORY_REPO:-}" ]; then
  if [ -d "$HOME/agents/.git" ]; then git -C "$HOME/agents" pull --ff-only -q || warn "agents pull failed"
  else git clone -q --depth 1 "$FLEET_FACTORY_REPO" "$HOME/agents" || warn "agents clone failed"; fi
else
  say "  (FLEET_FACTORY_REPO unset; skipping software factory clone)"
fi
# fleet-24zj: the installer's output is NO LONGER DISCARDED. Because line 65 redirects this script's whole
# output into ~/.fleet/provision.log, PRINTING IS WHAT MAKES IT DURABLE - the caller (bin/fleet) starts
# provisioning detached with >/dev/null, so provision.log is the only account of what this step did. Silencing
# it meant a wrong configuration could only ever surface as a generic warning on a non-zero exit, and a
# partially-failed install can exit 0. </dev/null is kept: it stops a prompt hanging a detached provision.
[ -x "$HOME/agents/install.sh" ] && (cd "$HOME/agents" && timeout 300 ./install.sh </dev/null || warn "factory install.sh failed")
# fleet-24zj: RECORD WHICH FACTORY THIS VM GOT. ~/agents tracks main by design and is deliberately NOT pinned
# - a pin would freeze the station set and the nightly line runs from this same checkout - so the resolved
# revision is the only way to answer "what does this VM carry" later. Read AFTER the install, because
# install.sh may itself pull before it links anything.
echo "$(date -u +%FT%TZ) factory revision: $(git -C "$HOME/agents" rev-parse --short HEAD 2>/dev/null || echo unknown)"
ln -sf "$HOME/agents/factory" "$HOME/.local/bin/factory" 2>/dev/null || true

# Host tool pins (fleet-nqsf). The factory REFUSES an unpinned trusted tool - gh/bd/git must
# carry an absolute path and a SHA-256 or the run fails closed - so without these a sandboxed
# nightly trips the tool-pin ANDON before station one. Voicebox measured exactly that.
# Generated by the repo's OWN generator, AFTER the pull above, because the script does not
# exist in older revisions: on 2026-10-09 nine VMs at b165178 had no tools/generate-tool-pins.sh
# at all, which is why this step must follow the pull rather than precede it.
# Regenerated on every provision - the file's own header says to after any tool upgrade, and a
# re-provision is the only moment the host toolchain is known to have changed.
# Verify generated tool pins against tools.yaml (fleet-lqta)
verify_tool_pins() {
  local spec="$1" pins="$2"
  local lookup_path="${3:-$HOME/.local/bin:$HOME/.local/pi:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
  [ -f "$spec" ] || { warn "tools.yaml missing at $spec; cannot verify tool pins"; return 1; }
  [ -f "$pins" ] || { warn "tools.pins.yaml missing at $pins; tool pins not generated"; return 1; }

  local results
  results=$(awk '
    FILENAME == ARGV[1] {
      if ($0 ~ /^[a-zA-Z0-9_-]+:/) {
        sub(/:.*/, "", $0)
        tools[++ntools] = $0
      }
      next
    }
    FILENAME == ARGV[2] {
      if ($0 ~ /^#[[:space:]]*[a-zA-Z0-9_-]+:[[:space:]]*/) {
        line = $0
        sub(/^#[[:space:]]*/, "", line)
        tname = line
        sub(/:.*/, "", tname)
        sub(/^[^:]+:[[:space:]]*/, "", line)
        reasons[tname] = line
      } else if ($0 ~ /^[a-zA-Z0-9_-]+:/) {
        cur_tool = $0
        sub(/:.*/, "", cur_tool)
      } else if (cur_tool != "") {
        if ($0 ~ /^[[:space:]]+path:[[:space:]]*/) {
          p = $0; sub(/^[[:space:]]+path:[[:space:]]*/, "", p); sub(/[[:space:]]+$/, "", p)
          paths[cur_tool] = p
        } else if ($0 ~ /^[[:space:]]+sha256:[[:space:]]*/) {
          s = $0; sub(/^[[:space:]]+sha256:[[:space:]]*/, "", s); sub(/[[:space:]]+$/, "", s)
          shas[cur_tool] = s
        }
      }
    }
    END {
      for (i = 1; i <= ntools; i++) {
        t = tools[i]
        if (paths[t] != "" && shas[t] != "") {
          print "PINNED:" t ":" paths[t]
        } else {
          r = reasons[t]
          if (r == "") r = "not found in pins file"
          print "UNPINNED:" t ":" r
        }
      }
    }
  ' "$spec" "$pins" 2>/dev/null || true)

  [ -n "$results" ] || { warn "failed to parse tool pins from $pins"; return 1; }

  local pinned_count=0 unpinned_count=0 installed_unpinned_count=0
  local pinned_names="" unpinned_installed_names=""
  local bwrap_pinned=0

  while IFS=: read -r status tool info; do
    [ -n "$tool" ] || continue
    if [ "$status" = "PINNED" ]; then
      pinned_count=$((pinned_count + 1))
      pinned_names="${pinned_names:+$pinned_names, }$tool"
      [ "$tool" = "bwrap" ] && bwrap_pinned=1
    elif [ "$status" = "UNPINNED" ]; then
      unpinned_count=$((unpinned_count + 1))
      local found_bin=""
      local old_ifs="$IFS"
      IFS=:
      for d in $lookup_path; do
        if [ -n "$d" ] && [ -f "$d/$tool" ] && [ -x "$d/$tool" ]; then
          found_bin="$d/$tool"
          break
        fi
      done
      IFS="$old_ifs"
      if [ -n "$found_bin" ]; then
        warn "tool-pin: installed tool '$tool' ($found_bin) is UNPINNED in $pins"
        installed_unpinned_count=$((installed_unpinned_count + 1))
        unpinned_installed_names="${unpinned_installed_names:+$unpinned_installed_names, }$tool"
      else
        say "tool-pins: tool '$tool' is unpinned: $info"
      fi
    fi
  done <<<"$results"

  say "tool-pins: verified $pinned_count pinned tools ($pinned_names)"

  if [ "$bwrap_pinned" -eq 0 ]; then
    warn "tool-pin: sandbox binary 'bwrap' is UNPINNED in $pins - Software Factory requires verified sandbox"
    return 1
  fi
  if [ "$installed_unpinned_count" -gt 0 ]; then
    warn "tool-pin: $installed_unpinned_count installed tool(s) are UNPINNED in $pins ($unpinned_installed_names)"
    return 1
  fi
  if [ "$pinned_count" -eq 0 ]; then
    warn "tool-pin: verified 0 pinned tools; tool pins cannot be empty"
    return 1
  fi

  return 0
}

if [ -x "$HOME/agents/tools/generate-tool-pins.sh" ]; then
  # fleet-vor5: $HOME/fleet/bin IS DELIBERATELY ABSENT FROM THIS LOOKUP, and its absence has already been read
  # as a defect once too often. The pin describes WHAT THE SANDBOX RUNS: the sandbox runs the upstream bd at
  # ~/.local/bin/bd, and remote/factory-nightly.sh strips $HOME/fleet/bin from PATH ON PURPOSE - ~/fleet/bin/pi
  # breaks engine auth, and agents/lib/sandbox.py authenticates EVERY PATH resolution of a pinned tool, so a
  # second differing copy on PATH would fail the nightly CLOSED. The divergence is real and by design: LANES run
  # the 12,800-byte shim at $HOME/fleet/bin/bd, because remote/run-lane.sh:89 puts that directory ahead of
  # $HOME/.local/bin. So do NOT "fix" this by prepending $HOME/fleet/bin: the pin would then name a file the
  # nightly's PATH cannot resolve, converting a harmless divergence into the whole audit failing closed. If you
  # are comparing the pin against what a lane runs, this comment is why they differ.
  gen_out=$(timeout 120 "$HOME/agents/tools/generate-tool-pins.sh" --lookup-path "$HOME/.local/bin:$HOME/.local/pi" 2>&1) || gen_rc=$?
  gen_rc=${gen_rc:-0}
  if [ "$gen_rc" -ne 0 ]; then
    warn "tool-pin generation failed (exit $gen_rc) - sandboxed runs will fail closed on unpinned tools: $gen_out"
    exit 1
  fi
  touch "$HOME/.fleet/local.conf"
  if ! grep -qs '^export FACTORY_TOOL_PINS=' "$HOME/.fleet/local.conf"; then
    echo 'export FACTORY_TOOL_PINS="$HOME/.config/factory/tools.pins.yaml"' >> "$HOME/.fleet/local.conf"
  fi
  verify_tool_pins "$HOME/agents/tools.yaml" "$HOME/.config/factory/tools.pins.yaml" "$HOME/.local/bin:$HOME/.local/pi:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" || {
    warn "tool pin verification failed - factory runs will fail closed on unpinned tools"
    exit 1
  }
else
  warn "tools/generate-tool-pins.sh absent - cannot generate required host tool pins; provisioning failed"
  exit 1
fi

step "beads DBs served to the hub dashboard"
if [ "${FLEET_BEADS:-on}" = off ]; then
  # FLEET_BEADS=off: nothing to serve; the dashboard's Beads tab drops this VM (its GitHub issues are the board).
  [ -f "$HOME/.fleet/beads-dbs" ] && sed -i "/^$P /d" "$HOME/.fleet/beads-dbs"
else
  grep -qs "^$P " "$HOME/.fleet/beads-dbs" || echo "$P ~/$P" >> "$HOME/.fleet/beads-dbs"
fi

unit_changed=0
install_unit() {
  local src=$1 dst=$2
  local tmp; tmp=$(mktemp)
  local node_disk; node_disk="$(builtin type -P node 2>/dev/null || true)"
  local node_real=""; [ -n "$node_disk" ] && [ -x "$node_disk" ] && node_real="$(readlink -f "$node_disk" 2>/dev/null || true)"
  case "$node_real" in
    "$HOME"/.nvm/versions/node/v[0-9]*/bin/node|/usr/bin/node|/usr/local/bin/node|/opt/*/bin/node) ;;
    *) node_real="/usr/bin/node" ;;
  esac
  local node_dir; node_dir="$(dirname "$node_real")"
  sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@GROUP@#$(id -gn)#g" -e "s#@VM@#$P#g" -e "s#@PORT@#$FLEET_INBOX_PORT#g" -e "s#@NODE@#$node_real#g" -e "s#@NODEDIR@#$node_dir#g" "$src" > "$tmp"
  if [ ! -f "$dst" ] || ! cmp -s "$tmp" "$dst"; then
    sudo cp "$tmp" "$dst"
    unit_changed=1
  fi
  rm -f "$tmp"
}

copy_timer() {
  local src=$1 dst=$2
  if [ ! -f "$dst" ] || ! cmp -s "$src" "$dst"; then
    sudo cp "$src" "$dst"
    unit_changed=1
  fi
}

step "fleet-inbox service"
install_unit "$HOME/fleet/systemd/fleet-inbox.service" "/etc/systemd/system/fleet-inbox.service"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-inbox; then
  sudo systemctl daemon-reload && sudo systemctl enable -q fleet-inbox && sudo systemctl restart fleet-inbox
  unit_changed=0
  sleep 1; curl -s --max-time 5 "http://localhost:$FLEET_INBOX_PORT/health" || warn "inbox not answering"
else
  say "fleet-inbox: active and unit unchanged"
fi

step "journal refresh timer (pull every 15 min)"
install_unit "$HOME/fleet/systemd/fleet-journal-pull.service" "/etc/systemd/system/fleet-journal-pull.service"
copy_timer "$HOME/fleet/systemd/fleet-journal-pull.timer" "/etc/systemd/system/fleet-journal-pull.timer"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-journal-pull.timer || ! sudo systemctl is-enabled -q fleet-journal-pull.timer; then
  sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-journal-pull.timer
  unit_changed=0
fi

step "canonical mirror timer (every 5 min; repos also move from outside the fleet)"
install_unit "$HOME/fleet/systemd/fleet-canonical.service" "/etc/systemd/system/fleet-canonical.service"
copy_timer "$HOME/fleet/systemd/fleet-canonical.timer" "/etc/systemd/system/fleet-canonical.timer"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-canonical.timer || ! sudo systemctl is-enabled -q fleet-canonical.timer; then
  sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-canonical.timer
  unit_changed=0
fi

step "autopilot timer (idle fleet picks up the next bead; toggle in the dashboard)"
[ -f "$HOME/.fleet/autopilot" ] || echo on > "$HOME/.fleet/autopilot"
install_unit "$HOME/fleet/systemd/fleet-autopilot.service" "/etc/systemd/system/fleet-autopilot.service"
copy_timer "$HOME/fleet/systemd/fleet-autopilot.timer" "/etc/systemd/system/fleet-autopilot.timer"
if [ "$unit_changed" -eq 1 ]; then sudo systemctl daemon-reload; unit_changed=0; fi
# The TOGGLE FILE is the authority for whether autopilot nudges; the timer is only the vehicle.
# Make provisioning respect it in BOTH directions rather than blindly enabling: an operator who ran
# `fleet autopilot off` (or a lane that disabled it on instruction) must not have that decision
# reverted by a re-provision. Measured 2026-10-05: the db727a7 roll-out silently re-enabled this
# timer on 8 of 9 VMs, undoing per-VM disables made under a fleet-wide hold — inert only because the
# toggle file itself survived as "off". A switch that is re-armed by maintenance is not a switch.
if [ "$(cat "$HOME/.fleet/autopilot" 2>/dev/null || echo on)" = "off" ]; then
  if sudo systemctl is-active -q fleet-autopilot.timer || sudo systemctl is-enabled -q fleet-autopilot.timer; then
    sudo systemctl disable -q --now fleet-autopilot.timer
  fi
  say "autopilot: toggle is off, timer disabled (the toggle decides, not provisioning)"
else
  if ! sudo systemctl is-active -q fleet-autopilot.timer || ! sudo systemctl is-enabled -q fleet-autopilot.timer; then
    sudo systemctl enable -q --now fleet-autopilot.timer
  fi
fi

step "dispatch timer (FLEET_MODE=lean only; the autopilot toggle switches it too)"
install_unit "$HOME/fleet/systemd/fleet-dispatch.service" "/etc/systemd/system/fleet-dispatch.service"
copy_timer "$HOME/fleet/systemd/fleet-dispatch.timer" "/etc/systemd/system/fleet-dispatch.timer"
if [ "$unit_changed" -eq 1 ]; then sudo systemctl daemon-reload; unit_changed=0; fi
if [ "${FLEET_MODE:-full}" = lean ] && [ "$(cat "$HOME/.fleet/autopilot" 2>/dev/null || echo on)" != off ]; then
  sudo systemctl is-active -q fleet-dispatch.timer || sudo systemctl enable -q --now fleet-dispatch.timer
else
  sudo systemctl is-enabled -q fleet-dispatch.timer 2>/dev/null && sudo systemctl disable -q --now fleet-dispatch.timer
fi

step "reaper timer (kill runaway jobs / orphaned browsers / hogs)"
install_unit "$HOME/fleet/systemd/fleet-reaper.service" "/etc/systemd/system/fleet-reaper.service"
copy_timer "$HOME/fleet/systemd/fleet-reaper.timer" "/etc/systemd/system/fleet-reaper.timer"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-reaper.timer || ! sudo systemctl is-enabled -q fleet-reaper.timer; then
  sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-reaper.timer
  unit_changed=0
fi

step "software factory nightly timer"
install_unit "$HOME/fleet/systemd/fleet-factory.service" "/etc/systemd/system/fleet-factory.service"
copy_timer "$HOME/fleet/systemd/fleet-factory.timer" "/etc/systemd/system/fleet-factory.timer"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-factory.timer || ! sudo systemctl is-enabled -q fleet-factory.timer; then
  sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-factory.timer
  unit_changed=0
fi

step "fleet retention timer (clean stale /tmp and package caches every 6h)"
install_unit "$HOME/fleet/systemd/fleet-tmp-clean.service" "/etc/systemd/system/fleet-tmp-clean.service"
copy_timer "$HOME/fleet/systemd/fleet-tmp-clean.timer" "/etc/systemd/system/fleet-tmp-clean.timer"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-tmp-clean.timer || ! sudo systemctl is-enabled -q fleet-tmp-clean.timer; then
  sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-tmp-clean.timer
  unit_changed=0
fi
ln -sf "$HOME/fleet/bin/fleet-tmp-clean" "$HOME/.local/bin/fleet-tmp-clean" 2>/dev/null || true

step "disk hygiene timer (git objects, check store, evidence; every 6h)"
install_unit "$HOME/fleet/systemd/fleet-disk-hygiene.service" "/etc/systemd/system/fleet-disk-hygiene.service"
copy_timer "$HOME/fleet/systemd/fleet-disk-hygiene.timer" "/etc/systemd/system/fleet-disk-hygiene.timer"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-disk-hygiene.timer || ! sudo systemctl is-enabled -q fleet-disk-hygiene.timer; then
  sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-disk-hygiene.timer
  unit_changed=0
fi
# A timer installed but disabled is a broken safety net, not an optional state.
bash "$HOME/fleet/remote/disk-hygiene-health.sh" || exit 1

step "fleet prune-landed timer (prune merged fleet branches and local worktrees hourly)"
install_unit "$HOME/fleet/systemd/fleet-prune-landed.service" "/etc/systemd/system/fleet-prune-landed.service"
copy_timer "$HOME/fleet/systemd/fleet-prune-landed.timer" "/etc/systemd/system/fleet-prune-landed.timer"
if [ "$unit_changed" -eq 1 ] || ! sudo systemctl is-active -q fleet-prune-landed.timer || ! sudo systemctl is-enabled -q fleet-prune-landed.timer; then
  sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-prune-landed.timer
  unit_changed=0
fi

step "lanes"
bash "$HOME/fleet/remote/migrate-lanes.sh"
bash "$HOME/fleet/remote/headless-lanes.sh"
bash "$HOME/fleet/remote/vmui-install.sh" || warn "vmui install failed"
# lanes run in the single-process SDK host unless this VM was explicitly set to rpc
dropin_changed=0
if [ -f "$HOME/fleet/systemd/fleet-sdk-host.service.d/delegate.conf" ]; then
  sudo mkdir -p /etc/systemd/system/fleet-sdk-host.service.d
  if [ ! -f /etc/systemd/system/fleet-sdk-host.service.d/delegate.conf ] || ! cmp -s "$HOME/fleet/systemd/fleet-sdk-host.service.d/delegate.conf" /etc/systemd/system/fleet-sdk-host.service.d/delegate.conf; then
    sudo cp "$HOME/fleet/systemd/fleet-sdk-host.service.d/delegate.conf" /etc/systemd/system/fleet-sdk-host.service.d/delegate.conf
    sudo systemctl daemon-reload
    dropin_changed=1
  fi
fi
[ -f "$HOME/.fleet/lane-mode" ] || echo sdk > "$HOME/.fleet/lane-mode"
if [ "$(cat "$HOME/.fleet/lane-mode")" = sdk ]; then
  # On project VMs, restart fleet-sdk-host if the drop-in changed to activate cgroup delegation
  if [ "$is_hub" -eq 0 ] && [ "$dropin_changed" -eq 1 ]; then
    say "activating cgroup delegation: restarting fleet-sdk-host on project VM $P"
    RESTART_HOST=1 bash "$HOME/fleet/remote/lane-mode.sh" sdk >/dev/null
  else
    if [ "$is_hub" -eq 1 ] && [ "$dropin_changed" -eq 1 ]; then
      say "(fleet-sdk-host cgroup delegation installed; hub restart deferred until coordinated window)"
    fi
    bash "$HOME/fleet/remote/lane-mode.sh" sdk >/dev/null
  fi
fi
bash "$HOME/fleet/remote/lanes.sh" start

step "tooling revision stamp"
# RECORD WHAT WAS JUST DEPLOYED (fleet-ci38). The tooling-drift alert (fleet-crng) fires when a VM has no
# ~/.fleet/tooling.json, and the only things that wrote one were `fleet tooling sync`/`check` - so a VM
# updated the NORMAL way (provision.sh, which is what `fleet sync` runs) had no record and the alert could
# never clear, no matter what anyone did. The deploy path is the thing that knows the revision, so it is the
# thing that records it.
#
# What is recorded is a CONTENT DIGEST of the tooling set, not a commit id: these VMs have no .git (provision
# pushes a tar bundle and resets the tree), so there is no revision to name - a fact that made the original
# alert text misleading, since it asked for the revision of something with no revision.
if [ -f "$HOME/fleet/bin/fleet" ]; then
  dig=$(cd "$HOME/fleet" && find bin remote watchdog inbox dashboard vmui sdk-host roles systemd -type f \( -name '*.sh' -o -name '*.mjs' -o -name '*.js' -o -name '*.py' -o -name '*.md' -o -name '*.service' -o -name '*.timer' \) ! -path '*node_modules*' 2>/dev/null | sort | xargs -r sha256sum 2>/dev/null | sha256sum | cut -c1-16)
  nf=$(cd "$HOME/fleet" && find bin remote watchdog inbox dashboard vmui sdk-host roles systemd -type f \( -name '*.sh' -o -name '*.mjs' -o -name '*.js' -o -name '*.py' -o -name '*.md' -o -name '*.service' -o -name '*.timer' \) ! -path '*node_modules*' 2>/dev/null | wc -l)
  mkdir -p "$HOME/.fleet"
  jq -nc --arg at "$(date -u +%FT%TZ)" --argjson files "$nf" --arg digest "$dig" \
    '{at:$at, files:$files, digest:$digest, by:"provision.sh"}' > "$HOME/.fleet/tooling.json" 2>/dev/null \
    && echo "  tooling digest ${dig} over ${nf} files recorded" || echo "  WARN: could not record the tooling digest"
fi

step "report to hub"
# fleet-fh4s: a missing file means ZERO warnings BY CONSTRUCTION (:86 rm's it and only warn() recreates it), so
# the existence test states that invariant instead of relying on suppression that cannot work here: the input
# redirection is set up BEFORE the command's own 2>/dev/null applies, so 'wc -l < missing 2>/dev/null' still
# prints "No such file or directory" - into the log of every CLEAN re-provision, which is the one case where the
# file is absent by design. Measured: 72 bytes of shell error before, 0 after, count unchanged when it exists.
curr_warn_count=0
[ -f "$HOME/.fleet/provision-warnings" ] && curr_warn_count=$(wc -l < "$HOME/.fleet/provision-warnings")
if [ -f "$HOME/.fleet/provisioned" ]; then
  prev_warn_count=$(cat "$HOME/.fleet/provisioned-warnings" 2>/dev/null || echo 0)
  if [ "$curr_warn_count" -le "$prev_warn_count" ]; then
    say "(re-provision clean: $curr_warn_count warning(s), unchanged from previous $prev_warn_count; not notifying hub)"
  else
    say "(re-provision warning increase: $prev_warn_count -> $curr_warn_count; notifying hub)"
    FLEET_LANE=coord "$HOME/fleet/bin/fleet-send" "$FLEET_HUB" coord "Project VM $P re-provisioned with NEW warnings ($REPO). Warnings: $curr_warn_count (was $prev_warn_count). Lanes: $(bash "$HOME/fleet/remote/lanes.sh" list | tr '\n' ' ')." \
      || warn "could not reach hub mailbox"
  fi
else
  FLEET_LANE=coord "$HOME/fleet/bin/fleet-send" "$FLEET_HUB" coord "Project VM $P provisioned ($REPO). Lanes: $(bash "$HOME/fleet/remote/lanes.sh" list | tr '\n' ' '). Warnings: $curr_warn_count." \
    || warn "could not reach hub mailbox"
fi
echo "$curr_warn_count" > "$HOME/.fleet/provisioned-warnings"
touch "$HOME/.fleet/provisioned"
echo; echo "PROVISION DONE"
