# workspace

## Setup

```sh
make setup
exec zsh -l
make help
```

## Workspace flow

![Workspace flow: kitty runs Neovim on this machine or a remote one; agents run in herdr-core, which the herdr apps on macOS and phone also reach over SSH; the floating terminal uses tmux; tunnel forwards URLs and clipboard](docs/workspace-flow.svg)

- **Front end:** kitty + Neovim, rendering only.
  - Quit or lose Neovim anytime; reopening it reattaches everything.
- **Back end:** herdr-core (agents) + tmux (terminals) keep processes running.
- Run `nvim` straight in kitty, not inside tmux.
  - `<leader>t` shows the default tmux server, so a Neovim inside it would show itself.
- [`view_container`](nvim/lua/luanphan/view_container): panel lifecycle, layout, focus, sidebar, editor tile.
  - Each panel: a backend for processes and history, plus its own commands and sidebar data.
- `<leader>a`: workspace agents.
  - Visual mode: sends the selection to an agent.
  - `<leader>o`: swaps between the editor and the panel; the file goes along into the panel's editor tile and back.
  - [Plugins](nvim/lua/luanphan/agents/plugins): Codex, Cursor, Claude launch and sessions.
  - Codex: [`mcodex`](bin/mcodex) connects its TUI to a shared app-server.
- `<leader>a` and `<leader>t`: workspace (sidebar) > tab (row on top) > pane (tiles, each named in its border).
  - In the herdr app: space > tab > pane; tabs and their names are shared with it.
  - In `<leader>t`: tmux session > window; each pane has a tmux window of its own, never a tmux split.
    - Every session is loaded and listed with its panes, one tmux connection each. `<D-1>` to `<D-9>` or `<C-S-h/l>` in the sidebar switch.
    - A session's split windows become windows of their own when it is opened here, not before.
    - `<leader>nw` new session.
  - `<leader>np` new terminal pane, `<leader>na` / `<leader>nA` new agent pane (default / picked), all in this tab.
  - `<leader>nta` / `<leader>ntp`: new tab with the default agent / a terminal.
  - The sidebar lists the panes under their tabs once a workspace has two. A tab with one pane is one line, `tab - pane`, and its keys work on the tab. `<CR>` opens the line under the cursor, `<C-S-j/k>` move it.
  - `e` in the sidebar renames what is under the cursor: a tmux session, a tab or a pane (empty name: the pane's own title).
  - Option+1 through Option+9 switch directly to a tab in kitty, including while typing in a pane. `g1` through `g9` and counts like `2gt` also work in Normal mode.
  - `<Tab>` / `<S-Tab>` and `gt` / `gT` cycle tabs in Normal mode. `<D-S-h>` / `<D-S-l>` switch to the previous or next tab, including while typing in kitty outside tmux.
  - `<C-h/j/k/l>`: switch between panes (tiles) by direction. `<leader>sk` edits `[view_container_navigation]` key bindings live (for example, switching `<Tab>` from `cycle_tab` to `cycle_pane` or rebinding `focus_pane_*` / `move_pane_*`).
  - `<leader>nr` renames the tab you are in, `<leader>n<` / `<leader>n>` move it.
  - `jump_history` in the global settings (off): `<C-o>` / `<C-i>` between the tabs you used, numbered in the sidebar.
- Agents sidebar: each workspace heading shows `+120 −30` from its last `<leader>gd` / `<leader>gD`; nothing counts in the background.
- Above the agents sidebar: each agent's icon and how much of its plan is used.
  - Claude, Codex: `42%` of the session limit, then the week's in gray (`W65%`). Cursor: its month (`M24%`), then `$120/$500` or `120/500` requests in gray. `--`: nothing known yet.
  - `[agents.usage.codex]`, `[agents.usage.claude]`, `[agents.usage.cursor]` in `settings.toml`: `enabled`, which of `weekly`, `session` and (Cursor) `detail` to show, and `show = "used"` or `"left"`.
  - Claude: the limits [its status line](bin/claude-code-statusline) is given, kept in a file. Codex: the limits in its session's log. No login, no network.
  - Cursor: asked of its dashboard with the login its CLI saved (macOS keychain, else `~/.config/cursor/auth.json`).
  - Read when the row comes on screen and when an agent finishes a turn. Nothing runs in the background, and nothing is read while the row is not on screen.
  - A sidebar too narrow for the row shortens it: Cursor's amounts to `$120`, then no gray parts.
- **Reviewing agent work:**
  - `<leader>vc`: note a line or selection in a box over it (Enter saves, Shift+Enter new line, any other way out discards); `<leader>ve` edits and `<leader>vd` deletes the note at the cursor, all of its lines; `<leader>vs` pastes all notes into the agent's prompt.
  - `<leader>vl` picks a note (Telescope), `]v`/`[v` jump between notes, `<leader>vd` deletes one, `<leader>vx` clears them.
- **Neovim 0.13 built-ins:**
  - Multiple cursors: `<C-n>` next match, `<C-x>` skip, `<S-Down>`/`<S-Up>` add, `<Esc>` clears; also `Q`, `zq*`.
  - Images: opening a `.png`/`.jpg`/… shows it in kitty; `:ImagePreview` for an SVG.

## Local workspaces

- [`mkws`](bin/mkws): one Git worktree per selected repo.
  - Run it from a folder of repos, direct or grouped one level deep.

```sh
mkws --name example-a --branch example-branch-a --add repo-a repo-b
mkws --name example-b --branch example-branch-b --add repo-b front-end/repo-c@example-branch-c
```

```text
<root>/
├── repo-a/
├── repo-b/
├── front-end/
│   └── repo-c/
└── local_workspaces/
    ├── example-a/
    │   ├── workspace.yml
    │   ├── tech_doc/
    │   ├── repo-a/    # example-branch-a
    │   └── repo-b/    # example-branch-a
    └── example-b/
        ├── workspace.yml
        ├── tech_doc/
        ├── repo-b/    # example-branch-b
        └── front-end/
            └── repo-c/    # example-branch-c
```

- **Worktrees:** own working files, shared history.
- `repo@branch`: overrides the default branch for that repo.
- `workspace.yml`: each repo's root-relative path and branches.
  - Direct repo names still work.
- `tech_doc/`: shared notes.
- `mkws resume`: restores missing worktrees.
- **Neovim keys:** Space is `<leader>`.
  - `<leader>wp`: workspaces.
  - `<leader>wr`: repositories.
  - `<leader>ww`: tabs in the active agent or terminal view; searches workspace, tab and pane names.
  - `:WorktreeSwitch`: Git worktrees.

## Remote development

```sh
# Local machine:
ssh example-host

# Remote machine, from the workspace directory:
nvim

# Separate local terminal, for browser and clipboard forwarding:
tunnel connect example-host
```

- **Dropped connection:** agents and terminals keep running on the host.
  - Reattach: `ssh`, then `nvim`.
