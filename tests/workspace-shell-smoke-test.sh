#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
tmp=${TMPDIR:-/tmp}/workspace-shell-smoke-test.$$
test_stage=setup
fakebin="$tmp/bin"
log="$tmp/zoxide.log"
fzf_log="$tmp/fzf.log"
codex_log="$tmp/codex.log"
daemon_file="$tmp/daemon-running"
mkdir -p "$fakebin" "$tmp/home/bin/shell" "$tmp/home/.nix-profile/bin"
cleanup() {
	status=$?
	if [ "$status" -ne 0 ]; then
		printf 'FAIL workspace shell smoke test during: %s\n' "$test_stage" >&2
	fi
	rm -rf "$tmp"
	exit "$status"
}
trap cleanup EXIT
cp "$repo_root/bin/shell/workspace-env.sh" "$tmp/home/bin/shell/workspace-env.sh"

cat > "$tmp/home/.nix-profile/bin/python3" <<'SH'
#!/bin/sh
printf 'Python 3.14.0\n'
SH
chmod +x "$tmp/home/.nix-profile/bin/python3"

cat > "$fakebin/zoxide" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$log"
if [ "\${1:-}" = "init" ]; then
  printf 'export ZOXIDE_INIT_SHELL=%s\n' "\${2:-}"
fi
SH
chmod +x "$fakebin/zoxide"

cat > "$fakebin/fzf" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$fzf_log"
case "\${1:-}" in
  --zsh)
    printf 'export FZF_INIT_SHELL=zsh\n'
    ;;
  --bash)
    printf 'export FZF_INIT_SHELL=bash\n'
    ;;
  *)
    exit 1
    ;;
esac
SH
chmod +x "$fakebin/fzf"

cat > "$fakebin/codex" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$codex_log"
if [ "\${1:-}" = "-c" ] && [ "\${2:-}" = "tui.animations=false" ]; then
  shift 2
fi
case "\${1:-} \${2:-} \${3:-}" in
  "remote-control start --json")
    : > "$daemon_file"
    printf '{"status":"started","managedCodexVersion":"0.142.1","cliVersion":"0.142.1","appServerVersion":"0.142.1"}\n'
    exit 0
    ;;
  "app-server daemon version")
    if [ -n "\${CODEX_FAKE_CLI_VERSION_DRIFT:-}" ]; then
      printf '{"status":"running","managedCodexVersion":"0.142.1","cliVersion":"0.142.0","appServerVersion":"0.142.1"}\n'
      exit 0
    fi
    if [ -f "$daemon_file" ]; then
      printf '{"status":"running","managedCodexVersion":"0.142.1","cliVersion":"0.142.1","appServerVersion":"0.142.1"}\n'
      exit 0
    fi
    if [ -n "\${CODEX_FAKE_STALE_DAEMON:-}" ]; then
      printf '{"status":"running","managedCodexVersion":"0.142.1","cliVersion":"0.142.0","appServerVersion":"0.142.0"}\n'
      exit 0
    fi
    exit 1
    ;;
  "--remote unix:// "*)
    exit 0
    ;;
  "resume --remote unix://")
    exit 0
    ;;
  "queue --remote unix://")
    exit 0
    ;;
  "queue --resume --remote")
    exit 0
    ;;
  "app-server proxy ")
    exit 0
    ;;
  "--version  ")
    exit 0
    ;;
esac
exit 1
SH
chmod +x "$fakebin/codex"

cat > "$fakebin/ps" <<'SH'
#!/bin/sh
if [ -n "${CODEX_FAKE_DUPLICATE_DAEMONS:-}" ]; then
	process_home="${CODEX_FAKE_PROCESS_HOME:-${CODEX_HOME}}"
  printf '%s\n' \
    "999997 ${process_home}/packages/standalone/releases/0.1.0/bin/codex app-server --remote-control --listen unix://" \
    "999998 ${process_home}/packages/standalone/releases/0.2.0/bin/codex app-server --remote-control --listen unix://"
  exit 0
fi
exec /bin/ps "$@"
SH
chmod +x "$fakebin/ps"

cat > "$fakebin/meta-hub" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/meta-hub.log"
SH
chmod +x "$fakebin/meta-hub"

