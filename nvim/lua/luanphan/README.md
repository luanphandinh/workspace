# Working on this config

For an agent, or me later. The rules in `CLAUDE.md` / `AGENTS.md` at the repository root come
first. This page is how to do the work fast and keep the editor fast.

## The loop

1. Edit under `nvim/`. Never the installed copy.
2. `make nvim-config`: about 1 second. It rewrites only the files that changed and asks the
   plugins' remotes only when one is not at `lazy-lock.json`.
3. Run the smallest relevant smoke test subset with `make nvim-test ONLY="<part of a test name>"`.
   The tests load the installed config, so step 2 comes first. Run `make nvim-test JOBS=6` only
   when the user explicitly asks for the full suite.
4. For a script under `bin/`, run `make workspace-bin`, then its `make <name>-test`. Run
   `make test` only when the user explicitly asks for the full suite.

A new test:

- Body in `tests/nvim/<area>.lua`, one line in `tests/nvim-smoke-test.lua`: `test(name, fn, seconds)`.
- Say the seconds of a test that takes 2 or more. The runner splits the list into blocks of
  about equal time, one Neovim each.
- `tests/nvim/helpers.lua` has the parts: `write`, `wait_until`, `short_temp`,
  `child_nvim_luafile_command` (a second Neovim with the whole config).

## Where things are

| To change | Look in |
| --- | --- |
| Startup, the plugin list | `nvim/init.lua`, one file per plugin group in `plugins/` |
| Keys | `keymap/keymap.lua`, `keybindings.lua` (`<leader>sk`); the names of their menus in `plugins/which-key.lua` |
| A setting in the settings file | `global_settings.lua`: one row in `SECTIONS` |
| What all panels share | `view_container/`: `init.lua` (which view is in front), `managed_panel.lua` (panes, sessions, status, keys), `window_bar.lua` and `sidebar.lua`, `tile_render.lua` and `tab_render.lua`, `geometry.lua`, `terminal.lua` |
| Where panes run | `view_container/hc/` (`managed.lua`, `layout.lua`, `screen.lua`, `events.lua` for herdr-core), `view_container/tmux/` (tmux); shared parts in `backend_panes.lua` |
| Agents panel `<leader>a` | `agents/panel.lua`; one agent in `agents/plugins/<agent>/` |
| Terminal panel `<leader>t` | `view_container/shell_panel.lua`, `view_container/tmux/panel.lua` |
| Folders and worktrees `<leader>w` | `worktree/` |
| Diff view | `plugins/git-diff.lua`, `git_diff/` (`stats.lua`, `navigation.lua`, `history_render.lua`) |
| What `make nvim-config` runs in Neovim | `lazy_sync.lua` |

## Reuse before writing

- A new agent: a folder in `agents/plugins/` with its provider (command, resume arguments, title,
  `decode_event`) and its name in `agent_order` of `agents/panel.lua`. `managed_panel.lua` does
  sessions, status, titles and keys. Its plan usage: `usage.read` in the plugin's `usage.lua`.
- A new panel: build it on `managed_panel.lua`, as `agents/panel.lua` does.
- A new setting: a row `{ key, default, check, comment = ... }` in `global_settings.lua`.
- A file the user edits in a popup: `settings_editor.open(path, opts)`.
- Text typed in a box over the lines: `inline_box.lua`. A picker in a panel: `view_container/picker.lua`.
- Git: `git.lua` runs it and waits. `repositories.lua` and `paths.lua` find repositories and
  check paths without starting git.
- Filesystem helpers: `file_stamp.lua` for stat-based cache stamps; `atomic_file.lua` for temp-file
  + rename writes.
- A folder this repo owns whole, installed by Make: `$(call mirror,<folder here>,<installed folder>)`.

## Keep it fast

- Nothing on a timer and nothing in the background. Read when a thing comes on screen or when an
  event says it changed.
- Starting a program takes 10 to 15 ms. None in a path that runs on a key, a redraw or a panel
  toggle. One stream that stays open (`hc events`) instead of one question per pane, and one
  background check at a time (`backend.restore`).
- Menus of which-key are named once, in `plugins/which-key.lua`. `require("which-key").add()`
  while Neovim runs makes it build the key tree of every buffer again.
- A scratch buffer of your own gets its file type without the `FileType` event when nothing
  listens for it (`scratch_buffer` in `view_container/window_bar.lua`). The event takes 2 ms a
  buffer: Neovim looks for file type plugins, indent rules and syntax in every runtime folder.
- Showing a panel runs `backend.restore` and the bar's layout each time. Keep both free of
  programs and of work for panes that are not on screen.
- The install leaves a file that did not change alone, so Neovim keeps the Lua it compiled.
  No install step that rewrites every file.
- A script that runs on every install or shell start: count the programs it starts. Each
  `$(...)`, each part of a pipe and each command is one.

## Measuring

- Always take performance into account when changing startup, panel rendering, workspace switching,
  diff views, file watchers, or hot-path autocmds. Run the isolated benchmark before and after
  perf-sensitive changes:
  - Single run: `make nvim-bench`
  - Interleaved A/B comparison against a baseline commit:
    `make nvim-bench-compare BASE=<commit> [ROUNDS=2] [BENCH_CHECK=1]`
- `tests/run-nvim-bench.sh` + `tests/nvim-bench.lua` isolate `XDG_CONFIG_HOME`, `XDG_STATE_HOME`,
  `XDG_CACHE_HOME`, `HC_SESSION`, and usage sources, and run both quiet and under an active
  background FSEvents + `.git/` churn worker.
- It tracks both wall-clock latency (`p50`/`p95`/`max`) and deterministic regression counters:
  synchronous subprocess spawns (`sync_spawns`) and active `uv.fs_event` watcher handles.
- CI (`.github/workflows/workspace.yaml` and `.github/workflows/workspace-latest.yaml`) runs
  `make nvim-bench-compare` right after `make nvim-test` on `macos-latest` first, then
  `ubuntu-latest`, against the pinned `BASELINE_COMMIT` (with optional `base_commit`/`rounds`
  overrides on `workflow_dispatch`) and publishes the comparison table to the job summary.
- Ad-hoc profiling: never attach mutating probes to a live Neovim or live `herdr-core` session.
  - Startup: `nvim --startuptime <log> <file>`. Compare warm runs that share an isolated cache.
  - One action: time it with `vim.uv.hrtime()` around the call, ten times or more, in an isolated
    Neovim (`nvim --server <socket> --remote-expr`).
  - `jit.profile` charges the time before a callback to the callback's first line. Time a suspect
    directly before changing it.
- Reference numbers (Apple Silicon macOS, warm cache, isolated `herdr-core`):

| What | Time |
| --- | --- |
| Startup (warm, 2 eager plugins) | ~27 ms |
| Show agents panel, 15 panes + redraw | ~4–7 ms (0 sync spawns) |
| Switch workspace `Cmd+1`/`Cmd+2` (5 files + jumps) | ~5–7 ms (0 sync spawns) |
| Open `<leader>gd` (25 dirty files, warm) | ~27 ms (0 sync git spawns) |
| `make nvim-config`, plugins at the lock file | 1–2 s |
| `make nvim-test JOBS=6` | 50 s |
