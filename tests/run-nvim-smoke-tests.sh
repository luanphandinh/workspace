#!/bin/sh
# Runs the Neovim smoke tests split across JOBS headless Neovims at once. Each one gets its own
# recent-paths file and cache folder; the tests give each its own temp folder, tmux sockets and hc session.
set -u
jobs=${JOBS:-4}
# A shard still running after this many seconds is stopped: a hung test then fails the run and is
# named, instead of the run going on until CI cancels it without any test output.
limit=${SMOKE_TIMEOUT:-600}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pids=
i=1
while [ "$i" -le "$jobs" ]; do
	# Its own cache folder too: Neovims sharing one compile Lua into the same cache files at once and
	# read each other's half-written ones, so a cold cache makes require() return `true`.
	# -i NONE: no ShaDa, or every test Neovim writes its marks and history into the user's own file.
	# NVIM_GLOBAL_SETTINGS_FILE: the config reads (and may rewrite) the settings file as it loads,
	# in this Neovim and every child one, before a test can point it at its own temp file.
	XDG_CACHE_HOME="$tmp/cache-$i" NVIM_RECENT_PATHS_FILE="$tmp/recent-paths-$i.json" GOWORK=off \
		NVIM_GLOBAL_SETTINGS_FILE="$tmp/settings-$i.toml" \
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
# Repeat the failures last, so the end of a long log names them.
if [ "$status" -ne 0 ]; then
	printf '\nFailed:\n'
	grep -h -o 'FAIL .*' "$tmp"/out-* || echo "a Neovim exited with an error before reporting a test failure"
fi
exit "$status"
