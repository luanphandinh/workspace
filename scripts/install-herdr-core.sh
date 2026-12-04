#!/usr/bin/env sh
# Installs herdr-core (hc), which runs the Neovim agent terminals of the "herdr" backend.
# It is left alone when already installed: `hc update` updates it and keeps terminals running.
set -eu

bin_dir="${HERDR_CORE_INSTALL_DIR:-$HOME/.local/bin}"
installer_url="${HERDR_CORE_INSTALLER_URL:-https://releases.herdr.dev/core/install.sh}"

export PATH="${bin_dir}:${PATH}"

installed() {
  command -v herdr-core >/dev/null 2>&1
}

install() {
  if installed; then
    return
  fi
  if ! command -v curl >/dev/null 2>&1; then
    echo "curl is required to install herdr-core" >&2
    exit 1
  fi
  installer="$(mktemp "${TMPDIR:-/tmp}/herdr-core-install.XXXXXX")"
  trap 'rm -f "$installer"' EXIT
  if ! curl -fsSL "$installer_url" -o "$installer"; then
    echo "herdr-core installer download failed: $installer_url" >&2
    exit 1
  fi
  mkdir -p "$bin_dir"
  if ! HC_INSTALL_DIR="$bin_dir" sh "$installer"; then
    echo "herdr-core installation failed" >&2
    exit 1
  fi
}

verify() {
  if ! installed; then
    echo "herdr-core is not installed or not on PATH" >&2
    exit 1
  fi
  if ! herdr-core --version >/dev/null 2>&1; then
    echo "herdr-core --version failed" >&2
    exit 1
  fi
}

case "${1:-install}" in
  install)
    install
    verify
    ;;
  verify)
    verify
    ;;
  *)
    echo "usage: $0 [install|verify]" >&2
    exit 2
    ;;
esac
