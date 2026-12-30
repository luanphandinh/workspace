#!/bin/sh
set -eu

# Merges the workspace Cursor files into a Cursor config folder of its own, then runs the
# registered prompt hook the way Cursor does.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM

fail() {
	printf '%s\n' "$1" >&2
	exit 1
}

assert_json() {
	python3 - "$@" <<'PY'
import json
import sys

path, expression = sys.argv[1], sys.argv[2]
config = json.load(open(path))
if not eval(expression, {"config": config}):
    raise SystemExit(f"{path} does not satisfy: {expression}\n{json.dumps(config, indent=2)}")
PY
}

cursor="$TMP/.cursor"
mkdir -p "$cursor"
# Settings and another event's hook that Cursor or the user wrote: they stay.
printf '%s\n' '{"version":1,"model":"example-model","display":{"showLineNumbers":true}}' > "$cursor/cli-config.json"
printf '%s\n' '{"version":1,"hooks":{"sessionStart":[{"command":"example-session-hook"}]}}' > "$cursor/hooks.json"

merge() {
	python3 "$ROOT/bin/merge_json" "$cursor/cli-config.json" "$ROOT/cursor/cli-config.json"
	python3 "$ROOT/bin/merge_json" "$cursor/hooks.json" "$ROOT/cursor/hooks.json"
}
merge
assert_json "$cursor/cli-config.json" 'config["display"] == {"showLineNumbers": True, "showStatusIndicators": True, "showThinkingBlocks": True, "showStatusLineRunningTime": True}'
assert_json "$cursor/cli-config.json" 'config["model"] == "example-model"'
assert_json "$cursor/hooks.json" 'config["hooks"]["sessionStart"] == [{"command": "example-session-hook"}]'
assert_json "$cursor/hooks.json" 'len(config["hooks"]["beforeSubmitPrompt"]) == 1'

cp "$cursor/hooks.json" "$TMP/first-hooks.json"
merge
cmp -s "$cursor/hooks.json" "$TMP/first-hooks.json" || fail 'a second merge changed the hooks file again'

# Cursor runs the command in a shell with the event on stdin. The command finds the hook under
# the installed editor config, here the repository's.
mkdir -p "$TMP/config"
ln -s "$ROOT/nvim" "$TMP/config/nvim"
command=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["hooks"]["beforeSubmitPrompt"][0]["command"])' "$cursor/hooks.json")
answer=$(printf '%s' '{"hook_event_name":"beforeSubmitPrompt","model":"example-model"}' |
	env -u NVIM_CURSOR_AGENT_TTY XDG_CONFIG_HOME="$TMP/config" sh -c "$command")
[ "$answer" = '{"continue":true}' ] || fail "the registered prompt hook did not answer Cursor: $answer"

printf 'cursor-config smoke test passed\n'
