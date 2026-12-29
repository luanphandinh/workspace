[ -r "$HOME/bin/shell/workspace-env.sh" ] && . "$HOME/bin/shell/workspace-env.sh"
hash -r 2>/dev/null || true
export COLORTERM=truecolor
unset NO_COLOR
export FORCE_COLOR=1
if [ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ] && [ -x "$HOME/bin/tunnel" ]; then
  export BROWSER="$HOME/bin/tunnel"
fi
if [ -n "${ZSH_VERSION:-}" ]; then
  HISTFILE=${HISTFILE:-"$HOME/.zsh_history"}
  HISTSIZE=2000
  SAVEHIST=1000
  setopt APPEND_HISTORY
  setopt HIST_EXPIRE_DUPS_FIRST
  setopt HIST_FIND_NO_DUPS
  setopt HIST_IGNORE_ALL_DUPS
  setopt HIST_SAVE_NO_DUPS
  PROMPT='%1~ %# '
fi
case $- in
  *i*)
    if [ -n "${ZSH_VERSION:-}" ]; then
      bindkey '\e[1;3D' backward-word
      bindkey '\e[1;3C' forward-word
      # Tells the terminal when a command starts and how it ended (prompt marks, OSC 133), so a
      # pane showing this shell can show a running command and whether the last one failed.
      _workspace_command_start() { _workspace_command=1; printf '\033]133;C\007'; }
      _workspace_command_end() {
        local code=$?
        [ -n "${_workspace_command:-}" ] || return 0
        _workspace_command=
        printf '\033]133;D;%s\007' "$code"
      }
      autoload -Uz add-zsh-hook
      add-zsh-hook preexec _workspace_command_start
      add-zsh-hook precmd _workspace_command_end
    elif [ -n "${BASH_VERSION:-}" ]; then
      bind '"\e[1;3D": backward-word'
      bind '"\e[1;3C": forward-word'
    fi
    ;;
esac
if command -v fzf >/dev/null 2>&1; then
  if [ -n "${ZSH_VERSION:-}" ]; then
    case $- in
      *i*) [ -t 0 ] && eval "$(fzf --zsh)" ;;
      *) eval "$(fzf --zsh)" ;;
    esac
  elif [ -n "${BASH_VERSION:-}" ]; then
    eval "$(fzf --bash)"
  fi
fi
if [ -n "${ZSH_VERSION:-}" ] && command -v zoxide >/dev/null 2>&1; then
  eval "$(zoxide init zsh --cmd z)"
elif [ -n "${BASH_VERSION:-}" ] && [ -z "${POSIXLY_CORRECT:-}" ] && command -v zoxide >/dev/null 2>&1; then
  eval "$(zoxide init bash --cmd z)"
fi
unset -f meta-hub 2>/dev/null || true
