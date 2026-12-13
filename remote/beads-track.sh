#!/usr/bin/env bash
# beads-track.sh <owner/repo> [name] — (hub) mirror a repo's beads DB so the dashboard shows it,
# for projects with no fleet VM (e.g. ones only Paul works on). Reads/writes sync via
# the repo's refs/dolt/data, exactly like every other beads client. Needs the gh-<name> integration (fleet adds it).
set -euo pipefail
REPO=${1:?owner/repo}; NAME=${2:-${REPO#*/}}
source "$HOME/.fleet/env"; export BD_NON_INTERACTIVE=1 GIT_TERMINAL_PROMPT=0
D="$HOME/mirrors/$NAME"; mkdir -p "$HOME/mirrors"
# beads' sync.remote is usually https://github.com/<repo>; route it through the exe.dev integration
git config --global url."https://github.int.exe.xyz/$REPO".insteadOf "https://github.com/$REPO"
git config --global url."https://github.int.exe.xyz/$REPO".insteadOf "git@github.com:$REPO" 2>/dev/null || true
if [ ! -d "$D/.git" ]; then git clone -q --depth 50 "https://github.int.exe.xyz/$REPO.git" "$D"; else git -C "$D" pull -q --ff-only || true; fi
cd "$D"
if ! grep -q . <<<"$(git ls-remote origin 'refs/dolt/data')"; then echo "$REPO has no beads data (refs/dolt/data) on GitHub"; exit 2; fi
[ -d .beads/embeddeddolt ] || timeout 600 bd bootstrap
timeout 15 bd config set events-journal true >/dev/null 2>&1 || true
chmod 700 .beads 2>/dev/null || true
if [ -d .beads ] && command -v bd >/dev/null 2>&1; then
  target_remote="git+https://github.int.exe.xyz/$REPO.git"
  cur_dolt_remote="$(bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' || true)"
  cur_cfg_remote=""
  if [ -f .beads/config.yaml ]; then
    cur_cfg_remote="$(awk '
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
    ' .beads/config.yaml 2>/dev/null || true)"
  fi
  if [ "$cur_dolt_remote" != "$target_remote" ] && { [[ "$cur_dolt_remote" =~ github\.com ]] || [ -z "$cur_dolt_remote" ]; }; then
    real_git="$(builtin type -P git 2>/dev/null || echo /usr/bin/git)"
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
    added=0
    if PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote add --allow-git-origin __fleet_probe "$target_remote" >/dev/null 2>&1; then
      if ! PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote remove __fleet_probe >/dev/null 2>&1; then
        echo "WARN: failed to remove beads probe remote __fleet_probe; aborting replacement to preserve origin" >&2
      else
        backup_ok=1
        if [ -n "$cur_dolt_remote" ]; then
          if ! echo "$cur_dolt_remote" > .beads/remote.origin.backup 2>/dev/null || [ ! -s .beads/remote.origin.backup ]; then
            backup_ok=0
            rm -f .beads/remote.origin.backup 2>/dev/null || true
            echo "WARN: failed to write beads remote backup to .beads/remote.origin.backup; preserving existing origin remote '$cur_dolt_remote'" >&2
          fi
        fi
        if [ "$backup_ok" -eq 1 ]; then
          [ -n "$cur_dolt_remote" ] && PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote remove origin >/dev/null 2>&1 || true
          if PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote add --allow-git-origin origin "$target_remote" >/dev/null 2>&1; then
            verified_remote="$(bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' || true)"
            if [ "$verified_remote" = "$target_remote" ]; then
              cur_dolt_remote="$verified_remote"
              rm -f .beads/remote.origin.backup 2>/dev/null || true
              added=1
            fi
          fi
          if [ "$added" -eq 0 ]; then
            echo "WARN: failed to set beads dolt sync remote to $target_remote (was: ${cur_dolt_remote:-<none>})" >&2
            if [ -n "$cur_dolt_remote" ]; then
              if ! PATH="$no_commit_dir:$PATH" timeout 30 bd dolt remote add --allow-git-origin origin "$cur_dolt_remote" >/dev/null 2>&1; then
                echo "WARN: failed to restore beads dolt remote 'origin' to '$cur_dolt_remote'; recoverable backup retained at .beads/remote.origin.backup" >&2
              else
                rm -f .beads/remote.origin.backup 2>/dev/null || true
              fi
            fi
          fi
        fi
      fi
    else
      echo "WARN: beads dolt remote add probe failed for $target_remote; preserving existing origin remote '${cur_dolt_remote:-<none>}'" >&2
    fi
    rm -rf "$no_commit_dir" 2>/dev/null || true
  fi
  if [ "$cur_dolt_remote" = "$target_remote" ] && [ "$cur_cfg_remote" != "$target_remote" ]; then
    if [ -f .beads/config.yaml ]; then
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
    fi
  fi
fi
grep -qs "^$NAME " "$HOME/.fleet/beads-dbs" || echo "$NAME ~/mirrors/$NAME" >> "$HOME/.fleet/beads-dbs"
echo "$NAME: $(bd list --json --limit 0 2>/dev/null | jq length) open beads"