cat > "$fakebin/uname" <<'SH'
#!/bin/sh
echo Linux
SH
cat > "$fakebin/zsh" <<'SH'
#!/bin/sh
exit 0
SH
cat > "$fakebin/id" <<'SH'
#!/bin/sh
printf '%s\n' 1000
SH
cat > "$fakebin/getent" <<SH
#!/bin/sh
printf '%s:x:1000:1000::/home/%s:/bin/bash\n' "\$2" "\$2"
SH
cat > "$fakebin/chsh" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/chsh.log"
exit 0
SH
cat > "$fakebin/sudo" <<SH
#!/bin/sh
printf 'sudo %s\n' "\$*" >> "$tmp/chsh.log"
exit 1
SH
chmod +x "$fakebin/uname" "$fakebin/zsh" "$fakebin/id" "$fakebin/getent" "$fakebin/chsh" "$fakebin/sudo"
printf '%s\n' "$fakebin/zsh" > "$tmp/shells"
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" USER=example-user WORKSPACE_SHELLS_FILE="$tmp/shells" \
	sh "$repo_root/scripts/configure-default-zsh.sh"
test ! -f "$tmp/chsh.log"
rm -f "$fakebin/uname" "$fakebin/zsh" "$fakebin/id" "$fakebin/getent" "$fakebin/chsh" "$fakebin/sudo"

test_stage='environment initialization'
env -i PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" NO_COLOR=1 sh -c ". '$repo_root/bin/shell/workspace.sh'; test -z \"\${NO_COLOR+x}\"; test \"\$FORCE_COLOR\" = 1; test \"\$GOPATH\" = \"\$HOME/go\"; case \"\$PATH\" in \"\$HOME/.local/share/mise/shims:\$HOME/.local/bin:\$HOME/bin:\$HOME/.nix-profile/bin:\$HOME/.local/state/nix/profile/bin:/nix/var/nix/profiles/default/bin:/usr/local/bin:\"*) ;; *) exit 1 ;; esac; case \":\$PATH:\" in *\":\$GOPATH/bin:\"*) ;; *) exit 1 ;; esac"
env -i PATH="$fakebin:/usr/bin:/bin:/usr/bin" HOME="$tmp/home" sh -c ". '$repo_root/bin/shell/workspace.sh'; first=\$PATH; . '$repo_root/bin/shell/workspace.sh'; test \"\$PATH\" = \"\$first\"; test -z \"\$(printf '%s\n' \"\$PATH\" | tr ':' '\n' | sort | uniq -d)\""

test_stage='mise node version selection'
mise_bin=$(command -v mise)
mise_home="$tmp/mise-home"
mise_data="$mise_home/.local/share/mise"
mise_config="$mise_home/.config/mise"
node_20="$tmp/node-20"
node_22="$tmp/node-22"
mkdir -p "$mise_data/shims" "$mise_config" "$node_20/bin" "$node_22/bin" "$tmp/mise-default" "$tmp/mise-project"
cat > "$node_20/bin/node" <<'SH'
#!/bin/sh
printf 'v20-test\n'
SH
cat > "$node_22/bin/node" <<'SH'
#!/bin/sh
printf 'v22-test\n'
SH
chmod +x "$node_20/bin/node" "$node_22/bin/node"
printf '[tools]\nnode = "path:%s"\n' "$node_22" > "$mise_config/config.toml"
printf '[tools]\nnode = "path:%s"\n' "$node_20" > "$tmp/mise-project/mise.toml"
ln -s "$mise_bin" "$mise_data/shims/node"
mise_node() {
	directory=$1
	(
		cd "$directory"
		HOME="$mise_home" \
			MISE_DATA_DIR="$mise_data" \
			MISE_CONFIG_DIR="$mise_config" \
			MISE_CACHE_DIR="$tmp/mise-cache" \
			MISE_STATE_DIR="$tmp/mise-state" \
			MISE_TRUSTED_CONFIG_PATHS="$(cd "$tmp" && pwd -P):$tmp" \
			"$mise_data/shims/node" --version
	)
}
test "$(mise_node "$tmp/mise-default")" = v22-test
test "$(mise_node "$tmp/mise-project")" = v20-test
test "$(mise_node "$tmp/mise-default")" = v22-test

