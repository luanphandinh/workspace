-- Tests never use the real herdr-core session: its terminals are the user's running work, and a
-- test that closes panes would end them. A test that needs herdr-core sets the backend and its
-- own hc session for its child.
vim.env.LUANPHAN_AGENT_BACKEND = "tmux"
vim.env.LUANPHAN_AGENT_HC_SESSION = "smoke-unused-" .. vim.uv.os_getpid()

-- Saved sessions, the workspace order, logs and hc's own files go to a state folder of this run, for
-- this Neovim and every program it starts: the default one is the user's. It is in the runner's
-- folder, which the runner deletes, also when a test Neovim is killed. hc keeps its socket there
-- and allows only a short path.
vim.env.XDG_STATE_HOME = vim.uv.fs_realpath(assert(vim.uv.fs_mkdtemp((vim.env.SMOKE_TMP or "/tmp") .. "/state-XXXXXX")))

-- The usage row above the agents sidebar reads what the agents saved about their limits, and asks
-- Cursor's service with the login its CLI saved. Here all of it is in the state folder above and
-- holds nothing, for this Neovim and every program it starts: no test reads the user's sessions or
-- logins, or goes on the network. A test of the row puts its own files and server there.
vim.env.CODEX_HOME = vim.env.XDG_STATE_HOME .. "/codex"
vim.fn.mkdir(vim.env.CODEX_HOME, "p")
vim.env.GROK_HOME = vim.env.XDG_STATE_HOME .. "/grok"
vim.fn.mkdir(vim.env.GROK_HOME, "p")
vim.env.NVIM_CURSOR_LOGIN_FILE = vim.env.XDG_STATE_HOME .. "/cursor-login.json"
vim.env.NVIM_CURSOR_API = "http://127.0.0.1:1"
vim.env.NVIM_GROK_AUTH_FILE = vim.env.XDG_STATE_HOME .. "/grok-auth.json"
vim.env.NVIM_GROK_API = "http://127.0.0.1:1"
vim.env.NVIM_GROK_USAGE_CMD = ""
-- A proxy named in the shell would get the requests that are for this machine.
vim.env.NO_PROXY, vim.env.no_proxy = "127.0.0.1,localhost", "127.0.0.1,localhost"

-- Headless Neovim smoke tests. Test bodies live in tests/nvim/<area>.lua.
-- Run one test or a group of tests with ONLY="<part of the test name>".
local dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/nvim/"
vim.env.SMOKE_TAB_ROW = dir .. "tab_row.lua"
local H = dofile(dir .. "helpers.lua")
local uv = H.uv
local cleanup_agent_servers = H.cleanup_agent_servers
local temp_root = H.temp_root
local require_command = H.require_command
local make_fixture = H.make_fixture
local close_agent_terminals = H.close_agent_terminals
-- Saved agent sessions go to the test's own folders: the default ones are the user's, which the
-- editor restores agents from. A test that sets its own folders puts these back after it.
for _, kind in ipairs({ "codex", "cursor", "claude", "grok", "terminal" }) do
  vim.g["luanphan_" .. kind .. "_sessions_dir"] = temp_root .. "/default-" .. kind .. "-sessions"
end
local T = {}
for _, area in ipairs({ "editor", "search", "agents", "view_container", "terminal", "lsp", "git", "review" }) do
  for name, fn in pairs(assert(loadfile(dir .. area .. ".lua"))(H)) do T[name] = fn end
end

local tests = {}

