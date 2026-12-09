#!/usr/bin/env sh
set -eu

root_dir="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

fake_bin="$tmp_dir/fake-bin"
prefix="$tmp_dir/homebrew"
downloads="$tmp_dir/downloads.log"
mkdir -p "$fake_bin"

# Fakes: uname reports FAKE_UNAME; sudo -n succeeds when FAKE_SUDO=1; curl serves an installer that puts a brew
# in the fake prefix when it runs with NONINTERACTIVE=1, as the real one needs to run without prompts.
cat > "$fake_bin/uname" <<'EOF'
#!/bin/sh
echo "$FAKE_UNAME"
EOF
cat > "$fake_bin/sudo" <<'EOF'
#!/bin/sh
[ "${FAKE_SUDO:-0}" = 1 ]
EOF
cat > "$fake_bin/curl" <<'EOF'
#!/bin/sh
echo "$*" >> "$FAKE_DOWNLOADS"
while [ "$#" -gt 1 ]; do
  [ "$1" = "--output" ] && out="$2"
  shift
done
cat > "$out" <<'INSTALLER'
[ "${NONINTERACTIVE:-}" = 1 ] || exit 1
mkdir -p "$FAKE_PREFIX/bin"
printf '%s\n' '#!/bin/sh' 'echo "Homebrew 0.0.0"' > "$FAKE_PREFIX/bin/brew"
chmod +x "$FAKE_PREFIX/bin/brew"
INSTALLER
EOF
chmod +x "$fake_bin/uname" "$fake_bin/sudo" "$fake_bin/curl"

run_script() {
  FAKE_UNAME="$1" FAKE_SUDO="${FAKE_SUDO:-0}" FAKE_DOWNLOADS="$downloads" FAKE_PREFIX="$prefix" \
    PATH="$fake_bin:$prefix/bin:/usr/bin:/bin" \
    sh "$root_dir/scripts/install-homebrew.sh" < /dev/null
}

# Linux: nothing to do, nothing downloaded.
: > "$downloads"
run_script Linux >/dev/null
if [ -s "$downloads" ]; then
  echo "Homebrew install ran on Linux: $(cat "$downloads")" >&2
  exit 1
fi

# macOS without sudo and without a terminal: a clear error, nothing downloaded.
if out="$(run_script Darwin 2>&1)"; then
  echo "install went on without sudo or a terminal" >&2
  exit 1
fi
case "$out" in
  *"needs interactive sudo"*) ;;
  *) echo "unexpected error without sudo: $out" >&2; exit 1 ;;
esac
if [ -s "$downloads" ]; then
  echo "install downloaded without sudo: $(cat "$downloads")" >&2
  exit 1
fi

# macOS with sudo: the official installer runs unattended.
FAKE_SUDO=1 run_script Darwin >/dev/null
if [ ! -x "$prefix/bin/brew" ]; then
  echo "install did not run the installer" >&2
  exit 1
fi
if ! grep -q "raw.githubusercontent.com/Homebrew/install/HEAD/install.sh" "$downloads"; then
  echo "install did not fetch the official installer: $(cat "$downloads")" >&2
  exit 1
fi

# Already installed: nothing is downloaded.
: > "$downloads"
run_script Darwin >/dev/null
if [ -s "$downloads" ]; then
  echo "install downloaded again with brew present: $(cat "$downloads")" >&2
  exit 1
fi

echo "install-homebrew smoke test passed"