test_stage='mcodex startup and argument forwarding'
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex"
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex" prompt
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex" next
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex" -C "$tmp/other" explicit
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex" resume --last
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex" resume -C "$tmp/resume-other" explicit
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex" queue --thread thread-1 --model legacy-model --message queued
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh "$repo_root/bin/mcodex" app-server proxy
test "$(grep -Fxc 'remote-control start --json' "$codex_log")" = 1
grep -Fxq 'app-server daemon version' "$codex_log"
grep -Fxq -- '-c tui.animations=false resume --remote unix:// -C '"$repo_root" "$codex_log"
grep -Fxq -- '-c tui.animations=false --remote unix:// -C '"$repo_root"' prompt' "$codex_log"
grep -Fxq -- '-c tui.animations=false --remote unix:// -C '"$repo_root"' next' "$codex_log"
grep -Fxq -- '-c tui.animations=false --remote unix:// -C '"$tmp/other"' explicit' "$codex_log"
grep -Fxq -- '-c tui.animations=false resume --remote unix:// -C '"$repo_root"' --last' "$codex_log"
grep -Fxq -- '-c tui.animations=false resume --remote unix:// -C '"$tmp/resume-other"' explicit' "$codex_log"
grep -Fxq -- '-c tui.animations=false queue --resume --remote unix:// --thread thread-1 --message queued' "$codex_log"
grep -Fxq -- 'app-server proxy' "$codex_log"

stale_home="$tmp/stale-codex-home"
test_stage='mcodex stale-daemon recovery'
mkdir -p "$stale_home/app-server-control" "$stale_home/app-server-daemon"
: > "$stale_home/app-server-control/mcodex-remote-control-started"
: > "$stale_home/app-server-control/app-server-control.sock"
printf '{"pid":999999}\n' > "$stale_home/app-server-daemon/daemon.pid"
printf '{"pid":999998}\n' > "$stale_home/app-server-daemon/daemon-updater.pid"
: > "$stale_home/app-server-daemon/daemon-updater.sock"
: > "$codex_log"
rm -f "$daemon_file"
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" CODEX_HOME="$stale_home" CODEX_FAKE_STALE_DAEMON=1 \
	sh "$repo_root/bin/mcodex" stale-prompt
grep -Fxq 'app-server daemon version' "$codex_log"
grep -Fxq 'remote-control start --json' "$codex_log"
grep -Fxq -- '-c tui.animations=false --remote unix:// -C '"$repo_root"' stale-prompt' "$codex_log"
test ! -e "$stale_home/app-server-control/app-server-control.sock"
test ! -e "$stale_home/app-server-daemon/daemon.pid"
test ! -e "$stale_home/app-server-daemon/daemon-updater.pid"
test ! -e "$stale_home/app-server-daemon/daemon-updater.sock"

drift_home="$tmp/drift-codex-home"
test_stage='mcodex version-drift handling'
mkdir -p "$drift_home/app-server-control" "$drift_home/app-server-daemon"
: > "$drift_home/app-server-control/mcodex-remote-control-started"
: > "$drift_home/app-server-control/app-server-control.sock"
printf '{"pid":999995}\n' > "$drift_home/app-server-daemon/daemon.pid"
: > "$codex_log"
rm -f "$daemon_file"
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" CODEX_HOME="$drift_home" CODEX_FAKE_CLI_VERSION_DRIFT=1 \
	sh "$repo_root/bin/mcodex" drift-prompt
grep -Fxq 'app-server daemon version' "$codex_log"
test "$(grep -Fxc 'remote-control start --json' "$codex_log" || true)" = 0
grep -Fxq -- '-c tui.animations=false --remote unix:// -C '"$repo_root"' drift-prompt' "$codex_log"
test -e "$drift_home/app-server-control/app-server-control.sock"
test -e "$drift_home/app-server-daemon/daemon.pid"

duplicate_physical_home="$tmp/duplicate-codex-home-physical"
test_stage='mcodex duplicate-daemon recovery'
duplicate_home="$tmp/duplicate-codex-home-link"
mkdir -p "$duplicate_physical_home/app-server-control" "$duplicate_physical_home/app-server-daemon"
duplicate_physical_home=$(CDPATH= cd -- "$duplicate_physical_home" && pwd -P)
ln -s "$duplicate_physical_home" "$duplicate_home"
: > "$duplicate_home/app-server-control/mcodex-remote-control-started"
: > "$duplicate_home/app-server-control/app-server-control.sock"
printf '{"pid":999997}\n' > "$duplicate_home/app-server-daemon/daemon.pid"
printf '{"pid":999996}\n' > "$duplicate_home/app-server-daemon/daemon-updater.pid"
: > "$duplicate_home/app-server-daemon/daemon-updater.sock"
: > "$codex_log"
rm -f "$daemon_file"
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" CODEX_HOME="$duplicate_home" \
	CODEX_FAKE_PROCESS_HOME="$duplicate_physical_home" CODEX_FAKE_DUPLICATE_DAEMONS=1 \
	sh "$repo_root/bin/mcodex" duplicate-prompt 2> "$tmp/duplicate-stderr"
