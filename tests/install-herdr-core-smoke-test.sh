#!/usr/bin/env sh
set -eu

root_dir="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT HUP INT TERM

fake_bin="$tmp_dir/fake-bin"
home_dir="$tmp_dir/home"
install_dir="$tmp_dir/install-bin"
downloads="$tmp_dir/downloads.log"
mkdir -p "$fake_bin" "$home_dir"

# A fake curl that serves an installer: it puts a working herdr-core where the real one would.
cat > "$fake_bin/curl" <<'CURL'
#!/usr/bin/env sh
echo "$*" >> "$FAKE_DOWNLOADS"
[ "${FAKE_CURL_FAILS:-0}" = 1 ] && exit 22
while [ "$#" -gt 1 ]; do
  [ "$1" = "-o" ] && out="$2"
  shift
done
cat > "$out" <<'INSTALLER'
mkdir -p "$HC_INSTALL_DIR"
printf '%s\n' '#!/usr/bin/env sh' 'echo "hc 0.0.0"' > "$HC_INSTALL_DIR/herdr-core"
chmod +x "$HC_INSTALL_DIR/herdr-core"
INSTALLER
CURL
chmod +x "$fake_bin/curl"

run_script() {
  HOME="$home_dir" \
    HERDR_CORE_INSTALL_DIR="$install_dir" \
    FAKE_DOWNLOADS="$downloads" \
    FAKE_CURL_FAILS="${FAKE_CURL_FAILS:-0}" \
    PATH="$fake_bin:/usr/bin:/bin" \
    sh "$root_dir/scripts/install-herdr-core.sh" "$@"
}

if run_script verify >/dev/null 2>&1; then
  echo "verification passed without herdr-core" >&2
  exit 1
fi

if FAKE_CURL_FAILS=1 run_script install >/dev/null 2>&1; then
  echo "install ignored a failed download" >&2
  exit 1
fi
if [ -e "$install_dir/herdr-core" ]; then
  echo "a failed download left a herdr-core behind" >&2
  exit 1
fi

: > "$downloads"
run_script install >/dev/null
if [ "$("$install_dir/herdr-core" --version)" != "hc 0.0.0" ]; then
  echo "install did not put herdr-core in the install folder" >&2
  exit 1
fi
if ! grep -q "releases.herdr.dev/core/install.sh" "$downloads"; then
  echo "install did not fetch the official installer: $(cat "$downloads")" >&2
  exit 1
fi
run_script verify >/dev/null

# Already installed: nothing is downloaded, so a running core is never replaced by setup.
: > "$downloads"
run_script install >/dev/null
if [ -s "$downloads" ]; then
  echo "install downloaded again with herdr-core present: $(cat "$downloads")" >&2
  exit 1
fi

echo "install-herdr-core smoke test passed"
