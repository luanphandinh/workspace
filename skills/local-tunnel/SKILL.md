---
name: "local-tunnel"
description: "Use when running inside an SSH session on a remote host (`$SSH_CONNECTION` or `$SSH_TTY` is set) and a task needs either: (1) network access only available from the connected local client machine (private/office network endpoints unreachable from the remote host), or (2) a tool, browser automation CLI, GUI app, clipboard, or command installed only on the connected local client machine. Drives `tunnel` (`tunnel with-proxy`, `tunnel proxy-env`, `tunnel exec`, `tunnel open`, `tunnel paste`, `tunnel status`)."
---

# Local Tunnel

Read [../be-practical/SKILL.md](../be-practical/SKILL.md) for progress notes and final output.

## When this applies

This skill applies on a remote SSH host when a client machine is connected via `tunnel connect <ssh-host>`.

## Check first

Verify whether an incoming client tunnel is active before routing commands through it:

```sh
tunnel status
```

- If `Incoming connection:` shows `active on 127.0.0.1:<port>`, the bridge is ready.
- If no client is connected or the connection is inactive, tell the user to run `tunnel connect <ssh-host>` on their local machine (and ensure both machines have updated `~/bin/tunnel` via `make workspace-bin`).

## Choose the right mode

| Need | Command |
| --- | --- |
| Remote CLI (`curl`, `git`, `go`, `node`, `python`, etc.) needs network access through the client's network | `tunnel with-proxy <cmd> [args...]` |
| Multiple commands in one shell need client-network routing | `eval "$(tunnel proxy-env)"` (turn off with `eval "$(tunnel proxy-env --unset)"`) |
| Need the raw authenticated proxy URL for a tool flag (`--proxy`, config, etc.) | `tunnel proxy-url` |
| Run a tool or browser CLI installed only on the local client machine | `tunnel exec [options] -- <cmd> [args...]` |
| Run a shell pipeline or command using local client shell syntax | `tunnel exec --sh '<shell command>'` |
| Open a URL (including remote `http://127.0.0.1:<port>` previews) in the client browser | `tunnel open <url>` |
| Pull a file, directory, or image from the client clipboard onto the remote host | `tunnel paste` |

## Network proxy through the local client

The same reverse-forwarded loopback port serves an authenticated HTTP/HTTPS `CONNECT` proxy (`http://tunnel:<token>@127.0.0.1:<port>`). Port numbers are allocated dynamically on each connection — never hardcode a port.

```sh
# Preferred for single commands (keeps the auth token out of argv and shell history)
tunnel with-proxy curl -fsSL https://example.com/internal-endpoint

# Multi-command shell session
eval "$(tunnel proxy-env)"
curl -fsSL https://example.com/api
eval "$(tunnel proxy-env --unset)"
```

Notes:
- DNS resolution for proxied requests happens on the local client machine, so client-only internal hostnames resolve automatically.
- `tunnel with-proxy` and `tunnel proxy-env` preserve existing `NO_PROXY` entries and ensure `localhost,127.0.0.1,::1` bypass the proxy so local services on the remote host continue to work.
- Do not print or log the output of `tunnel proxy-url` or `tunnel proxy-env` in chat output or committed files because it contains the session auth token.

## Execute commands on the local client

```sh
# Run an argv command directly on the local client (preferred: no double-quoting issues)
tunnel exec -- <client-cli> --version

# Pass working directory, extra env vars, or timeout
tunnel exec --cwd ~/projects/example-repo --env FOO=bar --timeout 60 -- <client-cli> status

# Stream stdin (heredocs or pipes work end-to-end)
tunnel exec -- <client-cli> run <<'EOF'
console.log("hello from local client");
EOF

# Shell pipeline or chained commands on the local client (single-quote so the remote shell does not split `&&` or `|`)
tunnel exec --sh 'cd ~/projects/example-repo && ls -la | head -n 10'
```

Notes:
- Without `--sh`, `tunnel exec` runs argv directly (no shell), and unquoted shell operators (`&&`, `||`, `;`, `|`, `>`, globs) are interpreted by the **remote host's** shell instead of the local client. Prefer `--cwd <dir> -- <cmd>` over `cd <dir> && <cmd>`, or pass `--sh '<command>'` in single quotes when shell syntax is needed.
- `tunnel exec` streams `stdin`, `stdout`, `stderr`, and returns the client command's real exit code (`124` on `--timeout`, `127` if the command is not found).
- Commands run on the **local client machine**, so paths passed to the command refer to client-side paths unless you stream file data via `stdin`/`stdout` (or use `tunnel paste`).
- Avoid long-lived interactive TUIs through `tunnel exec`; prefer non-interactive subcommands or scripts.

## Rules

- Do not assume the client machine and remote host share a filesystem.
- Never leak `~/.cache/workspace-tunnel/connection` or `tunnel proxy-url` tokens into logs, transcripts, or files.
- If `tunnel connect` was started with `--no-exec` or `--no-proxy`, report the disabled capability clearly instead of retrying in a loop.
