#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
DATE=$(date +%Y%m%d)

cleanup() {
	rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

assert_contains() {
	grep -F "$2" "$1" >/dev/null || {
		printf 'expected %s to contain: %s\n' "$1" "$2" >&2
		cat "$1" >&2
		exit 1
	}
}

assert_exists() {
	test -e "$1" || {
		printf 'missing expected path: %s\n' "$1" >&2
		exit 1
	}
}

assert_not_exists() {
	if [ -e "$1" ]; then
		printf 'expected path to not exist: %s\n' "$1" >&2
		exit 1
	fi
}

config="$TMP/config.toml"
cat > "$config" <<'TOML'
[cli]
channel = "unified"

[cli.channels.unified]
binary = "agent-host"

[[cli.channels.unified.sources]]
url = "https://example.invalid/unified"
auth = "anonymous"

[models]
default = "example-model"
TOML

python3 "$ROOT/bin/merge_toml" "$config" "$ROOT/grok/config.toml"
assert_exists "${config}_${DATE}_0"
assert_contains "$config" 'channel = "unified"'
assert_contains "$config" '[[cli.channels.unified.sources]]'
assert_contains "$config" 'default = "example-model"'
assert_contains "$config" '[compat.claude]'
assert_contains "$config" '[compat.cursor]'
assert_contains "$config" 'hooks = false'

# Validate resulting TOML parses cleanly and has expected values.
python3 - "$config" <<'PY'
import sys, tomllib
data = tomllib.load(open(sys.argv[1], "rb"))
assert data["cli"]["channel"] == "unified", data
assert data["cli"]["channels"]["unified"]["sources"][0]["url"] == "https://example.invalid/unified", data
assert data["models"]["default"] == "example-model", data
assert data["compat"]["claude"]["hooks"] is False, data
assert data["compat"]["cursor"]["hooks"] is False, data
PY

# Idempotent on a second run.
cp "$config" "$TMP/after-first.toml"
python3 "$ROOT/bin/merge_toml" "$config" "$ROOT/grok/config.toml"
assert_not_exists "${config}_${DATE}_1"
if ! cmp -s "$config" "$TMP/after-first.toml"; then
	printf 'expected idempotent merge to leave %s unchanged\n' "$config" >&2
	exit 1
fi

echo "PASS grok config smoke test"
