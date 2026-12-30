#!/bin/sh
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
test_tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/tunnel-test.XXXXXX")
fakebin=$test_tmp_dir/bin
fakehome=$test_tmp_dir/home
mkdir -p "$fakebin" "$fakehome/bin"
ln -s "$(command -v python3)" "$fakebin/python3"
clipboard_path_file=$test_tmp_dir/clipboard-path
: > "$clipboard_path_file"

cleanup() {
	cleanup_status=$?
	if [ -n "${connect_pid:-}" ]; then
		kill "$connect_pid" 2>/dev/null || true
		wait "$connect_pid" 2>/dev/null || true
	fi
	if [ -n "${bridge_pid:-}" ]; then
		kill "$bridge_pid" 2>/dev/null || true
		wait "$bridge_pid" 2>/dev/null || true
	fi
	if [ -n "${disabled_pid:-}" ]; then
		kill "$disabled_pid" 2>/dev/null || true
		wait "$disabled_pid" 2>/dev/null || true
	fi
	if [ "$cleanup_status" -ne 0 ]; then
		for diagnostic in bridge.log linux-bridge.log connect.log; do
			if [ -f "$test_tmp_dir/$diagnostic" ]; then
				printf 'Tunnel smoke test failed; %s:\n' "$diagnostic" >&2
				cat "$test_tmp_dir/$diagnostic" >&2
			fi
		done
	fi
	rm -rf "$test_tmp_dir"
}
trap cleanup EXIT INT TERM HUP

cat > "$fakebin/swift" <<'SH'
#!/bin/sh
case "${2:-}" in
	*urlReadingFileURLsOnly*)
		[ -s "$TUNNEL_TEST_CLIPBOARD_PATH_FILE" ] || exit 2
		path=$(sed -n '1p' "$TUNNEL_TEST_CLIPBOARD_PATH_FILE")
		printf '%s\0' "$path"
		;;
	*) printf '\211PNG\r\n\032\nclipboard-image' ;;
esac
SH

cat > "$fakebin/open" <<'SH'
#!/bin/sh
printf '%s\n' "$1" >> "$TUNNEL_TEST_OPEN_LOG"
SH
ln -s open "$fakebin/xdg-open"

cat > "$fakebin/ssh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$TUNNEL_TEST_SSH_LOG"
SH

chmod +x "$fakebin/swift" "$fakebin/open" "$fakebin/ssh"
cp "$repo_root/bin/tunnel" "$fakehome/bin/tunnel"
cp "$repo_root/bin/.tunnel-bridge" "$fakehome/bin/.tunnel-bridge"
chmod +x "$fakehome/bin/tunnel" "$fakehome/bin/.tunnel-bridge"

port=$($repo_root/bin/.tunnel-bridge allocate --count 1)
token=$($repo_root/bin/.tunnel-bridge token)
: > "$test_tmp_dir/open.log"
: > "$test_tmp_dir/ssh.log"

TUNNEL_TEST_OPEN_LOG=$test_tmp_dir/open.log \
TUNNEL_TEST_SSH_LOG=$test_tmp_dir/ssh.log \
TUNNEL_TEST_CLIPBOARD_PATH_FILE=$clipboard_path_file \
PATH="$fakebin:/usr/bin:/bin" \
"$repo_root/bin/.tunnel-bridge" serve \
	--listen-port "$port" \
	--token "$token" \
	--opener open \
	--control-socket "$test_tmp_dir/control" \
	--ssh-host example-host \
	--clipboard-backend macos \
	2> "$test_tmp_dir/bridge.log" &
bridge_pid=$!
"$repo_root/bin/.tunnel-bridge" wait --port "$port" --timeout 10