grep -Fxq 'mcodex: consolidating duplicate app-server processes' "$tmp/duplicate-stderr"
grep -Fxq 'remote-control start --json' "$codex_log"
grep -Fxq -- '-c tui.animations=false --remote unix:// -C '"$repo_root"' duplicate-prompt' "$codex_log"
test ! -e "$duplicate_home/app-server-control/app-server-control.sock"
test ! -e "$duplicate_home/app-server-daemon/daemon.pid"
test ! -e "$duplicate_home/app-server-daemon/daemon-updater.pid"
test ! -e "$duplicate_home/app-server-daemon/daemon-updater.sock"

PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh -c ". '$repo_root/bin/shell/workspace.sh'; ! command -v mcodex >/dev/null 2>&1"
test_stage='shell function replacement'
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" bash -c "meta-hub() { cd '$tmp'; }; . '$repo_root/bin/shell/workspace.sh'; before=\$PWD; meta-hub pull; test \"\$PWD\" = \"\$before\""
grep -Fxq 'pull' "$tmp/meta-hub.log"

zsh_bin=$(command -v zsh || true)
if [ -n "$zsh_bin" ]; then
	test_stage='zsh interactive setup'
  PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" "$zsh_bin" -fc "meta-hub() { cd '$tmp'; }; . '$repo_root/bin/shell/workspace.sh'; before=\$PWD; meta-hub pull; test \"\$PWD\" = \"\$before\""
  PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" "$zsh_bin" -fc ". '$repo_root/bin/shell/workspace.sh'; test \"\$ZOXIDE_INIT_SHELL\" = zsh"
  PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" "$zsh_bin" -fc ". '$repo_root/bin/shell/workspace.sh'; test \"\$FZF_INIT_SHELL\" = zsh"
  PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" "$zsh_bin" -fc ". '$repo_root/bin/shell/workspace.sh'; test \"\$PROMPT\" = '%1~ %# '"
  PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" "$zsh_bin" -fc ". '$repo_root/bin/shell/workspace.sh'; test \"\$HISTSIZE\" = 2000; test \"\$SAVEHIST\" = 1000; test \"\$options[histexpiredupsfirst]\" = on; test \"\$options[histfindnodups]\" = on; test \"\$options[histignorealldups]\" = on; test \"\$options[histsavenodups]\" = on"
  WORKSPACE_SHELL="$repo_root/bin/shell/workspace.sh" PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" \
    "$zsh_bin" -fic '. "$WORKSPACE_SHELL"; bindkey "$(printf "\033[1;3D")"; bindkey "$(printf "\033[1;3C")"' \
    > "$tmp/zsh-option-arrow-bindings"
  grep -Fq 'backward-word' "$tmp/zsh-option-arrow-bindings"
  grep -Fq 'forward-word' "$tmp/zsh-option-arrow-bindings"
  grep -qx 'init zsh --cmd z' "$log"
  grep -qx -- '--zsh' "$fzf_log"
	test_stage='zsh command start and end marks'
  # Each command is marked as started, then as ended with its exit code; an empty line is not a command.
  printf '%s\n' '. "$WORKSPACE_SHELL"' 'true' '' 'sh -c "exit 7"' 'echo hi' |
    WORKSPACE_SHELL="$repo_root/bin/shell/workspace.sh" PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" "$zsh_bin" -fis \
    2>/dev/null | od -An -c | tr -d ' \n' > "$tmp/zsh-command-marks"
  mark_start='033]133;C\a'
  test "$(cat "$tmp/zsh-command-marks")" = "${mark_start}033]133;D;0\a${mark_start}033]133;D;7\a${mark_start}hi\n033]133;D;0\a"
fi

: > "$log"
test_stage='POSIX shell setup'
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" sh -c ". '$repo_root/bin/shell/workspace.sh'; test \"\${ZOXIDE_INIT_SHELL:-}\" = \"\""
! grep -q '^init ' "$log"

: > "$log"
test_stage='bash interactive setup'
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" bash -c ". '$repo_root/bin/shell/workspace.sh'; test \"\$ZOXIDE_INIT_SHELL\" = bash"
PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" bash -c ". '$repo_root/bin/shell/workspace.sh'; test \"\$FZF_INIT_SHELL\" = bash"
WORKSPACE_SHELL="$repo_root/bin/shell/workspace.sh" PATH="$fakebin:/usr/bin:/bin" HOME="$tmp/home" \
	bash --noprofile --norc -ic '. "$WORKSPACE_SHELL"; bind -p' > "$tmp/bash-option-arrow-bindings" 2>/dev/null
