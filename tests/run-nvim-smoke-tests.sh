#!/bin/sh
# Runs the Neovim smoke tests split across JOBS headless Neovims at once. Each one gets its own
# recent-paths file and cache folder; the tests give each its own temp folder, tmux sockets and hc session.
set -u
if [ -n "${JOBS:-}" ]; then
	jobs=$JOBS
elif [ -n "${ONLY:-}" ]; then
	jobs=1
else
	ncpu=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
	jobs=$ncpu
	[ "$jobs" -lt 4 ] && jobs=4
	[ "$jobs" -gt 12 ] && jobs=12
fi
# A shard still running after this many seconds is stopped: a hung test then fails the run and is
# named, instead of the run going on until CI cancels it without any test output.
limit=${SMOKE_TIMEOUT:-600}
# Everything the tests make is in here: their temp and state folders and their sockets. The path is
# short because a socket's path length is limited.
tmp=$(mktemp -d /tmp/smoke-XXXXXX)
pids= watchdog=

# Runs however the tests end. A test Neovim that was killed or interrupted cleans up nothing itself.
cleanup() {
	trap '' INT TERM
	for pid in $watchdog $pids; do kill -KILL "$pid" 2>/dev/null; done
	find "$tmp" -type s ! -name 'nvim.*' ! -name '*.sock' 2>/dev/null | while read -r socket; do
		tmux -S "$socket" kill-server 2>/dev/null
	done
	hc=$(command -v herdr-core || echo "$HOME/.local/bin/herdr-core")
	for session in "$tmp"/state-*/herdr-core/*/; do
		[ -d "$session" ] && [ -x "$hc" ] || continue
		XDG_STATE_HOME=${session%/herdr-core/*} HC_SESSION=$(basename "$session") "$hc" server stop >/dev/null 2>&1
	done
	# A program that is still ending can write a file while its folder is deleted.
	tries=0
	until rm -rf "$tmp" 2>/dev/null || [ "$tries" -ge 25 ]; do sleep 0.2; tries=$((tries + 1)); done
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Check the external tools once in parallel instead of once per shard.
verify_tools() {
	tool_pids=
	for spec in "git:--version" "go:version" "gopls:version" "cargo:--version" "rustc:--version" "rust-analyzer:--version" "tsc:--version" "typescript-language-server:--version" "jq:--version"; do
		cmd=${spec%%:*}
		arg=${spec#*:}
		(
			out=$("$cmd" "$arg" 2>&1) || {
				printf 'FAIL setup\n%s is required: %s\n' "$cmd" "$out" >&2
				exit 1
			}
		) &
		tool_pids="$tool_pids $!"
	done
	tool_status=0
	for pid in $tool_pids; do
		wait "$pid" || tool_status=1
	done
	return "$tool_status"
}
verify_tools || exit 1

# When running multiple shards, pre-warm one tiny bytecode cache and clone it to each shard so
# shards and their child Neovims start warm without ever sharing mutable cache files.
cache_seed=
if [ "$jobs" -gt 1 ]; then
	XDG_CACHE_HOME="$tmp/cache-seed" LUANPHAN_AGENT_BACKEND=tmux \
		NVIM_RECENT_PATHS_FILE="$tmp/recent-seed.json" \
		NVIM_GLOBAL_SETTINGS_FILE="$tmp/settings-seed.toml" \
		NVIM_KEYBINDINGS_FILE="$tmp/keybindings-seed.toml" \
		CODEX_HOME="$tmp/codex-seed" GROK_HOME="$tmp/grok-seed" \
		NVIM_CURSOR_LOGIN_FILE="$tmp/cursor-seed.json" NVIM_CURSOR_API="http://127.0.0.1:1" \
		NVIM_GROK_AUTH_FILE="$tmp/grok-seed.json" NVIM_GROK_API="http://127.0.0.1:1" NVIM_GROK_USAGE_CMD="" \
		nvim --headless -i NONE +qa >/dev/null 2>&1 || true
	[ -d "$tmp/cache-seed/nvim/luac" ] && cache_seed="$tmp/cache-seed/nvim/luac"
fi

i=1
while [ "$i" -le "$jobs" ]; do
	# Its own cache folder too: Neovims sharing one compile Lua into the same cache files at once and
	# read each other's half-written ones, so a cold cache makes require() return `true`.
	# -i NONE: no ShaDa, or every test Neovim writes its marks and history into the user's own file.
	# NVIM_GLOBAL_SETTINGS_FILE: the config reads (and may rewrite) the settings file as it loads,
	# in this Neovim and every child one, before a test can point it at its own temp file.
	if [ -n "$cache_seed" ]; then
		mkdir -p "$tmp/cache-$i/nvim"
		cp -c -R "$cache_seed" "$tmp/cache-$i/nvim/luac" 2>/dev/null || cp -a "$cache_seed" "$tmp/cache-$i/nvim/luac"
	fi
	TMPDIR="$tmp" SMOKE_TMP="$tmp" SMOKE_TOOLS_VERIFIED=1 XDG_CACHE_HOME="$tmp/cache-$i" NVIM_RECENT_PATHS_FILE="$tmp/recent-paths-$i.json" GOWORK=off \
		NVIM_GLOBAL_SETTINGS_FILE="$tmp/settings-$i.toml" \
		NVIM_KEYBINDINGS_FILE="$tmp/keybindings-$i.toml" \
		LUANPHAN_AGENT_BACKEND=tmux SHARD="$i/$jobs" SMOKE_PROGRESS="$tmp/progress-$i" \
		nvim --headless -i NONE "+luafile tests/nvim-smoke-test.lua" +qa >"$tmp/out-$i" 2>&1 &
	pids="$pids $!"
	i=$((i + 1))
done
# Seconds counted one at a time, so stopping the watchdog does not leave a long sleep behind.
(
	elapsed=0
	while [ "$elapsed" -lt "$limit" ]; do sleep 1; elapsed=$((elapsed + 1)); done
	for pid in $pids; do kill "$pid" 2>/dev/null && echo "$pid" >>"$tmp/stopped"; done
	# Neovim handles SIGTERM in its event loop, which a stuck test never returns to.
	sleep 5
	for pid in $pids; do kill -KILL "$pid" 2>/dev/null; done
) &
watchdog=$!
status=0
i=1
for pid in $pids; do
	wait "$pid" || status=1
	cat "$tmp/out-$i"
	if grep -qx "$pid" "$tmp/stopped" 2>/dev/null; then
		echo "FAIL shard $i/$jobs stopped after ${limit}s while running: $(cat "$tmp/progress-$i" 2>/dev/null)" | tee -a "$tmp/out-$i"
	fi
	i=$((i + 1))
done
kill "$watchdog" 2>/dev/null
pids= watchdog=
# Repeat the failures last, so the end of a long log names them.
if [ "$status" -ne 0 ]; then
	printf '\nFailed:\n'
	grep -h -o 'FAIL .*' "$tmp"/out-* || echo "a Neovim exited with an error before reporting a test failure"
fi
exit "$status"