printf '%s %s %s\n' "$port" "$token" example-client | HOME="$fakehome" "$fakehome/bin/tunnel" _register
HOME="$fakehome" "$fakehome/bin/tunnel" status > "$test_tmp_dir/status.log"
grep -Fx 'Incoming connection:' "$test_tmp_dir/status.log" >/dev/null
grep -Fx "  example-client: active on 127.0.0.1:$port" "$test_tmp_dir/status.log" >/dev/null
HOME="$fakehome" "$fakehome/bin/tunnel" open https://example.com/docs
HOME="$fakehome" "$fakehome/bin/tunnel" https://example.com/guide
HOME="$fakehome" "$fakehome/bin/tunnel" open http://127.0.0.1:4321/page/7

source_root="$test_tmp_dir/source items"
source_file="$source_root/example file.txt"
source_dir="$source_root/example directory"
mkdir -p "$source_dir/nested"
printf '%s\n' 'clipboard file' > "$source_file"
printf '%s\n' 'nested clipboard file' > "$source_dir/nested/item.txt"
ln -s nested/item.txt "$source_dir/item-link.txt"
chmod +x "$source_file"

printf '%s\n' "$source_file" > "$clipboard_path_file"
clipboard_result=$(HOME="$fakehome" "$fakehome/bin/tunnel" paste)
tab=$(printf '\t')
test "${clipboard_result%%"$tab"*}" = file
remote_file=${clipboard_result#*"$tab"}
cmp "$source_file" "$remote_file"
test -x "$remote_file"

printf '%s\n' "$source_dir" > "$clipboard_path_file"
clipboard_result=$(HOME="$fakehome" "$fakehome/bin/tunnel" paste)
test "${clipboard_result%%"$tab"*}" = directory
remote_dir=${clipboard_result#*"$tab"}
test -d "$remote_dir"
cmp "$source_dir/nested/item.txt" "$remote_dir/nested/item.txt"
test "$(readlink "$remote_dir/item-link.txt")" = nested/item.txt

: > "$clipboard_path_file"
clipboard_result=$(HOME="$fakehome" "$fakehome/bin/tunnel" paste)
test "${clipboard_result%%"$tab"*}" = image
clipboard_image_path=${clipboard_result#*"$tab"}
test -f "$clipboard_image_path"
python3 - "$clipboard_image_path" <<'PY'
import pathlib
import sys

assert pathlib.Path(sys.argv[1]).read_bytes() == b"\x89PNG\r\n\x1a\nclipboard-image"
PY

attempt=0
while [ "$(wc -l < "$test_tmp_dir/open.log")" -lt 3 ] && [ "$attempt" -lt 40 ]; do
	sleep 0.05
	attempt=$((attempt + 1))
done
grep -Fx 'https://example.com/docs' "$test_tmp_dir/open.log" >/dev/null
grep -Fx 'https://example.com/guide' "$test_tmp_dir/open.log" >/dev/null
grep -E '^http://127\.0\.0\.1:[0-9]+/page/7$' "$test_tmp_dir/open.log" >/dev/null
grep -F -- '-O forward -L 127.0.0.1:' "$test_tmp_dir/ssh.log" >/dev/null
grep -F -- ':127.0.0.1:4321 example-host' "$test_tmp_dir/ssh.log" >/dev/null

python3 - "$port" <<'PY'
import socket
import sys

with socket.create_connection(("127.0.0.1", int(sys.argv[1]))) as connection:
    connection.sendall(b"AUTH wrong-token ping\n")
    response = connection.makefile("rb").readline()
assert response.startswith(b"ERROR authentication failed")
PY

exec_out=$(HOME="$fakehome" "$fakehome/bin/tunnel" exec --env TUNNEL_TEST_VAR=hello --cwd "$test_tmp_dir" -- python3 -c 'import os, sys; print(os.environ["TUNNEL_TEST_VAR"] + ":" + os.path.realpath(os.getcwd())); print("err:ok", file=sys.stderr)' 2>"$test_tmp_dir/exec.err")
expected_cwd=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$test_tmp_dir")
test "$exec_out" = "hello:$expected_cwd"
grep -Fx 'err:ok' "$test_tmp_dir/exec.err" >/dev/null

stdin_out=$(printf 'alpha\nbeta\n' | HOME="$fakehome" "$fakehome/bin/tunnel" exec -- python3 -c 'import sys; sys.stdout.write(sys.stdin.read().upper())')
test "$stdin_out" = "$(printf 'ALPHA\nBETA')"

sh_out=$(HOME="$fakehome" "$fakehome/bin/tunnel" exec --sh 'printf "one\ntwo\n" | wc -l | tr -d " "')
test "$sh_out" = "2"

set +e
HOME="$fakehome" "$fakehome/bin/tunnel" exec -- python3 -c 'import sys; sys.exit(42)'
exec_rc=$?
HOME="$fakehome" "$fakehome/bin/tunnel" exec -- definitely-missing-tunnel-command-xyz 2>/dev/null
missing_rc=$?
HOME="$fakehome" "$fakehome/bin/tunnel" exec --timeout 0.2 -- python3 -c 'import time; time.sleep(5)' 2>/dev/null
timeout_rc=$?
set -e
test "$exec_rc" -eq 42
test "$missing_rc" -eq 127
test "$timeout_rc" -eq 124

proxy_url_out=$(HOME="$fakehome" "$fakehome/bin/tunnel" proxy-url)
test "$proxy_url_out" = "http://tunnel:$token@127.0.0.1:$port"

HOME="$fakehome" "$fakehome/bin/tunnel" proxy-env > "$test_tmp_dir/proxy-env.sh"
(
	. "$test_tmp_dir/proxy-env.sh"
	test "$http_proxy" = "$proxy_url_out"
	test "$HTTPS_PROXY" = "$proxy_url_out"
	case ",$NO_PROXY," in
		*",127.0.0.1,"*) ;;
		*) exit 1 ;;
	esac
	eval "$(HOME="$fakehome" "$fakehome/bin/tunnel" proxy-env --unset)"
	test -z "${http_proxy:-}"
	test -z "${HTTPS_PROXY:-}"
)

python3 - "$fakehome" "$port" "$token" <<'PY'
import base64
import http.server
import socket
import subprocess
import sys
import threading

fakehome, proxy_port, token = sys.argv[1], int(sys.argv[2]), sys.argv[3]

class TargetHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = f"GET:{self.path}".encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        payload = self.rfile.read(length)
        body = b"POST:" + payload
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), TargetHandler)
target_port = server.server_address[1]
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()

