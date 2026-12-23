#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/tunnel-status-test.XXXXXX")

cleanup() {
	cleanup_status=$?
	if [ -n "${latency_bridge_pid:-}" ]; then
		kill "$latency_bridge_pid" 2>/dev/null || true
		wait "$latency_bridge_pid" 2>/dev/null || true
	fi
	if [ "$cleanup_status" -ne 0 ]; then
		printf 'Tunnel status smoke test failed; latency-bridge.log:\n' >&2
		cat "$test_tmp_dir/latency-bridge.log" >&2 || true
	fi
	rm -rf "$test_tmp_dir"
}
trap cleanup EXIT INT TERM HUP

latency_port=$($repo_root/bin/.tunnel-bridge allocate --count 1)
latency_token=$($repo_root/bin/.tunnel-bridge token)
mkdir -p "$test_tmp_dir/cache/workspace-tunnel"
printf '%s %s %s\n' "$latency_port" "$latency_token" example-client \
	> "$test_tmp_dir/cache/workspace-tunnel/connection"
"$repo_root/bin/.tunnel-bridge" serve \
	--listen-port "$latency_port" \
	--token "$latency_token" \
	--opener /usr/bin/true \
	--control-socket "$test_tmp_dir/control" \
	--ssh-host example-host \
	--clipboard-backend none \
	2> "$test_tmp_dir/latency-bridge.log" &
latency_bridge_pid=$!
"$repo_root/bin/.tunnel-bridge" wait --port "$latency_port" --timeout 3

cat > "$test_tmp_dir/latency-test.lua" <<'LUA'
local remote = require("luanphan.remote_tunnel")
local summary = remote.latency_summary({ 100, 110, 120, 130, false })
assert(summary.average_ms == 115, "rolling latency average is incorrect")
assert(summary.deviation_ms == 11, "rolling latency deviation is incorrect")
assert(summary.p95_ms == 130, "rolling latency p95 is incorrect")
assert(summary.failures == 1 and summary.attempts == 5, "rolling latency loss is incorrect")

remote.setup()
assert(vim.wait(3000, function()
  return remote.statusline():match("^latency avg %d+±0ms p95 %d+ms loss 0/1$") ~= nil
end, 20), "remote tunnel latency did not reach the statusline")

require("luanphan.keymap.keymap")
assert(_G.statusline():find(remote.statusline(), 1, true), "editor statusline omitted tunnel latency")
vim.bo.buftype = "nofile"
assert(_G.statusline():find(remote.statusline(), 1, true), "special-buffer statusline omitted tunnel latency")

assert(os.remove(vim.env.XDG_CACHE_HOME .. "/workspace-tunnel/connection"))
assert(vim.wait(3000, function()
  return remote.statusline() == "tunnel not connected"
end, 20), "disconnected tunnel remained active in the statusline")
LUA

XDG_CACHE_HOME=$test_tmp_dir/cache SSH_CONNECTION='192.0.2.1 1 192.0.2.2 22' nvim --headless --clean \
	--cmd "set runtimepath^=$repo_root/nvim" \
	-l "$test_tmp_dir/latency-test.lua"

printf 'PASS tunnel status smoke test\n'
