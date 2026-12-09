#!/bin/sh
# Installs Homebrew on macOS when it is missing; the desktop apps are casks. Other platforms skip it.
# The Makefile's PATH includes Homebrew's prefixes, so a fresh install is found right after.
set -eu

[ "$(uname)" = "Darwin" ] || exit 0
command -v brew >/dev/null 2>&1 && exit 0

if ! sudo -n true >/dev/null 2>&1; then
	if [ ! -t 0 ]; then
		echo "Homebrew installation needs interactive sudo. Run make setup from a terminal." >&2
		exit 1
	fi
	# The installer runs without prompts (NONINTERACTIVE), so it needs sudo already granted.
	sudo -v
fi

installer=$(mktemp "${TMPDIR:-/tmp}/workspace-homebrew-install.XXXXXX")
trap 'rm -f "$installer"' EXIT
curl -fsSL --output "$installer" https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh
NONINTERACTIVE=1 /bin/bash "$installer"
command -v brew >/dev/null 2>&1 || { echo "Homebrew installed but brew is not on PATH" >&2; exit 1; }
