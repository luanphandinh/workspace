#!/bin/sh
# Runs the Neovim smoke tests split across JOBS headless Neovims at once. Each one gets its own
# recent-paths file and cache folder; the tests give each its own temp folder, tmux sockets and hc session.
set -u
jobs=${JOBS:-4}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pids=
i=1
while [ "$i" -le "$jobs" ]; do
	# Its own cache folder too: Neovims sharing one compile Lua into the same cache files at once and
	# read each other's half-written ones, so a cold cache makes require() return `true`.
	# -i NONE: no ShaDa, or every test Neovim writes its marks and history into the user's own file.
	XDG_CACHE_HOME="$tmp/cache-$i" NVIM_RECENT_PATHS_FILE="$tmp/recent-paths-$i.json" GOWORK=off \
		LUANPHAN_AGENT_BACKEND=tmux SHARD="$i/$jobs" \
		nvim --headless -i NONE "+luafile tests/nvim-smoke-test.lua" +qa >"$tmp/out-$i" 2>&1 &
	pids="$pids $!"
	i=$((i + 1))
done
status=0
i=1
for pid in $pids; do
	wait "$pid" || status=1
	cat "$tmp/out-$i"
	i=$((i + 1))
done
# Repeat the failures last, so the end of a long log names them.
if [ "$status" -ne 0 ]; then
	printf '\nFailed:\n'
	grep -h -o 'FAIL .*' "$tmp"/out-* || echo "a Neovim exited with an error before reporting a test failure"
fi
exit "$status"