-- `seconds`: about how long the test takes, given for one of 2 seconds or more, so that the
-- Neovims that share the suite each get about the same time of it.
local function test(name, fn, seconds)
  if vim.env.ONLY and vim.env.ONLY ~= "" and not name:find(vim.env.ONLY, 1, true) then return end
  tests[#tests + 1] = { name = name, fn = fn, seconds = seconds or 0.4 }
end

local search_and_navigation_tests = {
  flow = T.test_flow_line_navigation,
  lsp_search_priority = T.test_lsp_pickers_use_search_priority,
  live_grep_highlights = T.test_live_grep_highlights_content_only,
  live_grep_cache = T.test_live_grep_caches_only_completed_searches,
  live_grep_debounce = T.test_live_grep_debounces_real_picker,
  search_rules = T.test_search_rules,
  search_rules_disk = T.test_search_rules_filter_disk_searches,
  search_settings_editor = T.test_search_priority_editor_closes_on_focus_loss,
}

local agent_tests = {
  cli_commands = T.test_agent_cli_commands_available,
  sidebar_restore = T.test_agent_sidebar_restore,
  workspaces_resume = T.test_agent_workspaces_resume,
  reattach_reports = T.test_reports_kept_while_reattaching,
  repeat_at_edge = T.test_terminal_repeat_at_edge,
  refused_quit_all = T.test_refused_quit_all_keeps_agent,
  running_command_reopen = T.test_running_command_status_after_reopen,
  default_setting = T.test_default_agent_setting,
  usage_row = T.test_agent_usage_row,
  keys = T.test_agent_keys_invoke_cli_commands,
  lifecycle = T.test_agent_terminal_lifecycle,
  panel_shells = T.test_panel_shell_sessions,
  herdr_panel = T.test_herdr_agents_panel,
  herdr_external = T.test_herdr_external_and_drawn_cursor,
  herdr_adoption = T.test_herdr_resize_links_and_adoption,
  herdr_delayed_split = T.test_herdr_reattach_coalesces_delayed_split_screen,
  herdr_tabs = T.test_herdr_tabs,
  reference_links = T.test_terminal_reference_links,
  reference_view = T.test_agent_terminal_reference_restores_view,
  send_selection = T.test_leader_a_sends_visual_selection_to_active_agent,
  terminal_shortcuts = T.test_terminal_normal_mode_shows_shortcuts,
  tiled_workspace_picker = T.test_tiled_agent_workspace_picker,
  view_container = T.test_agent_view_container,
  floating_terminal = T.test_floating_terminal_windows,
  tmux_terminal = T.test_tmux_floating_terminal,
  tmux_sessions = T.test_tmux_sessions_stay_loaded,
  tmux_resize = T.test_tmux_resize_rebuilds_inline_output,
  tmux_split_sequence = T.test_tmux_paint_keeps_split_escape_sequence,
  drawn_cursor = T.test_drawn_cursor_follows_painted_cell,
  terminal_colors = T.test_terminal_reports_colorscheme_colors,
  tmux_split_window = T.test_tmux_split_window_keeps_cursor,
  tmux_steady_output = T.test_tmux_repaint_recovers_under_output,
  tmux_scroll_region = T.test_tmux_frame_restores_scroll_region,
  tmux_pending_wrap = T.test_tmux_frame_keeps_pending_wrap,
  record_dump = T.test_terminal_record_dump,
  record_limits = T.test_terminal_record_limits,
  record_trace = T.test_terminal_record_traces_grid_change,
  tab_switch_grid = T.test_agent_tab_switch_keeps_terminal_grid,
  claude_title_status = T.test_claude_title_reports_status,
  icon_colors = T.test_agent_icon_colors,
}

local lsp_lifecycle_tests = {
  restart_current = T.test_lsp_restart_reattaches_current_client_only,
  switch_with_keymaps = T.test_workspace_keymaps_restart_lsp_for_selected_directory,
  typescript_compatibility = T.test_typescript_server_matches_project_version,
}

local safe_cleanup_tests = {
  buffer_only = T.test_buffer_only_keeps_current_and_special_buffers,
  tree_width = T.test_nvim_tree_keeps_width_with_terminal,
  ctrl_f_navigation = T.test_ctrl_f_uses_native_navigation,
  editor_defaults = T.test_editor_runtime_defaults,
  editor_text_helpers = T.test_editor_text_helpers,
  file_tree_focus = T.test_file_tree_focuses_current_file,
  filetype_options = T.test_filetype_editor_options,
  git_remote_links = T.test_git_remote_file_links,
  json_temporary_folds = T.test_temporary_json_buffer_folds,
  only_keep_tree = T.test_only_keep_tree_closes_other_windows,
  repository_remove = T.test_remove_repository_from_workspace,
  run_actions = T.test_run_actions,
  telescope_keymaps = T.test_telescope_keymaps_dispatch_to_modules,
  telescope_runtime_defaults = T.test_telescope_runtime_defaults,
  toggle_gitignore = T.test_gitignore_toggle_updates_telescope,
  worktree_keymaps = T.test_worktree_keymaps_dispatch_to_pickers,
  worktree_notification = T.test_worktree_switch_notification_is_compact,
}

local repo, worktree

local setup_ok, setup_err = xpcall(function()
  if vim.env.SMOKE_TOOLS_VERIFIED ~= "1" then
    require_command("git", { "git", "--version" })
    require_command("go", { "go", "version" })
    require_command("gopls", { "gopls", "version" })
    require_command("cargo", { "cargo", "--version" })
    require_command("rustc", { "rustc", "--version" })
    require_command("rust-analyzer", { "rust-analyzer", "--version" })
    require_command("tsc", { "tsc", "--version" })
    require_command("typescript-language-server", { "typescript-language-server", "--version" })
    require_command("jq", { "jq", "--version" })
  end

  vim.env.GOWORK = "off"

  test("worktree plugin starts lazy", function()
    T.test_worktree_plugin_starts_lazy()
  end)

  test("make nvim-config restores plugins only when one is behind the lock file", T.test_plugins_at_lock_are_not_restored, 3)

  test("editor defaults and global mappings resolve at runtime", function()
    safe_cleanup_tests.editor_defaults()
  end)

  test("editor text helpers load and edit text", function()
    safe_cleanup_tests.editor_text_helpers()
  end)

  test("Ctrl-F pages forward natively, n and N go to the next and previous match", function()
    safe_cleanup_tests.ctrl_f_navigation()
  end)

  test("worktree keymaps dispatch to their pickers", function()
    safe_cleanup_tests.worktree_keymaps()
  end)

  test("telescope keymaps dispatch to their modules", function()
    safe_cleanup_tests.telescope_keymaps()
  end)

  test("run actions use configured command and current file", function()
    safe_cleanup_tests.run_actions(repo)
  end)

  test("telescope runtime defaults filter and rank files", function()
    safe_cleanup_tests.telescope_runtime_defaults()
  end)

  test("gitignore toggle updates Telescope searches", function()
    safe_cleanup_tests.toggle_gitignore()
  end)

  test("nvim-tree hides dotfiles", function()
    T.test_nvim_tree_hides_dotfiles()
  end)

  test("nvim-tree keeps fixed width beside terminals", function()
    safe_cleanup_tests.tree_width(repo)
  end)

  test("a picked file opens to the right of a file tree that is the only window", function()
    T.test_picked_file_opens_beside_lone_tree()
  end)

  test("a file window gets its editor looks back", function()
    T.test_file_window_gets_editor_looks_back()
  end)

  test("file tree runs without folder watches and reloads on demand", function()
    T.test_tree_stops_old_watches_after_the_switch()
  end)

  test("file tree reopen during switch does not resize a floating terminal", function()
    T.test_tree_reopen_during_switch_does_not_resize_terminal_float()
  end)

  test("external files use a temporary dependency tree", function()
    T.test_dependency_tree_keeps_workspace_tree(repo)
  end)

  test("file tree focuses the current file", function()
    safe_cleanup_tests.file_tree_focus(repo)
  end)

  test("file searches follow nvim-tree dotfile visibility", function()
    T.test_searches_follow_tree_dotfiles()
  end)

  test("search settings apply priority rules", function()
    search_and_navigation_tests.search_rules()
  end)

  test("custom ignores filter content and file searches", function()
    search_and_navigation_tests.search_rules_disk()
  end)

  test("search settings editor saves and closes on focus loss", function()
    search_and_navigation_tests.search_settings_editor()
  end)

  test("live grep highlights content only", function()
    search_and_navigation_tests.live_grep_highlights()
  end)

  test("live grep debounces its real picker", function()
    search_and_navigation_tests.live_grep_debounce(repo)
  end)

  test("live grep caches only completed searches", function()
    search_and_navigation_tests.live_grep_cache(repo)
  end)

  test("Flow stores editable line marks per workspace", function()
    search_and_navigation_tests.flow()
  end)

  test("toggle icons reflect state", function()
    T.test_toggle_icons_reflect_state()
  end)

  test("word wrap keymaps respect window scope", function()
    T.test_word_wrap_keymaps_respect_window_scope()
  end)

  test("Ctrl-J and Ctrl-K move between windows", function()
    T.test_ctrl_j_and_k_move_between_windows()
  end)

  test("buffer-only keeps current and special buffers", function()
    safe_cleanup_tests.buffer_only()
  end)

  test("only-keep-tree closes ordinary sibling windows", function()
    safe_cleanup_tests.only_keep_tree()
  end)

  test("markdown browser preview keymap", function()
    T.test_markdown_browser_preview_keymap()
  end)

  test("markdown preview toggle does not block", function()
    T.test_markdown_preview_toggle_does_not_block()
  end)

  test("csv preview keymap", function()
    T.test_csv_preview_keymap()
  end)

  test("multiple cursors use the built-in ones on vim-visual-multi's keys", function()
    T.test_builtin_multicursor_keys()
  end)

  test("an image file shows as a picture in its window, under floats", function()
    T.test_image_files_show_in_their_window()
  end)

  test("review notes follow edits and become one message for the agent", function()
    T.test_review_notes_follow_edits_and_become_a_message()
  end)

  test("failed review-note delivery preserves notes", function()
    T.test_review_notes_preserved_on_failed_delivery()
  end)

  test("statusline shows percent signs of language server progress", function()
    T.test_lsp_progress_keeps_percent_signs()
  end)

  test("workspace changes are counted only when a diff opens", function()
    T.test_workspace_changes_count_only_when_a_diff_opens()
  end)

  test("no italic highlights", function()
    T.test_no_italic_highlights()
  end)

  test("git conflict decoration guard", function()
    T.test_git_conflict_decoration_guard()
  end)

  test("git remote links use current branch, file, and line", function()
    safe_cleanup_tests.git_remote_links()
  end)

  test("shell treesitter reads workspace scripts", function()
    T.test_shell_treesitter_reads_workspace_scripts()
  end)

  test("treesitter uses native runtime", function()
    T.test_treesitter_uses_native_runtime()
  end)

  test("treesitter uses nix parser runtime", function()
    T.test_treesitter_uses_nix_parser_runtime()
  end)

  test("treesitter required parsers available", function()
    T.test_treesitter_required_parsers_available()
  end)

  test("go treesitter configures default folds", function()
    T.test_go_treesitter_configures_default_folds()
  end)

  test("go treesitter preserves fold options on start", function()
    T.test_go_treesitter_preserves_fold_options_on_start()
  end)

  test("treesitter preserves existing fold options on enter", function()
    T.test_treesitter_preserves_existing_fold_options_on_enter()
  end)

  test("diff windows keep diff folds on enter", function()
    T.test_diff_windows_keep_diff_folds_on_enter()
  end)

  test("go runtime recovers when entering loaded buffer", function()
    T.test_go_runtime_recovers_when_entering_loaded_buffer(worktree)
  end)

  test("Go test runs from nested module", function()
    T.test_go_test_runs_from_nested_module()
  end)

  test("agent cli commands are executable", function()
    agent_tests.cli_commands()
  end)

  test("Neovide Cmd+V pastes text without probing images", function()
    T.test_neovide_command_v_pastes_text_without_image_probe()
  end)

  test("remote clipboard references preserve paths", function()
    T.test_remote_clipboard_references()
  end)

  test("agent terminal paths become editor reference links", function()
    agent_tests.reference_links()
  end)

  test("agent terminal reference restores scrollback view", function()
    agent_tests.reference_view(repo)
  end)

  test("terminal normal mode shows leader shortcuts", function()
    agent_tests.terminal_shortcuts()
  end)

  test("agent keys invoke cli commands inside nvim", function()
    agent_tests.keys()
  end)

  test("leader a sends visual selection to active agent", function()
    agent_tests.send_selection()
  end)

  test("default agent setting controls empty workspace launch", function()
    agent_tests.default_setting()
  end)

  test("agent terminals share a tabbed view container", function()
    agent_tests.view_container(repo)
  end, 4)
  test("plain shells tile with agents and reopen after a restart", function()
    agent_tests.panel_shells(repo)
  end, 3)
  test("agents panel on herdr-core runs in hc, keeps scrollback, status marks and workspace priority", function()
    agent_tests.herdr_panel(repo)
  end, 4)
  test("agents panel on herdr-core adopts external app terminals, layout RPC and painted cursors", function()
    agent_tests.herdr_external(repo)
  end, 5)
  test("agents panel on herdr-core handles resizes, labelled links, jump switches and restart adoption", function()
    agent_tests.herdr_adoption(repo)
  end, 7)
  test("herdr-core re-attach coalesces delayed and split screen paints", function()
    agent_tests.herdr_delayed_split(repo)
  end, 2)
  test("tabs on herdr-core are the herdr app's, both ways and after a restart", function()
    agent_tests.herdr_tabs(repo)
  end, 5)
  test("floating terminal nests tabs inside global windows", agent_tests.floating_terminal, 2)
  test("key bindings config rebinds view container navigation live", T.test_agent_keybindings_config, 1)
  test("tmux terminal restores native panes across Neovim restarts", agent_tests.tmux_terminal, 6)
  test("tmux sessions all stay loaded", agent_tests.tmux_sessions, 2)
  test("tmux terminal rebuilds inline output after resize", agent_tests.tmux_resize, 4)
  test("tmux terminal keeps escape sequences split across a repaint", agent_tests.tmux_split_sequence, 2)
  test("a program's painted cursor gets the terminal's real cursor", agent_tests.drawn_cursor, 3)
  test("a program asking for the terminal's colors gets the colorscheme's", agent_tests.terminal_colors, 1)
  test("tmux terminal stays in sync after showing in split windows", agent_tests.tmux_split_window, 2)
  test("tmux terminal recovers from steady output and failed captures", agent_tests.tmux_steady_output, 3)
  test("tmux terminal repaint keeps the scroll region", agent_tests.tmux_scroll_region)
  test("tmux terminal repaint keeps a pending wrap", agent_tests.tmux_pending_wrap)
  test("terminal record dumps output and repaints", agent_tests.record_dump)
  test("terminal record keeps its size limit", agent_tests.record_limits)
  test("terminal record traces a terminal grid change", agent_tests.record_trace, 1)
  test("agent tab switch keeps the terminal grid", agent_tests.tab_switch_grid, 1.5)
  test("claude title reports working and done", agent_tests.claude_title_status, 3)
  test("agent icons keep their colors", agent_tests.icon_colors)
  test("agent window picker keeps the tiled panel together", function()
    agent_tests.tiled_workspace_picker(repo, worktree)
  end, 2.5)
  test("Codex sidebar restores exact threads across editor restarts", function()
    agent_tests.sidebar_restore(repo, "codex")
  end, 1)
  test("Cursor sidebar restores exact threads across editor restarts", function()
    agent_tests.sidebar_restore(repo, "cursor")
  end, 2.3)
  test("Codex threads resume on herdr-core after the core and the editor restart", function()
    agent_tests.sidebar_restore(repo, "codex", "herdr")
  end, 4.5)
  test("Cursor chats resume on herdr-core after the core and the editor restart", function()
    agent_tests.sidebar_restore(repo, "cursor", "herdr")
  end, 5.7)
  test("Claude sessions resume on herdr-core after the core and the editor restart", function()
    agent_tests.sidebar_restore(repo, "claude", "herdr")
  end, 4.5)
  test("Claude sidebar restores exact sessions across editor restarts", function()
    agent_tests.sidebar_restore(repo, "claude")
  end, 1.1)
  test("Grok sessions resume on herdr-core after the core and the editor restart", function()
    agent_tests.sidebar_restore(repo, "grok", "herdr")
  end, 4.5)
  test("Grok sidebar restores exact sessions across editor restarts", function()
    agent_tests.sidebar_restore(repo, "grok")
  end, 1.1)
  test("a repeated character that ends on the last column does not wrap on herdr-core", function()
    agent_tests.repeat_at_edge(repo, "herdr")
  end, 1.1)
  test("a repeated character that ends on the last column does not wrap on tmux", function()
    agent_tests.repeat_at_edge(repo)
  end)
  test("a refused :qa in an agent pane keeps the agent on herdr-core", function()
    agent_tests.refused_quit_all(repo, "herdr")
  end, 1.6)
  test("a refused :qa in an agent pane keeps the agent on tmux", function()
    agent_tests.refused_quit_all(repo)
  end, 1.4)
  test("the row above the agents sidebar shows how much of each agent's plan is used", function()
    agent_tests.usage_row(repo)
  end, 3.3)

  test("overlapping usage refreshes display the newest result", function()
    T.test_usage_overlapping_refreshes_display_newest()
  end)
  test("a command still running in a terminal pane shows working after Neovim reopens on herdr-core", function()
    agent_tests.running_command_reopen(repo)
  end, 6)
  test("what a program reports while its pane attaches again on herdr-core is kept", function()
    agent_tests.reattach_reports(repo)
  end, 1)
  test("Claude panes of three workspaces resume after herdr-core stops", function()
    agent_tests.workspaces_resume(repo, "claude", "herdr")
  end, 3.5)
  test("Claude panes of three workspaces resume after tmux stops", function()
    agent_tests.workspaces_resume(repo, "claude")
  end, 2.1)
  test("Cursor panes of three workspaces resume after herdr-core stops", function()
    agent_tests.workspaces_resume(repo, "cursor", "herdr")
  end, 3.5)
  test("Cursor panes of three workspaces resume after tmux stops", function()
    agent_tests.workspaces_resume(repo, "cursor")
  end, 2.2)

  test("deleted startup workspace falls back to master worktree", function()
    T.test_deleted_workspace_started_at_workspace_falls_back_to_master_worktree()
  end)

  test("deleted workspace lazy key falls back to master worktree", function()
    T.test_deleted_workspace_falls_back_to_master_worktree_from_lazy_key()
  end)

  test("adjacent project picker discovers sibling git repositories", function()
    T.test_adjacent_project_discovery()
  end)

  test("navigation pickers order destinations by most recent visit", function()
    T.test_recent_navigation_ordering(repo, worktree)
  end)

  test("project picker discovers grouped workspace and root repositories", function()
    T.test_workspace_and_master_project_discovery()
  end)

  test("workspace picker switches to root and workspace destinations", function()
    T.test_workspace_project_discovery()
  end)

  test("workspace folder picker browses and switches directories", function()
    T.test_workspace_folder_browser()
  end, 1.7)

  test("repository picker adds a one-level nested project to the current workspace", function()
    T.test_add_repository_to_workspace()
  end)

  test("repository picker removes one clean project from the current workspace", function()
    safe_cleanup_tests.repository_remove()
  end)

  test("saved pane discovery observes external edits and deletions", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local store = require("luanphan.view_container.pane_state")
    local function list() return store.list(dir, function() return true end) end
    local path = dir .. "/pane.json"
    vim.fn.writefile({ '{"label":"first"}' }, path)
    list().pane.label = "local edit"
    assert(list().pane.label == "first")
    vim.fn.writefile({ '{"label":"other"}' }, path .. ".tmp")
    assert(vim.uv.fs_rename(path .. ".tmp", path))
    assert(list().pane.label == "other")
    -- Once the directory stamp settles past the racy window, warm calls stat only the directory.
    for i = 1, 20 do vim.fn.writefile({ ('{"label":"p%d"}'):format(i) }, ("%s/p%d.json"):format(dir, i)) end
    vim.wait(30, function() return false end)
    assert(list().p20.label == "p20")
    local orig_stat, stat_calls = vim.uv.fs_stat, 0
    vim.uv.fs_stat = function(...)
      stat_calls = stat_calls + 1
      return orig_stat(...)
    end
    local ok, err = pcall(function()
      local warm = list()
      assert(warm.pane.label == "other" and warm.p20.label == "p20")
    end)
    vim.uv.fs_stat = orig_stat
    assert(ok, err)
    assert(stat_calls == 1, "expected 1 dir stat on warm settled cache, got " .. tostring(stat_calls))
    -- External atomic edit and deletion still invalidate immediately after settling.
    vim.fn.writefile({ '{"label":"after-settle"}' }, path .. ".tmp")
    assert(vim.uv.fs_rename(path .. ".tmp", path))
    assert(list().pane.label == "after-settle")
    vim.fn.delete(path)
    assert(list().pane == nil)
    vim.fn.delete(dir, "rf")
  end)

  test("workspace switching preserves ordinary running terminal jobs", function()
    T.test_workspace_switch_preserves_running_terminal_jobs()
  end)

  test("delayed paste never redirects to another terminal", function()
    T.test_delayed_paste_never_redirects_to_another_terminal()
  end)

  test("dismissing a session during a pending write survives shutdown", function()
    T.test_pane_state_forget_during_pending_write_survives_shutdown()
  end)

  test("tmux backend restore retries after transient failure", function()
    T.test_tmux_backend_restore_retries_after_transient_failure()
  end)

  test("configuration reload does not leak autocmds", function()
    T.test_config_reload_does_not_leak_autocmds()
  end)

  test("sidebar performance remains acceptable with 1000 saved sessions", function()
    T.test_sidebar_performance_with_1000_saved_sessions()
  end)

  test("window bar raise reorders without rebuilding groups", function()
    local window_bar = require("luanphan.view_container.window_bar")
    local buf_a = vim.api.nvim_create_buf(false, true)
    local buf_b = vim.api.nvim_create_buf(false, true)
    local ws = { [buf_a] = "/example/ws-a", [buf_b] = "/example/ws-b" }
    local group_calls, saved = 0, nil
    local bar = window_bar.create({
      group_id = function(buf) return ws[buf] end,
      load_order = function() return saved end,
      save_order = function(order) saved = vim.deepcopy(order) return true end,
      groups = function()
        group_calls = group_calls + 1
        return {
          { id = "/example/ws-a", title = "ws-a", items = { { id = "a", bufnr = buf_a, label = "a" } } },
          { id = "/example/ws-b", title = "ws-b", items = { { id = "b", bufnr = buf_b, label = "b" } } },
        }
      end,
    })
    -- Hidden bar: raise updates order directly without calling opts.groups().
    bar:raise(buf_b)
    bar:raise(buf_a)
    bar:raise(buf_b)
    assert(group_calls == 0, "hidden bar:raise rebuilt groups " .. tostring(group_calls) .. " times")
    assert(vim.deep_equal(bar.order, { "/example/ws-b", "/example/ws-a" }),
      "unexpected order after hidden raises: " .. vim.inspect(bar.order))
    -- Opening/building groups honors the updated order.
    local ordered = bar:groups()
    assert(group_calls == 1 and ordered[1].id == "/example/ws-b" and ordered[2].id == "/example/ws-a",
      "groups() did not honor raised order")
    -- Cached groups: raise reorders in place without calling opts.groups().
    bar.cached_groups = ordered
    bar:raise(buf_a)
    assert(group_calls == 1 and bar.order[1] == "/example/ws-a",
      "cached bar:raise rebuilt groups or failed to raise ws-a")
    bar:flush_order()
    assert(vim.deep_equal(saved, { "/example/ws-a", "/example/ws-b" }),
      "bar:flush_order did not persist raised order")
    pcall(vim.api.nvim_buf_delete, buf_a, { force = true })
    pcall(vim.api.nvim_buf_delete, buf_b, { force = true })
  end)
  test("agent sessions discover running project terminals", function()
    T.test_active_agent_discovery(repo, worktree)
  end)

  test("agent session selection replaces the visible repository agent window", function()
    T.test_agent_switch_replaces_visible_repo_buffer(repo, worktree)
  end)

  test("filetype refresh uses each target buffer context", function()
    T.test_filetype_refire_uses_target_buffer()
  end)

  test("lsp definition and references", function()
    T.test_lsp_definition_and_references(repo)
  end)

  test("TypeScript projects use a compatible language server", function()
    lsp_lifecycle_tests.typescript_compatibility()
  end, 1.2)

  test("lsp references and implementations use search priority", function()
    search_and_navigation_tests.lsp_search_priority(repo)
  end)

  test("lsp survives duplicate split close", function()
    T.test_lsp_survives_duplicate_split_close(repo)
  end)

  test("workspace root starts one gopls client per Go module", function()
    T.test_workspace_root_uses_one_gopls_per_module()
  end)

  test("lsp recursive incoming call graph", function()
    T.test_lsp_recursive_incoming_call_graph(repo)
  end, 1.5)

  test("json buffers format before write", function()
    T.test_json_format_keymap()
  end)

  test("temporary JSON buffers fold", function()
    safe_cleanup_tests.json_temporary_folds()
  end)

  test("filetype editor options", function()
    safe_cleanup_tests.filetype_options()
  end)

  test("lsp restart reattaches only the current client", function()
    lsp_lifecycle_tests.restart_current(repo, worktree)
  end, 3)

  test("workspace keymaps restart lsp for the selected directory", function()
    lsp_lifecycle_tests.switch_with_keymaps(repo, worktree)
  end)

  test("repository switches keep language servers", function()
    T.test_worktree_switch_keeps_lsp(repo, worktree)
  end)

  test("worktree switch hides files from the previous repository", function()
    T.test_worktree_switch_hides_foreign_file(repo, worktree)
  end)

  test("switching away from a workspace folder waits on no git command", function()
    T.test_switch_from_workspace_folder_waits_on_no_git(repo)
  end)

  test("worktree switch notification stays compact for long paths", function()
    safe_cleanup_tests.worktree_notification(repo)
  end)

  test("worktree switch restores repository jump history", function()
    T.test_worktree_switch_restores_repository_jumplist(repo, worktree)
  end)

  test("worktree switch does not read the left folder's file tree again", function()
    T.test_worktree_switch_leaves_old_tree_alone()
  end)

  test("shell terminal tabs and worktree hiding", function()
    T.test_worktree_switch_hides_toggleterm(repo, worktree)
  end)

  test("agent terminal quits or hides without stale buffers", function()
    agent_tests.lifecycle(repo)
  end)

  test("git diff previews", function()
    T.test_git_diff_previews(worktree)
  end, 3)

  test("a file window made from a panel tile looks like an editor", function()
    T.test_file_window_made_from_panel_tile_looks_like_editor()
  end, 2)

  test("git diff repository bar from workspace root", function()
    T.test_git_diff_repository_bar_from_workspace_root()
  end, 4.6)

  test("git diff opens a workspace before its repositories' changes are read", function()
    T.test_git_diff_workspace_opens_before_changes_are_read()
  end)

  test("git diff repository bar spans three-way conflicts", function()
    T.test_git_diff_repository_bar_spans_conflict_layout()
  end, 1)

  test("git diff separates commit and push for its selected repository", function()
    T.test_git_diff_separate_commit_and_push_from_workspace_root()
  end, 1)

  test("git diff original file jump starts go runtime", function()
    T.test_git_diff_original_file_jump_starts_go_runtime(worktree)
  end, 1.1)

  test("worktree switch hides agent terminal", function()
    T.test_worktree_switch_hides_agent_terminal(repo, worktree)
  end)

  test("git diff refresh preserves directory folds", function()
    T.test_git_diff_refresh_preserves_directory_folds(worktree)
  end)

end, debug.traceback)

if not setup_ok then
  if temp_root and uv.fs_stat(temp_root) then
    vim.fn.delete(temp_root, "rf")
  end
  cleanup_agent_servers()
  io.stderr:write("FAIL setup\n" .. tostring(setup_err) .. "\n")
  vim.cmd("cquit")
end

-- SHARD="<i>/<n>" runs the i-th of n blocks of consecutive tests, so n Neovims can split the suite
-- while each test still runs after the same tests it follows in a full run. The blocks take about
-- the same time, going by the seconds each test says it takes: a block ends where it has its share
-- of the time that is left.
local shard, shards = (vim.env.SHARD or ""):match("^(%d+)/(%d+)$")
shard, shards = tonumber(shard) or 1, tonumber(shards) or 1
local starts, total, left = { 1 }, 0, 0
for _, item in ipairs(tests) do left = left + item.seconds end
for index, item in ipairs(tests) do
  if total > 0 and #starts < shards and total + item.seconds / 2 > left / (shards - #starts + 1) then
    starts[#starts + 1], left, total = index, left - total, 0
  end
  total = total + item.seconds
end
local first, last = starts[shard] or #tests + 1, (starts[shard + 1] or #tests + 1) - 1

if first <= last then
  local fixture_ok, fixture_err = xpcall(function()
    repo, worktree = make_fixture()
  end, debug.traceback)
  if not fixture_ok then
    if temp_root and uv.fs_stat(temp_root) then
      vim.fn.delete(temp_root, "rf")
    end
    cleanup_agent_servers()
    io.stderr:write("FAIL setup\n" .. tostring(fixture_err) .. "\n")
    vim.cmd("cquit")
  end
end

-- The runner names the test that was running when it stops a shard that took too long.
local function progress(name)
  if vim.env.SMOKE_PROGRESS then vim.fn.writefile({ name }, vim.env.SMOKE_PROGRESS) end
end

local failed = {}
for _, item in ipairs({ unpack(tests, first, last) }) do
  progress(item.name)
  local started = uv.hrtime()
  local ok, err = xpcall(item.fn, debug.traceback)
  local took = string.format(" (%.1fs)", (uv.hrtime() - started) / 1e9)
  if ok then
    io.stdout:write("PASS " .. item.name .. took .. "\n")
  else
    failed[#failed + 1] = "FAIL " .. item.name .. took .. "\n" .. tostring(err)
  end
end

progress("the cleanup after the last test")
vim.cmd("stopinsert")
close_agent_terminals()
for _, buf in ipairs(vim.api.nvim_list_bufs()) do
  if vim.api.nvim_buf_is_valid(buf) then
    if vim.bo[buf].buftype == "terminal" then
      local job = vim.b[buf].terminal_job_id
      if type(job) == "number" and job > 0 then
        pcall(vim.fn.jobstop, job)
        pcall(vim.fn.jobwait, { job }, 1000)
      end
    end
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

if temp_root and uv.fs_stat(temp_root) then
  vim.fn.delete(temp_root, "rf")
end

cleanup_agent_servers()

if #failed > 0 then
  io.stderr:write(table.concat(failed, "\n\n") .. "\n")
  vim.cmd("cquit")
end

io.stdout:write("PASS nvim smoke tests\n")
