if [ -r /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ]; then
  . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
elif [ -r "$HOME/.nix-profile/etc/profile.d/nix.sh" ]; then
  . "$HOME/.nix-profile/etc/profile.d/nix.sh"
fi
export GOPATH="${GOPATH:-$HOME/go}"
# Keep global npm installs writable and their commands on the shared PATH.
export NPM_CONFIG_PREFIX="${NPM_CONFIG_PREFIX:-$HOME/.local}"
_ws_raw_path="$HOME/.local/share/mise/shims:$HOME/.local/bin:$HOME/bin:$HOME/.nix-profile/bin:$HOME/.local/state/nix/profile/bin:/nix/var/nix/profiles/default/bin:/usr/local/bin:/opt/homebrew/bin:$PATH:/usr/local/go/bin:$GOPATH/bin"
case ":$_ws_raw_path:" in
  *":$NPM_CONFIG_PREFIX/bin:"*) ;;
  *) _ws_raw_path="$NPM_CONFIG_PREFIX/bin:$_ws_raw_path" ;;
esac
_ws_path_rest="$_ws_raw_path:"
_ws_path_out=""
while [ -n "$_ws_path_rest" ]; do
  _ws_dir=${_ws_path_rest%%:*}
  _ws_path_rest=${_ws_path_rest#*:}
  [ -n "$_ws_dir" ] || continue
  case ":$_ws_path_out:" in
    *":$_ws_dir:"*) ;;
    *) _ws_path_out="${_ws_path_out:+$_ws_path_out:}$_ws_dir" ;;
  esac
done
export PATH="$_ws_path_out"
unset _ws_raw_path _ws_path_rest _ws_path_out _ws_dir