grep -Eq '^"\\(e\[|M-\[)1;3D": backward-word$' "$tmp/bash-option-arrow-bindings"
grep -Eq '^"\\(e\[|M-\[)1;3C": forward-word$' "$tmp/bash-option-arrow-bindings"
grep -qx 'init bash --cmd z' "$log"
grep -qx -- '--bash' "$fzf_log"

mkdir -p "$tmp/sync-home"
test_stage='shell profile synchronization'
mkdir -p "$tmp/sync-home/bin/shell"
cp "$repo_root/bin/shell/workspace.sh" "$tmp/sync-home/bin/shell/workspace.sh"
cp "$repo_root/bin/shell/workspace-env.sh" "$tmp/sync-home/bin/shell/workspace-env.sh"
cat > "$tmp/sync-home/.zshrc" <<SH
# >>> workspace-bin
old managed block
# <<< workspace-bin
keep-zsh
SH
printf 'keep-bash\n' > "$tmp/sync-home/.bashrc"
# The last line of this one has no end.
printf 'keep-profile' > "$tmp/sync-home/.profile"
printf '# keep-zprofile\n' > "$tmp/sync-home/.zprofile"
# npm is slow to start: it is asked to keep the prefix once, not on every sync.
cat > "$fakebin/npm" <<SH
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/npm.log"
printf 'prefix=%s\n' "\$4" >> "\$HOME/.npmrc"
SH
chmod +x "$fakebin/npm"
sync_profiles() {
	HOME="$tmp/sync-home" PATH="$fakebin:/usr/bin:/bin" NPM_CONFIG_PREFIX="$tmp/npm-prefix" \
		sh "$repo_root/bin/workspace-shell-sync" >/dev/null
}
sync_profiles
source_line='[ -f "$HOME/bin/shell/workspace.sh" ] && . "$HOME/bin/shell/workspace.sh"'
env_source_line='[ -r "$HOME/bin/shell/workspace-env.sh" ] && . "$HOME/bin/shell/workspace-env.sh"'
grep -Fxq "$source_line" "$tmp/sync-home/.zshrc"
grep -Fxq "$source_line" "$tmp/sync-home/.bashrc"
grep -Fxq "$source_line" "$tmp/sync-home/.profile"
grep -Fxq "$env_source_line" "$tmp/sync-home/.zprofile"
test "$(grep -Fxc "$source_line" "$tmp/sync-home/.zshrc")" = 1
test "$(grep -Fxc "$env_source_line" "$tmp/sync-home/.zprofile")" = 1
! grep -Fq '# >>> workspace-bin' "$tmp/sync-home/.zshrc"
! grep -Fq 'old managed block' "$tmp/sync-home/.zshrc"
grep -Fxq 'keep-zsh' "$tmp/sync-home/.zshrc"
grep -Fxq 'keep-bash' "$tmp/sync-home/.bashrc"
grep -Fxq 'keep-profile' "$tmp/sync-home/.profile"
grep -Fxq '# keep-zprofile' "$tmp/sync-home/.zprofile"
cp "$tmp/sync-home/.zshrc" "$tmp/sync-home/.zshrc.after-first-sync"
cp "$tmp/sync-home/.zprofile" "$tmp/sync-home/.zprofile.after-first-sync"
sync_profiles
cmp -s "$tmp/sync-home/.zshrc" "$tmp/sync-home/.zshrc.after-first-sync"
cmp -s "$tmp/sync-home/.zprofile" "$tmp/sync-home/.zprofile.after-first-sync"
test "$(cat "$tmp/npm.log")" = "config set prefix $tmp/npm-prefix --location=user"

if [ -n "$zsh_bin" ]; then
	test_stage='non-interactive login zsh environment'
  mkdir -p "$tmp/sync-home/.nix-profile/bin"
  cp "$tmp/home/.nix-profile/bin/python3" "$tmp/sync-home/.nix-profile/bin/python3"
  env -i HOME="$tmp/sync-home" ZDOTDIR="$tmp/sync-home" PATH="/usr/bin:/bin" "$zsh_bin" -lc \
    'test "$(command -v python3)" = "$HOME/.nix-profile/bin/python3"; test "$(python3 --version)" = "Python 3.14.0"'
fi

echo "PASS workspace shell smoke test"
