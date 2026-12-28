-- Git smoke tests, loaded by tests/nvim-smoke-test.lua with the shared helpers.
local H = ...
local terminal_io = H.terminal_io
local temp_root = H.temp_root
local assert_true = H.assert_true
local assert_nonrecursive_map = H.assert_nonrecursive_map
local realpath = H.realpath
local run = H.run
local write = H.write
local child_nvim_luafile_command = H.child_nvim_luafile_command
local wait_until = H.wait_until
local read_lines = H.read_lines
local make_project_scope_fixture = H.make_project_scope_fixture
local active_lsp_client = H.active_lsp_client
local assert_lsp_navigation = H.assert_lsp_navigation
local visible_toggleterm_window_count = H.visible_toggleterm_window_count
local close_toggleterm_terminals = H.close_toggleterm_terminals
local visible_agent_window_count = H.visible_agent_window_count
local assert_agent_float = H.assert_agent_float
local close_agent_terminals = H.close_agent_terminals
local invoke_map = H.invoke_map
local registered_agent_bufnrs = H.registered_agent_bufnrs
local feed_normal = H.feed_normal
local worktree_plugin_loaded = H.worktree_plugin_loaded
local worktree_test_api = H.worktree_test_api
local open_agent_test_shell = H.open_agent_test_shell

local cleanup_fixture_id = 0

local function make_workspace_cleanup_fixture()
  cleanup_fixture_id = cleanup_fixture_id + 1
  local repo_name = "example-cleanup-repo-" .. cleanup_fixture_id
  local repo = temp_root .. "/" .. repo_name
  local workspace = temp_root .. "/local_workspaces/example-workspace-" .. cleanup_fixture_id .. "/" .. repo_name
  vim.fn.mkdir(repo, "p")
  vim.fn.mkdir(vim.fn.fnamemodify(workspace, ":h"), "p")

  run({ "git", "init", "-b", "main" }, repo)
  run({ "git", "config", "user.name", "Example User" }, repo)
  run({ "git", "config", "user.email", "example@example.invalid" }, repo)
  write(repo .. "/README.md", { "source worktree" })
  run({ "git", "add", "." }, repo)
  run({ "git", "commit", "-m", "initial cleanup fixture" }, repo)
  run({ "git", "branch", "feature-cleanup" }, repo)
  run({ "git", "worktree", "add", workspace, "feature-cleanup" }, repo)

  return repo, workspace
end

local function has_visible_diffview()
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
      if name:match("^diffview://") then
        return true
      end
    end
  end
  return false
end

local function wait_for_diffview(path)
  wait_until(path and ("diffview repository " .. path) or "diffview", function()
    local ok, lib = pcall(require, "diffview.lib")
    local view = ok and lib.get_current_view() or nil
    if not view or not has_visible_diffview() or not view.ready or not view.initialized then
      return false
    end
    if path then
      local root = view.adapter and view.adapter.ctx and view.adapter.ctx.toplevel
      if not root or realpath(root) ~= realpath(path) then
        return false
      end
    end
    if not view.cur_entry or not view.cur_entry.opened or not view.cur_layout then
      return false
    end
    for _, win in ipairs(view.cur_layout.windows or {}) do
      if not win:is_file_open() then
        return false
      end
    end
    return true
  end, 10000)
end

local function close_diffview()
  for _ = 1, 20 do
    if not has_visible_diffview() then
      break
    end
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
        if name:match("^diffview://") then
          vim.api.nvim_set_current_tabpage(tab)
          break
        end
      end
    end
    pcall(vim.cmd, "DiffviewClose")
    vim.wait(50)
  end
  wait_until("diffview close", function()
    return not has_visible_diffview()
  end, 5000)
end