try:
    # 1. Plain HTTP GET & POST via `tunnel with-proxy` (bypassing NO_PROXY for 127.0.0.1 using explicit proxy URL)
    get_res = subprocess.check_output(
        [
            f"{fakehome}/bin/tunnel",
            "with-proxy",
            "python3",
            "-c",
            (
                "import os, urllib.request; "
                "opener = urllib.request.build_opener(urllib.request.ProxyHandler({'http': os.environ['http_proxy']})); "
                f"print(opener.open('http://127.0.0.1:{target_port}/hello?x=1').read().decode()); "
                f"req = urllib.request.Request('http://127.0.0.1:{target_port}/submit', data=b'payload-123'); "
                "print(opener.open(req).read().decode())"
            ),
        ],
        env={"HOME": fakehome, "PATH": "/usr/bin:/bin"},
        text=True,
    )
    assert get_res.splitlines() == ["GET:/hello?x=1", "POST:payload-123"], get_res

    # 2. CONNECT tunnel with valid Basic Proxy-Authorization
    auth = base64.b64encode(f"tunnel:{token}".encode()).decode()
    with socket.create_connection(("127.0.0.1", proxy_port), timeout=5) as sock:
        sock.sendall(
            f"CONNECT 127.0.0.1:{target_port} HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{target_port}\r\n"
            f"Proxy-Authorization: Basic {auth}\r\n\r\n".encode()
        )
        head = b""
        while b"\r\n\r\n" not in head:
            head += sock.recv(1024)
        assert head.startswith(b"HTTP/1.1 200 "), head
        sock.sendall(f"GET /via-connect HTTP/1.1\r\nHost: 127.0.0.1:{target_port}\r\nConnection: close\r\n\r\n".encode())
        resp = b""
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            resp += chunk
        assert resp.endswith(b"GET:/via-connect"), resp

    # 3. Unauthenticated and wrong-token CONNECT rejected with 407
    for hdr in ("", "Proxy-Authorization: Basic " + base64.b64encode(b"tunnel:wrong").decode() + "\r\n"):
        with socket.create_connection(("127.0.0.1", proxy_port), timeout=5) as sock:
            sock.sendall(
                f"CONNECT 127.0.0.1:{target_port} HTTP/1.1\r\nHost: 127.0.0.1:{target_port}\r\n{hdr}\r\n".encode()
            )
            line = sock.makefile("rb").readline()
            assert line.startswith(b"HTTP/1.1 407 "), line
