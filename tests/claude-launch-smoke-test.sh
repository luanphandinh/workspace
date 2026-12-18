#!/bin/sh
set -eu

# The launch script of the editor's Claude panes, against a fake claude.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PLUGIN="$ROOT/nvim/lua/luanphan/agents/plugins/claude"
TMP=$(mktemp -d)

cleanup() {
	rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP/bin"
LOG="$TMP/claude.log"
cat > "$TMP/bin/claude" <<'SH'
#!/bin/sh
printf '%s tty=%s\n' "$*" "${NVIM_CLAUDE_AGENT_TTY:+set}" >> "$CLAUDE_TEST_LOG"
case " $* " in
	*" --resume ") exit "${CLAUDE_TEST_PICKER_STATUS:-0}" ;;
esac
exit 0
SH
chmod +x "$TMP/bin/claude"
export PATH="$TMP/bin:$PATH" CLAUDE_TEST_LOG="$LOG"

expect_calls() {
	expected="$1"
	shift
	: > "$LOG"
	status=0
	# A terminal of its own, as in a pane (util-linux script and BSD script differ).
	if script --version >/dev/null 2>&1; then
		script -qec "$(printf '%s ' "$PLUGIN/launch" "$@")" /dev/null >/dev/null 2>&1 </dev/null || status="$?"
	else
		script -q /dev/null "$PLUGIN/launch" "$@" >/dev/null 2>&1 </dev/null || status="$?"
	fi
	actual=$(cat "$LOG")
	if [ "$actual" != "$expected" ]; then
		printf 'launch %s\nexpected calls:\n%s\nactual calls:\n%s\n' "$*" "$expected" "$actual" >&2
		exit 1
	fi
	return "$status"
}

# A new pane: the session picker.
expect_calls "--plugin-dir $PLUGIN --resume tty=set"

# The picker closed without a pick: a new session.
CLAUDE_TEST_PICKER_STATUS=1 expect_calls "--plugin-dir $PLUGIN --resume tty=set
--plugin-dir $PLUGIN tty=set"

# Any other picker failure ends the pane.
if CLAUDE_TEST_PICKER_STATUS=3 expect_calls "--plugin-dir $PLUGIN --resume tty=set"; then
	printf 'expected the launch to return the picker failure status\n' >&2
	exit 1
fi

# A saved session: resumed by its id.
expect_calls "--plugin-dir $PLUGIN --resume 01234567-89ab-cdef-0123-456789abcdef tty=set" \
	--resume 01234567-89ab-cdef-0123-456789abcdef

printf 'claude launch smoke test passed\n'