local function find_diffview_tab()
  local current = vim.api.nvim_get_current_tabpage()
  local tabs = { current }
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if tab ~= current then
      tabs[#tabs + 1] = tab
    end
  end
  for _, tab in ipairs(tabs) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
      if name:match("^diffview://") then
        return tab
      end
    end
  end
  return nil
end

local function find_workspace_diff_bar()
  local current = vim.api.nvim_get_current_tabpage()
  local tabs = { current }
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if tab ~= current then
      tabs[#tabs + 1] = tab
    end
  end
  for _, tab in ipairs(tabs) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.b[buf].luanphan_workspace_diff_bar then
        return tab, win, buf
      end
    end
  end
  return nil, nil, nil
end

local function wait_for_diffview_repository(path)
  wait_for_diffview(path)
end

-- The repositories of a workspace diff as tabs: the window bar laid over the top row of the
-- diff's tab. Returns the bar's window and buffer, then the row's window and its tab.
local function repository_tabs()
  local tab, row = find_workspace_diff_bar()
  local bar = row and vim.w[row].luanphan_window_bar
  if not bar or not vim.api.nvim_win_is_valid(bar) then return nil end
  return bar, vim.api.nvim_win_get_buf(bar), row, tab
end

local function repository_tabs_line()
  local _, buf = repository_tabs()
  return buf and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
end

-- Presses a key that the current buffer maps for itself, once it does.
local function press_buffer_key(lhs)
  wait_until(lhs .. " mapping of the buffer", function()
    local map = vim.fn.maparg(lhs, "n", false, true)
    return type(map) == "table" and map.buffer == 1 and type(map.callback) == "function"
  end, 5000)
  vim.fn.maparg(lhs, "n", false, true).callback()
end

local function focus_file_window_inside_diffview_tab(path)
  local tab = find_diffview_tab()
  assert_true(tab ~= nil, "Diffview tab was not found")
  vim.api.nvim_set_current_tabpage(tab)

  local fallback = nil
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    local name = vim.api.nvim_buf_get_name(buf)
    if not name:match("^diffview://") and vim.bo[buf].buftype == "" then
      vim.api.nvim_set_current_win(win)
      return
    end
    if not name:match("^diffview://") then
      fallback = fallback or win
    end
  end

  vim.api.nvim_set_current_win(fallback or vim.api.nvim_get_current_win())
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  assert_true(not vim.api.nvim_buf_get_name(0):match("^diffview://"), "focused buffer should be a normal file")
  assert_true(has_visible_diffview(), "Diffview should remain visible beside the focused file")
end

local function test_worktree_switch_keeps_lsp(repo, worktree)
  worktree_test_api().switch_to(worktree)
  local expected = realpath(worktree)
  wait_until("worktree cwd", function()
    return realpath(vim.fn.getcwd()) == expected
  end, 10000)
  assert_lsp_navigation(worktree .. "/main.go")

  local rust_repo = temp_root .. "/example-rust-repo"
  vim.fn.mkdir(rust_repo .. "/src", "p")
  run({ "git", "init", "-b", "main" }, rust_repo)
  write(rust_repo .. "/Cargo.toml", {
    "[package]",
    'name = "example-rust-repo"',
    'version = "0.1.0"',
    'edition = "2024"',
  })
  write(rust_repo .. "/src/lib.rs", {
    "pub fn example_value() -> usize {",
    "    1",
    "}",
  })

  local api = worktree_test_api()
  api.switch_to(rust_repo, "repository")
  vim.cmd("edit " .. vim.fn.fnameescape(rust_repo .. "/src/lib.rs"))
  local buf = vim.api.nvim_get_current_buf()
  wait_until("rust_analyzer after repository switch", function()
    local client = active_lsp_client(buf, "rust_analyzer")
    return client and client.initialized
  end, 30000)

  local client = active_lsp_client(buf, "rust_analyzer")
  assert_true(realpath(client.config.root_dir) == realpath(rust_repo), "rust_analyzer used the wrong repository root")

  api.switch_to(repo, "repository")
end

-- Shell commands the editor waited on while `action` ran: each one freezes it and hides the cursor.
local function blocking_shell_commands(action)
  local commands = {}
  local originals = { system = vim.fn.system, systemlist = vim.fn.systemlist }
  for name, original in pairs(originals) do
    rawset(vim.fn, name, function(command, ...)
      commands[#commands + 1] = type(command) == "table" and table.concat(command, " ") or command
      return original(command, ...)
    end)
  end
  local ok, err = pcall(action)
  for name, original in pairs(originals) do rawset(vim.fn, name, original) end
  if not ok then error(err, 0) end
  return commands
end

local function test_switch_from_workspace_folder_waits_on_no_git(repo)
  local api = worktree_test_api()
  local recent_paths = require("luanphan.recent_paths")
  local _, _, station, workspace_name = make_project_scope_fixture()
  local workspace_root = station .. "/local_workspaces/" .. workspace_name
  vim.fn.delete(vim.g.luanphan_recent_paths_file)
  vim.cmd("cd " .. vim.fn.fnameescape(workspace_root))
  local commands = blocking_shell_commands(function() api.switch_to(repo, "repository", nil, true) end)
  local touched = vim.tbl_map(realpath, recent_paths.entries())
  vim.fn.delete(vim.g.luanphan_recent_paths_file)
  assert_true(realpath(vim.fn.getcwd()) == realpath(repo), "the switch did not change the folder")
  assert_true(#commands == 0, "the switch waited on shell commands: " .. vim.inspect(commands))
  assert_true(vim.tbl_contains(touched, realpath(workspace_root)),
    "the switch did not remember the workspace it left: " .. vim.inspect(touched))
end

local function test_worktree_switch_hides_foreign_file(repo, worktree)
  local api = worktree_test_api()
  local recent_paths = require("luanphan.recent_paths")
  local function listed_unnamed_buffers()
    local count = 0
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(buf)
        and vim.bo[buf].buflisted
        and vim.bo[buf].buftype == ""
        and vim.api.nvim_buf_get_name(buf) == ""
      then
        count = count + 1
      end
    end
    return count
  end

  vim.fn.delete(vim.g.luanphan_recent_paths_file)
  local clean_path = repo .. "/switch-clean.go"
  local modified_path = repo .. "/switch-modified.go"
  write(clean_path, { "package main", "", "var switchClean = true" })
  write(modified_path, { "package main", "", "var switchModified = true" })

  vim.cmd("cd " .. vim.fn.fnameescape(repo))
  vim.cmd("edit " .. vim.fn.fnameescape(modified_path))
  local modified_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(modified_buf, -1, -1, false, { "var pendingChange = true" })
  vim.cmd("hide edit " .. vim.fn.fnameescape(clean_path))
  local clean_buf = vim.api.nvim_get_current_buf()

  local store = vim.g[api.store_key] or {}
  store[worktree] = nil
  vim.g[api.store_key] = store

  local foreign_filetype_events = 0
  local group = vim.api.nvim_create_augroup("SmokeWorktreeForeignFile", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    callback = function(args)
      if args.buf == modified_buf then
        foreign_filetype_events = foreign_filetype_events + 1
      end
    end,
  })

  local unnamed_before = listed_unnamed_buffers()
  api.switch_to(worktree, "worktree")
  assert_true(realpath(vim.fn.getcwd()) == realpath(worktree), "worktree switch did not change cwd")
  assert_true(
    listed_unnamed_buffers() == unnamed_before,
    "worktree switch leaked a listed unnamed placeholder buffer"
  )
  local targets = recent_paths.switch_targets({
    { path = repo },
    { path = worktree },
  }, function(item)
    return item.path
  end, worktree)
  assert_true(
    #targets == 2
      and realpath(targets[1].path) == realpath(repo)
      and realpath(targets[2].path) == realpath(worktree),
    "worktree switch did not preserve the previous destination"
  )
  vim.fn.delete(vim.g.luanphan_recent_paths_file)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local visible = vim.api.nvim_win_get_buf(win)
    assert_true(visible ~= clean_buf, "previous repository file remained visible after switch")
    assert_true(visible ~= modified_buf, "modified previous repository file remained visible after switch")
  end
  assert_true(not vim.api.nvim_buf_is_valid(clean_buf), "unmodified foreign buffer was not deleted")
  assert_true(vim.api.nvim_buf_is_valid(modified_buf), "modified foreign buffer was discarded")
  assert_true(vim.bo[modified_buf].modified, "modified foreign buffer lost its unsaved state")
  assert_true(foreign_filetype_events == 0, "foreign buffer restarted its filetype after switch")

  api.snapshot(worktree)
  local entry = (vim.g[api.store_key] or {})[worktree] or {}
  for _, path in ipairs(entry.files or {}) do
    assert_true(realpath(path) ~= realpath(modified_path), "foreign buffer leaked into repository snapshot")
  end

  vim.api.nvim_del_augroup_by_id(group)
  vim.bo[modified_buf].modified = false
  vim.api.nvim_buf_delete(modified_buf, { force = true })
end

local function test_worktree_switch_notification_is_compact(repo)
  local api = worktree_test_api()
  local target = temp_root
    .. "/a-very-long-parent-directory-used-to-exercise-workspace-switch-messages"
    .. "/example-workspace"
  local active = target
    .. "/a/deeply/nested/directory/with/a/long/path/to/the/previously-active-file.txt"
  vim.fn.mkdir(vim.fn.fnamemodify(active, ":h"), "p")
  write(active, { "example" })

  vim.cmd("cd " .. vim.fn.fnameescape(target))
  vim.cmd("edit " .. vim.fn.fnameescape(active))
  api.switch_to(repo, "folder")

  local original_notify = vim.notify
  local messages = {}
  vim.notify = function(message, level)
    messages[#messages + 1] = { message = message, level = level }
  end
  local ok, err = xpcall(function()
    api.switch_to(target, "folder")
  end, debug.traceback)
  vim.notify = original_notify
  assert_true(ok, tostring(err))

  local notification = messages[#messages]
  assert_true(notification ~= nil, "workspace switch did not notify")
  assert_true(
    notification.message == "Switched to folder: example-workspace (restored 1 buffer)",
    "workspace switch notification was not compact: " .. notification.message
  )
  assert_true(
    vim.fn.strdisplaywidth(notification.message) < vim.o.columns,
    "workspace switch notification exceeds the available command line"
  )
  assert_true(realpath(vim.api.nvim_buf_get_name(0)) == realpath(active), "workspace switch did not restore active file")

  api.switch_to(repo, "repository")
end

local function test_worktree_switch_restores_repository_jumplist(repo, worktree)
  local api = worktree_test_api()
  close_agent_terminals()

  local function make_jump_files(root, prefix)
    local paths = {}
    for index, suffix in ipairs({ "first", "second", "current" }) do
      local path = root .. "/" .. prefix .. "-" .. suffix .. ".go"
      local symbol = (prefix .. "_" .. suffix):gsub("[^%w_]", "_")
      write(path, {
        "package main",
        "",
        "// " .. suffix .. " jump target",
        "var " .. symbol .. " = 1",
      })
      paths[index] = path
    end
    return paths
  end

  local function build_jumplist(paths)
    vim.cmd("clearjumps")
    vim.cmd("edit " .. vim.fn.fnameescape(paths[1]))
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.cmd("edit " .. vim.fn.fnameescape(paths[2]))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.cmd("edit " .. vim.fn.fnameescape(paths[3]))
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
  end

  local function jump_back(expected_path, expected_line)
    vim.api.nvim_feedkeys(vim.keycode("<C-o>"), "nx", false)
    assert_true(realpath(vim.api.nvim_buf_get_name(0)) == realpath(expected_path), "jump history restored wrong file")
    assert_true(vim.api.nvim_win_get_cursor(0)[1] == expected_line, "jump history restored wrong line")
  end

  local repo_paths = make_jump_files(repo, "repo-jump")
  local worktree_paths = make_jump_files(worktree, "worktree-jump")

  vim.cmd("cd " .. vim.fn.fnameescape(repo))
  build_jumplist(repo_paths)
  api.switch_to(worktree, "worktree")
  build_jumplist(worktree_paths)

  local replay_filetypes = {}
  local group = vim.api.nvim_create_augroup("SmokeJumplistLspIsolation", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "go",
    callback = function(args)
      replay_filetypes[realpath(vim.api.nvim_buf_get_name(args.buf))] = true
    end,
  })
  api.switch_to(repo, "repository")
  assert_true(
    realpath(vim.api.nvim_buf_get_name(0)) == realpath(repo_paths[3]),
    "repository active file was not restored: " .. vim.api.nvim_buf_get_name(0)
  )
  assert_true(replay_filetypes[realpath(repo_paths[3])] == true, "active Go buffer did not run normal FileType startup")
  assert_true(replay_filetypes[realpath(repo_paths[1])] == nil, "jumplist replay triggered FileType for a hidden Go buffer")
  assert_true(replay_filetypes[realpath(repo_paths[2])] == nil, "jumplist replay triggered FileType for a hidden Go buffer")
  assert_true(vim.api.nvim_win_get_cursor(0)[1] == 4, "repository active cursor was not restored")
  jump_back(repo_paths[2], 3)
  wait_until("jumped Go buffer FileType startup", function()
    return replay_filetypes[realpath(repo_paths[2])] == true
  end, 3000)
  vim.api.nvim_del_augroup_by_id(group)

  api.switch_to(worktree, "worktree")
  assert_true(realpath(vim.api.nvim_buf_get_name(0)) == realpath(worktree_paths[3]), "worktree active file was not restored")
  jump_back(worktree_paths[2], 3)

  api.switch_to(repo, "repository")
  assert_true(realpath(vim.api.nvim_buf_get_name(0)) == realpath(repo_paths[2]), "mid-list active file was not restored")
  jump_back(repo_paths[1], 2)
end

-- A switch does not make the file tree read the folder being left again (it did, by going into
-- the tree's window while clearing jump lists), and the tree shows the new folder after it.
local function test_worktree_switch_leaves_old_tree_alone()
  local api = worktree_test_api()
  local tree_api = require("nvim-tree.api")
  local core = require("nvim-tree.core")
  local original_cwd, original_tab = vim.fn.getcwd(), vim.api.nvim_get_current_tabpage()
  local base = realpath(vim.fn.tempname():match("^(.*)/")) .. "/tree-switch-" .. vim.fn.getpid()
  local left, entered = base .. "/left", base .. "/entered"
  for index = 1, 5 do vim.fn.mkdir(left .. "/folder" .. index, "p") end
  vim.fn.mkdir(entered .. "/inside", "p")
  local test_tab, float, close
  local ok, err = xpcall(function()
    vim.cmd("tabnew")
    test_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("cd " .. vim.fn.fnameescape(left))
    -- The tree alone in its tab under a floating window that has the focus, as when no file is
    -- open under the agents panel: the tree cannot close for the switch.
    tree_api.tree.open({ path = left, focus = true })
    tree_api.tree.change_root(left)
    local tree_win = tree_api.tree.winid()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if win ~= tree_win then vim.api.nvim_win_close(win, true) end
    end
    float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true, { relative = "editor", row = 1, col = 1, width = 20, height = 5 })
    local old_tree, reloads = core.get_explorer(), 0
    assert_true(old_tree ~= nil and realpath(old_tree.absolute_path) == left, "the tree does not show the folder to leave")
    local reload = old_tree.reload_explorer
    old_tree.reload_explorer = function(self, ...)
      reloads = reloads + 1
      return reload(self, ...)
    end
    -- In a Neovim with one tab the tree, as the last window, cannot close; with the test's
    -- second tab it could, so closing is held off for the switch.
    close = tree_api.tree.close
    tree_api.tree.close = function() end
    api.switch_to(entered, "folder")
    tree_api.tree.close, close = close, nil
    assert_true(reloads == 0, "the switch read the left folder's tree again " .. reloads .. " times")
    local tree = core.get_explorer()
    assert_true(tree ~= nil and realpath(tree.absolute_path) == entered, "the tree does not show the new folder")
  end, debug.traceback)
  if close then tree_api.tree.close = close end
  if float and vim.api.nvim_win_is_valid(float) then pcall(vim.api.nvim_win_close, float, true) end
  if vim.fn.isdirectory(original_cwd) == 1 then pcall(api.switch_to, original_cwd, "folder") end
  if test_tab and vim.api.nvim_tabpage_is_valid(test_tab) and #vim.api.nvim_list_tabpages() > 1 then
    vim.api.nvim_set_current_tabpage(test_tab)
    pcall(tree_api.tree.close)
    pcall(vim.cmd, "tabclose!")
  end
  if vim.api.nvim_tabpage_is_valid(original_tab) then vim.api.nvim_set_current_tabpage(original_tab) end
  vim.fn.delete(base, "rf")
  assert_true(ok, tostring(err))
end

local function test_agent_terminal_lifecycle(repo)
  vim.cmd("cd " .. vim.fn.fnameescape(repo))
  local agents = require("luanphan.agents.main")
  open_agent_test_shell(agents)

  wait_until("agent terminal open before toggleterm", function()
    return visible_agent_window_count() == 1
  end, 1000)
  local first_buf = vim.api.nvim_get_current_buf()
  local first_used = tonumber(vim.b[first_buf].luanphan_view_last_used) or 0
  assert_true(first_used > 0, "new agent terminal did not record its use order")
  local quit_ok, quit_err = pcall(vim.cmd, "quit")
  assert_true(quit_ok, "agent terminal :q failed: " .. tostring(quit_err))
  wait_until("agent terminal client exit", function()
    return not vim.api.nvim_buf_is_valid(first_buf)
  end, 3000)

  open_agent_test_shell(agents)
  wait_until("fresh agent terminal after quit", function()
    return visible_agent_window_count() == 1 and vim.api.nvim_get_current_buf() ~= first_buf
  end, 1000)
  local second_buf = vim.api.nvim_get_current_buf()
  local second_used = tonumber(vim.b[second_buf].luanphan_view_last_used) or 0
  assert_true(second_used > first_used, "replacement agent terminal did not advance its use order")
  for _, lhs in ipairs({ "<C-h>", "<C-j>", "<C-k>", "<C-l>" }) do
    assert_nonrecursive_map(lhs, "n", second_buf)
  end
  local terminal_maps = vim.api.nvim_buf_get_keymap(second_buf, "t")
  for _, lhs in ipairs({ "<C-h>", "<C-j>", "<C-k>" }) do
    local expected = vim.api.nvim_replace_termcodes(lhs, true, false, true)
    for _, map in ipairs(terminal_maps) do
      local actual = vim.api.nvim_replace_termcodes(map.lhs, true, false, true)
      local passthrough = map.noremap == 1 and map.rhs and vim.keycode(map.rhs) == expected
      assert_true(actual ~= expected or passthrough, "agent terminal insert mode captured " .. lhs)
    end
  end
  vim.cmd("stopinsert")
  agents.toggle()
  assert_true(visible_agent_window_count() == 0, "Agents toggle did not return to the editor")
  agents.toggle()
  wait_until("agent terminal reopened after toggle", function()
    return visible_agent_window_count() == 1
  end, 1000)
  assert_true(
    (tonumber(vim.b[second_buf].luanphan_view_last_used) or 0) > second_used,
    "refocused agent terminal did not advance its use order"
  )

  invoke_map("<leader>-t")
  wait_until("toggleterm open after agent terminal", function()
    return visible_toggleterm_window_count() > 0
  end, 3000)
  assert_true(visible_agent_window_count() == 0, "agent terminal remained visible after <leader>-t")

  open_agent_test_shell(agents, second_buf)
  wait_until("agent terminal open before ctrl-d", function()
    return visible_agent_window_count() == 1
  end, 1000)
  local exit_buf = vim.api.nvim_get_current_buf()
  terminal_io.send(exit_buf, "\004")
  wait_until("agent terminal ctrl-d exit", function()
    return not vim.api.nvim_buf_is_valid(exit_buf) and visible_agent_window_count() == 0
  end, 3000)

  close_agent_terminals()
  close_toggleterm_terminals()
end

local function test_worktree_switch_hides_agent_terminal(repo, worktree)
  vim.cmd("cd " .. vim.fn.fnameescape(repo))

  local agents = require("luanphan.agents.main")
  open_agent_test_shell(agents)

  wait_until("repo agent terminal open", function()
    return visible_agent_window_count() == 1
  end, 1000)
  assert_agent_float(vim.api.nvim_get_current_win(), "repository agent container")

  worktree_test_api().switch_to(worktree)
  local expected_worktree = realpath(worktree)
  wait_until("worktree cwd", function()
    return realpath(vim.fn.getcwd()) == expected_worktree
  end, 10000)
  assert_true(visible_agent_window_count() == 0, "agent terminal unexpectedly visible in new worktree")

  open_agent_test_shell(agents)
  wait_until("worktree agent terminal open", function()
    return visible_agent_window_count() == 1
  end, 1000)
  assert_agent_float(vim.api.nvim_get_current_win(), "workspace agent container")

  worktree_test_api().switch_to(repo)
  local expected_repo = realpath(repo)
  wait_until("repo cwd", function()
    return realpath(vim.fn.getcwd()) == expected_repo
  end, 10000)
  assert_true(visible_agent_window_count() == 0, "workspace switch did not hide the worktree agent terminal")

  open_agent_test_shell(agents)
  wait_until("repo agent terminal manually reopened", function()
    return visible_agent_window_count() == 1
  end, 1000)

  worktree_test_api().switch_to(worktree)
  assert_true(visible_agent_window_count() == 0, "workspace switch did not hide the repository agent terminal")

  open_agent_test_shell(agents)
  wait_until("worktree agent terminal manually reopened", function()
    return visible_agent_window_count() == 1
  end, 1000)

  local repo_buf = registered_agent_bufnrs("terminal", repo)[1]
  local worktree_buf = registered_agent_bufnrs("terminal", worktree)[1]
  assert_true(repo_buf and worktree_buf, "agent terminal buffers were not persisted per workspace")
  local function window_for_buffer(bufnr)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(win) == bufnr then
        return win
      end
    end
    return nil
  end

  local worktree_win = window_for_buffer(worktree_buf)
  assert_true(worktree_win ~= nil, "worktree agent terminal was not visible before explicit focus")
  pcall(vim.api.nvim_win_close, worktree_win, false)

  local source_win = vim.api.nvim_get_current_win()
  local polluted_options = {
    cursorbind = true,
    diff = true,
    foldenable = true,
    foldmethod = "diff",
    list = true,
    scrollbind = true,
    spell = true,
    winhighlight = "Normal:ErrorMsg",
    wrap = false,
  }
  local saved_options = {}
  for name, value in pairs(polluted_options) do
    saved_options[name] = vim.api.nvim_get_option_value(name, { win = source_win })
    vim.api.nvim_set_option_value(name, value, { win = source_win, scope = "local" })
  end
  local function assert_clean_terminal_window(win)
    local buf = vim.api.nvim_win_get_buf(win)
    assert_true(vim.wo[win].diff == false, "agent terminal inherited diff mode")
    assert_true(vim.wo[win].scrollbind == false, "agent terminal inherited scroll binding")
    assert_true(vim.wo[win].cursorbind == false, "agent terminal inherited cursor binding")
    assert_true(vim.wo[win].foldmethod == "manual", "agent terminal inherited fold formatting")
    assert_true(vim.wo[win].list == false, "agent terminal inherited list formatting")
    assert_true(vim.wo[win].spell == false, "agent terminal inherited spell checking")
    assert_true(vim.wo[win].wrap == false, "agent terminal inherited wrapping")
    assert_true(not vim.wo[win].winhighlight:find("ErrorMsg", 1, true), "agent terminal inherited highlights")
    assert_true(vim.bo[buf].syntax == "", "agent terminal inherited syntax highlighting")
  end

  assert_true(agents.focus("terminal", repo_buf), "agent could not focus the selected repository terminal")
  local repo_win = window_for_buffer(repo_buf)
  assert_true(repo_win ~= nil, "agent focused the cwd terminal instead of the selected terminal")
  assert_clean_terminal_window(repo_win)
  assert_true(window_for_buffer(worktree_buf) == nil, "cwd terminal reopened while focusing another terminal")

  local target_buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_call(target_buf, function()
    vim.bo.filetype = "go"
  end)
  local callback_buf = nil
  local group = vim.api.nvim_create_augroup("SmokeLspRecoveryBufferContext", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    buffer = target_buf,
    callback = function()
      callback_buf = vim.api.nvim_get_current_buf()
    end,
  })
  vim.api.nvim_exec_autocmds("BufEnter", {
    group = "LuanphanLspRecoverEnteredBuffers",
    buffer = target_buf,
    modeline = false,
  })
  wait_until("LSP recovery FileType refresh", function()
    return callback_buf ~= nil
  end, 3000)
  assert_true(callback_buf == target_buf, "LSP recovery FileType ran in the agent terminal")
  assert_true(vim.bo[repo_buf].syntax == "", "LSP recovery applied source syntax to the agent terminal")
  pcall(vim.api.nvim_buf_delete, target_buf, { force = true })
  pcall(vim.api.nvim_del_augroup_by_id, group)

  vim.bo[repo_buf].syntax = "go"
  assert_true(agents.focus("terminal", repo_buf), "agent could not repair a polluted terminal")
  assert_true(vim.bo[repo_buf].syntax == "", "agent focus did not clear inherited syntax highlighting")

  pcall(vim.api.nvim_win_close, repo_win, false)
  assert_true(agents.focus("terminal", worktree_buf), "agent could not restore the selected worktree terminal")
  assert_clean_terminal_window(window_for_buffer(worktree_buf))
  for name, value in pairs(saved_options) do
    vim.api.nvim_set_option_value(name, value, { win = source_win, scope = "local" })
  end
end

local function test_deleted_workspace_falls_back_to_master_worktree_from_lazy_key()
  local source, workspace = make_workspace_cleanup_fixture()
  vim.cmd("cd " .. vim.fn.fnameescape(workspace))

  run({ "git", "worktree", "remove", "--force", workspace }, source)
  feed_normal((vim.g.mapleader or "\\") .. "wf")

  local expected = realpath(source)
  wait_until("master worktree fallback", function()
    return realpath(vim.fn.getcwd()) == expected
  end, 10000)
  assert_true(worktree_plugin_loaded(), "worktree plugin did not lazy-load from <leader>wf")
end

local function test_deleted_workspace_started_at_workspace_falls_back_to_master_worktree()
  local source, workspace = make_workspace_cleanup_fixture()
  local script = temp_root .. "/deleted-workspace-start.lua"
  write(script, {
    "local uv = vim.uv or vim.loop",
    "local source = " .. string.format("%q", source),
    "local workspace = " .. string.format("%q", workspace),
    "local expected = " .. string.format("%q", realpath(source)),
    "local function fail(message) error(message, 0) end",
    "local function assert_true(value, message) if not value then fail(message) end end",
    "local function realpath(path) return uv.fs_realpath(path) or path end",
    "local function cwd() local ok, value = pcall(vim.fn.getcwd); return ok and value or '' end",
    "local plugin = require('lazy.core.config').plugins['luanphan-worktree']",
    "assert_true(plugin and plugin.lazy == true, 'worktree plugin is not lazy')",
    "assert_true(not (plugin._ and plugin._.loaded), 'worktree plugin loaded before key')",
    "local out = vim.fn.systemlist({ 'git', '-C', source, 'worktree', 'remove', '--force', workspace })",
    "assert_true(vim.v.shell_error == 0, table.concat(out, '\\n'))",
    "vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes((vim.g.mapleader or '\\\\') .. 'wf', true, false, true), 'xt', false)",
    "local ok = vim.wait(10000, function() return realpath(cwd()) == expected end, 50, false)",
    "assert_true(ok, 'cwd did not fall back to master: ' .. cwd())",
    "assert_true(plugin._ and plugin._.loaded, 'worktree plugin did not load after key')",
  })

  local cmd = child_nvim_luafile_command(workspace, script)
  local out = vim.fn.systemlist(cmd)
  assert_true(vim.v.shell_error == 0, table.concat(out, "\n"))
end

local function test_git_diff_previews(worktree)
  vim.cmd("cd " .. vim.fn.fnameescape(worktree))
  local status = table.concat(run({ "git", "status", "--short" }, worktree), "\n")
  assert_true(status:find("main.go", 1, true), "fixture has no current git change")

  invoke_map("<leader>gd")
  wait_for_diffview()
  assert_true(find_workspace_diff_bar() == nil, "single-repository diff unexpectedly created a repository bar")

  local floating = require("luanphan.view_container.floating")
  local old_settings, old_shell, old_env = vim.g.luanphan_global_settings_path, vim.o.shell, vim.env.ENV
  local settings = temp_root .. "/diffview-terminal-settings.toml"
  vim.g.luanphan_global_settings_path = settings
  vim.o.shell, vim.env.ENV = "/bin/sh", nil
  local shell
  local ok, err = xpcall(function()
    for _, style in ipairs({ "vertical", "horizontal" }) do
      write(settings, { "[terminal.float]", 'backend = "shell"', "[terminal.float.layout]", 'bar = "' .. style .. '"' })
      floating.toggle()
      local pane = vim.api.nvim_get_current_win()
      shell = vim.api.nvim_get_current_buf()
      local bar = vim.w[pane].luanphan_window_bar
      assert_true(bar and vim.b[shell].luanphan_floating_terminal, "floating terminal did not open over Diffview")
      vim.api.nvim_feedkeys(vim.g.mapleader .. "e", "xt", false)
      assert_true(vim.api.nvim_get_current_win() == bar, "Diffview stole <leader>e from the " .. style .. " terminal")
      vim.api.nvim_feedkeys(vim.g.mapleader .. "e", "xt", false)
      assert_true(vim.api.nvim_get_current_win() == pane, "Diffview stole <leader>e from the " .. style .. " bar")
      floating.hide()
    end

    -- A toggle key brings its view to the front; on the front view it closes it and brings back what it covered.
    write(settings, { "[terminal.float]", 'backend = "shell"' })
    -- Lazy-loaded keys replay themselves through typeahead; run it before checking.
    local function press(lhs)
      invoke_map(lhs)
      vim.api.nvim_feedkeys("", "x", false)
    end
    press("<leader>t")
    assert_true(floating.visible() and has_visible_diffview(), "floating terminal did not open over the diff")
    shell = vim.api.nvim_get_current_buf()
    press("<leader>gd")
    assert_true(not floating.visible() and has_visible_diffview(), "<leader>gd did not bring the diff back to the front")
    press("<leader>gd")
    wait_until("diff closes and the floating terminal returns", function()
      return not has_visible_diffview() and floating.visible()
    end, 5000)
    press("<leader>t")
    assert_true(not floating.visible() and not has_visible_diffview(), "closing the last view brought another one back")

    local agents = require("luanphan.agents.main")
    local function agent_shown() return agents.panel.visible() ~= nil end
    open_agent_test_shell(agents)
    wait_until("agent panel open", function() return agent_shown() end, 3000)
    press("<leader>t")
    assert_true(floating.visible() and not agent_shown(), "<leader>t did not replace the agent panel")
    press("<leader>t")
    wait_until("agent panel returns after the floating terminal closes", function()
      return not floating.visible() and agent_shown()
    end, 3000)
    press("<leader>a")
    assert_true(not agent_shown() and not floating.visible(), "<leader>a did not close the agent panel")
    press("<leader>t")
    press("<leader>a")
    wait_until("agent panel replaces the floating terminal", function()
      return not floating.visible() and agent_shown()
    end, 3000)
    press("<leader>a")
    assert_true(floating.visible() and not agent_shown(),
      "closing the agent panel did not bring the floating terminal back")
    press("<leader>t")
    assert_true(not floating.visible() and not agent_shown(), "<leader>t did not close the floating terminal")
    close_agent_terminals()

    invoke_map("<leader>gd")
    wait_for_diffview()
  end, debug.traceback)
  floating.hide()
  if shell and vim.api.nvim_buf_is_valid(shell) then vim.api.nvim_buf_delete(shell, { force = true }) end
  vim.g.luanphan_global_settings_path, vim.o.shell, vim.env.ENV = old_settings, old_shell, old_env
  assert_true(ok, tostring(err))

  focus_file_window_inside_diffview_tab(worktree .. "/main.go")
  local diff_tab, diff_file = vim.api.nvim_get_current_tabpage(), vim.api.nvim_get_current_buf()
  local function own_key(lhs) return vim.fn.maparg(lhs, "n", false, true).buffer == 1 end
  assert_true(own_key("<leader>o") and own_key("<leader>e"), "the diff's file has no diff keys")
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if tab ~= diff_tab then vim.api.nvim_set_current_tabpage(tab) break end
  end
  assert_true(vim.api.nvim_get_current_tabpage() ~= diff_tab, "no tab outside the diff")
  vim.cmd("buffer " .. diff_file)
  for _, lhs in ipairs({ "<leader>o", "<leader>e", "<leader>gc", "<leader>gp", "[r", "]r" }) do
    assert_true(not own_key(lhs), lhs .. " of the diff followed the file out of the diff")
  end
  -- The editor's own <leader>o runs there (it goes back to the agents); the agents stay closed.
  local views = require("luanphan.view_container")
  local back_from_editor, went_back = views.back_from_editor, false
  views.back_from_editor = function() went_back = true end
  vim.v.errmsg = ""
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<leader>o", true, false, true), "mx", false)
  views.back_from_editor = back_from_editor
  assert_true(vim.v.errmsg == "", "<leader>o failed outside the diff: " .. vim.v.errmsg)
  assert_true(went_back, "<leader>o outside the diff did not run the editor's own key")
  assert_true(vim.api.nvim_get_current_tabpage() ~= diff_tab, "<leader>o outside the diff went to the diff")
  -- Same file on both sides: the tab switch fires no BufEnter.
  vim.api.nvim_set_current_tabpage(diff_tab)
  assert_true(vim.api.nvim_get_current_buf() == diff_file and own_key("<leader>o"),
    "the diff's file lost its keys when the diff came back")
  invoke_map("<leader>gd")
  wait_until("diffview closes from file window", function()
    return not has_visible_diffview()
  end, 5000)

  invoke_map("<leader>gD")
  wait_for_diffview()
  local branch_view = require("diffview.lib").get_current_view()
  local branch_tab = branch_view.tabpage
  branch_view.panel:focus()
  invoke_map("L")
  wait_until("Diffview commit log", function()
    return branch_view.commit_log_panel:is_focused()
  end, 5000)
  invoke_map("q")
  wait_until("Diffview commit log closes", function()
    return not branch_view.commit_log_panel:is_open()
  end, 5000)
  assert_true(vim.api.nvim_tabpage_is_valid(branch_tab), "closing the commit log closed the Diffview tab")
  assert_true(require("diffview.lib").get_current_view() == branch_view, "closing the commit log replaced the branch Diffview")
  close_diffview()

  local original_cmd = vim.cmd
  local history_commands = {}
  local history_ok, history_err = xpcall(function()
    vim.cmd = function(command)
      if type(command) == "string" and command:match("^DiffviewFileHistory") then
        history_commands[#history_commands + 1] = command
        return
      end
      return original_cmd(command)
    end
    invoke_map("<leader>gH")
    invoke_map("<leader>gA")
    invoke_map("<leader>gC")
  end, debug.traceback)
  vim.cmd = original_cmd
  assert_true(history_ok, history_err)

  assert_true(vim.deep_equal(history_commands, {
    "DiffviewFileHistory %",
    "DiffviewFileHistory",
    "DiffviewFileHistory",
  }), "file history mappings dispatched unexpected commands")

  -- A commit's line in the history starts with its title: no file or line counts, no commit id.
  local log = vim.fn.systemlist({ "git", "-C", worktree, "log", "-1", "--format=%s%n%h" })
  assert_true(vim.v.shell_error == 0 and #log == 2, "the fixture has no commit")
  vim.cmd("DiffviewFileHistory")
  local history_lines = {}
  wait_until("the commit list", function()
    local view = require("diffview.lib").get_current_view()
    local panel = view and view.panel
    if not panel or not panel.bufid or not vim.api.nvim_buf_is_valid(panel.bufid) then return false end
    history_lines = vim.api.nvim_buf_get_lines(panel.bufid, 0, -1, false)
    return vim.iter(history_lines):any(function(line) return line:find(log[1], 1, true) ~= nil end)
  end, 10000)
  local signs = require("diffview.config").get_config().signs
  local commit_line = vim.iter(history_lines):find(function(line) return line:find(log[1], 1, true) ~= nil end)
  assert_true(vim.startswith(commit_line, signs.fold_closed .. " " .. log[1]) or vim.startswith(commit_line, signs.fold_open .. " " .. log[1]),
    "a commit's line does not start with its title: " .. commit_line)
  assert_true(not commit_line:find(log[2], 1, true) and not commit_line:find("%d+ files?"),
    "a commit's line still shows its id or file count: " .. commit_line)
  close_diffview()
end

-- A tab with only the file tree, and a panel tile in front (a float with a terminal tile's
-- window options). A file opened from there gets a new window, which must look like an editor
-- and not like the tile it was split from: also for the next file in it, and after the diff
-- has remembered the window and jumped back to it.
local function test_file_window_made_from_panel_tile_looks_like_editor()
  local tree_api = require("nvim-tree.api")
  local original_cwd, original_tab = vim.fn.getcwd(), vim.api.nvim_get_current_tabpage()
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  repo = realpath(repo)
  run({ "git", "init", "-b", "main" }, repo)
  run({ "git", "config", "user.name", "Example User" }, repo)
  run({ "git", "config", "user.email", "example@example.invalid" }, repo)
  write(repo .. "/tracked.txt", { "first" })
  write(repo .. "/other.txt", { "other" })
  run({ "git", "add", "." }, repo)
  run({ "git", "commit", "-m", "fixture" }, repo)
  write(repo .. "/tracked.txt", { "first", "changed" })

  local function assert_editor_looks(win, when)
    local looks = ("number=%s relativenumber=%s cursorline=%s signcolumn=%s winhighlight=%s"):format(
      tostring(vim.wo[win].number), tostring(vim.wo[win].relativenumber), tostring(vim.wo[win].cursorline),
      vim.wo[win].signcolumn, vim.wo[win].winhighlight)
    assert_true(looks == "number=true relativenumber=true cursorline=true signcolumn=yes winhighlight=",
      when .. " looks like the tile it was opened from: " .. looks)
  end

  local test_tab, tile
  local ok, err = xpcall(function()
    vim.cmd("tabnew")
    test_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("cd " .. vim.fn.fnameescape(repo))
    tree_api.tree.open({ path = repo, focus = true })
    local tree_win = tree_api.tree.winid()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if win ~= tree_win then vim.api.nvim_win_close(win, true) end
    end
    tile = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true,
      { relative = "editor", row = 2, col = 50, width = 60, height = 12, border = "single" })
    require("luanphan.view_container.terminal").configure_window(tile, "NormalFloat:LuanphanInactiveTile,EndOfBuffer:")

    local target = require("luanphan.telescope_find_opts").get_selection_window({ original_win_id = tile })
    vim.api.nvim_set_current_win(target)
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/other.txt"))
    assert_editor_looks(target, "a file opened from a panel tile")
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/tracked.txt"))
    assert_editor_looks(target, "the next file in that window")

    vim.api.nvim_set_current_win(tile)
    invoke_map("<leader>gd")
    wait_for_diffview()
    wait_for_diffview_repository(repo)
    local view = require("diffview.lib").get_current_view()
    -- The diff's tab starts as a copy of the window it was opened from, the tile here.
    for index, window in ipairs(view.cur_layout.windows) do
      local looks = ("number=%s relativenumber=%s signcolumn=%s"):format(tostring(vim.wo[window.id].number),
        tostring(vim.wo[window.id].relativenumber), vim.wo[window.id].signcolumn)
      assert_true(looks == "number=true relativenumber=true signcolumn=yes",
        "diff window " .. index .. " of a diff opened from a panel tile looks like the tile: " .. looks)
      -- A file that the window has not shown before takes the window's own copy of the defaults.
      assert_true(vim.api.nvim_get_option_value("number", { win = window.id, scope = "global" }),
        "the next file in diff window " .. index .. " would have no line numbers")
    end
    vim.api.nvim_set_current_win(view.cur_layout:get_main_win().id)
    invoke_map("<leader>o")
    assert_true(realpath(vim.api.nvim_buf_get_name(0)) == repo .. "/tracked.txt", "the diff's file did not open")
    assert_true(vim.api.nvim_get_current_win() == target, "the diff's file did not open in the file window")
    assert_editor_looks(target, "the file jumped to from the diff")

    -- Options changed since that diff stay when a later view jumps back to the window.
    close_diffview()
    vim.api.nvim_set_current_win(target)
    local wrap = not vim.wo[target].wrap
    vim.wo[target].wrap = wrap
    vim.cmd("DiffviewFileHistory")
    wait_until("the file history", function()
      view = require("diffview.lib").get_current_view()
      return view and view.cur_entry and view.cur_layout and view.cur_layout:get_main_win().file ~= nil
    end, 10000)
    vim.api.nvim_set_current_win(view.cur_layout:get_main_win().id)
    invoke_map("<leader>o")
    assert_true(vim.api.nvim_get_current_win() == target, "the history's file did not open in the file window")
    assert_true(vim.wo[target].wrap == wrap, "jumping from the history brought back the window's old wrap option")
  end, debug.traceback)

  close_diffview()
  if tile and vim.api.nvim_win_is_valid(tile) then vim.api.nvim_win_close(tile, true) end
  if test_tab and vim.api.nvim_tabpage_is_valid(test_tab) then
    vim.api.nvim_set_current_tabpage(test_tab)
    tree_api.tree.close()
    vim.cmd("tabclose!")
  end
  if vim.api.nvim_tabpage_is_valid(original_tab) then vim.api.nvim_set_current_tabpage(original_tab) end
  vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
  pcall(tree_api.tree.change_root, original_cwd)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf):find(repo, 1, true) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
  end
  vim.fn.delete(repo, "rf")
  assert_true(ok, tostring(err))
end

local function test_git_diff_repository_bar_from_workspace_root()
  local original_cwd = vim.fn.getcwd()
  local _, workspaces, station, workspace_name = make_project_scope_fixture()
  local workspace_root = station .. "/local_workspaces/" .. workspace_name
  local first_repo = workspaces["example-project-a"]
  local second_repo = workspaces["example-project-b-long"]
  local grouped_repo = workspace_root .. "/front-end/example-project-c"
  local clean_repo = workspace_root .. "/example-project-clean"
  local recent_paths = require("luanphan.recent_paths")
  local settings_path = vim.g.luanphan_global_settings_path
  local original_settings = vim.fn.filereadable(settings_path) == 1 and read_lines(settings_path) or nil
  vim.fn.delete(vim.g.luanphan_recent_paths_file)

  vim.fn.mkdir(clean_repo, "p")
  run({ "git", "init", "-b", "main" }, clean_repo)
  run({ "git", "config", "user.name", "Example User" }, clean_repo)
  run({ "git", "config", "user.email", "example@example.invalid" }, clean_repo)
  write(clean_repo .. "/README.md", { "clean repository" })
  run({ "git", "add", "." }, clean_repo)
  run({ "git", "commit", "-m", "clean fixture" }, clean_repo)
  -- The diff opens on the most recent repository; the clean one, also recent, still goes last.
  recent_paths.touch(clean_repo)
  recent_paths.touch(first_repo)
  local recent_entries = recent_paths.entries()

  local function assert_recent_paths_unchanged()
    assert_true(vim.deep_equal(recent_paths.entries(), recent_entries), "git diff preview changed recent folders")
  end

  write(first_repo .. "/first-change.txt", {
    "first repository change",
    "cursor state should persist",
    "last line",
  })
  write(first_repo .. "/README.md", {
    "replacement line one",
    "replacement line two",
  })
  write(second_repo .. "/second-change.txt", { "second repository change" })
  vim.fn.mkdir(grouped_repo, "p")
  run({ "git", "init", "-b", "main" }, grouped_repo)
  run({ "git", "config", "user.name", "Example User" }, grouped_repo)
  run({ "git", "config", "user.email", "example@example.invalid" }, grouped_repo)
  write(grouped_repo .. "/README.md", { "grouped repository" })
  run({ "git", "add", "." }, grouped_repo)
  run({ "git", "commit", "-m", "grouped fixture" }, grouped_repo)
  write(grouped_repo .. "/grouped-chänge.txt", { "grouped repository change" })

  vim.cmd("cd " .. vim.fn.fnameescape(first_repo))
  local source_tab = vim.api.nvim_get_current_tabpage()
  invoke_map("<leader>gd")
  wait_for_diffview()
  wait_for_diffview_repository(first_repo)
  assert_true(find_workspace_diff_bar() == nil, "single-repository setup unexpectedly created a repository bar")
  vim.api.nvim_set_current_tabpage(source_tab)
  vim.cmd("cd " .. vim.fn.fnameescape(workspace_root))

  -- The repositories are read without waiting on them: only the check that the folder is no
  -- repository itself blocks, however many repositories it holds.
  local commands = blocking_shell_commands(function() invoke_map("<leader>gd") end)
  assert_true(#commands <= 1, "the diff waited on git for each repository: " .. vim.inspect(commands))
  wait_for_diffview()
  wait_for_diffview_repository(first_repo)
  local bar_win, bar_buf = repository_tabs()
  assert_true(bar_win ~= nil, "multi-repository diff did not show its repositories as tabs")
  local function assert_bar_over_row(label)
    local bar, _, row = repository_tabs()
    assert_true(bar ~= nil, label .. ": the repository tabs are missing")
    -- A window that follows another window gets its place when the screen is drawn.
    vim.cmd("redraw")
    local at, row_at = vim.fn.win_screenpos(bar), vim.fn.win_screenpos(row)
    assert_true(at[1] == row_at[1] and at[2] == 1 and row_at[2] == 1
      and vim.api.nvim_win_get_width(bar) == vim.o.columns and vim.api.nvim_win_get_width(row) == vim.o.columns
      and vim.api.nvim_win_get_height(bar) == 1 and vim.api.nvim_win_get_height(row) == 1,
      label .. ": the repository tabs do not cover the top row: " .. vim.inspect({ at, row_at,
        vim.api.nvim_win_get_width(bar), vim.api.nvim_win_get_width(row) }))
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(win).relative == "" then
        assert_true(row_at[1] <= vim.fn.win_screenpos(win)[1], label .. ": the row of the tabs is not the top window")
      end
    end
  end
  local function focus_tabs(label)
    vim.cmd("wincmd k")
    wait_until(label .. ": moving up from the diff reaches the repository tabs", function()
      local bar = repository_tabs()
      return bar ~= nil and vim.api.nvim_get_current_win() == bar
    end, 3000)
  end
  local function main_window(view)
    return view.cur_layout:get_main_win().id
  end
  assert_bar_over_row("first repository")
  local initial_view = require("diffview.lib").get_current_view()
  wait_until("first repository files", function()
    return initial_view.files and initial_view.files:len() > 0
  end, 10000)
  initial_view:set_file_by_path("first-change.txt", true, true)
  wait_until("first repository file selection", function()
    return initial_view.cur_entry and initial_view.cur_entry.path == "first-change.txt"
  end, 5000)
  local initial_main_win = main_window(initial_view)
  local saved_line = math.min(2, vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(initial_main_win)))
  vim.api.nvim_win_set_cursor(initial_main_win, { saved_line, 0 })
  vim.api.nvim_set_current_win(initial_main_win)
  focus_tabs("first repository")
  invoke_map("<leader>e")
  assert_true(vim.api.nvim_get_current_win() == initial_main_win,
    "<leader>e in the repository tabs did not give the focus back to the diff")
  invoke_map("<leader>o")
  assert_true(
    realpath(vim.api.nvim_buf_get_name(0)) == realpath(first_repo .. "/first-change.txt"),
    "original file did not open"
  )
  assert_true(vim.wo.foldcolumn == "0" and vim.wo.winbar == "",
    "original file kept the diff's fold column or title: " .. vim.wo.foldcolumn .. " / " .. vim.wo.winbar)
  assert_true(vim.api.nvim_get_current_tabpage() == source_tab, "original file did not open in the code tab")
  assert_true(not vim.wo.diff, "original file retained Diffview diff mode")
  assert_true(not vim.wo.scrollbind, "original file retained Diffview scroll binding")
  assert_true(not vim.wo.cursorbind, "original file retained Diffview cursor binding")
  assert_true(vim.wo.number, "original file did not restore line numbers")
  assert_true(vim.wo.relativenumber, "original file did not restore relative line numbers")
  assert_true(vim.wo.cursorline, "original file did not restore the cursor line")
  assert_true(vim.wo.signcolumn == "yes", "original file did not restore the sign column")
  assert_true(not vim.wo.winfixheight, "original file retained the fixed height of the tabs' row")
  assert_true(vim.wo.winhighlight == "", "the highlight of the tabs' row leaked into the original file")
  local original_systemlist = vim.fn.systemlist
  vim.fn.systemlist = function()
    error("focusing an existing Diffview must not run synchronous repository discovery", 0)
  end
  local focus_ok, focus_error = pcall(invoke_map, "<leader>gd")
  vim.fn.systemlist = original_systemlist
  assert_true(focus_ok, tostring(focus_error))
  assert_true(vim.api.nvim_get_current_tabpage() == initial_view.tabpage, "existing Diffview was not focused")
  wait_until("repository changes are read", function()
    return repository_tabs_line():find("front-end/example-project-c +1 -0", 1, true) ~= nil
  end, 10000)
  local line = repository_tabs_line()
  assert_true(
    line:find("[example-project-a +5 -1]", 1, true) ~= nil,
    "initial diff repository omitted aggregate line changes: " .. line
  )
  assert_true(line:find("example-project-b-long", 1, true) ~= nil, "repository tabs omitted a child repository")
  assert_true(
    line:find("front-end/example-project-c +1 -0", 1, true) ~= nil,
    "repository tabs omitted a grouped repository"
  )
  assert_true(
    line:find("example-project-b-long +1 -0", 1, true) ~= nil,
    "repository tabs omitted untracked line changes"
  )
  assert_true(
    line:find("example-project-clean +", 1, true) == nil,
    "clean repository displayed line changes"
  )
  local namespace = vim.api.nvim_get_namespaces().LuanphanWindowTabs
  local stat_highlights = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bar_buf, namespace, 0, -1, { details = true })) do
    local text = line:sub(mark[3] + 1, mark[4].end_col)
    stat_highlights[mark[4].hl_group] = (stat_highlights[mark[4].hl_group] or "") .. text
  end
  assert_true(stat_highlights.DiffviewFilePanelInsertions == " +5 +1 +1",
    "repository additions were not highlighted: " .. vim.inspect(stat_highlights))
  assert_true(stat_highlights.DiffviewFilePanelDeletions == " -1 -0 -0",
    "repository deletions were not highlighted: " .. vim.inspect(stat_highlights))
  local changed_position = line:find("example-project-b-long", 1, true)
  local clean_position = line:find("example-project-clean", 1, true)
  assert_true(clean_position and clean_position > changed_position, "clean repository was not moved behind changed repositories")

  -- A click on a tab while the cursor is in the diff.
  vim.api.nvim_set_current_win(initial_main_win)
  local mouse_map = vim.fn.maparg("<LeftMouse>", "n", false, true)
  assert_true(
    type(mouse_map) == "table" and type(mouse_map.callback) == "function",
    "diff content does not handle clicks on the repository tabs"
  )
  local original_getmousepos = vim.fn.getmousepos
  vim.fn.getmousepos = function()
    return { winid = bar_win, line = 1, wincol = changed_position }
  end
  local click_ok, click_result = pcall(mouse_map.callback)
  vim.fn.getmousepos = original_getmousepos
  assert_true(click_ok, "repository tab click failed: " .. tostring(click_result))
  assert_true(click_result == "", "repository tab click was not consumed: " .. vim.inspect(click_result))
  wait_for_diffview_repository(second_repo)
  local second_view = require("diffview.lib").get_current_view()
  assert_true(second_view ~= initial_view, "repository tab click did not switch Diffview")
  wait_until("a clicked repository puts the cursor in its diff", function()
    return vim.api.nvim_get_current_win() == main_window(second_view)
  end, 3000)
  assert_bar_over_row("second repository")
  line = repository_tabs_line()
  assert_true(line:find("[example-project-b-long +1 -0]", 1, true) ~= nil,
    "visible diff repository is not the selected tab: " .. line)

  -- <Tab> and <S-Tab> go through the repositories and keep each one's Diffview.
  press_buffer_key("<S-Tab>")
  wait_for_diffview_repository(first_repo)
  assert_true(require("diffview.lib").get_current_view() == initial_view, "returning to a repository rebuilt Diffview")
  assert_true(vim.api.nvim_get_current_win() == initial_main_win, "returning to a repository left its diff")
  assert_true(initial_view.cur_entry.path == "first-change.txt", "repository switch lost the selected diff file")
  assert_true(vim.api.nvim_win_get_cursor(initial_main_win)[1] == saved_line, "repository switch lost the diff cursor line")
  assert_true(repository_tabs_line():find("[example-project-a +5 -1]", 1, true) ~= nil,
    "returning to a repository did not select its tab: " .. repository_tabs_line())
  assert_bar_over_row("first repository again")
  press_buffer_key("<Tab>")
  wait_for_diffview_repository(second_repo)
  assert_true(require("diffview.lib").get_current_view() == second_view, "revisiting the second repository rebuilt Diffview")

  -- From the file panel the cursor stays in the file panel of the next repository.
  second_view.panel:focus()
  press_buffer_key("<Tab>")
  wait_for_diffview_repository(grouped_repo)
  local grouped_view = require("diffview.lib").get_current_view()
  wait_until("<Tab> in the file panel keeps the cursor in the file panel", function()
    return grouped_view.panel.winid and vim.api.nvim_get_current_win() == grouped_view.panel.winid
  end, 3000)
  assert_bar_over_row("grouped repository")

  -- In the tabs: h and l move the selection, Enter opens it, as in every window bar.
  focus_tabs("grouped repository")
  bar_win = repository_tabs()
  invoke_map("h")
  assert_true(repository_tabs_line():find("[example-project-b-long +1 -0]", 1, true) ~= nil,
    "h in the repository tabs did not move the selection: " .. repository_tabs_line())
  assert_true(require("diffview.lib").get_current_view() == grouped_view, "moving the selection switched the repository")
  invoke_map("<CR>")
  wait_for_diffview_repository(second_repo)
  wait_until("an opened tab puts the cursor in its diff", function()
    return vim.api.nvim_get_current_win() == main_window(second_view)
  end, 3000)

  -- The window keys of every panel: Cmd+digit takes the tab at that place.
  invoke_map("<D-1>")
  wait_for_diffview_repository(first_repo)
  assert_true(require("diffview.lib").get_current_view() == initial_view, "Cmd+1 did not take the first repository")
  invoke_map("<D-3>")
  wait_for_diffview_repository(grouped_repo)
  assert_true(require("diffview.lib").get_current_view() == grouped_view, "Cmd+3 did not take the third repository")
  assert_true(realpath(vim.fn.getcwd()) == realpath(workspace_root), "repository switching changed the workspace cwd")
  -- A repository without changes shows empty buffers that Diffview gives no keys.
  invoke_map("<D-4>")
  wait_until("a repository without changes puts the cursor in its diff", function()
    local view = require("diffview.lib").get_current_view()
    local root = view and view.adapter and view.adapter.ctx and view.adapter.ctx.toplevel
    if not root or realpath(root) ~= realpath(clean_repo) or not view.cur_layout then return false end
    local found, main = pcall(main_window, view)
    return found and vim.api.nvim_get_current_win() == main
  end, 5000)
  assert_true(repository_tabs_line():find("[example-project-clean]", 1, true) ~= nil,
    "a repository without changes is not the selected tab: " .. repository_tabs_line())
  press_buffer_key("<S-Tab>")
  wait_for_diffview_repository(grouped_repo)
  invoke_map("<D-2>")
  wait_for_diffview_repository(second_repo)
  original_systemlist = vim.fn.systemlist
  vim.fn.systemlist = function()
    error("closing Diffview must not run synchronous repository discovery", 0)
  end
  local close_ok, close_error = pcall(invoke_map, "<leader>gd")
  vim.fn.systemlist = original_systemlist
  assert_true(close_ok, tostring(close_error))
  wait_until("workspace diff group closes", function()
    return not has_visible_diffview()
  end, 5000)
  local function assert_tabs_gone(label)
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      assert_true(not vim.b[buf].luanphan_workspace_diff_bar and vim.bo[buf].filetype ~= "DiffviewRepoBar",
        label .. " left a buffer of the repository tabs behind")
    end
  end
  assert_tabs_gone("closing the diff")
  assert_recent_paths_unchanged()

  -- <leader>gb replaces the whole workspace diff with the commit of the line, from any repository.
  local views = require("diffview.lib").views
  local blame_tab = vim.api.nvim_get_current_tabpage()
  invoke_map("<leader>gd")
  wait_for_diffview_repository(second_repo)
  press_buffer_key("<Tab>")
  wait_for_diffview_repository(grouped_repo)
  press_buffer_key("<S-Tab>")
  wait_for_diffview_repository(second_repo)
  assert_true(#views == 2, "the diff does not hold two repositories")
  vim.api.nvim_set_current_tabpage(blame_tab)
  vim.cmd("edit " .. vim.fn.fnameescape(grouped_repo .. "/README.md"))
  invoke_map("<leader>gb")
  wait_until("the line's commit replaces the workspace diff", function()
    return #views == 1 and views[1].tabpage == vim.api.nvim_get_current_tabpage()
      and realpath(views[1].adapter.ctx.toplevel) == realpath(grouped_repo)
  end, 10000)
  assert_tabs_gone("opening the commit of a line")
  wait_for_diffview()
  invoke_map("<leader>gb")
  wait_until("<leader>gb in a diff closes it", function() return #views == 0 end, 5000)

  invoke_map("<leader>gd")
  wait_for_diffview_repository(second_repo)
  line = repository_tabs_line()
  assert_true(
    line:find("[example-project-b-long +1 -0]", 1, true) ~= nil,
    "reopened diff did not focus the last visited repository: " .. line
  )
  focus_tabs("reopened diff")
  invoke_map("q")
  wait_until("q in the repository tabs closes the workspace diff", function()
    return not has_visible_diffview()
  end, 5000)
  assert_tabs_gone("q in the repository tabs")
  assert_recent_paths_unchanged()

  write(second_repo .. "/branch-change.txt", { "committed branch change" })
  run({ "git", "add", "branch-change.txt" }, second_repo)
  run({ "git", "commit", "-m", "branch diff fixture" }, second_repo)
  recent_paths.touch(clean_repo)
  recent_entries = recent_paths.entries()
  invoke_map("<leader>gD")
  wait_for_diffview()
  assert_true(repository_tabs() ~= nil, "branch diff omitted the repository tabs")
  wait_until("branch diff shows committed line changes", function()
    return repository_tabs_line():find("[example-project-b-long +1 -0]", 1, true) ~= nil
  end, 10000)
  close_diffview()

  write(settings_path, {
    "[navigation]",
    "max_recent_folders = 5",
    "",
    "[git.diff]",
    'ignore_repositories = ["example-project-c"]',
  })
  local function invoke_without_ignored_repo_git(lhs)
    local original_system = vim.fn.system
    local original_systemlist = vim.fn.systemlist
    local function rejects_ignored_repo(command)
      return type(command) == "table"
        and command[1] == "git"
        and command[2] == "-C"
        and realpath(command[3]) == realpath(grouped_repo)
    end
    vim.fn.system = function(command, ...)
      assert_true(not rejects_ignored_repo(command), "ignored repository ran a Git command")
      return original_system(command, ...)
    end
    vim.fn.systemlist = function(command, ...)
      assert_true(not rejects_ignored_repo(command), "ignored repository ran a Git command")
      return original_systemlist(command, ...)
    end
    local ok, err = xpcall(function()
      invoke_map(lhs)
    end, debug.traceback)
    vim.fn.system = original_system
    vim.fn.systemlist = original_systemlist
    assert_true(ok, err)
  end

  for _, lhs in ipairs({ "<leader>gd", "<leader>gD" }) do
    invoke_without_ignored_repo_git(lhs)
    wait_for_diffview()
    assert_true(repository_tabs() ~= nil, lhs .. " did not create the filtered repository tabs")
    line = repository_tabs_line()
    assert_true(
      line:find("front-end/example-project-c", 1, true) == nil,
      lhs .. " included an ignored repository"
    )
    close_diffview()
  end
  if original_settings then
    write(settings_path, original_settings)
  else
    vim.fn.delete(settings_path)
  end
  assert_recent_paths_unchanged()
  vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
end

-- Holds the git commands that run in the background under `root` until release() starts them.
local function hold_background_git(root)
  local held, original = {}, vim.system
  rawset(vim, "system", function(command, opts, on_exit)
    if on_exit and type(command) == "table" and command[1] == "git" and command[2] == "-C"
      and vim.startswith(realpath(command[3]), realpath(root))
    then
      held[#held + 1] = { command, opts, on_exit }
      return {}
    end
    return original(command, opts, on_exit)
  end)
  local released = false
  return held, function()
    if released then return end
    released = true
    rawset(vim, "system", original)
    for _, call in ipairs(held) do original(call[1], call[2], call[3]) end
  end
end

local function test_git_diff_workspace_opens_before_changes_are_read()
  local original_cwd = vim.fn.getcwd()
  local recent_paths = require("luanphan.recent_paths")
  local _, workspaces, station, workspace_name = make_project_scope_fixture()
  local workspace_root = station .. "/local_workspaces/" .. workspace_name
  local clean_repo = workspaces["example-project-a"]
  -- A new file counts its lines, also the last one without a line end; a binary file has none.
  write(workspaces["example-project-b-long"] .. "/change.txt", { "change" })
  vim.fn.writefile({ "one", "two" }, workspaces["example-project-b-long"] .. "/no-end.txt", "b")
  vim.fn.writefile(vim.fn.eval("0z610A00620A"), workspaces["example-project-b-long"] .. "/data.bin", "b")
  vim.fn.delete(vim.g.luanphan_recent_paths_file)
  recent_paths.touch(clean_repo)
  local spinner = {}
  for frame = 1, 10 do spinner[#spinner + 1] = require("luanphan.view_container.pane_status").icon("working", frame) end
  local function has_spinner(text, name)
    for _, glyph in ipairs(spinner) do
      if text:find(name .. " " .. glyph, 1, true) then return true end
    end
    return false
  end

  vim.cmd("cd " .. vim.fn.fnameescape(workspace_root))
  local held, release = hold_background_git(workspace_root)
  local ok, err = xpcall(function()
    invoke_map("<leader>gd")
    -- The most recent repository opens at once, though it has no changes: Diffview shows no buffer of its own.
    wait_until("the most recent repository opens", function()
      local view = require("diffview.lib").get_current_view()
      local root = view and view.adapter and view.adapter.ctx and view.adapter.ctx.toplevel
      return root ~= nil and realpath(root) == realpath(clean_repo)
    end, 10000)
    assert_true(#held > 0, "the changes were not read in the background")
    local line
    wait_until("repository tabs before their changes are read", function()
      line = repository_tabs() and repository_tabs_line() or ""
      return has_spinner(line, "example-project-a") and has_spinner(line, "example-project-b-long")
    end, 5000)
    assert_true(line:find(" +", 1, true) == nil, "changes showed before they were read: " .. line)

    -- Reading a large new file here would freeze the editor.
    local opened_new_file
    local original_open = io.open
    io.open = function(path, ...)
      if path:find("example-project-b-long", 1, true) then opened_new_file = path end
      return original_open(path, ...)
    end
    release()
    local filled = vim.wait(10000, function()
      return repository_tabs_line():find("example-project-b-long +3 -0", 1, true) ~= nil
    end, 20)
    io.open = original_open
    assert_true(filled, "new files were not counted: " .. repository_tabs_line())
    assert_true(not opened_new_file, "a new file was read on the main loop: " .. tostring(opened_new_file))
    wait_until("repository changes fill in", function()
      line = repository_tabs_line()
      return line:find("example-project-b-long +3 -0", 1, true) ~= nil
        and not has_spinner(line, "example-project-a") and not has_spinner(line, "example-project-b-long")
    end, 10000)
    assert_true(line:find("example-project-b-long", 1, true) < line:find("example-project-a", 1, true),
      "the changed repository did not move ahead of the clean one: " .. line)
    assert_true(line:find("example-project-a +", 1, true) == nil, "the clean repository showed changes: " .. line)
  end, debug.traceback)
  release()
  local view = require("diffview.lib").get_current_view()
  if view then
    -- Closed while it still reads its files, Diffview fails to start them.
    vim.wait(5000, function() return view.ready and view.initialized end, 50)
    invoke_map("<leader>gd")
    wait_until("workspace diff closes", function() return #require("diffview.lib").views == 0 end, 5000)
  end
  vim.fn.delete(vim.g.luanphan_recent_paths_file)
  vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
  assert_true(ok, err)
end

local function test_git_diff_repository_bar_spans_conflict_layout()
  local original_cwd = vim.fn.getcwd()
  local _, workspaces, station, workspace_name = make_project_scope_fixture()
  local workspace_root = station .. "/local_workspaces/" .. workspace_name
  local conflicted_repo = workspaces["example-project-a"]
  local changed_repo = workspaces["example-project-b-long"]
  local conflict_path = "conflict.txt"
  vim.fn.delete(vim.g.luanphan_recent_paths_file)

  write(conflicted_repo .. "/" .. conflict_path, { "base" })
  run({ "git", "add", conflict_path }, conflicted_repo)
  run({ "git", "commit", "-m", "conflict base" }, conflicted_repo)
  run({ "git", "switch", "-c", "incoming" }, conflicted_repo)
  write(conflicted_repo .. "/" .. conflict_path, { "incoming" })
  run({ "git", "add", conflict_path }, conflicted_repo)
  run({ "git", "commit", "-m", "incoming change" }, conflicted_repo)
  run({ "git", "switch", "feature/a" }, conflicted_repo)
  write(conflicted_repo .. "/" .. conflict_path, { "local" })
  run({ "git", "add", conflict_path }, conflicted_repo)
  run({ "git", "commit", "-m", "local change" }, conflicted_repo)
  vim.fn.system({ "git", "-C", conflicted_repo, "merge", "incoming" })
  assert_true(vim.v.shell_error ~= 0, "merge conflict fixture did not conflict")
  write(changed_repo .. "/changed.txt", { "changed" })

  local ok, err = xpcall(function()
    vim.cmd("cd " .. vim.fn.fnameescape(workspace_root))
    invoke_map("<leader>gd")
    wait_for_diffview_repository(conflicted_repo)
    local tab, bar_win = find_workspace_diff_bar()
    assert_true(tab ~= nil and bar_win ~= nil, "conflict diff omitted the repository bar")
    wait_until("three-way conflict windows", function()
      return #vim.api.nvim_tabpage_list_wins(tab) >= 5
    end, 5000)
    wait_until("three-way conflict buffers", function()
      local count = 0
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if win ~= bar_win and vim.wo[win].diff then
          count = count + 1
        end
      end
      return count >= 3
    end, 5000)
    local bar_spans_layout = vim.wait(5000, function()
      local position = vim.fn.win_screenpos(bar_win)
      return position[2] == 1 and vim.api.nvim_win_get_width(bar_win) == vim.o.columns
    end, 50, false)
    local final_position = vim.fn.win_screenpos(bar_win)
    assert_true(bar_spans_layout, string.format(
      "repository bar geometry row=%d col=%d width=%d columns=%d layout=%s",
      final_position[1],
      final_position[2],
      vim.api.nvim_win_get_width(bar_win),
      vim.o.columns,
      vim.inspect(vim.fn.winlayout())
    ))

    local position = vim.fn.win_screenpos(bar_win)
    assert_true(position[2] == 1, "repository bar shifted into a three-way merge column")
    assert_true(vim.api.nvim_win_get_width(bar_win) == vim.o.columns, "repository bar did not span the conflict layout")
    local tabs_win = repository_tabs()
    assert_true(tabs_win ~= nil, "conflict diff omitted the repository tabs")
    wait_until("the repository tabs span the conflict layout", function()
      vim.cmd("redraw")
      local at = vim.fn.win_screenpos(tabs_win)
      return at[1] == position[1] and at[2] == 1 and vim.api.nvim_win_get_width(tabs_win) == vim.o.columns
    end, 3000)
  end, debug.traceback)

  if has_visible_diffview() then
    close_diffview()
  end
  vim.fn.system({ "git", "-C", conflicted_repo, "merge", "--abort" })
  if vim.fn.isdirectory(original_cwd) == 1 then
    vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
  end
  assert_true(ok, tostring(err))
end

local function test_git_diff_separate_commit_and_push_from_workspace_root()
  local original_cwd = vim.fn.getcwd()
  local original_input = vim.ui.input
  local _, workspaces, station, workspace_name = make_project_scope_fixture()
  local workspace_root = station .. "/local_workspaces/" .. workspace_name
  local selected_repo = workspaces["example-project-b-long"]
  local remote = station .. "/example-remote.git"
  local message = "commit from diffview"
  local staged_file = selected_repo .. "/committed-from-diff.txt"
  local unstaged_file = selected_repo .. "/left-unstaged.txt"
  vim.fn.delete(vim.g.luanphan_recent_paths_file)

  run({ "git", "init", "--bare", remote })
  run({ "git", "remote", "add", "origin", remote }, selected_repo)
  write(workspaces["example-project-a"] .. "/unrelated-change.txt", { "keep first repository changed" })
  write(staged_file, { "staged change" })
  write(unstaged_file, { "unstaged change" })
  run({ "git", "add", "committed-from-diff.txt" }, selected_repo)

  local ok, err = xpcall(function()
    vim.cmd("cd " .. vim.fn.fnameescape(workspace_root))
    invoke_map("<leader>gd")
    wait_for_diffview()
    wait_for_diffview_repository(workspaces["example-project-a"])
    wait_until("next diff repository mapping", function()
      local map = vim.fn.maparg("]r", "n", false, true)
      return type(map) == "table"
        and type(map.callback) == "function"
        and map.desc == "Next diff repository"
    end, 10000)
    invoke_map("]r")
    wait_for_diffview_repository(selected_repo)
    focus_file_window_inside_diffview_tab(staged_file)

    wait_until("diff commit keymap", function()
      local map = vim.fn.maparg("<leader>gc", "n", false, true)
      return type(map) == "table"
        and type(map.callback) == "function"
        and map.desc == "Commit staged changes"
    end, 3000)

    vim.ui.input = function(_, callback)
      callback(message)
    end
    invoke_map("<leader>gc")

    local branch = run({ "git", "rev-parse", "--abbrev-ref", "HEAD" }, selected_repo)[1]
    wait_until("diff commit", function()
      local subject = vim.fn.systemlist({ "git", "-C", selected_repo, "log", "-1", "--format=%s" })
      return vim.v.shell_error == 0 and subject[1] == message
    end, 10000)
    vim.fn.system({
      "git", "--git-dir", remote, "rev-parse", "--verify", "refs/heads/" .. branch,
    })
    assert_true(vim.v.shell_error ~= 0, "diff commit unexpectedly pushed before <leader>gp")
    local commit_callback_settled = false
    vim.defer_fn(function()
      commit_callback_settled = true
    end, 100)
    wait_until("diff commit callback", function()
      return commit_callback_settled
    end, 1000)

    local push_map = vim.fn.maparg("<leader>gp", "n", false, true)
    assert_true(
      type(push_map) == "table" and type(push_map.callback) == "function" and push_map.desc == "Push origin HEAD",
      "Diffview <leader>gp push mapping is missing"
    )
    invoke_map("<leader>gp")
    wait_until("diff commit push", function()
      vim.fn.system({
        "git", "--git-dir", remote, "rev-parse", "--verify", "refs/heads/" .. branch,
      })
      return vim.v.shell_error == 0
    end, 10000)

    local subject = run({ "git", "log", "-1", "--format=%s" }, selected_repo)[1]
    assert_true(subject == message, "diff commit used the wrong message or repository")
    local local_head = run({ "git", "rev-parse", "HEAD" }, selected_repo)[1]
    local remote_head = run({ "git", "--git-dir", remote, "rev-parse", "refs/heads/" .. branch })[1]
    assert_true(local_head == remote_head, "diff commit did not push the selected repository branch")
    local status = table.concat(run({ "git", "status", "--short" }, selected_repo), "\n")
    assert_true(status:find("left%-unstaged%.txt") ~= nil, "diff commit unexpectedly staged unrelated changes")
    assert_true(realpath(vim.fn.getcwd()) == realpath(workspace_root), "diff commit changed the workspace cwd")
  end, debug.traceback)

  vim.ui.input = original_input
  if has_visible_diffview() then
    close_diffview()
  end
  if vim.fn.isdirectory(original_cwd) == 1 then
    vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
  end
  assert_true(ok, tostring(err))
end

local function test_git_diff_refresh_preserves_directory_folds(worktree)
  local first_path = "nested/first.txt"
  local later_path = "nested/later.txt"
  write(worktree .. "/" .. first_path, { "first" })
  run({ "git", "add", first_path }, worktree)
  vim.cmd("cd " .. vim.fn.fnameescape(worktree))

  invoke_map("<leader>gd")
  wait_for_diffview()

  local lib = require("diffview.lib")
  local view = lib.get_current_view()
  local function has_file(path)
    for _, entry in view.files:iter() do
      if entry.path == path then
        return true
      end
    end
    return false
  end
  local function nested_directory()
    for _, section in ipairs({ "conflicting", "working", "staged" }) do
      local files = view.panel.components[section].files
      local found = nil
      files.comp:deep_some(function(comp)
        if comp.name == "directory" and comp.context.path == "nested" then
          found = comp.context
          return true
        end
        return false
      end)
      if found then
        return found
      end
    end
    return nil
  end

  wait_until("initial nested diff directory", function()
    return has_file(first_path) and nested_directory() ~= nil
  end, 10000)
  nested_directory().collapsed = true
  view.panel:render()
  view.panel:redraw()

  local normal_tab = lib.get_prev_non_view_tabpage()
  assert_true(normal_tab ~= nil, "normal tab not found beside Diffview")
  vim.api.nvim_set_current_tabpage(normal_tab)
  write(worktree .. "/" .. later_path, { "later" })
  run({ "git", "add", later_path }, worktree)
  vim.api.nvim_set_current_tabpage(view.tabpage)

  wait_until("Diffview refresh with new file", function()
    return has_file(later_path)
  end, 10000)
  assert_true(nested_directory().collapsed, "Diffview directory fold was lost after refresh")
  close_diffview()
end

local function test_git_diff_original_file_jump_starts_go_runtime(worktree)
  local script = temp_root .. "/diffview-original-runtime.lua"
  write(script, {
    "local uv = vim.uv or vim.loop",
    "local worktree = " .. string.format("%q", worktree),
    "local file = worktree .. '/main.go'",
    "local function fail(message) error(message, 0) end",
    "local function assert_true(value, message) if not value then fail(message) end end",
    "local function realpath(path) return uv.fs_realpath(path) or path end",
    "local function wait_until(label, predicate, timeout)",
    "  local ok = vim.wait(timeout or 10000, predicate, 50, false)",
    "  assert_true(ok, 'timeout waiting for ' .. label)",
    "end",
    "local function invoke_map(lhs)",
    "  local map = vim.fn.maparg(lhs, 'n', false, true)",
    "  assert_true(type(map) == 'table' and type(map.callback) == 'function', lhs .. ' missing callback')",
    "  map.callback()",
    "end",
    "local function has_visible_diffview()",
    "  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do",
    "    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do",
    "      local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))",
    "      if name:match('^diffview://') then return true end",
    "    end",
    "  end",
    "  return false",
    "end",
    "local function find_diffview_tab()",
    "  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do",
    "    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do",
    "      local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))",
    "      if name:match('^diffview://') then return tab end",
    "    end",
    "  end",
    "  return nil",
    "end",
    "local function diffview_file_count()",
    "  local ok, lib = pcall(require, 'diffview.lib')",
    "  local view = ok and lib.get_current_view() or nil",
    "  if view and view.files and type(view.files.len) == 'function' then",
    "    local len_ok, len = pcall(function() return view.files:len() end)",
    "    if len_ok then return len end",
    "  end",
    "  return 0",
    "end",
    "local function focus_diffview_jump_buffer()",
    "  wait_until('diffview original jump mapping', function()",
    "    local tab = find_diffview_tab()",
    "    if not tab then return false end",
    "    vim.api.nvim_set_current_tabpage(tab)",
    "    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do",
    "      if pcall(vim.api.nvim_set_current_win, win) then",
    "        local map = vim.fn.maparg('<leader>o', 'n', false, true)",
    "        if type(map) == 'table' and type(map.callback) == 'function' then return true end",
    "      end",
    "    end",
    "    return false",
    "  end, 5000)",
    "end",
    "local function focus_diff_line(needle)",
    "  wait_until('diffview changed line', function()",
    "    local tab = find_diffview_tab()",
    "    if not tab then return false end",
    "    vim.api.nvim_set_current_tabpage(tab)",
    "    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do",
    "      local buf = vim.api.nvim_win_get_buf(win)",
    "      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)",
    "      for i, line in ipairs(lines) do",
    "        if line:find(needle, 1, true) then",
    "          vim.api.nvim_set_current_win(win)",
    "          local map = vim.fn.maparg('<leader>o', 'n', false, true)",
    "          if not (type(map) == 'table' and type(map.callback) == 'function') then return false end",
    "          vim.api.nvim_win_set_cursor(win, { i, 0 })",
    "          return true",
    "        end",
    "      end",
    "    end",
    "    return false",
    "  end, 5000)",
    "end",
    "local function line_number_for_content(path, needle)",
    "  local lines = vim.fn.readfile(path)",
    "  for i, line in ipairs(lines) do",
    "    if line:find(needle, 1, true) then return i end",
    "  end",
    "  return nil",
    "end",
    "local function wait_for_lsp(buf)",
    "  wait_until('gopls after diff jump', function()",
    "    for _, client in ipairs(vim.lsp.get_clients({ bufnr = buf })) do",
    "      if client.name == 'gopls' and not client:is_stopped() then return true end",
    "    end",
    "    return false",
    "  end, 30000)",
    "end",
    "local function wait_for_normal_editor_options()",
    "  wait_until('normal editor window options', function()",
    "    return not vim.wo.diff and vim.wo.number and vim.wo.relativenumber",
    "      and vim.wo.foldenable and vim.wo.winhighlight == ''",
    "  end, 5000)",
    "end",
    "vim.env.GOWORK = 'off'",
    "vim.cmd('cd ' .. vim.fn.fnameescape(worktree))",
    "vim.cmd('edit ' .. vim.fn.fnameescape(worktree .. '/go.mod'))",
    "vim.wo.colorcolumn = '73'",
    "vim.wo.cursorline = true",
    "local code_win = vim.api.nvim_get_current_win()",
    "require('nvim-tree.api').tree.open({ focus = true })",
    "assert_true(vim.bo.filetype == 'NvimTree', 'nvim-tree did not receive focus before diff jump test')",
    "invoke_map('<leader>gd')",
    "wait_until('diffview', has_visible_diffview, 10000)",
    "wait_until('diffview files', function() return diffview_file_count() > 0 end, 10000)",
    "focus_diffview_jump_buffer()",
    "local needle = 'uncommitted fixture change'",
    "focus_diff_line(needle)",
    "local expected_line = line_number_for_content(file, needle)",
    "assert_true(expected_line ~= nil, 'fixture changed line missing from original file')",
    "vim.bo.filetype = ''",
    "local foldminlines_changes = 0",
    "local fold_group = vim.api.nvim_create_augroup('DiffJumpFoldOptions', { clear = true })",
    "vim.api.nvim_create_autocmd('OptionSet', {",
    "  group = fold_group,",
    "  pattern = 'foldminlines',",
    "  callback = function() foldminlines_changes = foldminlines_changes + 1 end,",
    "})",
    "invoke_map('<leader>o')",
    "vim.api.nvim_del_augroup_by_id(fold_group)",
    "assert_true(foldminlines_changes == 0, 'diff jump rewrote foldminlines')",
    "wait_until('original file buffer', function() return realpath(vim.api.nvim_buf_get_name(0)) == realpath(file) end, 5000)",
    "assert_true(vim.api.nvim_get_current_win() == code_win, 'diff jump did not use the existing code window')",
    "assert_true(has_visible_diffview(), 'diffview should remain open after original jump')",
    "assert_true(vim.api.nvim_win_get_cursor(0)[1] == expected_line, 'jumped cursor line should match focused diff line')",
    "local buf = vim.api.nvim_get_current_buf()",
    "assert_true(vim.bo[buf].filetype == 'go', 'jumped buffer filetype is ' .. vim.bo[buf].filetype)",
    "wait_until('go treesitter after diff jump', function() return vim.treesitter.highlighter.active[buf] ~= nil end, 5000)",
    "wait_for_lsp(buf)",
    "wait_for_normal_editor_options()",
    "assert_true(vim.wo.colorcolumn == '73', 'diff jump did not preserve the code window colorcolumn')",
    "assert_true(vim.wo.cursorline, 'diff jump did not preserve the code window cursorline')",
    "local working_diff_tab = find_diffview_tab()",
    "vim.api.nvim_buf_delete(buf, { force = true })",
    "vim.api.nvim_set_current_tabpage(working_diff_tab)",
    "wait_until('Diffview working tree after code buffer delete', function()",
    "  local view = require('diffview.lib').get_current_view()",
    "  local main = view and view.cur_layout and view.cur_layout:get_main_win() or nil",
    "  return main and main.id and vim.api.nvim_win_is_valid(main.id)",
    "    and realpath(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(main.id))) == realpath(file)",
    "end, 5000)",
    "focus_diff_line(needle)",
    "assert_true(has_visible_diffview(), 'deleting the code buffer broke Diffview')",
    "vim.cmd('DiffviewClose')",
    "wait_until('working diffview closes', function() return not has_visible_diffview() end, 5000)",
    "local tree_win",
    "for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do",
    "  if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == 'NvimTree' then tree_win = win end",
    "end",
    "assert_true(tree_win ~= nil, 'nvim-tree disappeared before tree-only diff test')",
    "if vim.api.nvim_win_is_valid(code_win) then vim.api.nvim_win_close(code_win, true) end",
    "vim.api.nvim_set_current_win(tree_win)",
    "assert_true(#vim.api.nvim_tabpage_list_wins(0) == 1, 'tree-only diff test still has an editor window')",
    "invoke_map('<leader>gd')",
    "wait_until('tree-only diffview', has_visible_diffview, 10000)",
    "wait_until('tree-only diffview files', function() return diffview_file_count() > 0 end, 10000)",
    "focus_diffview_jump_buffer()",
    "focus_diff_line(needle)",
    "invoke_map('<leader>o')",
    "wait_until('tree-only original file buffer', function() return realpath(vim.api.nvim_buf_get_name(0)) == realpath(file) end, 5000)",
    "assert_true(vim.api.nvim_get_current_win() ~= tree_win, 'tree-only diff jump replaced nvim-tree')",
    "assert_true(vim.api.nvim_win_is_valid(tree_win), 'tree-only diff jump closed nvim-tree')",
    "wait_for_normal_editor_options()",
    "vim.api.nvim_set_current_tabpage(find_diffview_tab())",
    "vim.cmd('DiffviewClose')",
    "wait_until('tree-only diffview closes', function() return not has_visible_diffview() end, 5000)",
    "invoke_map('<leader>gD')",
    "wait_until('committed diffview', has_visible_diffview, 10000)",
    "wait_until('committed diffview files', function() return diffview_file_count() > 0 end, 10000)",
    "focus_diffview_jump_buffer()",
    "needle = 'func branchValue() string {'",
    "focus_diff_line(needle)",
    "expected_line = line_number_for_content(file, needle)",
    "assert_true(expected_line ~= nil, 'committed changed line missing from original file')",
    "invoke_map('<leader>o')",
    "wait_until('committed original file buffer', function() return realpath(vim.api.nvim_buf_get_name(0)) == realpath(file) end, 5000)",
    "assert_true(has_visible_diffview(), 'committed diffview should remain open after original jump')",
    "local actual_line = vim.api.nvim_win_get_cursor(0)[1]",
    "assert_true(actual_line == expected_line, 'committed jump cursor line ' .. actual_line .. ' should match focused diff line ' .. expected_line)",
    "wait_for_normal_editor_options()",
  })

  local cmd = child_nvim_luafile_command(worktree, script)
  local out = vim.fn.systemlist(cmd)
  assert_true(vim.v.shell_error == 0, table.concat(out, "\n"))
end

return {
  test_worktree_switch_keeps_lsp = test_worktree_switch_keeps_lsp,
  test_worktree_switch_hides_foreign_file = test_worktree_switch_hides_foreign_file,
  test_switch_from_workspace_folder_waits_on_no_git = test_switch_from_workspace_folder_waits_on_no_git,
  test_worktree_switch_notification_is_compact = test_worktree_switch_notification_is_compact,
  test_worktree_switch_restores_repository_jumplist = test_worktree_switch_restores_repository_jumplist,
  test_worktree_switch_leaves_old_tree_alone = test_worktree_switch_leaves_old_tree_alone,
  test_agent_terminal_lifecycle = test_agent_terminal_lifecycle,
  test_worktree_switch_hides_agent_terminal = test_worktree_switch_hides_agent_terminal,
  test_deleted_workspace_falls_back_to_master_worktree_from_lazy_key = test_deleted_workspace_falls_back_to_master_worktree_from_lazy_key,
  test_deleted_workspace_started_at_workspace_falls_back_to_master_worktree = test_deleted_workspace_started_at_workspace_falls_back_to_master_worktree,
  test_git_diff_previews = test_git_diff_previews,
  test_file_window_made_from_panel_tile_looks_like_editor = test_file_window_made_from_panel_tile_looks_like_editor,
  test_git_diff_repository_bar_from_workspace_root = test_git_diff_repository_bar_from_workspace_root,
  test_git_diff_workspace_opens_before_changes_are_read = test_git_diff_workspace_opens_before_changes_are_read,
  test_git_diff_repository_bar_spans_conflict_layout = test_git_diff_repository_bar_spans_conflict_layout,
  test_git_diff_separate_commit_and_push_from_workspace_root = test_git_diff_separate_commit_and_push_from_workspace_root,
  test_git_diff_refresh_preserves_directory_folds = test_git_diff_refresh_preserves_directory_folds,
  test_git_diff_original_file_jump_starts_go_runtime = test_git_diff_original_file_jump_starts_go_runtime,
}