finally:
    server.shutdown()
    server.server_close()
PY

disabled_port=$($repo_root/bin/.tunnel-bridge allocate --count 1)
disabled_token=$($repo_root/bin/.tunnel-bridge token)
"$repo_root/bin/.tunnel-bridge" serve \
	--listen-port "$disabled_port" \
	--token "$disabled_token" \
	--opener /usr/bin/true \
	--control-socket "$test_tmp_dir/control" \
	--ssh-host example-host \
	--clipboard-backend none \
	--no-exec \
	--no-proxy \
	2> "$test_tmp_dir/disabled-bridge.log" &
disabled_pid=$!
"$repo_root/bin/.tunnel-bridge" wait --port "$disabled_port" --timeout 10
if "$repo_root/bin/.tunnel-bridge" request-exec --port "$disabled_port" --token "$disabled_token" -- /usr/bin/true 2>/dev/null; then
	kill "$disabled_pid" 2>/dev/null || true
	exit 1
fi
python3 - "$disabled_port" "$disabled_token" <<'PY'
import base64
import socket
import sys

port, token = int(sys.argv[1]), sys.argv[2]
auth = base64.b64encode(f"tunnel:{token}".encode()).decode()
with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
    sock.sendall(f"CONNECT 127.0.0.1:80 HTTP/1.1\r\nHost: 127.0.0.1:80\r\nProxy-Authorization: Basic {auth}\r\n\r\n".encode())
    line = sock.makefile("rb").readline()
assert line.startswith(b"HTTP/1.1 403 "), line
PY
kill "$disabled_pid"
wait "$disabled_pid" 2>/dev/null || true
disabled_pid=

mkdir -p "$fakehome/.cache/workspace-tunnel/outgoing"
printf '%s\n%s\n%s\n%s\n%s\n' \
	"$$" example-host "$port" 42001 "$test_tmp_dir/control" \
	> "$fakehome/.cache/workspace-tunnel/outgoing/$$"
HOME="$fakehome" TUNNEL_TEST_SSH_LOG=$test_tmp_dir/ssh.log PATH="$fakebin:/usr/bin:/bin" \
	"$fakehome/bin/tunnel" status > "$test_tmp_dir/status.log"
grep -Fx 'Outgoing connections:' "$test_tmp_dir/status.log" >/dev/null
grep -Fx "  example-host: active (PID $$, local 127.0.0.1:$port -> remote 127.0.0.1:42001)" "$test_tmp_dir/status.log" >/dev/null

printf '%s\n' "$token" | HOME="$fakehome" "$fakehome/bin/tunnel" _unregister
rm -f "$fakehome/.cache/workspace-tunnel/outgoing/$$"
if HOME="$fakehome" "$fakehome/bin/tunnel" status >/dev/null 2>&1; then
	exit 1
fi

kill "$bridge_pid"
wait "$bridge_pid" 2>/dev/null || true
bridge_pid=

