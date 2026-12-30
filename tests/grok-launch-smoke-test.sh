#!/bin/sh
set -eu

# The launch script of the editor's Grok panes, against a fake grok.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PLUGIN="$ROOT/nvim/lua/luanphan/agents/plugins/grok"
TMP=$(mktemp -d)

cleanup() {
	rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/bin"
LOG="$TMP/grok.log"
OUT="$TMP/grok.out"
cat > "$TMP/bin/grok" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$GROK_TEST_LOG"
exit 0
SH
chmod +x "$TMP/bin/grok"
export PATH="$TMP/bin:$PATH" GROK_TEST_LOG="$LOG"

run_launch() {
	: > "$LOG"
	: > "$OUT"
	if script --version >/dev/null 2>&1; then
		script -qec "$(printf '%s ' "$PLUGIN/launch" "$@")" "$OUT" >/dev/null 2>&1 </dev/null
	else
		script -q "$OUT" "$PLUGIN/launch" "$@" >/dev/null 2>&1 </dev/null
	fi
}

# A new pane generates a UUID, reports it with OSC 39001, and passes --session-id.
run_launch
call=$(cat "$LOG")
case "$call" in
	"--session-id "????????-????-????-????-????????????)
		id=${call#"--session-id "}
		;;
	*)
		printf 'expected --session-id <uuid>, got: %s\n' "$call" >&2
		exit 1
		;;
esac
if ! grep -Fq "39001;grok-session=$id" "$OUT"; then
	printf 'launch did not emit OSC 39001 for %s\n' "$id" >&2
	exit 1
fi

# A saved session: resumed by its id without generating a new one.
saved="01234567-89ab-4def-8123-456789abcdef"
run_launch --resume "$saved"
call=$(cat "$LOG")
if [ "$call" != "--resume $saved" ]; then
	printf 'expected --resume %s, got: %s\n' "$saved" "$call" >&2
	exit 1
fi
if grep -Fq "39001;grok-session=" "$OUT"; then
	printf 'resumed launch unexpectedly emitted a new session id\n' >&2
	exit 1
fi

printf 'grok launch smoke test passed\n'
