#!/bin/sh
# Runs the Neovim smoke tests split across JOBS headless Neovims at once. Each one gets its own
# recent-paths file; the tests already give each Neovim its own temp folder, tmux sockets and hc session.
set -u
jobs=${JOBS:-4}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
pids=
i=1
while [ "$i" -le "$jobs" ]; do
	NVIM_RECENT_PATHS_FILE="$tmp/recent-paths-$i.json" GOWORK=off LUANPHAN_AGENT_BACKEND=tmux SHARD="$i/$jobs" \
		nvim --headless "+luafile tests/nvim-smoke-test.lua" +qa >"$tmp/out-$i" 2>&1 &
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
exit "$status"