cat > "$fakebin/wl-paste" <<'SH'
#!/bin/sh
case "$1" in
	--list-types)
		[ ! -s "$TUNNEL_TEST_CLIPBOARD_PATH_FILE" ] || printf '%s\n' 'x-special/gnome-copied-files'
		printf '%s\n' 'image/png'
		;;
	--no-newline)
		case "$3" in
			x-special/gnome-copied-files)
				[ -s "$TUNNEL_TEST_CLIPBOARD_PATH_FILE" ] || exit 2
				python3 - "$(sed -n '1p' "$TUNNEL_TEST_CLIPBOARD_PATH_FILE")" <<'PY'
import sys
from urllib.parse import quote

print("copy")
print("file://" + quote(sys.argv[1]))
PY
				;;
			image/png) printf '\211PNG\r\n\032\nclipboard-image' ;;
			*) exit 2 ;;
		esac
		;;
	*) exit 2 ;;
esac
SH
chmod +x "$fakebin/wl-paste"

linux_port=$($repo_root/bin/.tunnel-bridge allocate --count 1)
linux_token=$($repo_root/bin/.tunnel-bridge token)
TUNNEL_TEST_CLIPBOARD_PATH_FILE=$clipboard_path_file \
PATH="$fakebin:/usr/bin:/bin" \
"$repo_root/bin/.tunnel-bridge" serve \
	--listen-port "$linux_port" \
	--token "$linux_token" \
	--opener open \
	--control-socket "$test_tmp_dir/control" \
	--ssh-host example-host \
	--clipboard-backend wayland \
	2> "$test_tmp_dir/linux-bridge.log" &
bridge_pid=$!
"$repo_root/bin/.tunnel-bridge" wait --port "$linux_port" --timeout 10
printf '%s %s %s\n' "$linux_port" "$linux_token" example-client \
	| HOME="$fakehome" "$fakehome/bin/tunnel" _register
printf '%s\n' "$source_file" > "$clipboard_path_file"
clipboard_result=$(HOME="$fakehome" "$fakehome/bin/tunnel" paste)
test "${clipboard_result%%"$tab"*}" = file
linux_remote_file=${clipboard_result#*"$tab"}
cmp "$source_file" "$linux_remote_file"
printf '%s\n' "$linux_token" | HOME="$fakehome" "$fakehome/bin/tunnel" _unregister
kill "$bridge_pid"
wait "$bridge_pid" 2>/dev/null || true
bridge_pid=

connect_home=$test_tmp_dir/connect-home
remote_home=$test_tmp_dir/remote-home
mkdir -p "$connect_home/bin" "$remote_home/bin"
cp "$repo_root/bin/tunnel" "$connect_home/bin/tunnel"
cp "$repo_root/bin/.tunnel-bridge" "$connect_home/bin/.tunnel-bridge"
cp "$repo_root/bin/tunnel" "$remote_home/bin/tunnel"
cp "$repo_root/bin/.tunnel-bridge" "$remote_home/bin/.tunnel-bridge"
chmod +x \
	"$connect_home/bin/tunnel" \
	"$connect_home/bin/.tunnel-bridge" \
	"$remote_home/bin/tunnel" \
	"$remote_home/bin/.tunnel-bridge"
cat > "$fakebin/ssh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$TUNNEL_TEST_SSH_LOG"
case " $* " in
	*" _register "*)
		HOME="$TUNNEL_TEST_REMOTE_HOME" "$TUNNEL_TEST_REMOTE_HOME/bin/tunnel" _register
		;;
	*" _unregister "*)
		HOME="$TUNNEL_TEST_REMOTE_HOME" "$TUNNEL_TEST_REMOTE_HOME/bin/tunnel" _unregister
		;;
	*" -O forward "*)
		printf '%s\n' 43001
		;;
	*" -O check "*)
		test -f "$TUNNEL_TEST_KEEPALIVE"
		;;
	*)
		exit 0
		;;
esac
SH
chmod +x "$fakebin/ssh"
: > "$test_tmp_dir/connect-ssh.log"
: > "$test_tmp_dir/connect-open.log"
: > "$test_tmp_dir/keepalive"
HOME="$connect_home" \
TUNNEL_TEST_KEEPALIVE=$test_tmp_dir/keepalive \
TUNNEL_TEST_OPEN_LOG=$test_tmp_dir/connect-open.log \
TUNNEL_TEST_REMOTE_HOME=$remote_home \
TUNNEL_TEST_SSH_LOG=$test_tmp_dir/connect-ssh.log \
PATH="$fakebin:/usr/bin:/bin" \
	"$connect_home/bin/tunnel" connect example-host > "$test_tmp_dir/connect.log" 2>&1 &
connect_pid=$!
attempt=0
while { [ ! -f "$connect_home/.cache/workspace-tunnel/outgoing/$connect_pid" ] \
	|| [ ! -f "$remote_home/.cache/workspace-tunnel/connection" ]; } \
	&& [ "$attempt" -lt 60 ]
do
	sleep 0.05
	attempt=$((attempt + 1))
done
test -f "$connect_home/.cache/workspace-tunnel/outgoing/$connect_pid"
test -f "$remote_home/.cache/workspace-tunnel/connection"
HOME="$connect_home" \
TUNNEL_TEST_KEEPALIVE=$test_tmp_dir/keepalive \
TUNNEL_TEST_REMOTE_HOME=$remote_home \
TUNNEL_TEST_SSH_LOG=$test_tmp_dir/connect-ssh.log \
PATH="$fakebin:/usr/bin:/bin" \
	"$connect_home/bin/tunnel" status > "$test_tmp_dir/connect-status.log"
grep -F "  example-host: active (PID $connect_pid," "$test_tmp_dir/connect-status.log" >/dev/null
finished_connect_pid=$connect_pid
kill -TERM "$connect_pid"
wait "$connect_pid" 2>/dev/null || true
connect_pid=
test ! -e "$connect_home/.cache/workspace-tunnel/outgoing/$finished_connect_pid"
test ! -e "$remote_home/.cache/workspace-tunnel/connection"

cat > "$fakehome/bin/tunnel" <<'SH'
#!/bin/sh
printf 'image\t%s\n' /tmp/clipboard-test.png
SH
cat > "$fakebin/tmux" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$TUNNEL_TEST_TMUX_LOG"
SH
chmod +x "$fakehome/bin/tunnel" "$fakebin/tmux"
: > "$test_tmp_dir/tmux.log"
HOME="$fakehome" TUNNEL_TEST_TMUX_LOG=$test_tmp_dir/tmux.log PATH="$fakebin:/usr/bin:/bin" \
	"$repo_root/bin/tmux-paste-clipboard" %7
grep -Fx 'send-keys -l -t %7 [Image: /tmp/clipboard-test.png] ' "$test_tmp_dir/tmux.log" >/dev/null

cat > "$fakehome/bin/tunnel" <<'SH'
#!/bin/sh
printf 'directory\t%s\n' '/tmp/clipboard directory'
SH
chmod +x "$fakehome/bin/tunnel"
: > "$test_tmp_dir/tmux.log"
HOME="$fakehome" TUNNEL_TEST_TMUX_LOG=$test_tmp_dir/tmux.log PATH="$fakebin:/usr/bin:/bin" \
	"$repo_root/bin/tmux-paste-clipboard" %7
grep -Fx 'send-keys -l -t %7 /tmp/clipboard directory ' "$test_tmp_dir/tmux.log" >/dev/null

cat > "$fakehome/bin/tunnel" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$fakehome/bin/tunnel"
: > "$test_tmp_dir/tmux.log"
HOME="$fakehome" TUNNEL_TEST_TMUX_LOG=$test_tmp_dir/tmux.log PATH="$fakebin:/usr/bin:/bin" \
	"$repo_root/bin/tmux-paste-clipboard" %7
grep -Fx 'send-keys -t %7 C-v' "$test_tmp_dir/tmux.log" >/dev/null

printf 'PASS workspace tunnel smoke test\n'
