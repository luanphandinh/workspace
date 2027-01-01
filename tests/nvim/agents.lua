-- Agents smoke tests, loaded by tests/nvim-smoke-test.lua with the shared helpers.
local H = ...
local uv = H.uv
local terminal_io = H.terminal_io
local agent_socket = H.agent_socket
local temp_root = H.temp_root
local agent_cli_commands = H.agent_cli_commands
local fail = H.fail
local assert_true = H.assert_true
local realpath = H.realpath
local require_command = H.require_command
local run = H.run
local write = H.write
local child_nvim_luafile_command = H.child_nvim_luafile_command
local write_executable = H.write_executable
local wait_until = H.wait_until
local read_lines = H.read_lines
local read_log = H.read_log
local visible_agent_window_count = H.visible_agent_window_count
local assert_agent_float = H.assert_agent_float
local close_agent_terminals = H.close_agent_terminals
local invoke_map = H.invoke_map
local agent_bufnr = H.agent_bufnr
local plugin_loaded = H.plugin_loaded
local worktree_test_api = H.worktree_test_api
local open_agent_test_shell = H.open_agent_test_shell

local function is_macos_ci_workspace()
  return vim.env.IS_CI_WORKSPACE == "1" and uv.os_uname().sysname == "Darwin"
end

vim.notify = function(message, level)
  if level and level >= vim.log.levels.WARN then
    io.stderr:write(tostring(message) .. "\n")
  end
end

local function log_has_prefix(path, prefix)
  for _, line in ipairs(read_log(path)) do
    if line:sub(1, #prefix) == prefix then
      return true
    end
  end
  return false
end

local function ensure_lazy_key_ready(lhs, plugin, mode)
  mode = mode or "n"
  if plugin_loaded(plugin) then
    return
  end
  local lazy_map = vim.fn.maparg(lhs, mode, false, true)
  assert_true(type(lazy_map) == "table" and type(lazy_map.callback) == "function", lhs .. " is not a lazy callback mapping")
  local lazy_callback = lazy_map.callback
  lazy_callback()
  wait_until(plugin .. " lazy load", function()
    return plugin_loaded(plugin)
  end, 3000)
  wait_until(lhs .. " real callback", function()
    local map = vim.fn.maparg(lhs, mode, false, true)
    return type(map) == "table" and type(map.callback) == "function" and map.callback ~= lazy_callback
  end, 3000)
end

local function invoke_lazy_map(lhs, plugin, mode)
  ensure_lazy_key_ready(lhs, plugin, mode)
  invoke_map(lhs, mode)
end

local function start_agent_fixture(buffers, name, cwd, title)
  local buf = vim.api.nvim_create_buf(false, true)
  buffers[#buffers + 1] = buf
  local command = "exec sleep 30"
  if title then
    command = "printf '\\033]2;%s\\007' " .. vim.fn.shellescape(title) .. "; " .. command
  end
  local ok, err = require("luanphan.agents.tmux").launch(buf, { "sh", "-c", command }, {
    kind = name,
    cwd = cwd,
    workspace = require("luanphan.plugins.worktree").agent_workspace(cwd),
    label = name,
  }, 80, 24)
  assert_true(ok, "failed to start agent fixture: " .. tostring(err))
  return buf
end

local function close_agent_fixtures(buffers)
  for _, buf in ipairs(buffers) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(terminal_io.stop, buf)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
end

local function test_active_agent_discovery(repo, worktree)
  local api = worktree_test_api()
  local original_buf = vim.api.nvim_get_current_buf()
  local original_cwd = vim.fn.getcwd()
  local buffers = {}
  local agents_module
  local original_focus

  local ok, err = xpcall(function()
    -- The panel adopts running panes once, on first use; do that before the fixtures start, as the
    -- panel itself does before it launches, or it adopts them a second time.
    H.load_agent_plugins()
    require("luanphan.agents.main").instances()
    local repo_codex_buf = start_agent_fixture(buffers, "codex", repo, "Review example parser")
    local worktree_codex_buf = start_agent_fixture(buffers, "codex", worktree, "Fix test failures")
    local worktree_cursor_buf = start_agent_fixture(buffers, "cursor", worktree)
    vim.b[repo_codex_buf].luanphan_view_last_used = 3
    vim.b[worktree_codex_buf].luanphan_view_last_used = 2
    vim.b[worktree_cursor_buf].luanphan_view_last_used = 1
    wait_until("agent terminal titles", function()
      return vim.b[repo_codex_buf].term_title == "Review example parser"
        and vim.b[worktree_codex_buf].term_title == "Fix test failures"
    end, 3000)

    local function live_agents()
      local instances = require("luanphan.agents.main").instances()
      assert_true(#instances == 3, "agent session discovery returned " .. #instances .. " instances, want 3: "
        .. vim.inspect(vim.tbl_map(function(i) return { i.kind or i.name, i.workspace, i.bufnr } end, instances)))
      local by_buffer = {}
      for _, instance in ipairs(instances) do
        by_buffer[instance.bufnr] = instance
      end
      return by_buffer
    end

    local instances = live_agents()
    local codex, peer, cursor = instances[repo_codex_buf], instances[worktree_codex_buf], instances[worktree_cursor_buf]
    assert_true(codex and codex.workspace == realpath(repo), "Codex session has the wrong workspace")
    assert_true(peer and peer.workspace == realpath(worktree), "worktree session has the wrong workspace")
    assert_true(codex.label == "Review example parser", "agent sessions ignored the terminal title")
    assert_true(cursor and cursor.label == "cursor", "untitled agent did not retain its fallback label")
    vim.b[repo_codex_buf].term_title = "Renamed parser review"
    assert_true(live_agents()[repo_codex_buf].label == "Renamed parser review", "agent session kept a stale title")

    agents_module = require("luanphan.agents.main")
    original_focus = agents_module.focus
    local focused = nil
    agents_module.focus = function(name)
      focused = name
      return true
    end
    api.activate_agent({ kind = "codex", path = original_cwd })
    assert_true(focused == "codex", "agent selection did not focus its terminal")
  end, debug.traceback)

  if agents_module and original_focus then
    agents_module.focus = original_focus
  end
  close_agent_fixtures(buffers)
  if vim.api.nvim_buf_is_valid(original_buf) then
    pcall(vim.api.nvim_set_current_buf, original_buf)
  end
  vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
  assert_true(ok, tostring(err))
end

local function test_agent_switch_replaces_visible_repo_buffer(repo, worktree)
  local api = worktree_test_api()
  local original_cwd = vim.fn.getcwd()
  local original_buf = vim.api.nvim_get_current_buf()
  local agents = require("luanphan.agents.main")
  local original_focus = agents.focus
  local buffers = {}
  local panel = agents.container

  local function window_for_buffer(bufnr)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(win) == bufnr then
        return win
      end
    end
    return nil
  end

  local ok, err = xpcall(function()
    vim.cmd("cd " .. vim.fn.fnameescape(repo))
    local old_buf = start_agent_fixture(buffers, "codex", repo)
    local target_buf = start_agent_fixture(buffers, "cursor", worktree)
    vim.b[old_buf].luanphan_view_last_used = 1
    vim.b[target_buf].luanphan_view_last_used = 2

    panel:open_float(panel.opts.layout(), old_buf, true)
    assert_true(window_for_buffer(old_buf) ~= nil, "old repository agent fixture is not visible")

    agents.focus = function(name, bufnr)
      assert_true(name == "cursor", "agent switch focused the wrong agent type")
      assert_true(bufnr == target_buf, "agent switch did not focus the selected workspace terminal")
      if not window_for_buffer(target_buf) then
        panel:open_float(panel.opts.layout(), target_buf, true)
      end
      return true
    end

    api.activate_agent({ kind = "cursor", path = worktree, bufnr = target_buf })
    assert_true(realpath(vim.fn.getcwd()) == realpath(worktree), "agent switch did not change repositories")
    assert_true(window_for_buffer(old_buf) == nil, "old repository agent window remained visible")
    assert_true(window_for_buffer(target_buf) ~= nil, "selected repository agent window was not focused")
    assert_true(visible_agent_window_count() == 1, "agent switch left multiple agent windows visible")

    api.switch_to(repo, "worktree")
    assert_true(realpath(vim.fn.getcwd()) == realpath(repo), "workspace switch did not return to the repository")
    assert_true(window_for_buffer(target_buf) == nil, "previous workspace agent remained visible")
    assert_true(visible_agent_window_count() == 0, "workspace switch kept an agent from another cwd visible")
  end, debug.traceback)

  agents.focus = original_focus
  close_agent_fixtures(buffers)
  if vim.api.nvim_buf_is_valid(original_buf) then
    pcall(vim.api.nvim_set_current_buf, original_buf)
  end
  if vim.fn.isdirectory(original_cwd) == 1 then
    vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
  end
  assert_true(ok, tostring(err))
end

local function test_default_agent_setting()
  local agents = require("luanphan.agents.main")
  local container = require("luanphan.view_container")
  local original_file = vim.g.luanphan_default_agent_file
  local original_select = container.select
  local original_open = agents.open
  local setting_file = temp_root .. "/default-agent"
  vim.g.luanphan_default_agent_file = setting_file
  vim.fn.delete(setting_file)
  close_agent_terminals()

  local ok, err = xpcall(function()
    assert_true(agents.default_agent() == "codex", "missing default-agent setting did not fall back to Codex")

    local selected = false
    container.select = function(title, choices, on_select)
      assert_true(title == "Default Agent", "default-agent picker has the wrong title")
      assert_true(#choices == 4, "default-agent picker did not list every agent")
      assert_true(choices[1].id == "codex", "default-agent picker did not list Codex first")
      assert_true(choices[2].id == "cursor", "default-agent picker omitted Cursor")
      assert_true(choices[3].id == "claude", "default-agent picker omitted Claude")
      assert_true(choices[4].id == "grok", "default-agent picker omitted Grok")
      assert_true(choices[1].display == "codex (current)", "default-agent picker did not mark the current agent")
      selected = true
      on_select(choices[2])
    end

    H.load_agent_plugins()
    local map = vim.fn.maparg("<leader>sad", "n", false, true)
    assert_true(type(map) == "table" and type(map.callback) == "function", "<leader>sad is missing its picker")
    assert_true(map.desc == "Default agent", "<leader>sad has the wrong description")
    map.callback()
    assert_true(selected, "<leader>sad did not open the default-agent picker")
    assert_true(agents.default_agent() == "cursor", "selected default agent was not persisted")
    assert_true(read_lines(setting_file)[1] == "cursor", "default-agent setting file has the wrong value")
    assert_true(vim.fn.maparg("<leader>sa", "n") == "", "<leader>sa still shadows the agent settings group")
    assert_true(vim.fn.maparg("<leader>sap", "n") == "", "old agent position shortcut is still mapped")

    local opened
    agents.open = function(name, bufnr)
      opened = { name = name, bufnr = bufnr }
      return true
    end
    agents.toggle()
    assert_true(opened and opened.name == "cursor", "empty workspace did not launch the default agent")
    assert_true(opened.bufnr == nil, "empty workspace unexpectedly reused an agent buffer")

    write(setting_file, { "unknown" })
    assert_true(agents.default_agent() == "codex", "invalid default-agent setting did not fall back to Codex")
  end, debug.traceback)

  agents.open = original_open
  container.select = original_select
  vim.g.luanphan_default_agent_file = original_file
  vim.fn.delete(setting_file)
  assert_true(ok, tostring(err))
end

local function test_filetype_refire_uses_target_buffer()
  local api = worktree_test_api()
  local original_cwd = vim.fn.getcwd()
  local original_buf = vim.api.nvim_get_current_buf()
  local fixture = temp_root .. "/filetype-context"
  local markdown_path = fixture .. "/context.md"
  local other_path = fixture .. "/other.txt"
  write(markdown_path, { "# Context" })
  write(other_path, { "other" })
  vim.cmd("cd " .. vim.fn.fnameescape(fixture))
  vim.cmd("edit " .. vim.fn.fnameescape(markdown_path))
  local markdown_buf = vim.api.nvim_get_current_buf()
  vim.cmd("edit " .. vim.fn.fnameescape(other_path))
  local other_buf = vim.api.nvim_get_current_buf()
  local group = vim.api.nvim_create_augroup("SmokeFileTypeBufferContext", { clear = true })
  local callback_buf = nil

  local ok, err = xpcall(function()
    vim.bo[markdown_buf].filetype = "markdown"
    vim.api.nvim_create_autocmd("FileType", {
      group = group,
      pattern = "markdown",
      callback = function(args)
        if args.buf == markdown_buf then
          callback_buf = vim.api.nvim_get_current_buf()
        end
      end,
    })

    api.refire_filetype_all()
    assert_true(callback_buf == markdown_buf, "FileType ran outside its target buffer context")
  end, debug.traceback)

  pcall(vim.api.nvim_del_augroup_by_id, group)
  if vim.api.nvim_buf_is_valid(original_buf) then
    pcall(vim.api.nvim_set_current_buf, original_buf)
  end
  if vim.fn.isdirectory(original_cwd) == 1 then
    vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
  end
  for _, buf in ipairs({ markdown_buf, other_buf }) do
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end
  assert_true(ok, err)
end

local function test_agent_cli_commands_available()
  for _, item in ipairs(agent_cli_commands) do
    if not (item.optional_in_macos_ci and is_macos_ci_workspace()) then
      require_command(item.command, { item.command, "--version" })
    end
  end
end

local function test_neovide_command_v_pastes_text_without_image_probe()
  local original_neovide = vim.g.neovide
  local original_getreg = vim.fn.getreg
  local original_paste = vim.api.nvim_paste
  local remote = require("luanphan.remote_tunnel")
  local original_clipboard_paste = remote.paste_clipboard_item
  local pasted

  local ok, err = xpcall(function()
    vim.g.neovide = true
    vim.api.nvim_exec_autocmds("UIEnter", {})
    remote.paste_clipboard_item = function()
      fail("Cmd+V attempted a tunnel clipboard request")
    end
    vim.fn.getreg = function(register)
      assert_true(register == "+", "Cmd+V read the wrong clipboard register")
      return "clipboard text"
    end
    vim.api.nvim_paste = function(text, crlf, phase)
      pasted = { text = text, crlf = crlf, phase = phase }
      return true
    end

    local mapping = vim.fn.maparg("<D-v>", "n", false, true)
    assert_true(type(mapping.callback) == "function", "Cmd+V mapping is missing")
    mapping.callback()
    assert_true(pasted and pasted.text == "clipboard text", "Cmd+V did not paste clipboard text")
    assert_true(pasted.crlf == true and pasted.phase == -1, "Cmd+V used unexpected paste semantics")
  end, debug.traceback)

  vim.g.neovide = original_neovide
  vim.fn.getreg = original_getreg
  vim.api.nvim_paste = original_paste
  remote.paste_clipboard_item = original_clipboard_paste
  assert_true(ok, err)
end

local function test_remote_clipboard_references()
  local remote = require("luanphan.remote_tunnel")
  local image, image_kind, image_path = remote.clipboard_reference("image\t/tmp/clipboard.png\n")
  assert_true(image == "[Image: /tmp/clipboard.png] ", "remote image reference is malformed")
  assert_true(image_kind == "image" and image_path == "/tmp/clipboard.png", "remote image metadata is malformed")

  local path, path_kind, remote_path = remote.clipboard_reference("directory\t/tmp/example directory\r\n")
  assert_true(path == "/tmp/example directory ", "remote directory reference is malformed")
  assert_true(path_kind == "directory" and remote_path == "/tmp/example directory", "remote path metadata is malformed")
  assert_true(remote.clipboard_reference("unknown\t/tmp/item\n") == nil, "unknown clipboard kind was accepted")
end

local function test_terminal_reference_links()
  local root = temp_root .. "/terminal-references"
  local first_path = root .. "/example-repo/main.go"
  local second_path = root .. "/example-repo/other.go"
  write(first_path, { "package main" })
  write(second_path, { "package main" })

  local buf = vim.api.nvim_create_buf(false, true)
  local references = require("luanphan.terminal_references")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "line example-repo/main.go:7 plain example-repo/other.go labelled @example-repo/main.go:L11 missing.go:2 https://example.com/docs?q=1#part.",
  })
  local original_neovide = vim.g.neovide
  vim.g.neovide = true
  references.attach(buf, root)
  local previous_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_buf(0, buf)

  local click_map = vim.fn.maparg("<M-LeftMouse>", "n", false, true)
  local command_click_map = vim.fn.maparg("<D-LeftMouse>", "n", false, true)
  local terminal_click_map = vim.fn.maparg("<M-LeftMouse>", "t", false, true)
  assert_true(
    type(click_map) == "table" and type(click_map.callback) == "function",
    "terminal reference normal-mode click mapping is missing"
  )
  assert_true(
    type(terminal_click_map) == "table" and type(terminal_click_map.callback) == "function",
    "terminal reference terminal-mode click mapping is missing"
  )
  assert_true(
    type(command_click_map) == "table" and type(command_click_map.callback) == "function",
    "terminal reference command-click mapping is missing"
  )

  local clicked_target = nil
  local clicked_url = nil
  local original_open = references.open
  local original_open_url = references.open_url
  local original_getmousepos = vim.fn.getmousepos
  references.open = function(path, line, column)
    clicked_target = { path = path, line = line, column = column }
    return true
  end
  vim.fn.getmousepos = function()
    return {
      winid = vim.api.nvim_get_current_win(),
      line = 1,
      column = assert((vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""):find("example%-repo")),
    }
  end
  local click_result = click_map.callback()
  vim.wait(50, function()
    return clicked_target ~= nil
  end)
  assert_true(click_result == "<Ignore>", "terminal reference click was not consumed")
  assert_true(clicked_target and clicked_target.path == first_path, "terminal reference click opened the wrong file")
  assert_true(clicked_target.line == 7 and clicked_target.column == 1, "terminal reference click lost its position")

  clicked_target = nil
  vim.fn.getmousepos = function()
    return {
      winid = vim.api.nvim_get_current_win(),
      line = 1,
      column = assert((vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""):find("plain")) + 6,
    }
  end
  assert_true(click_map.callback() == "<Ignore>", "plain terminal file reference was not consumed")
  vim.wait(50, function()
    return clicked_target ~= nil
  end)
  assert_true(clicked_target and clicked_target.path == second_path, "plain terminal file reference opened the wrong file")
  assert_true(clicked_target.line == 1 and clicked_target.column == 1, "plain terminal file reference lost its position")

  -- A path that ends a sentence opens without its full stop.
  vim.api.nvim_buf_set_lines(buf, 1, -1, false, { "Moved it into example-repo/other.go. Done." })
  clicked_target = nil
  vim.fn.getmousepos = function()
    return { winid = vim.api.nvim_get_current_win(), line = 2, column = 20 }
  end
  assert_true(click_map.callback() == "<Ignore>", "a file reference that ends a sentence was not consumed")
  vim.wait(50, function()
    return clicked_target ~= nil
  end)
  assert_true(clicked_target and clicked_target.path == second_path, "a file reference that ends a sentence opened the wrong file")
  vim.api.nvim_buf_set_lines(buf, 1, -1, false, {})

  -- A path given from inside one folder of the working folder opens; one that several folders
  -- hold asks which. Folders past the first ten by name, and deeper ones, are not looked in.
  write(root .. "/example-repo/internal/only.go", { "package internal" })
  write(root .. "/example-repo/internal/both.go", { "package internal" })
  write(root .. "/example-service/internal/both.go", { "package internal" })
  write(root .. "/example-repo/nested/deep/far.go", { "package deep" })
  for index = 1, 8 do write(root .. "/m-folder-" .. index .. "/keep.txt", { "" }) end
  write(root .. "/z-folder/late.go", { "package late" })
  vim.api.nvim_buf_set_lines(buf, 1, -1, false, { "see internal/only.go:4 and internal/both.go:9 not deep/far.go or late.go" })
  local function click_on(text)
    clicked_target = nil
    local column = assert(vim.api.nvim_buf_get_lines(buf, 1, 2, false)[1]:find(text, 1, true)) + 2
    vim.fn.getmousepos = function() return { winid = vim.api.nvim_get_current_win(), line = 2, column = column } end
    return click_map.callback()
  end
  local view_container = require("luanphan.view_container")
  local original_select, offered = view_container.select, nil
  view_container.select = function(_, items, choose)
    offered = vim.tbl_map(function(item) return item.label end, items)
    choose(items[2])
  end
  assert_true(click_on("internal/only.go") == "<Ignore>", "a path inside one folder was not consumed")
  vim.wait(50, function() return clicked_target ~= nil end)
  assert_true(clicked_target and clicked_target.path == root .. "/example-repo/internal/only.go" and clicked_target.line == 4
    and offered == nil, "a path inside one folder did not open at its line")
  assert_true(click_on("internal/both.go") == "<Ignore>", "a path inside two folders was not consumed")
  vim.wait(50, function() return clicked_target ~= nil end)
  assert_true(vim.deep_equal(offered, { "example-repo/internal/both.go", "example-service/internal/both.go" }),
    "a path inside two folders did not offer both: " .. vim.inspect(offered))
  assert_true(clicked_target and clicked_target.path == root .. "/example-service/internal/both.go" and clicked_target.line == 9,
    "the picked file did not open at its line")
  assert_true(click_on("deep/far.go") ~= "<Ignore>", "a path two folders down was opened")
  assert_true(click_on("late.go") ~= "<Ignore>", "a folder past the first ten was looked in")
  view_container.select = original_select
  vim.api.nvim_buf_set_lines(buf, 1, -1, false, {})

  clicked_target = nil
  vim.fn.getmousepos = function()
    return {
      winid = vim.api.nvim_get_current_win(),
      line = 1,
      column = assert((vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""):find("@example%-repo")),
    }
  end
  assert_true(click_map.callback() == "<Ignore>", "L-prefixed terminal reference was not consumed")
  vim.wait(50, function()
    return clicked_target ~= nil
  end)
  assert_true(clicked_target and clicked_target.path == first_path, "L-prefixed terminal reference opened the wrong file")
  assert_true(clicked_target.line == 11 and clicked_target.column == 1, "L-prefixed terminal reference lost its position")

  vim.g.neovide = false
  references.open_url = function(url)
    clicked_url = url
    return true
  end
  vim.fn.getmousepos = function()
    return {
      winid = vim.api.nvim_get_current_win(),
      line = 1,
      column = assert((vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""):find("https://", 1, true)),
    }
  end
  assert_true(click_map.callback() == "<Ignore>", "terminal URL click was not consumed")
  vim.wait(50, function()
    return clicked_url ~= nil
  end)
  assert_true(clicked_url == "https://example.com/docs?q=1#part", "terminal URL click opened the wrong URL")

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "https://google.com",
    "workspace %",
  })
  clicked_url = nil
  vim.fn.getmousepos = function()
    return { winid = vim.api.nvim_get_current_win(), line = 1, column = 1 }
  end
  assert_true(click_map.callback() == "<Ignore>", "URL before a shell prompt was not consumed")
  vim.wait(50, function()
    return clicked_url ~= nil
  end)
  assert_true(clicked_url == "https://google.com", "shell prompt was appended to URL: " .. tostring(clicked_url))

  local reference_win = vim.api.nvim_get_current_win()
  local narrow_win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 10,
    height = 6,
    style = "minimal",
  })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "https://go",
    "ogle.com",
    "workspace",
    "%",
  })
  clicked_url = nil
  vim.fn.getmousepos = function()
    return { winid = narrow_win, line = 1, column = 1 }
  end
  assert_true(click_map.callback() == "<Ignore>", "narrow wrapped URL was not consumed")
  vim.wait(50, function()
    return clicked_url ~= nil
  end)
  assert_true(clicked_url == "https://google.com", "narrow prompt was appended to URL: " .. tostring(clicked_url))

  vim.api.nvim_win_set_width(narrow_win, 20)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "wrapped https://exam",
    "ple.com/a/very/long/",
    "path/to/resource?query=value&other=yes#part.   ",
  })
  clicked_url = nil
  vim.fn.getmousepos = function()
    return { winid = narrow_win, line = 1, column = 9 }
  end
  assert_true(click_map.callback() == "<Ignore>", "wrapped URL first line was not consumed")
  vim.wait(50, function()
    return clicked_url ~= nil
  end)
  assert_true(
    clicked_url == "https://example.com/a/very/long/path/to/resource?query=value&other=yes#part",
    "wrapped URL first line opened the wrong URL: " .. tostring(clicked_url)
  )

  clicked_url = nil
  vim.fn.getmousepos = function()
    return { winid = narrow_win, line = 2, column = 4 }
  end
  assert_true(click_map.callback() == "<Ignore>", "wrapped URL continuation was not consumed")
  vim.wait(50, function()
    return clicked_url ~= nil
  end)
  assert_true(
    clicked_url == "https://example.com/a/very/long/path/to/resource?query=value&other=yes#part",
    "wrapped URL continuation opened the wrong URL: " .. tostring(clicked_url)
  )

  vim.api.nvim_win_set_width(narrow_win, 70)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "apply (https://example.invalid/access?payload=%7B%22auth_typ",
    "    e%22%3A%22person%22%2C%22role%22%3A%22tester%22%7D). See details.",
  })
  assert_true(
    vim.fn.strdisplaywidth(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]) < vim.api.nvim_win_get_width(narrow_win),
    "hard-wrapped URL fixture unexpectedly fills the window"
  )
  local click_remote = require("luanphan.remote_tunnel")
  local original_click_remote_enabled = click_remote.enabled
  local original_click_ui_open = vim.ui.open
  click_remote.enabled = function()
    return false
  end
  vim.ui.open = function(url)
    clicked_url = url
    return true
  end
  references.open_url = original_open_url
  vim.g.neovide = true
  clicked_url = nil
  vim.fn.getmousepos = function()
    return { winid = narrow_win, line = 2, column = 8 }
  end
  assert_true(command_click_map.callback() == "<Ignore>", "hard-wrapped command-click URL was not consumed")
  vim.wait(50, function()
    return clicked_url ~= nil
  end)
  assert_true(
    clicked_url == "https://example.invalid/access?payload=%7B%22auth_type%22%3A%22person%22%2C%22role%22%3A%22tester%22%7D",
    "hard-wrapped command-click opened the wrong URL: " .. tostring(clicked_url)
  )
  assert_true(not clicked_url:find("%s"), "hard-wrapped command-click URL contains whitespace")

  local wrapped_paths = {
    { lines = { "See tracker (example-repo/    ", "    other.go). See details." },
      columns = { 14, 5 }, line = 1, column = 1 },
    { lines = { "Trace (example-", "  repo/    ", "  other.go:L7:2)." },
      columns = { 8, 3, 3 }, line = 7, column = 2 },
  }
  for _, example in ipairs(wrapped_paths) do
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, example.lines)
    for row, col in ipairs(example.columns) do
      clicked_target = nil
      vim.api.nvim_win_set_buf(reference_win, previous_buf)
      vim.api.nvim_set_current_win(reference_win)
      vim.fn.getmousepos = function() return { winid = narrow_win, line = row, column = col } end
      local mapping = vim.fn.maparg("<D-LeftMouse>", "n", false, true)
      assert_true(mapping.callback and mapping.callback() == "<Ignore>", "wrapped path in an unfocused pane was not consumed")
      vim.wait(50, function() return clicked_target ~= nil end)
      assert_true(clicked_target and clicked_target.path == second_path and clicked_target.line == example.line
        and clicked_target.column == example.column, "wrapped path opened the wrong file or position")
    end
  end
  vim.api.nvim_win_set_buf(reference_win, buf)
  vim.g.neovide = false
  click_remote.enabled = original_click_remote_enabled
  vim.ui.open = original_click_ui_open
  vim.api.nvim_win_close(narrow_win, true)
  vim.api.nvim_set_current_win(reference_win)
  references.open = original_open
  references.open_url = original_open_url

  local remote = require("luanphan.remote_tunnel")
  local original_remote_enabled = remote.enabled
  local original_ui_open = vim.ui.open
  remote.enabled = function()
    return false
  end
  vim.ui.open = function(url)
    clicked_url = url
    return true
  end
  clicked_url = nil
  assert_true(references.open_url("https://example.com/from-terminal"), "terminal URL did not open locally")
  assert_true(clicked_url == "https://example.com/from-terminal", "terminal URL used the wrong local opener")
  remote.enabled = original_remote_enabled
  vim.ui.open = original_ui_open

  vim.fn.getmousepos = function()
    return { winid = vim.api.nvim_get_current_win(), line = 1, column = 1 }
  end
  local plain_click_result = click_map.callback()
  vim.fn.getmousepos = original_getmousepos
  assert_true(plain_click_result == "<M-LeftMouse>", "plain terminal click was not passed through")

  -- Links with a label, as a pane's output carries them: cut anywhere between two reads, ended by
  -- either terminator, colored inside, and one label wrapped over two rows.
  local output = "see \27]8;;https://example.com/first?a=1\27\\\27[4mFirst Label\27[24m\27]8;;\27\\ and "
    .. "\27]8;id=x;https://example.com/second\7Second\27]8;;\7 then \27]8;;https://example.com/long\27\\Long label that\27]8;;\27\\\r\n"
    .. "\27]8;;https://example.com/long\27\\wraps here\27]8;;\27\\ end \27]8;;file:///etc/hosts\27\\Local\27]8;;\27\\"
  local link_bufs = {}
  for size = 1, 40, 3 do
    local link_buf = vim.api.nvim_create_buf(false, true)
    link_bufs[#link_bufs + 1] = link_buf
    vim.api.nvim_buf_set_lines(link_buf, 0, -1, false, {
      "see First Label and Second then Long label that",
      "wraps here end Local",
    })
    references.attach(link_buf, root)
    vim.api.nvim_win_set_buf(0, link_buf)
    for from = 1, #output, size do
      references.record_links(link_buf, output:sub(from, from + size - 1))
    end
    local original_open_url = references.open_url
    local function click(line, column)
      local opened
      references.open_url = function(url) opened = url end
      vim.fn.getmousepos = function() return { winid = vim.api.nvim_get_current_win(), line = line, column = column } end
      local result = click_map.callback()
      if result == "<Ignore>" then vim.wait(1000, function() return opened ~= nil end) end
      vim.fn.getmousepos = original_getmousepos
      references.open_url = original_open_url
      return opened or result
    end
    for _, case in ipairs({
      { 1, 5, "https://example.com/first?a=1" }, { 1, 15, "https://example.com/first?a=1" },
      { 1, 2, "<M-LeftMouse>" }, { 1, 17, "<M-LeftMouse>" },
      { 1, 21, "https://example.com/second" }, { 1, 40, "https://example.com/long" },
      { 2, 3, "https://example.com/long" }, { 2, 13, "<M-LeftMouse>" }, { 2, 17, "<M-LeftMouse>" },
    }) do
      local got = click(case[1], case[2])
      assert_true(got == case[3], ("reads of %d bytes: a click at line %d column %d gave %s, not %s"):format(
        size, case[1], case[2], tostring(got), case[3]))
    end
  end
  vim.api.nvim_win_set_buf(0, buf)
  -- Entering a buffer schedules work for it: let that run before the buffers go.
  vim.wait(100)
  for _, link_buf in ipairs(link_bufs) do vim.api.nvim_buf_delete(link_buf, { force = true }) end

  for index = 1, 20 do
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "update-" .. index .. " example-repo/other.go:1:1",
    })
  end

  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "wrapped example-repo/",
    "  other.go:L1:1",
  })

  clicked_target = nil
  references.open = function(path, line, column)
    clicked_target = { path = path, line = line, column = column }
    return true
  end
  vim.fn.getmousepos = function()
    return { winid = vim.api.nvim_get_current_win(), line = 1, column = 9 }
  end
  assert_true(click_map.callback() == "<Ignore>", "wrapped reference first line was not consumed")
  vim.wait(50, function()
    return clicked_target ~= nil
  end)
  assert_true(clicked_target and clicked_target.path == second_path, "wrapped reference first line opened the wrong file")

  clicked_target = nil
  vim.fn.getmousepos = function()
    return { winid = vim.api.nvim_get_current_win(), line = 2, column = 3 }
  end
  assert_true(click_map.callback() == "<Ignore>", "wrapped reference second line was not consumed")
  vim.wait(50, function()
    return clicked_target ~= nil
  end)
  references.open = original_open
  vim.fn.getmousepos = original_getmousepos
  assert_true(clicked_target and clicked_target.path == second_path, "wrapped reference second line opened the wrong file")

  local toggle_map = vim.fn.maparg("<leader>sl", "n", false, true)
  assert_true(type(toggle_map) == "table" and type(toggle_map.callback) == "function", "terminal reference toggle is missing")
  toggle_map.callback()
  vim.fn.getmousepos = function()
    return { winid = vim.api.nvim_get_current_win(), line = 2, column = 3 }
  end
  assert_true(click_map.callback() == "<M-LeftMouse>", "disabled terminal reference click was consumed")
  vim.fn.getmousepos = original_getmousepos
  toggle_map.callback()
  vim.api.nvim_win_set_buf(0, previous_buf)
  vim.g.neovide = original_neovide

  vim.api.nvim_buf_delete(buf, { force = true })

  vim.cmd("tabnew")
  vim.cmd("edit " .. vim.fn.fnameescape(first_path))
  local editor_win = vim.api.nvim_get_current_win()
  local terminal_buf = vim.api.nvim_create_buf(false, true)
  local terminal_win = vim.api.nvim_open_win(terminal_buf, true, {
    relative = "editor",
    row = 1,
    col = 1,
    width = 20,
    height = 5,
    style = "minimal",
  })
  vim.fn.termopen({ "sh", "-c", "sleep 30" })
  vim.b[terminal_buf].luanphan_persist_term = true

  assert_true(references.open(second_path, 1, 1), "terminal reference did not open")
  assert_true(vim.api.nvim_get_current_win() == editor_win, "terminal reference did not focus the editor window")
  assert_true(realpath(vim.api.nvim_buf_get_name(0)) == realpath(second_path), "terminal reference replaced the wrong buffer")
  assert_true(not vim.api.nvim_win_is_valid(terminal_win), "terminal reference left its agent float open")
  assert_true(vim.api.nvim_buf_is_valid(terminal_buf), "terminal reference deleted the persistent agent buffer")

  local job = vim.fn.getbufvar(terminal_buf, "terminal_job_id")
  if type(job) == "number" and job > 0 then
    pcall(vim.fn.jobstop, job)
    pcall(vim.fn.jobwait, { job }, 1000)
  end
  pcall(vim.api.nvim_buf_delete, terminal_buf, { force = true })
  vim.cmd("tabclose!")
end

local function test_agent_terminal_reference_restores_view(repo)
  vim.cmd("cd " .. vim.fn.fnameescape(repo))
  local target_path = repo .. "/terminal-reference-target.txt"
  write(target_path, { "target" })
  vim.cmd("edit " .. vim.fn.fnameescape(target_path))
  local source_win = vim.api.nvim_get_current_win()

  local agents = require("luanphan.agents.main")
  open_agent_test_shell(agents)
  wait_until("agent terminal for reference view", function()
    return visible_agent_window_count() == 1
  end, 1000)

  local function assert_resize_restores_float(win, label)
    local width = vim.api.nvim_win_get_width(win)
    vim.api.nvim_win_set_config(win, { width = width - 1 })
    vim.api.nvim_exec_autocmds("VimResized", {})
    wait_until(label .. " restores its width", function()
      return vim.api.nvim_win_get_width(win) == width
    end, 1000)
  end

  local terminal_buf = vim.api.nvim_get_current_buf()
  local terminal_win = vim.api.nvim_get_current_win()
  assert_true(vim.api.nvim_win_get_config(terminal_win).zindex == 45, "agent terminal has the wrong float layer")
  assert_resize_restores_float(terminal_win, "new agent terminal")
  assert_true(not vim.wo[terminal_win].wrap, "agent terminal enabled editor line wrapping")
  assert_true(vim.b[terminal_buf].matchparen_timeout == 0, "agent terminal enabled matchparen scans")
  assert_true(vim.b[terminal_buf].matchparen_insert_timeout == 0, "agent terminal enabled insert matchparen scans")
  terminal_io.send(terminal_buf, "i=1; while [ $i -le 80 ]; do echo line-$i; i=$((i + 1)); done\n")
  wait_until("agent terminal scrollback", function()
    return vim.api.nvim_buf_line_count(terminal_buf) > 60
  end, 1000)
  local function top_line()
    local top = vim.fn.winsaveview().topline
    return vim.trim(vim.api.nvim_buf_get_lines(terminal_buf, top - 1, top, false)[1] or "")
  end
  terminal_io.send(terminal_buf, "printf '\\033[2J\\033[HVIEWPORT_PROMPT\\n'\n")
  local prompt_row
  wait_until("agent live prompt output", function()
    for row, line in ipairs(vim.api.nvim_buf_get_lines(terminal_buf, 0, -1, false)) do
      if line == "VIEWPORT_PROMPT" then
        prompt_row = row
        return true
      end
    end
  end, 3000)
  vim.fn.winrestview({ topline = prompt_row, lnum = prompt_row + 1, col = 0 })
  vim.wait(30)
  vim.cmd("stopinsert")
  vim.defer_fn(function() vim.api.nvim_input("<Esc>") end, 20)
  vim.api.nvim_feedkeys("i", "xt!", false)
  assert_true(agents.hide(), "could not hide the live agent")
  open_agent_test_shell(agents, terminal_buf)
  wait_until("agent prompt after input mode and reopening", function()
    return top_line() == "VIEWPORT_PROMPT"
  end, 3000)

  assert_true(agents.hide(), "could not hide the agent before background output")
  terminal_io.send(terminal_buf, "seq 1 70; printf '\\033[2J\\033[HVIEWPORT_HIDDEN_OUTPUT\\n'\n")
  wait_until("agent output while hidden", function()
    local lines = vim.api.nvim_buf_get_lines(terminal_buf, -30, -1, false)
    return vim.tbl_contains(lines, "VIEWPORT_HIDDEN_OUTPUT")
  end, 3000)
  open_agent_test_shell(agents, terminal_buf)
  wait_until("agent follows output received while hidden", function()
    local visible = vim.api.nvim_buf_get_lines(terminal_buf, vim.fn.line("w0") - 1, vim.fn.line("w$"), false)
    return vim.tbl_contains(visible, "VIEWPORT_HIDDEN_OUTPUT")
  end, 3000)
  terminal_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(terminal_win, { 10, 0 })
  vim.api.nvim_win_call(terminal_win, function()
    vim.cmd("normal! zt")
  end)
  local saved_view = vim.api.nvim_win_call(terminal_win, vim.fn.winsaveview)

  local references = require("luanphan.terminal_references")
  assert_true(references.open(target_path, 1, 1), "agent terminal reference did not open")
  local editor = require("luanphan.view_container.editor")
  assert_true(editor.window(terminal_win) == vim.api.nvim_get_current_win(), "reference did not open in an editor tile")
  agents.toggle()
  assert_true(not vim.api.nvim_win_is_valid(terminal_win), "toggling Agents left the terminal visible")
  assert_true(vim.api.nvim_get_current_win() == source_win, "toggling Agents did not restore the main editor")

  open_agent_test_shell(agents, terminal_buf)
  wait_until("agent terminal reopened with saved view", function()
    return visible_agent_window_count() == 1
  end, 1000)
  vim.wait(30)
  local reopened_win = vim.api.nvim_get_current_win()
  assert_true(vim.api.nvim_win_get_config(reopened_win).zindex == 45, "reopened agent terminal has the wrong float layer")
  assert_resize_restores_float(reopened_win, "reopened agent terminal")
  local restored_view = vim.api.nvim_win_call(reopened_win, vim.fn.winsaveview)
  assert_true(restored_view.lnum == saved_view.lnum, "agent terminal cursor returned to the end")
  assert_true(restored_view.topline == saved_view.topline, "agent terminal viewport returned to the end")

  vim.cmd("stopinsert")
  assert_true(editor.focus(reopened_win), "could not focus the reopened editor tile")
  vim.cmd.quit()
  close_agent_terminals()
  local target_buf = vim.fn.bufnr(target_path)
  if target_buf >= 0 and vim.api.nvim_buf_is_valid(target_buf) then
    pcall(vim.api.nvim_buf_delete, target_buf, { force = true })
  end
end

local function test_agent_keys_invoke_cli_commands()
  local shim_dir = temp_root .. "/agent-cli-shims"
  local log = temp_root .. "/agent-cli-invocations.log"
  vim.fn.mkdir(shim_dir, "p")
  write(log, {})

  for _, item in ipairs(agent_cli_commands) do
    write_executable(shim_dir .. "/" .. item.command, {
      "#!/bin/sh",
      "printf '%s|%s|%s\\n' \"$(basename \"$0\")\" \"$PWD\" \"$*\" >> \"$NVIM_AGENT_SMOKE_LOG\"",
      "sleep 30",
    })
  end

  local old_path = vim.env.PATH
  local old_log = vim.env.NVIM_AGENT_SMOKE_LOG
  local agents = require("luanphan.agents.main")
  local original_default_file = vim.g.luanphan_default_agent_file
  local original_grok_sessions = vim.g.luanphan_grok_sessions_dir
  local default_file = temp_root .. "/agent-cli-default"
  vim.env.PATH = shim_dir .. ":" .. old_path
  vim.env.NVIM_AGENT_SMOKE_LOG = log
  vim.g.luanphan_default_agent_file = default_file
  vim.g.luanphan_grok_sessions_dir = temp_root .. "/agent-cli-grok-sessions"
  vim.fn.delete(vim.g.luanphan_recent_paths_file)
  vim.fn.delete(default_file)
  local expected_recent_folder = vim.fn.getcwd()

  local ok, err = xpcall(function()
    local normal_map = vim.fn.maparg("<leader>a", "n", false, true)
    local visual_map = vim.fn.maparg("<leader>a", "x", false, true)
    local select_map = vim.fn.maparg("<leader>a", "s", false, true)
    assert_true(type(normal_map) == "table" and normal_map.desc == "Toggle agents", "<leader>a normal should toggle agents")
    assert_true(type(visual_map) == "table" and visual_map.desc == "Send to active agent", "<leader>a visual should send to the active agent")
    assert_true(type(select_map) == "table" and select_map.desc == "Send to active agent", "<leader>a select should send to the active agent")

    for _, lhs in ipairs({ "<leader>;", "<leader>ac", "<leader>af", "<leader>as", "<leader>xc", "<leader>xf", "<leader>xs", "<leader>cf" }) do
      assert_true(
        vim.fn.maparg(lhs, "n") == "" and vim.fn.maparg(lhs, "x") == "" and vim.fn.maparg(lhs, "s") == "",
        lhs .. " should be removed"
      )
    end

    for index, item in ipairs(agent_cli_commands) do
      assert_true(agents.set_default_agent(item.name), "could not select " .. item.name .. " as default agent")
      if index == 1 then
        invoke_lazy_map("<leader>a", "luanphan-codex-agent")
      else
        invoke_map("<leader>a")
      end
      wait_until(item.command .. " invocation", function()
        return log_has_prefix(log, item.command .. "|")
      end, 3000)
      assert_agent_float(vim.api.nvim_get_current_win(), item.command .. " terminal")
      close_agent_terminals()
      for _, saved in ipairs(agents.sessions.list()) do
        agents.sessions.forget(saved.kind, saved.thread_id)
      end
    end
    assert_true(plugin_loaded("luanphan-codex-agent"), "shared agent mapping did not lazy-load")
    local recent = require("luanphan.recent_paths").entries()
    assert_true(
      recent[1] and realpath(recent[1]) == realpath(expected_recent_folder),
      "<leader>a did not cache current folder"
    )
    local cursor_regular = false
    local plugin_args = "--plugin-dir " .. vim.fn.stdpath("config") .. "/lua/luanphan/agents/plugins/cursor"
    for _, line in ipairs(read_log(log)) do
      local command, _, args = line:match("^([^|]+)|([^|]*)|(.*)$")
      if command == "cursor-agent" and args == plugin_args then
        cursor_regular = true
      end
    end
    assert_true(cursor_regular, "Cursor agent did not start the regular native TUI")
  end, debug.traceback)

  vim.env.PATH = old_path
  vim.env.NVIM_AGENT_SMOKE_LOG = old_log
  vim.g.luanphan_default_agent_file = original_default_file
  vim.g.luanphan_grok_sessions_dir = original_grok_sessions
  vim.fn.delete(default_file)
  close_agent_terminals()
  assert_true(ok, tostring(err))
end

local function test_leader_a_sends_visual_selection_to_active_agent()
  local shim_dir = temp_root .. "/codex-send-shim"
  local invoke_log = temp_root .. "/codex-send-invocations.log"
  local file = temp_root .. "/codex-send-buffer.txt"
  vim.fn.mkdir(shim_dir, "p")
  write(invoke_log, {})
  write_executable(shim_dir .. "/mcodex", {
    "#!/bin/sh",
    "printf '%s|%s|%s\\n' \"$(basename \"$0\")\" \"$PWD\" \"$*\" >> \"$NVIM_AGENT_SMOKE_LOG\"",
    "sleep 30",
  })

  local old_cwd = vim.fn.getcwd()
  local old_path = vim.env.PATH
  local old_log = vim.env.NVIM_AGENT_SMOKE_LOG
  local original_default_file = vim.g.luanphan_default_agent_file
  local default_file = temp_root .. "/codex-send-default"
  vim.env.PATH = shim_dir .. ":" .. old_path
  vim.env.NVIM_AGENT_SMOKE_LOG = invoke_log
  vim.g.luanphan_default_agent_file = default_file
  write(default_file, { "codex" })

  local ok, err = xpcall(function()
    vim.cmd("cd " .. vim.fn.fnameescape(temp_root))
    write(file, {
      "selected payload line",
      "unselected payload line",
    })
    vim.cmd("edit " .. vim.fn.fnameescape(file))

    local normal_map = vim.fn.maparg("<leader>a", "n", false, true)
    local visual_map = vim.fn.maparg("<leader>a", "x", false, true)
    local select_map = vim.fn.maparg("<leader>a", "s", false, true)
    assert_true(type(normal_map) == "table" and normal_map.desc == "Toggle agents", "<leader>a normal should toggle agents")
    assert_true(type(visual_map) == "table" and visual_map.desc == "Send to active agent", "<leader>a visual should send to the active agent")
    assert_true(type(select_map) == "table" and select_map.desc == "Send to active agent", "<leader>a select should send to the active agent")
    assert_true(vim.fn.maparg("<leader>cc", "n") == "", "<leader>cc should be removed")
    assert_true(vim.fn.maparg("<leader>cs", "x") == "", "<leader>cs should be removed")

    vim.cmd("normal! ggV")
    ensure_lazy_key_ready("<leader>a", "luanphan-codex-agent", "x")
    vim.cmd("normal! ggV")
    invoke_map("<leader>a", "x")
    wait_until("codex invocation", function()
      return log_has_prefix(invoke_log, "mcodex|")
    end, 3000)

    wait_until("codex selection marker", function()
      local bufnr = agent_bufnr("codex")
      if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
        return false
      end
      local terminal_text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "")
      return terminal_text:find("codex-send-buffer.txt:1-1", 1, true) ~= nil
    end, 3000)
    assert_true(plugin_loaded("luanphan-codex-agent"), "codex agent did not lazy-load")

    -- Review notes go to the same agent: pasted into its prompt as one message.
    local notes = require("luanphan.review_notes")
    notes.clear()
    vim.cmd("stopinsert")
    vim.api.nvim_buf_call(vim.fn.bufnr(file), function() notes.add(2, 2, "tighten this line") end)
    assert_true(notes.send(), "review notes were not sent")
    wait_until("review notes in the agent", function()
      local bufnr = agent_bufnr("codex")
      local terminal_text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "")
      return terminal_text:find("tighten this line", 1, true) ~= nil
    end, 3000)

    -- From a terminal there is no file to point at: the selected text itself goes over.
    vim.cmd("stopinsert")
    vim.cmd("botright new")
    local term_buf = vim.api.nvim_get_current_buf()
    local chan = vim.api.nvim_open_term(term_buf, {})
    vim.api.nvim_chan_send(chan, "terminal picked line\r\nterminal skipped line\r\n")
    wait_until("terminal output", function()
      return vim.api.nvim_buf_get_lines(term_buf, 0, 1, false)[1] == "terminal picked line"
    end, 3000)
    vim.cmd("normal! ggV")
    invoke_map("<leader>a", "x")
    wait_until("terminal selection in the agent", function()
      local terminal_text = table.concat(vim.api.nvim_buf_get_lines(agent_bufnr("codex"), 0, -1, false), "")
      return terminal_text:find("terminal picked line", 1, true) ~= nil
    end, 3000)
    local terminal_text = table.concat(vim.api.nvim_buf_get_lines(agent_bufnr("codex"), 0, -1, false), "")
    assert_true(not terminal_text:find("terminal skipped line", 1, true), "unselected terminal line was sent")
    pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
  end, debug.traceback)

  vim.env.PATH = old_path
  vim.env.NVIM_AGENT_SMOKE_LOG = old_log
  vim.g.luanphan_default_agent_file = original_default_file
  vim.fn.delete(default_file)
  pcall(vim.cmd, "cd " .. vim.fn.fnameescape(old_cwd))
  close_agent_terminals()
  local file_buf = vim.fn.bufnr(file)
  if file_buf >= 0 and vim.api.nvim_buf_is_valid(file_buf) then
    pcall(vim.api.nvim_buf_delete, file_buf, { force = true })
  end
  assert_true(ok, tostring(err))
end

-- `backend` "herdr" runs the same restart on herdr-core, in its own hc session.
-- A fake of each agent's program under root/bin: it logs `<first arg>|<directory>|<id>` to
-- $TEST_AGENT_LOG, reports its session as the real one does, and runs until it is stopped. A new
-- session takes its id from $TEST_AGENT_THREAD.
local function write_fake_agent(root, agent, ids)
  if agent == "codex" then
    for _, id in ipairs(ids) do
      write(root .. "/codex/sessions/rollout-example-" .. id .. ".jsonl", {})
    end
    write_executable(root .. "/bin/mcodex", {
      "#!/bin/sh",
      'id="$2"',
      '[ "$id" != "-c" ] || id="$TEST_AGENT_THREAD"',
      'printf "%s|%s|%s\\n" "$1" "$(pwd -P)" "$2" >> "$TEST_AGENT_LOG"',
      'title="Example ${id##*-}"',
      'case "$*" in *project-name*) title="$title | $(basename "$PWD")";; esac',
      'printf "\\033]0;%.29s... | %s\\007" "$id" "$title"',
      "exec cat",
    })
  elseif agent == "claude" then
    write_executable(root .. "/bin/claude", {
      "#!/bin/sh",
      '[ "$1" = "--plugin-dir" ] || exit 1',
      'hook="$2/hooks/record-session"',
      "shift 2",
      'id="${2:-$TEST_AGENT_THREAD}"',
      'printf "%s|%s|%s\\n" "$1" "$(pwd -P)" "$2" >> "$TEST_AGENT_LOG"',
      -- As Claude: the session start hook runs on launch and on resume alike.
      [[printf '{"hook_event_name":"SessionStart","source":"startup","session_id":"%s"}\n' "$id" | "$hook"]],
      'printf "\\033]0;✳ Example %s\\007" "${id##*-}"',
      "exec cat",
    })
  elseif agent == "grok" then
    write_executable(root .. "/bin/grok", {
      "#!/bin/sh",
      'id="$2"',
      'printf "%s|%s|%s\\n" "$1" "$(pwd -P)" "$2" >> "$TEST_AGENT_LOG"',
      'model_dir="${GROK_HOME}/agent-host/sessions/$id"',
      'if [ "$1" = "--session-id" ]; then mkdir -p "$model_dir" && printf "%s\\n" "gemini-example" > "$model_dir/grok-session-model"; fi',
      'printf "\\033]0;Example %s\\007" "${id##*-}"',
      "while IFS= read -r phase; do",
      '  case "$phase" in',
      '    working|done|blocked|idle) printf "\\033]7501;state=%s:app=grok\\007" "$phase" ;;',
      '    model\\ *) mkdir -p "$model_dir" && printf "%s\\n" "${phase#model }" > "$model_dir/grok-session-model" && printf "\\033]7501;state=done:app=grok\\007" ;;',
      '  esac',
      "done",
    })
  else
    write_executable(root .. "/bin/cursor-agent", {
      "#!/bin/sh",
      '[ "$1" = "--plugin-dir" ] || exit 1',
      'hook="$2/hooks/record-session"',
      "shift 2",
      'id="${2:-$TEST_AGENT_THREAD}"',
      'printf "%s|%s|%s\\n" "$1" "$(pwd -P)" "$2" >> "$TEST_AGENT_LOG"',
      'printf "\\033]0;Example %s - ✅ Ready\\007" "${id##*-}"',
      -- As Cursor: the session start hook runs for a new session, not for a resumed one.
      [[[ "$1" = "--resume" ] || printf '{"hook_event_name":"sessionStart","conversation_id":"%s","model_id":"gemini-example"}\n' "$id" | "$hook" >/dev/null]],
      "while IFS= read -r phase; do",
      [[  case "$phase" in *clip-*) printf '%s\n' "$phase" >> "$TEST_AGENT_LOG.pasted" ;; esac]],
      [[  case "$phase" in submit) state="⏳ Working ..." ;; stop) state="✅ Ready" ;;]],
      -- A prompt after another model was picked.
      [[    model*) printf '{"hook_event_name":"beforeSubmitPrompt","conversation_id":"%s","model":"%s"}\n' "$id" "${phase#model }" | "$hook" >/dev/null ;;]],
      -- A prompt in another conversation, picked inside Cursor (/resume): no hook ran for the pick.
      [[    resume*) set -- $phase; printf '{"hook_event_name":"beforeSubmitPrompt","conversation_id":"%s","model":"%s"}\n' "$2" "$3" | "$hook" >/dev/null ;;]],
      "  esac",
      '  printf "\\033]0;Example %s - %s\\007" "${id##*-}" "$state"',
      "done",
    })
    -- The clipboard, as the Ctrl+V key of a Cursor pane reads it: a picture while the file is there.
    write_executable(root .. "/bin/osascript", {
      "#!/bin/sh",
      '[ -e "$TEST_AGENT_LOG.picture" ] || exit 1',
      'echo run >> "$TEST_AGENT_LOG.reads"',
      "sleep 0.2",
      [[for file; do :; done; printf '%s\n' "$file"]],
    })
  end
end

local function test_agent_sidebar_restore(repo, agent, backend)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if backend == "herdr" and vim.fn.executable(hc) ~= 1 then return end
  local hc_session = "sr" .. uv.os_getpid()
  local hc_env = { HC_SESSION = hc_session }
  local root = temp_root .. "/" .. agent .. "-sidebar" .. (backend == "herdr" and "-hc" or "")
  local first = "00000000-0001-4000-8000-000000000001"
  local second = "00000000-0002-4000-8000-000000000002"
  write_fake_agent(root, agent, { first, second })
  local script = root .. "/session.lua"
  local setup = {
    "local root = " .. string.format("%q", root),
    "local agent = " .. string.format("%q", agent),
    "local resume = " .. string.format("%q", agent == "codex" and "resume" or "--resume"),
    "local first, second = " .. string.format("%q, %q", first, second),
    "if vim.fn.filereadable(root .. '/ids') == 1 then local ids = vim.fn.readfile(root .. '/ids'); first, second = ids[1], ids[2] end",
    "vim.g.luanphan_codex_sessions_dir = root .. '/codex-state'",
    "vim.g.luanphan_cursor_sessions_dir = root .. '/cursor-state'",
    "vim.g.luanphan_claude_sessions_dir = root .. '/claude-state'",
    "vim.g.luanphan_grok_sessions_dir = root .. '/grok-state'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_default_agent_file = root .. '/default'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.env.CODEX_HOME = root .. '/codex'",
    "vim.env.CODEX_SQLITE_HOME = root .. '/codex'",
    "vim.env.GROK_HOME = root .. '/grok'",
    "vim.env.TEST_AGENT_LOG = root .. '/invocations'",
    "vim.env.PATH = root .. '/bin:' .. vim.env.PATH",
    "vim.o.columns = 160",
    "local agents = require('luanphan.agents.main')",
    "assert(agents.set_default_agent('codex'))",
  }
  local function run(lines)
    write(script, vim.list_extend(vim.list_slice(setup), lines))
    local env = backend == "herdr" and ("export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. hc_session
      .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc) .. "; ") or ""
    local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
    if vim.v.shell_error ~= 0 and backend == "herdr" then
      vim.system({ hc, "server", "stop" }, { env = hc_env }):wait()
    end
    assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  end
  -- Where the backend keeps each pane's thread id: a tmux pane option, or an hc label.
  local stored = backend == "herdr" and {
    "local hc, hc_env = vim.env.LUANPHAN_HC_BINARY, { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION }",
    "assert(vim.wait(5000, function()",
    "  local listing = vim.json.decode(vim.system({ hc, 'ls', '--json', '--label', 'luanphan-panel=agents' }, { text = true, env = hc_env }):wait().stdout)",
    "  local labels = ''",
    "  for _, item in ipairs(listing.terminals) do",
    "    labels = labels .. vim.system({ hc, 'get', item.address, '--json' }, { text = true, env = hc_env }):wait().stdout",
    "  end",
    "  return labels:find(first, 1, true) and labels:find(second, 1, true)",
    "end, 200), 'hc did not store both agent identities')",
  } or {
    "local socket = vim.env.LUANPHAN_AGENT_TMUX_SOCKET",
    "assert(vim.wait(3000, function()",
    "  local listing = vim.system({'tmux', '-S', socket, 'list-panes', '-a', '-F', '#{@luanphan-agent}'}, { text = true }):wait()",
    "  return listing.stdout:find(first, 1, true) and listing.stdout:find(second, 1, true)",
    "end), 'tmux did not store both agent identities')",
  }
  run(vim.list_extend({
    "local sessions = require('luanphan.agents.main').sessions",
    "local uuid = require('luanphan.view_container.uuid')",
    "local created = {}",
    "for _, id in ipairs({ first, second }) do",
    "  vim.env.TEST_AGENT_THREAD = id",
    "  local buf = assert(agents.new(agent))",
    "  if agent == 'grok' then",
    "    assert(vim.wait(3000, function()",
    "      return uuid.is_valid(vim.b[buf].luanphan_view_thread_id) and (vim.b[buf].term_title or ''):find('Example', 1, true)",
    "    end), 'missing generated grok session ID or title')",
    "    created[#created + 1] = vim.b[buf].luanphan_view_thread_id",
    "  else",
    "    assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_thread_id == id end), 'missing exact thread ID')",
    "  end",
    "end",
    "if agent == 'grok' then",
    "  first, second = created[1], created[2]",
    "  assert(first ~= second, 'two new grok panes reused the same session ID')",
    "  vim.fn.writefile({ first, second }, root .. '/ids')",
    "end",
    "assert(#sessions.list() == 2, 'both same-directory threads should be saved')",
  }, vim.list_extend(stored, { "os.exit(0)" })))
  run({
    "agents.toggle()",
    "assert(vim.b.luanphan_view_thread_id == second, 'reattach did not select the most recent running thread')",
    "assert(#require('luanphan.agents.main').sessions.instances(false) == 2, 'reattach lost a running pane')",
    "assert(#vim.fn.readfile(root .. '/invocations') == 2, 'reattach relaunched an existing thread')",
  })
  -- The backend goes away with every pane (a reboot): only the saved sessions are left.
  if backend == "herdr" then
    assert_true(vim.system({ hc, "server", "stop" }, { env = hc_env }):wait().code == 0, "could not stop the isolated hc core")
    local left = vim.system({ hc, "ls", "--json" }, { text = true, env = hc_env }):wait().stdout or ""
    assert_true(not left:find(first, 1, true) and not left:find(second, 1, true), "hc kept the terminals: " .. left)
  else
    assert_true(vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait().code == 0,
      "could not stop the isolated agent server")
  end
  run({
    "agents.toggle()",
    "local main = vim.api.nvim_get_current_win()",
    "local sidebar = assert(vim.w[main].luanphan_window_bar)",
    "local second_buf = vim.api.nvim_get_current_buf()",
    "assert(vim.b.luanphan_view_thread_id == second, 'did not resume the most recent thread')",
    "local rows = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(sidebar), 0, -1, false)",
    "local selected",
    "local expected_first_title = 'Example ' .. first:match('[^-]+$')",
    "for i, line in ipairs(rows) do",
    "  if vim.trim(line) == expected_first_title then selected = i end",
    "end",
    "assert(selected, 'saved thread was missing from the sidebar')",
    "vim.cmd.stopinsert()",
    "vim.api.nvim_set_current_win(sidebar)",
    "vim.api.nvim_win_set_cursor(sidebar, { selected, 0 })",
    "vim.fn.maparg('o', 'n', false, true).callback()",
    "assert(vim.b.luanphan_view_thread_id == first, 'wrong sidebar thread resumed')",
    -- Both threads were in one tab, so the second one stays on screen as a tile.
    "assert(require('luanphan.view_container').group_anchor(vim.api.nvim_get_current_win()) == main",
    "  and vim.fn.bufwinid(second_buf) == main and vim.w[main].luanphan_window_bar == sidebar,",
    "  'resuming a thread did not show it beside the other one of its tab')",
    "assert(vim.wait(3000, function()",
    "  return (vim.b.term_title or ''):find('Example', 1, true)",
    "end), 'missing agent title')",
    "assert(require('luanphan.view_container').tab_label(vim.api.nvim_get_current_buf()) == expected_first_title, 'unexpected agent tab label')",
    "if agent == 'grok' then",
    "  local send = require('luanphan.view_container.terminal').send",
    "  local buf = vim.api.nvim_get_current_buf()",
    "  send(buf, 'working\\n')",
    "  assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_status == 'working' end), 'Grok has no working status')",
    "  send(buf, 'done\\n')",
    "  assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_status == 'done' end), 'Grok has no done status')",
    "  send(buf, 'blocked\\n')",
    "  assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_status == 'blocked' end), 'Grok has no blocked status')",
    "  local galaxy = require('luanphan.agents.plugins.grok.grok').icon",
    "  assert(galaxy == '\u{f0e7b}', 'Grok did not use the galaxy icon')",
    "  local function grok_row_icons(pane)",
    "    local bar_buf = vim.api.nvim_win_get_buf(sidebar)",
    "    local width = vim.api.nvim_win_get_width(sidebar)",
    "    local label = require('luanphan.view_container').tab_label(pane)",
    "    local found = {}",
    "    for index, line in ipairs(vim.api.nvim_buf_get_lines(bar_buf, 0, -1, false)) do",
    "      if line:find(label, 1, true) then",
    "        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bar_buf, -1, { index - 1, 0 }, { index - 1, -1 }, { details = true })) do",
    "          if mark[4].virt_text then found[#found + 1] = (width - mark[4].virt_text_win_col) .. ':' .. mark[4].virt_text[1][1] end",
    "        end",
    "      end",
    "    end",
    "    table.sort(found)",
    "    return table.concat(found, ' ')",
    "  end",
    "  local function grok_shows(pane, expected, why)",
    "    assert(vim.wait(3000, function() return grok_row_icons(pane) == expected end), why .. ': ' .. grok_row_icons(pane))",
    "  end",
    "  grok_shows(buf, '2:! 4:\u{f0ae2} 6:' .. galaxy .. ' ', 'Grok did not show the Gemini maker icon')",
    "  send(buf, 'model claude-example\\n')",
    "  grok_shows(buf, '2:✓ 4:\u{ec82} 6:' .. galaxy .. ' ', 'Grok model sub-icon did not switch to Claude')",
    "  send(buf, 'model grok-example\\n')",
    "  grok_shows(buf, '2:✓ 4:' .. galaxy, 'Grok own model did not show its galaxy icon alone')",
    "  assert(grok_row_icons(second_buf):find('4:\u{f0ae2} 6:' .. galaxy .. ' ', 1, true), 'another Grok pane lost its model icon: ' .. grok_row_icons(second_buf))",
    "end",
    "if agent == 'cursor' then",
    "  local send = require('luanphan.view_container.terminal').send",
    "  local buf = vim.api.nvim_get_current_buf()",
    "  assert(vim.wait(3000, function() return vim.b.luanphan_view_status == 'idle' end), 'Cursor has no startup status')",
    "  send(buf, 'submit\\n')",
    "  assert(vim.wait(3000, function() return vim.b.luanphan_view_status == 'working' end), 'Cursor has no working status')",
    "  assert(vim.b[second_buf].luanphan_view_status == 'idle', 'another Cursor terminal was marked working')",
    "  send(buf, 'stop\\n')",
    "  assert(vim.wait(3000, function() return vim.b.luanphan_view_status == 'done' end), 'Cursor kept its working status')",
    -- Ctrl+V pastes the path of the clipboard's picture; with no picture there Cursor gets the key.
    "  if vim.fn.has('mac') == 1 and not require('luanphan.remote_tunnel').enabled() then",
    "    local terminal, sent = require('luanphan.view_container.terminal'), {}",
    "    terminal.send = function(target, bytes) sent[#sent + 1] = { target, bytes } return send(target, bytes) end",
    "    local log = vim.env.TEST_AGENT_LOG",
    "    vim.fn.writefile({}, log .. '.picture')",
    "    for _ = 1, 5 do vim.fn.maparg('<C-v>', 't', false, true).callback() end",
    "    assert(vim.wait(3000, function() return #sent == 1 end), 'Ctrl+V did not paste the picture')",
    "    vim.wait(400)",
    "    assert(#sent == 1 and #vim.fn.readfile(log .. '.reads') == 1, 'a held Ctrl+V pasted more than once')",
    "    local path = sent[1][2]:match('^\\27%[200~(/.*/cursor%-agent%-clipboard/clip%-%d+%.png) \\27%[201~$')",
    "    assert(path and sent[1][1] == buf, 'Ctrl+V did not paste the path of the picture: ' .. vim.inspect(sent))",
    "    send(buf, '\\n')",
    "    assert(vim.wait(3000, function()",
    "      return vim.fn.filereadable(log .. '.pasted') == 1 and vim.fn.readfile(log .. '.pasted')[1]:find(path, 1, true)",
    "    end), 'the path did not reach Cursor')",
    "    vim.fn.delete(log .. '.picture')",
    "    vim.fn.maparg('<C-v>', 't', false, true).callback()",
    "    assert(vim.wait(3000, function() return #sent == 2 end) and sent[2][2] == '\\22', 'without a picture Cursor did not get Ctrl+V')",
    "    send(buf, '\\n\\n')",
    "    terminal.send = send",
    "  end",
    -- The maker of a pane's model has its icon beside Cursor's own, in the pane's sidebar row.
    -- A pane's sidebar row, from the right edge: its status, the icon of its model's maker, then
    -- Cursor's own icon. With one of Cursor's own models, its icon has the maker's column.
    "  local cube = require('luanphan.agents.plugins.cursor.cursor').icon",
    "  local function row_icons(pane)",
    "    local bar_buf = vim.api.nvim_win_get_buf(sidebar)",
    "    local width = vim.api.nvim_win_get_width(sidebar)",
    "    local label = require('luanphan.view_container').tab_label(pane)",
    "    local found = {}",
    "    for index, line in ipairs(vim.api.nvim_buf_get_lines(bar_buf, 0, -1, false)) do",
    "      if line:find(label, 1, true) then",
    "        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bar_buf, -1, { index - 1, 0 }, { index - 1, -1 }, { details = true })) do",
    "          if mark[4].virt_text then found[#found + 1] = (width - mark[4].virt_text_win_col) .. ':' .. mark[4].virt_text[1][1] end",
    "        end",
    "      end",
    "    end",
    "    table.sort(found)",
    "    return table.concat(found, ' ')",
    "  end",
    "  local function shows(pane, expected, message)",
    "    assert(vim.wait(3000, function() return row_icons(pane) == expected end), message .. ': ' .. row_icons(pane))",
    "  end",
    "  assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_model == 'gemini-example' end), 'Cursor did not report its model: ' .. tostring(vim.b[buf].luanphan_view_model))",
    "  shows(buf, '2:✓ 4:\u{f0ae2} 6:' .. cube .. ' ', 'the sidebar row has no icon for the model')",
    "  send(buf, 'model claude-example-high\\n')",
    "  assert(vim.wait(10000, function() return vim.b[buf].luanphan_view_model == 'claude-example-high' end), 'a prompt did not report the model picked since: ' .. tostring(vim.b[buf].luanphan_view_model))",
    "  shows(buf, '2:✓ 4:\u{ec82} 6:' .. cube .. ' ', 'the sidebar row kept the old model icon')",
    "  send(buf, 'model composer-example\\n')",
    "  shows(buf, '2:✓ 4:' .. cube, 'a model of Cursor itself is not shown by its icon alone')",
    "  assert(row_icons(second_buf):find('4:\u{f0ae2} 6:' .. cube .. ' ', 1, true), 'another pane lost its model icon: ' .. row_icons(second_buf))",
    -- The maker's icon has the maker's color: Claude's and Codex's are those of their own panes.
    "  local function icon_color(pane, icon)",
    "    local bar_buf = vim.api.nvim_win_get_buf(sidebar)",
    "    local label = require('luanphan.view_container').tab_label(pane)",
    "    for index, line in ipairs(vim.api.nvim_buf_get_lines(bar_buf, 0, -1, false)) do",
    "      if line:find(label, 1, true) then",
    "        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bar_buf, -1, { index - 1, 0 }, { index - 1, -1 }, { details = true })) do",
    "          local text = mark[4].virt_text and mark[4].virt_text[1]",
    "          if text and text[1] == icon then return vim.api.nvim_get_hl(0, { name = text[2], link = false }).fg end",
    "        end",
    "      end",
    "    end",
    "  end",
    "  assert(icon_color(second_buf, '\u{f0ae2}') == 0xD96570, 'the Gemini icon is not rose: ' .. tostring(icon_color(second_buf, '\u{f0ae2}')))",
    "  send(buf, 'model claude-example-high\\n')",
    "  shows(buf, '2:✓ 4:\u{ec82} 6:' .. cube .. ' ', 'the model icon did not change back')",
    "  assert(icon_color(buf, '\u{ec82}') == 0xD97757, 'the Claude icon does not have the Claude color: ' .. tostring(icon_color(buf, '\u{ec82}')))",
    "  send(buf, 'model gpt-example-high\\n')",
    "  shows(buf, '2:✓ 4:\u{ec81} 6:' .. cube .. ' ', 'the model icon did not change to the OpenAI one')",
    "  assert(icon_color(buf, '\u{ec81}') == vim.api.nvim_get_hl(0, { name = 'Normal', link = false }).fg, 'icon should match normal text')",
    "  vim.cmd.colorscheme('default')",
    "  assert(icon_color(buf, '\u{ec81}') == vim.api.nvim_get_hl(0, { name = 'Normal', link = false }).fg, 'icon should match normal text')",
    "  assert(icon_color(second_buf, '\u{f0ae2}') == 0xD96570, 'a colorscheme change cleared the Gemini icon color')",
    -- Another conversation picked inside Cursor: its first prompt names it and its model, and the
    -- pane's saved session follows it.
    "  local third = '00000000-0003-4000-8000-000000000003'",
    "  send(buf, 'resume ' .. third .. ' gemini-example\\n')",
    "  assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_thread_id == third end), 'a prompt in another conversation kept the old thread: ' .. tostring(vim.b[buf].luanphan_view_thread_id))",
    "  assert(vim.b[buf].luanphan_view_model == 'gemini-example', 'a prompt in another conversation kept the old model: ' .. tostring(vim.b[buf].luanphan_view_model))",
    "  assert(vim.wait(3000, function()",
    "    local ids = vim.tbl_map(function(saved) return saved.thread_id end, require('luanphan.agents.main').sessions.list())",
    "    return vim.tbl_contains(ids, third) and not vim.tbl_contains(ids, first)",
    "  end), 'the saved sessions did not follow the conversation picked inside Cursor')",
    "end",
    "local cwd = vim.uv.fs_realpath(vim.fn.getcwd())",
    "assert(vim.wait(3000, function()",
    "  local lines = vim.fn.readfile(root .. '/invocations')",
    "  return vim.tbl_contains(lines, resume .. '|' .. cwd .. '|' .. first)",
    "    and vim.tbl_contains(lines, resume .. '|' .. cwd .. '|' .. second)",
    "end), 'agent did not receive the exact IDs and original directory')",
    "vim.cmd('quit')",
    "local sessions = require('luanphan.agents.main').sessions",
    "assert(vim.wait(3000, function()",
    "  local saved = sessions.list()",
    "  return #saved == 1 and saved[1].thread_id == second",
    "end), 'closing one agent should remove only its saved record')",
  })
  run({
    "local saved = require('luanphan.agents.main').sessions.list()",
    "assert(#saved == 1 and saved[1].thread_id == second, 'editor exit should preserve the remaining agent')",
    "assert((agent ~= 'cursor' and agent ~= 'grok') or saved[1].model == 'gemini-example', 'the saved session lost its model: ' .. tostring(saved[1].model))",
  })
  if backend == "herdr" then
    -- The core goes away while the editor is open: its panes end, but no agent exited.
    run({
      "agents.toggle()",
      "local sessions = require('luanphan.agents.main').sessions",
      "local buf = vim.api.nvim_get_current_buf()",
      "assert(vim.b[buf].luanphan_view_thread_id == second, 'the remaining agent was not reattached')",
      "assert(vim.system({ vim.env.LUANPHAN_HC_BINARY, 'server', 'stop' }, { env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait().code == 0)",
      "assert(vim.wait(5000, function()",
      "  return not vim.iter(sessions.instances(false)):any(function(pane) return pane.bufnr == buf end)",
      "end), 'the pane outlived the core')",
      "vim.wait(300)",
      "assert(#sessions.list() == 1, 'stopping the core forgot the saved agent')",
    })
    run({
      "local launches = #vim.fn.readfile(root .. '/invocations')",
      "agents.toggle()",
      "local buf = vim.api.nvim_get_current_buf()",
      "assert(vim.b[buf].luanphan_view_thread_id == second, 'the agent was not resumed after the core stopped')",
      "assert(vim.wait(5000, function() return #vim.fn.readfile(root .. '/invocations') > launches end), 'the agent did not start')",
      "vim.wait(300)",
      "require('luanphan.view_container.terminal').send(buf, '\\4')",
      "assert(vim.wait(5000, function() return #require('luanphan.agents.main').sessions.list() == 0 end), 'an agent that exited is still saved')",
    })
    vim.system({ hc, "server", "stop" }, { env = hc_env }):wait()
    return
  end
  if agent == "cursor" then
    write(script, vim.list_extend(vim.list_slice(setup), {
      "local open = agents.open",
      "agents.open = function(...) vim.g.smoke_shared_agent_open = 1; return open(...) end",
    }))
    local reference = repo .. "/local_workspaces/example-workspace/logs/example.json"
    write(reference, { '{"fixture": true}' })
    local socket = vim.fn.tempname() .. ".sock"
    local child = vim.fn.jobstart({
      "nvim", "--headless", "--embed", "-i", "NONE", "--listen", socket, "-c", "luafile " .. vim.fn.fnameescape(script),
    }, {
      cwd = repo,
      env = { LUANPHAN_AGENT_TMUX_SOCKET = agent_socket(script) },
      on_stdout = function() end,
    })
    assert_true(child > 0, "could not start embedded Neovim")
    local ok, err = xpcall(function()
      vim.api.nvim_chan_send(child, vim.mpack.encode({
        0, 1, "nvim_ui_attach", { 160, 40, { rgb = true, ext_linegrid = true } },
      }))
      wait_until("the embedded Neovim socket", function() return uv.fs_stat(socket) ~= nil end, 3000)
      local rpc = vim.fn.sockconnect("pipe", socket, { rpc = true })
      assert_true(rpc > 0, "could not connect to embedded Neovim")
      wait_until("the first UI restores the saved Cursor terminal", function()
        return vim.rpcrequest(rpc, "nvim_eval", "get(b:, 'luanphan_view_thread_id', '')") == second
      end, 4000)
      assert_true(vim.rpcrequest(rpc, "nvim_eval", "get(g:, 'smoke_shared_agent_open', 0)") == 1,
        "the first UI restored the pane through a second agent controller")
      vim.rpcrequest(rpc, "nvim_exec_lua", [[
        local file, thread = ...
        local agents = require('luanphan.agents.main')
        local views = require('luanphan.view_container')
        local startup_buf = vim.api.nvim_get_current_buf()
        local peer = assert(agents.new('cursor', { thread_id = thread, view_mode = true }))
        assert(agents.focus('cursor', startup_buf, { view_mode = true }))
        local anchor = views.group_anchor(vim.api.nvim_get_current_win())
        assert(require('luanphan.terminal_references').open(file), 'startup pane could not open its reference')
        local editor = require('luanphan.view_container.editor').window(anchor)
        assert(editor == vim.api.nvim_get_current_win() and vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0)) == vim.uv.fs_realpath(file),
          'the reference did not open in an editor tile')
        assert(views.group_anchor(vim.fn.bufwinid(peer)) == anchor and #views.group_windows(anchor) == 6,
          'opening the reference lost a pane or the sidebar')
      ]], { reference, first })
    end, debug.traceback)
    pcall(vim.api.nvim_chan_send, child, vim.mpack.encode({ 2, "nvim_command", { "qa!" } }))
    if vim.fn.jobwait({ child }, 1000)[1] == -1 then vim.fn.jobstop(child) end
    assert_true(ok, tostring(err))
  end
end

-- A program draws a full-width rule as Claude Code does: a character, a repeat of it (REP,
-- `CSI n b`), and the same character on the last column, then a line below it. Neovim's terminal
-- wraps that last character and the screen moves up a row, unless the panel writes the repeat out.
local function test_terminal_repeat_at_edge(repo, backend)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if backend == "herdr" and vim.fn.executable(hc) ~= 1 then return end
  -- Its own hc session: the default one is the user's running work.
  local hc_session = "rp" .. uv.os_getpid()
  local root = temp_root .. "/repeat-at-edge" .. (backend == "herdr" and "-hc" or "")
  write_executable(root .. "/bin/draw-rule", {
    "#!/usr/bin/env python3",
    "import os, shutil, termios, time",
    "attrs = termios.tcgetattr(0); attrs[3] &= ~termios.ECHO; termios.tcsetattr(0, termios.TCSANOW, attrs)",
    "cols, rows = shutil.get_terminal_size()",
    [[os.write(1, ("\033[2J\033[%d;1H\u2500\033[%db\u2500\033[%d;1Hbelow the rule" % (rows - 2, cols - 2, rows - 1)).encode())]],
    "time.sleep(60)",
  })
  local script = root .. "/session.lua"
  write(script, {
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent'",
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns, vim.o.lines = 120, 40",
    "vim.env.PATH = root .. '/bin:' .. vim.env.PATH",
    "vim.cmd.cd(root)",
    "local agents = require('luanphan.agents.main')",
    "local terminal = require('luanphan.view_container.terminal')",
    "local buf = assert(agents.new('terminal'))",
    "local function lines() return vim.api.nvim_buf_get_lines(buf, 0, -1, false) end",
    "local function text() return table.concat(lines(), '\\n') end",
    "assert(vim.wait(10000, function() return text():find('%$%s*$') ~= nil end, 50), 'no shell prompt')",
    "terminal.send(buf, 'exec draw-rule\\r')",
    "assert(vim.wait(10000, function() return text():find('below the rule', 1, true) ~= nil end, 50), 'the program did not draw')",
    "vim.wait(200)",
    "local all = lines()",
    "local below",
    "for i, line in ipairs(all) do if line:find('below the rule', 1, true) then below = i end end",
    "local win = vim.fn.win_findbuf(buf)[1]",
    "local width = vim.fn.getwininfo(win)[1].width - vim.fn.getwininfo(win)[1].textoff",
    "local rule = all[below - 1]",
    "assert(rule == string.rep('\\u{2500}', width), 'the rule is not one full row of ' .. width .. ': ' .. vim.inspect(vim.list_slice(all, below - 2, below)))",
    "assert(all[below] == 'below the rule', 'the line below the rule took a wrapped character: ' .. vim.inspect(all[below]))",
  })
  local env = backend == "herdr" and ("export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. hc_session
    .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc) .. "; ") or ""
  local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
  local ok = vim.v.shell_error == 0
  if backend == "herdr" then
    vim.system({ hc, "server", "stop" }, { env = { HC_SESSION = hc_session } }):wait()
  else
    vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
  end
  assert_true(ok, table.concat(output, "\n"))
end

-- :qa typed in an agent pane while a file is unsaved: Neovim refuses to leave and the agent keeps
-- running, whether the unsaved file is in a window or in none (Neovim then shows it to ask).
local function test_refused_quit_all_keeps_agent(repo, backend)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if backend == "herdr" and vim.fn.executable(hc) ~= 1 then return end
  -- Its own hc session: the default one is the user's running work.
  local hc_session = "qa" .. uv.os_getpid()
  local root = temp_root .. "/refused-quit-all" .. (backend == "herdr" and "-hc" or "")
  local script = root .. "/session.lua"
  write(script, {
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent'",
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns, vim.o.lines = 120, 40",
    "vim.cmd.cd(root)",
    "local api = vim.api",
    "local agents = require('luanphan.agents.main')",
    "local terminal = require('luanphan.view_container.terminal')",
    "local buf = assert(agents.new('terminal'))",
    "local function text() return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\\n') end",
    "assert(vim.wait(10000, function() return text():find('%$%s*$') ~= nil end, 50), 'no shell prompt')",
    "local function quit_all_from_agent(case)",
    "  local win = vim.fn.win_findbuf(buf)[1]",
    "  assert(win, case .. ': the agent is not in a window')",
    "  api.nvim_set_current_win(win)",
    "  vim.cmd.stopinsert()",
    "  vim.v.errmsg = ''",
    "  api.nvim_feedkeys(vim.keycode(':qa<CR>'), 'xt', false)",
    "  vim.wait(500)",
    "  assert(vim.v.errmsg ~= '', case .. ': Neovim did not refuse to leave')",
    "  assert(api.nvim_buf_is_valid(buf) and terminal.running(buf), case .. ': the refused :qa stopped the agent')",
    "  terminal.send(buf, 'echo still-$((40+2))\\r')",
    "  assert(vim.wait(5000, function() return text():find('still-42', 1, true) ~= nil end, 50), case .. ': the agent does not answer')",
    "end",
    -- The unsaved file in no window.
    "local hidden = vim.fn.bufadd(root .. '/hidden.txt')",
    "vim.bo[hidden].buflisted = true",
    "vim.fn.bufload(hidden)",
    "api.nvim_buf_set_lines(hidden, 0, -1, false, { 'unsaved' })",
    "assert(#vim.fn.win_findbuf(hidden) == 0, 'the unsaved file is in a window')",
    "quit_all_from_agent('unsaved file in no window')",
    "vim.bo[hidden].modified = false",
    -- The unsaved file in the editor beside the agent.
    "agents.hide()",
    "vim.cmd.edit(vim.fn.fnameescape(root .. '/shown.txt'))",
    "api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved' })",
    "local shown = api.nvim_get_current_buf()",
    "agents.toggle()",
    "assert(vim.wait(3000, function() return #vim.fn.win_findbuf(buf) > 0 end), 'the agent panel did not come back')",
    "quit_all_from_agent('unsaved file in a window')",
    "vim.bo[shown].modified = false",
  })
  local env = backend == "herdr" and ("export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. hc_session
    .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc) .. "; ") or ""
  local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
  local ok = vim.v.shell_error == 0
  if backend == "herdr" then
    vim.system({ hc, "server", "stop" }, { env = { HC_SESSION = hc_session } }):wait()
  else
    vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
  end
  assert_true(ok, table.concat(output, "\n"))
end

-- A command still running in a terminal pane keeps its working status and names the pane when
-- Neovim quits and comes back: the new Neovim never saw the command start. A command that ended
-- while no Neovim watched leaves the pane's own label.
local function test_running_command_status_after_reopen(repo)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if vim.fn.executable(hc) ~= 1 then return end
  -- Its own hc session: the default one is the user's running work.
  local hc_session = "rc" .. uv.os_getpid()
  local root = temp_root .. "/running-command-reopen-hc"
  local script = root .. "/session.lua"
  local setup = {
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent'",
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns, vim.o.lines = 120, 40",
    "vim.cmd.cd(root)",
    "local api = vim.api",
    "local agents = require('luanphan.agents.main')",
    "local hc, hc_env = vim.env.LUANPHAN_HC_BINARY, { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION }",
    "local tab_label = require('luanphan.view_container').tab_label",
    "local function foreground(address)",
    "  local info = vim.json.decode(vim.system({ hc, 'get', address, '--json' }, { text = true, env = hc_env }):wait().stdout)",
    "  return info.foreground and info.foreground.name",
    "end",
    "local function reopened_pane()",
    "  agents.toggle()",
    "  local buf",
    "  assert(vim.wait(5000, function()",
    "    for _, b in ipairs(api.nvim_list_bufs()) do",
    "      if vim.b[b].luanphan_view_kind == 'terminal' and vim.b[b].luanphan_hc_terminal then buf = b end",
    "    end",
    "    return buf ~= nil",
    "  end, 50), 'the terminal pane did not come back')",
    "  return buf",
    "end",
    "local function wait_label(buf, check, message)",
    "  assert(vim.wait(5000, function() return check(tab_label(buf)) end, 50), message .. ': ' .. tab_label(buf))",
    "end",
  }
  local function run(lines)
    write(script, vim.list_extend(vim.list_slice(setup), lines))
    local env = "export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. hc_session
      .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc) .. "; "
    local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
    return vim.v.shell_error == 0, table.concat(output, "\n")
  end
  local ok, output = run({
    "local buf = assert(agents.new('terminal'))",
    "local function text() return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), '\\n') end",
    "assert(vim.wait(10000, function() return text():find('%$%s*$') ~= nil end, 50), 'no shell prompt')",
    "local address = assert(vim.b[buf].luanphan_hc_terminal, 'the pane has no hc terminal')",
    "require('luanphan.view_container.terminal').send(buf, 'sleep 300\\r')",
    "assert(vim.wait(5000, function() return foreground(address) == 'sleep' end, 100), 'hc does not see the command running')",
    "wait_label(buf, function(label) return label == 'sleep' end, 'the pane is not named after its command')",
    "os.exit(0)",
  })
  if ok then
    ok, output = run({
      "local buf = reopened_pane()",
      "local address = vim.b[buf].luanphan_hc_terminal",
      "assert(vim.wait(5000, function() return vim.b[buf].luanphan_view_status == 'working' end, 50),",
      "  'the running command has status ' .. tostring(vim.b[buf].luanphan_view_status) .. ' after reopening')",
      "wait_label(buf, function(label) return label == 'sleep' end, 'the reopened pane is not named after its command')",
      -- The command ends: this shell gives no marks, the pane's status follows hc's foreground.
      "vim.system({ hc, 'keys', address, 'ctrl+c' }, { env = hc_env }):wait()",
      "assert(vim.wait(5000, function() return vim.b[buf].luanphan_view_status ~= 'working' end, 50),",
      "  'the pane still shows working after its command ended')",
      "wait_label(buf, function(label) return label ~= 'sleep' and label ~= '' end, 'the pane kept the name of its ended command')",
      -- Another command starts; it ends below while no Neovim runs.
      "vim.system({ hc, 'send', address, 'sleep 300' }, { env = hc_env }):wait()",
      "assert(vim.wait(5000, function() return foreground(address) == 'sleep' end, 100), 'the second command did not start')",
      "wait_label(buf, function(label) return label == 'sleep' end, 'the pane is not named after its second command')",
      "os.exit(0)",
    })
  end
  if ok then
    local listing = vim.system({ hc, "ls", "--json" }, { text = true, env = { HC_SESSION = hc_session } }):wait().stdout
    local address = vim.json.decode(listing).terminals[1].address
    vim.system({ hc, "keys", address, "ctrl+c" }, { env = { HC_SESSION = hc_session } }):wait()
    ok, output = run({
      "local buf = reopened_pane()",
      "assert(vim.wait(5000, function() return foreground(vim.b[buf].luanphan_hc_terminal) ~= 'sleep' end, 100), 'the command did not end')",
      "vim.wait(500)",
      "assert(vim.b[buf].luanphan_view_status ~= 'working', 'a command that ended unseen still shows working')",
      "wait_label(buf, function(label) return label ~= 'sleep' and label ~= '' end, 'a command that ended unseen still names the pane')",
    })
  end
  vim.system({ hc, "server", "stop" }, { env = { HC_SESSION = hc_session } }):wait()
  assert_true(ok, output)
end

-- The row above the agents sidebar: how much of each agent's plan is used. What the agents saved and
-- Cursor's service are the test's own here: files in its folder and a server on this machine.
local function test_agent_usage_row(repo)
  require_command("python3", { "python3", "--version" })
  local root = temp_root .. "/agent-usage"
  local statusline = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/bin/claude-code-statusline"
  for _, command in ipairs({ "mcodex", "cursor-agent" }) do
    write_executable(root .. "/bin/" .. command, { "#!/bin/sh", "stty -icanon min 1 time 0", "exec cat" })
  end
  write_executable(root .. "/bin/grok", {
    "#!/bin/sh",
    'if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then cat "$TEST_GROK_USAGE_JSON"; exit 0; fi',
    "stty -icanon min 1 time 0",
    "exec cat",
  })
  -- Stands in for Cursor's service: answers its two requests from files, and notes who asked.
  write(root .. "/server.py", vim.split([[
import http.server, os, sys, threading
root = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(root + "/asked", "a") as asked:
            asked.write("%s|%s\n" % (self.path, self.headers.get("Cookie", "")))
        name = "summary.json" if self.path == "/api/usage-summary" else "requests.json" if self.path.startswith("/api/usage?user=") else None
        if not name:
            return self.send_error(404)
        body = open(root + "/" + name, "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
# Ends by itself when the test that started it is gone.
threading.Timer(120, lambda: os._exit(0)).start()
with open(root + "/port.new", "w") as port:
    port.write(str(server.server_address[1]))
os.replace(root + "/port.new", root + "/port")
server.serve_forever()
]], "\n", { plain = true }))
  -- The person's own cap, in cents; the team's spend is not theirs.
  write(root .. "/summary.json", { vim.json.encode({
    individualUsage = { overall = { enabled = true, used = 12345, limit = 50000 } },
    teamUsage = { onDemand = { enabled = true, used = 99, limit = 100 } },
  }) })
  write(root .. "/requests.json", { vim.json.encode({ ["gpt-4"] = { numRequests = 0, numRequestsTotal = 0 } }) })
  local server = vim.system({ "python3", root .. "/server.py", root })
  local ok, output = pcall(function()
    wait_until("the stand-in for Cursor's service", function() return vim.fn.filereadable(root .. "/port") == 1 end, 10000)
    local script = root .. "/usage.lua"
    write(script, vim.list_extend({
      "local root, statusline = " .. string.format("%q", root) .. ", " .. string.format("%q", statusline),
    }, vim.split([[
vim.env.PATH = root .. '/bin:' .. vim.env.PATH
vim.g.luanphan_global_settings_path = root .. '/settings.toml'
vim.g.luanphan_recent_paths_file = root .. '/recent.json'
for _, kind in ipairs({ 'codex', 'cursor', 'claude', 'grok', 'terminal' }) do
  vim.g['luanphan_' .. kind .. '_sessions_dir'] = root .. '/' .. kind .. '-sessions'
end
vim.o.columns, vim.o.lines = 160, 40
local api = vim.api
local agents = require('luanphan.agents.main')
local terminal = require('luanphan.view_container.terminal')
local icon = {}
for _, kind in ipairs({ 'codex', 'cursor', 'claude', 'grok' }) do icon[kind] = require('luanphan.agents.plugins.' .. kind .. '.' .. kind).icon end
local later = os.time() + 3600

-- What the agents save: Claude's status line keeps the limits it is given, Codex writes them into
-- its session's log, and Cursor's CLI keeps a login.
local function claude_reports(limits)
  local result = vim.system({ statusline }, { text = true,
    stdin = vim.json.encode({ model = { display_name = 'model' }, rate_limits = limits }) }):wait()
  assert(result.code == 0 and result.stdout:find('model', 1, true), 'the status line failed: ' .. result.stdout .. result.stderr)
end
local session = '00000000-0002-4000-8000-000000000002'
local log = vim.env.CODEX_HOME .. '/sessions/2026/01/02/rollout-2026-01-02T03-04-05-' .. session .. '.jsonl'
local function codex_reports(time, limits, path)
  path = path or log
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile({ vim.json.encode({ timestamp = time, type = 'event_msg',
    payload = { type = 'token_count', rate_limits = limits } }) }, path, 'a')
end
local function part(text) return (vim.base64.encode(text):gsub('%+', '-'):gsub('/', '_'):gsub('=', '')) end
local login = part('{}') .. '.' .. part(vim.json.encode({ sub = 'provider|user_42', exp = later })) .. '.' .. part('signed')
vim.fn.writefile({ vim.json.encode({ accessToken = login }) }, vim.env.NVIM_CURSOR_LOGIN_FILE)

local function header()
  for _, win in ipairs(api.nvim_list_wins()) do
    if vim.bo[api.nvim_win_get_buf(win)].filetype == 'window-bar-header' then return win end
  end
end
local function row()
  local win = header()
  return win and api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, -1, false)[1]
end
local function shows(usage, gap)
  local parts = {}
  for _, kind in ipairs({ 'codex', 'cursor', 'claude', 'grok' }) do
    if usage[kind] then parts[#parts + 1] = icon[kind] .. ' ' .. usage[kind] end
  end
  local wanted = ' ' .. table.concat(parts, gap or '  ')
  assert(vim.wait(5000, function() return row() == wanted end, 20),
    'the usage row is ' .. vim.inspect(row()) .. ', not ' .. vim.inspect(wanted))
end
-- The row is drawn again when the panel opens.
local function reopen()
  agents.toggle()
  agents.toggle()
end

local codex = assert(agents.new('codex', { view_mode = true, thread_id = session, args = { 'resume', session } }))
-- Nothing saved yet by Codex or Claude; Cursor's service is asked as the row is drawn.
shows({ codex = '--', cursor = 'M25% $123/$500', claude = '--' })
local asked = vim.fn.readfile(root .. '/asked')
assert(#asked == 2 and asked[1] == '/api/usage-summary|WorkosCursorSessionToken=user_42%3A%3A' .. login
  and asked[2] == '/api/usage?user=user_42|WorkosCursorSessionToken=user_42%3A%3A' .. login,
  'the service was not asked with the saved login: ' .. vim.inspect(asked))

-- The sidebar starts under the row, level with the pane, and has no title in its border.
local anchor = require('luanphan.view_container').group_anchor(api.nvim_get_current_win())
local sidebar = api.nvim_win_get_config(vim.w[anchor].luanphan_window_bar)
local pane, top = api.nvim_win_get_config(vim.fn.bufwinid(codex)), api.nvim_win_get_config(header())
assert(sidebar.title == nil and sidebar.row == pane.row and sidebar.height == pane.height,
  'the sidebar is not level with the pane: ' .. vim.inspect({ sidebar.title, sidebar.row, pane.row, sidebar.height, pane.height }))
assert(top.row == sidebar.row - 1 and top.height == 1 and top.col == sidebar.col and top.width == sidebar.width + 2,
  'the usage row is not on top of the sidebar')

-- With no week's window, the session's; each icon has its agent's color.
claude_reports({ five_hour = { used_percentage = 77, resets_at = later } })
-- The first read must pick the freshest report, even when it comes from an older session.
codex_reports('2026-01-02T03:04:05.000Z', { primary = { used_percent = 99, window_minutes = 10080, resets_at = later } },
  vim.env.CODEX_HOME .. '/sessions/2026/01/02/rollout-2026-01-02T03-04-06-00000000-0003-4000-8000-000000000003.jsonl')
codex_reports('2026-01-02T03:04:06.000Z', { primary = { used_percent = 12.4, window_minutes = 10080, resets_at = later } })
reopen()
shows({ codex = 'W12%', cursor = 'M25% $123/$500', claude = '77%' })
local colors = {}
for _, mark in ipairs(api.nvim_buf_get_extmarks(api.nvim_win_get_buf(header()), -1, 0, -1, { details = true })) do
  colors[row():sub(mark[3] + 1, mark[4].end_col)] = mark[4].hl_group
end
assert(colors[icon.claude] == 'LuanphanViewIconClaude' and colors[icon.codex] == 'LuanphanViewIconCodex',
  'the icons do not have their colors: ' .. vim.inspect(colors))

-- New numbers are read when an agent finishes a turn, and only that agent's. Laying the panel out
-- again just draws the row. One too narrow for it gets shorter until it fits: one space between
-- the agents, then of the quota only what is used, then no gray part.
codex_reports('2026-01-02T03:05:00.000Z', { primary = { used_percent = 30.2, window_minutes = 300, resets_at = later },
  secondary = { used_percent = 64.5, window_minutes = 10080, resets_at = later } })
claude_reports({ five_hour = { used_percentage = 80, resets_at = later }, seven_day = { used_percentage = 41.6, resets_at = later } })
local function requests(used)
  vim.fn.writefile({ vim.json.encode({ ['gpt-4'] = { numRequestsTotal = used, maxRequestUsage = 500 } }) }, root .. '/requests.json')
end
requests(120)
local function wide(columns)
  vim.o.columns = columns
  api.nvim_exec_autocmds('VimResized', {})
end
wide(108)
shows({ codex = 'W12%', cursor = 'M25% $123/$500', claude = '77%' }, ' ')
wide(98)
shows({ codex = 'W12%', cursor = 'M25% $123', claude = '77%' })
wide(83)
shows({ codex = 'W12%', cursor = 'M25%', claude = '77%' })
wide(70)
shows({ codex = 'W12%', cursor = 'M25%', claude = '77%' }, ' ')
wide(160)
shows({ codex = 'W12%', cursor = 'M25% $123/$500', claude = '77%' })
-- The quota's own numbers are gray next to its percentage.
local function gray()
  local parts = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(api.nvim_win_get_buf(header()), -1, 0, -1, { details = true })) do
    if mark[4].hl_group == 'Comment' then parts[#parts + 1] = row():sub(mark[3] + 1, mark[4].end_col) end
  end
  return parts
end
assert(vim.deep_equal(gray(), { ' $123/$500' }), 'the quota is not the gray part of the row: ' .. vim.inspect(gray()))
-- A turn: the pane says it works, then that it is done.
local function finishes(buf, app)
  terminal.send(buf, '\27]7501;state=working:app=' .. app .. '\27\\')
  assert(vim.wait(5000, function() return vim.b[buf].luanphan_view_status == 'working' end, 20), app .. ' did not start working')
  terminal.send(buf, '\27]7501;state=done:app=' .. app .. '\27\\')
  assert(vim.wait(5000, function() return vim.b[buf].luanphan_view_status == 'done' end, 20), app .. ' did not finish')
end
local function asked_times() return #vim.fn.readfile(root .. '/asked') end
finishes(codex, 'codex')
-- Codex's session comes first, followed by the week.
shows({ codex = '30% W65%', cursor = 'M25% $123/$500', claude = '77%' })
assert(asked_times() == 2, 'the service was asked with no Cursor agent finishing')

-- A Cursor agent that finishes asks the service again: this plan counts requests.
local cursor = assert(agents.new('cursor', { view_mode = true }))
finishes(cursor, 'cursor-agent')
shows({ codex = '30% W65%', cursor = 'M24% 120/500', claude = '77%' })
assert(asked_times() == 4, 'the service was not asked once as the Cursor agent finished')

-- A row that is not on screen asks for nothing. It reads as it comes back.
local function toggle_sidebar()
  api.nvim_buf_call(cursor, function() vim.fn.maparg('<leader>b', 'n', false, true).callback() end)
end
toggle_sidebar()
assert(api.nvim_win_get_config(header()).hide, 'the row did not go with the sidebar')
requests(200)
finishes(cursor, 'cursor-agent')
vim.wait(300)
assert(asked_times() == 4, 'a row that is not on screen asked the service')
toggle_sidebar()
shows({ codex = '30% W65%', cursor = 'M40% 200/500', claude = '80% W42%' })
assert(asked_times() == 6, 'the row that came back did not ask the service once')
assert(vim.deep_equal(gray(), { ' W65%', ' 200/500', ' W42%' }), 'the gray parts of the row are ' .. vim.inspect(gray()))

-- Every Claude session saves what it saw at its own last reply into the one file. One that waited
-- is behind: its numbers do not replace newer ones. A later window does.
local function kept()
  return vim.json.decode(table.concat(vim.fn.readfile(vim.env.XDG_STATE_HOME .. '/agent-usage/claude.json'), '\n')).rate_limits
end
claude_reports({ five_hour = { used_percentage = 5, resets_at = later }, seven_day = { used_percentage = 20, resets_at = later } })
assert(kept().five_hour.used_percentage == 80 and kept().seven_day.used_percentage == 41.6,
  'a session that waited replaced newer limits: ' .. vim.inspect(kept()))
claude_reports({ seven_day = { used_percentage = 3, resets_at = later + 7 * 86400 } })
assert(kept().five_hour.used_percentage == 80 and kept().seven_day.used_percentage == 3,
  'a later window was not kept: ' .. vim.inspect(kept()))
reopen()
shows({ codex = '30% W65%', cursor = 'M40% 200/500', claude = '80% W3%' })

-- Limits pushed past the quick tail window by later log output are still found when the log grows.
codex_reports('2026-01-02T03:05:30.000Z', { primary = { used_percent = 44, window_minutes = 10080, resets_at = later } })
vim.fn.writefile({ string.rep('x', 20 * 1024) }, log, 'a')
finishes(codex, 'codex')
shows({ codex = 'W44%', cursor = 'M40% 200/500', claude = '80% W3%' })

-- A window that has ended starts again from nothing.
codex_reports('2026-01-02T03:06:00.000Z', { primary = { used_percent = 90, window_minutes = 10080, resets_at = os.time() - 10 } })
finishes(codex, 'codex')
shows({ codex = 'W0%', cursor = 'M40% 200/500', claude = '80% W3%' })

-- Each agent has its own section of the settings: what the row gives of it, and whether what is
-- used or what is left.
local settings = vim.g.luanphan_global_settings_path
local function set(section, key, value)
  local inside
  vim.fn.writefile(vim.tbl_map(function(line)
    inside = line:match('^%[(.-)%]$') or inside
    return inside == section and line:match('^' .. key .. ' = ') and key .. ' = ' .. value or line
  end, vim.fn.readfile(settings)), settings)
end
local written = table.concat(vim.fn.readfile(settings), '\n') .. '\n'
for _, section in ipairs({ 'agents.usage.codex', 'agents.usage.claude', 'agents.usage.cursor' }) do
  local escaped = section:gsub('%.', '%%.')
  assert(written:find('\n[' .. section .. ']\n', 1, true) and written:find('%[' .. escaped .. '%]\n[^%[]*enabled = true\n'),
    'the settings file has no [' .. section .. '] section: ' .. written)
end
set('agents.usage.claude', 'weekly', 'false')
set('agents.usage.cursor', 'show', '"left"')
reopen()
shows({ codex = 'W0%', cursor = 'M60% 300/500', claude = '80%' })
set('agents.usage.cursor', 'detail', 'false')
set('agents.usage.claude', 'show', '"left"')
set('agents.usage.codex', 'show', '"left"')
reopen()
shows({ codex = 'W100%', cursor = 'M60%', claude = '20%' })
-- A monthly percentage with no quota amounts has the same prefix.
vim.fn.writefile({ '{}' }, root .. '/requests.json')
vim.fn.writefile({ vim.json.encode({ individualUsage = { plan = { totalPercentUsed = 37 } } }) }, root .. '/summary.json')
finishes(cursor, 'cursor-agent')
shows({ codex = 'W100%', cursor = 'M63%', claude = '20%' })
-- With every agent off the row says what the sidebar lists.
set('agents.usage.codex', 'enabled', 'false')
set('agents.usage.cursor', 'enabled', 'false')
reopen()
shows({ claude = '20%' })
set('agents.usage.claude', 'enabled', 'false')
reopen()
assert(vim.wait(5000, function() return row() == ' Workspaces' end, 20), 'with every agent off the row is ' .. vim.inspect(row()))

-- Grok usage: standalone `grok usage --json` first, then fallback to shared Cursor auth when team-managed.
assert(written:find('\n[agents.usage.grok]\n', 1, true)
  and require('luanphan.global_settings').section('agents.usage.grok').enabled == false,
  'the settings file has no [agents.usage.grok] default disabled section: ' .. written)
local grok_json = root .. '/grok-usage.json'
vim.env.TEST_GROK_USAGE_JSON = grok_json
vim.env.NVIM_GROK_USAGE_CMD = root .. '/bin/grok'
vim.fn.writefile({ vim.json.encode({ status = 'ok', period = 'weekly', usedPercent = 42.5, resetsAt = '2099-01-01T00:00:00Z' }) }, grok_json)
set('agents.usage.grok', 'enabled', 'true')
reopen()
shows({ grok = 'W43%' })
vim.fn.writefile({ vim.json.encode({ status = 'managedByTeam' }) }, grok_json)
vim.fn.writefile({ vim.json.encode({ ['cursor::session'] = { key = login } }) }, vim.env.NVIM_GROK_AUTH_FILE)
vim.fn.writefile({ vim.json.encode({ individualUsage = { overall = { enabled = true, used = 12345, limit = 50000 } } }) }, root .. '/summary.json')
local grok_buf = assert(agents.new('grok', { view_mode = true }))
finishes(grok_buf, 'grok')
shows({ grok = 'M25% $123/$500' })
-- When sharing Cursor's account with only Cursor's usage slot shown, finishing a Grok turn refreshes Cursor's quota.
set('agents.usage.grok', 'enabled', 'false')
set('agents.usage.cursor', 'enabled', 'true')
set('agents.usage.cursor', 'detail', 'true')
set('agents.usage.cursor', 'show', '"used"')
reopen()
shows({ cursor = 'M25% $123/$500' })
vim.fn.writefile({ vim.json.encode({ individualUsage = { overall = { enabled = true, used = 25000, limit = 50000 } } }) }, root .. '/summary.json')
finishes(grok_buf, 'grok')
shows({ cursor = 'M50% $250/$500' })
]], "\n", { plain = true })))
    local env = "export XDG_STATE_HOME=" .. vim.fn.shellescape(root .. "/state")
      .. " CODEX_HOME=" .. vim.fn.shellescape(root .. "/codex")
      .. " GROK_HOME=" .. vim.fn.shellescape(root .. "/grok")
      .. " NVIM_CURSOR_LOGIN_FILE=" .. vim.fn.shellescape(root .. "/login.json")
      .. " NVIM_CURSOR_API=http://127.0.0.1:" .. vim.trim(read_lines(root .. "/port")[1])
      .. " NVIM_GROK_AUTH_FILE=" .. vim.fn.shellescape(root .. "/grok-auth.json")
      .. " NVIM_GROK_API=http://127.0.0.1:" .. vim.trim(read_lines(root .. "/port")[1])
      .. " NVIM_GROK_USAGE_CMD=''; "
    local lines = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
    assert_true(vim.v.shell_error == 0, table.concat(lines, "\n"))
  end)
  server:kill("sigterm")
  assert_true(ok, tostring(output))
end

-- A second pane starts at the first one's size and attaches again at its tile's. Until hc sends
-- the new attach its screen, the program's output reaches the old attach only: a long moment on a
-- busy machine. What the program reports in it (its session, its title) still arrives.
local function test_reports_kept_while_reattaching(repo)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if vim.fn.executable(hc) ~= 1 then return end
  -- Its own hc session: the default one is the user's running work.
  local hc_session = "ra" .. uv.os_getpid()
  local root = temp_root .. "/reattach-reports"
  -- hc, with a late start for an attach that takes over from another one (the only kind that
  -- asks for no history). It names the terminal first.
  write_executable(root .. "/bin/slow-hc", {
    "#!/bin/sh",
    'if [ "$1" = attach ] && [ "$4" = 0 ]; then',
    '  echo "$2" >> "$TEST_AGENT_LOG.attaching"',
    "  sleep 2",
    "fi",
    "exec " .. vim.fn.shellescape(hc) .. ' "$@"',
  })
  -- As Claude: the session start hook reports the session. The pane that is told to wait does so
  -- once its own terminal is being attached to again.
  write_executable(root .. "/bin/claude", {
    "#!/bin/sh",
    '[ "$1" = "--plugin-dir" ] || exit 1',
    'hook="$2/hooks/record-session"',
    'if [ -n "$TEST_AGENT_WAIT" ]; then',
    "  i=0",
    [[  until grep -qx "$(cat "$TEST_AGENT_LOG.pane" 2>/dev/null)" "$TEST_AGENT_LOG.attaching" 2>/dev/null || [ "$i" -ge 100 ]; do]],
    "    i=$((i + 1))",
    "    sleep 0.05",
    "  done",
    "fi",
    [[printf '{"hook_event_name":"SessionStart","source":"startup","session_id":"%s"}\n' "$TEST_AGENT_THREAD" | "$hook"]],
    'printf "\\033]0;✳ Example %s\\007" "${TEST_AGENT_THREAD##*-}"',
    "exec cat",
  })
  local script = root .. "/session.lua"
  write(script, {
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_claude_sessions_dir = root .. '/claude-state'",
    "vim.g.luanphan_grok_sessions_dir = root .. '/grok-state'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_default_agent_file = root .. '/default'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.env.TEST_AGENT_LOG = root .. '/invocations'",
    "vim.env.PATH = root .. '/bin:' .. vim.env.PATH",
    "vim.o.columns = 160",
    "vim.cmd.cd(root)",
    "local agents = require('luanphan.agents.main')",
    "local function reported(buf, id)",
    "  return vim.wait(10000, function() return vim.b[buf].luanphan_view_thread_id == id end)",
    "end",
    "vim.env.TEST_AGENT_THREAD = '00000000-0001-4000-8000-000000000001'",
    "local first = assert(agents.new('claude'))",
    "assert(reported(first, vim.env.TEST_AGENT_THREAD), 'the first pane did not report its session')",
    "vim.env.TEST_AGENT_THREAD, vim.env.TEST_AGENT_WAIT = '00000000-0002-4000-8000-000000000002', '1'",
    "local second = assert(agents.new('claude'))",
    "local address = vim.b[second].luanphan_hc_terminal",
    "vim.fn.writefile({ address }, vim.env.TEST_AGENT_LOG .. '.pane')",
    "assert(reported(second, vim.env.TEST_AGENT_THREAD), 'a session reported while its pane attached again was lost')",
    "assert(vim.wait(5000, function() return (vim.b[second].term_title or ''):find('Example 000000000002', 1, true) ~= nil end),",
    "  'a title set while its pane attached again was lost: ' .. tostring(vim.b[second].term_title))",
    "assert(vim.list_contains(vim.fn.readfile(vim.env.TEST_AGENT_LOG .. '.attaching'), address),",
    "  'the second pane never attached again: the report was not made while it did')",
    "os.exit(0)",
  })
  local output = vim.fn.systemlist("export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. hc_session
    .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(root .. "/bin/slow-hc") .. "; " .. child_nvim_luafile_command(repo, script))
  local ok = vim.v.shell_error == 0
  vim.system({ hc, "server", "stop" }, { env = { HC_SESSION = hc_session } }):wait()
  assert_true(ok, table.concat(output, "\n"))
end

-- Agents in three workspaces come back after the backend is gone (a reboot): every pane in its
-- own workspace, in any order.
local function test_agent_workspaces_resume(repo, agent, backend)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if backend == "herdr" and vim.fn.executable(hc) ~= 1 then return end
  -- Its own hc session: the default one is the user's running work.
  local hc_session = "ws" .. agent:sub(1, 2) .. uv.os_getpid()
  local hc_env = { HC_SESSION = hc_session }
  local root = temp_root .. "/" .. agent .. "-workspaces" .. (backend == "herdr" and "-hc" or "")
  local layout = {
    { name = "workspace1", ids = { "00000000-0011-4000-8000-000000000011", "00000000-0012-4000-8000-000000000012" } },
    { name = "workspace2", ids = { "00000000-0021-4000-8000-000000000021" } },
    { name = "workspace3", ids = { "00000000-0031-4000-8000-000000000031", "00000000-0032-4000-8000-000000000032",
      "00000000-0033-4000-8000-000000000033" } },
  }
  local all_ids = {}
  for _, workspace in ipairs(layout) do
    workspace.path = root .. "/" .. workspace.name
    vim.fn.mkdir(workspace.path, "p")
    vim.list_extend(all_ids, workspace.ids)
  end
  write_fake_agent(root, agent, all_ids)
  local script = root .. "/session.lua"
  local setup = {
    "local root = " .. string.format("%q", root),
    "local agent = " .. string.format("%q", agent),
    "local layout = " .. vim.inspect(layout, { newline = " ", indent = "" }),
    "vim.g.luanphan_codex_sessions_dir = root .. '/codex-state'",
    "vim.g.luanphan_cursor_sessions_dir = root .. '/cursor-state'",
    "vim.g.luanphan_claude_sessions_dir = root .. '/claude-state'",
    "vim.g.luanphan_grok_sessions_dir = root .. '/grok-state'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_default_agent_file = root .. '/default'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.env.CODEX_HOME = root .. '/codex'",
    "vim.env.CODEX_SQLITE_HOME = root .. '/codex'",
    "vim.env.GROK_HOME = root .. '/grok'",
    "vim.env.TEST_AGENT_LOG = root .. '/invocations'",
    "vim.env.PATH = root .. '/bin:' .. vim.env.PATH",
    "vim.o.columns = 160",
    "local agents = require('luanphan.agents.main')",
    "assert(agents.set_default_agent(agent))",
    -- The live panes of one workspace: their session ids, sorted.
    "local function running(path)",
    "  local ids = {}",
    "  for _, instance in ipairs(agents.sessions.instances(false)) do",
    "    if instance.bufnr and instance.kind == agent and vim.uv.fs_realpath(instance.path) == vim.uv.fs_realpath(path) then",
    "      ids[#ids + 1] = vim.b[instance.bufnr].luanphan_view_thread_id",
    "    end",
    "  end",
    "  table.sort(ids)",
    "  return ids",
    "end",
  }
  local function stop_backend()
    if backend == "herdr" then
      vim.system({ hc, "server", "stop" }, { env = hc_env }):wait()
    else
      vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
    end
  end
  local function run(lines)
    write(script, vim.list_extend(vim.list_slice(setup), lines))
    local env = backend == "herdr" and ("export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. hc_session
      .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc) .. "; ") or ""
    local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
    if vim.v.shell_error ~= 0 then stop_backend() end
    assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  end

  -- Each workspace gets its panes, each pane its own session.
  run({
    "for _, workspace in ipairs(layout) do",
    "  vim.cmd.cd(workspace.path)",
    "  for _, id in ipairs(workspace.ids) do",
    "    vim.env.TEST_AGENT_THREAD = id",
    "    local buf = assert(agents.new(agent))",
    "    assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_thread_id == id end), 'a pane did not report its session ' .. id)",
    "  end",
    "  assert(agents.hide())",
    "end",
    "assert(vim.wait(3000, function() return #agents.sessions.list(agent) == 6 end), 'not every session was saved')",
    -- One pane gets a name from the sidebar.
    "vim.cmd.cd(layout[2].path)",
    "agents.toggle()",
    "local bar = agents.window_bar().bar",
    "local input = vim.ui.input",
    "vim.ui.input = function(_, callback) callback('my chat') end",
    "bar:rename_pane(bar.rows[bar.rows_by_buffer[vim.api.nvim_get_current_buf()]].item)",
    "vim.ui.input = input",
    "vim.wait(300)",
    "os.exit(0)",
  })
  -- A reboot: the backend goes away with every pane.
  stop_backend()
  run({
    "local named = 0",
    "for _, session in ipairs(agents.sessions.list(agent)) do if session.name == 'my chat' then named = named + 1 end end",
    "assert(named == 1, named .. ' saved sessions have the name')",
    "for _, workspace in ipairs(layout) do",
    "  vim.cmd.cd(workspace.path)",
    "  agents.toggle()",
    "  local expected = vim.deepcopy(workspace.ids)",
    "  table.sort(expected)",
    "  assert(vim.wait(5000, function() return vim.deep_equal(running(workspace.path), expected) end),",
    "    workspace.name .. ' did not get its panes back: ' .. vim.inspect(running(workspace.path)))",
    "  if workspace.name == 'workspace2' then",
    "    local bar = agents.window_bar().bar",
    "    local label = bar.rows[bar.rows_by_buffer[vim.api.nvim_get_current_buf()]].item.label",
    "    assert(label == 'my chat', 'the resumed chat lost its name: ' .. label)",
    "  end",
    "  agents.toggle()",
    "end",
    -- Each program was started again in its own folder with its own session.
    "for _, workspace in ipairs(layout) do",
    "  local path = vim.uv.fs_realpath(workspace.path)",
    "  for _, id in ipairs(workspace.ids) do",
    "    local function resumed()",
    "      return vim.iter(vim.fn.readfile(root .. '/invocations')):any(function(line) return line == '--resume|' .. path .. '|' .. id end)",
    "    end",
    "    assert(vim.wait(5000, resumed), workspace.name .. ' did not resume ' .. id .. ' in its folder: '",
    "      .. table.concat(vim.fn.readfile(root .. '/invocations'), ', '))",
    "  end",
    "end",
    -- A folder picked (<leader>wf) from inside the agents float: its running agent takes the focus.
    -- A folder with no agent switches the editor as before.
    "local worktree = require('luanphan.plugins.worktree').config()",
    "vim.cmd.cd(layout[1].path)",
    "agents.toggle()",
    "assert(agents.has_focus(), 'the agents float does not have focus')",
    "worktree.activate_folder(layout[2].path, agents)",
    "local target = vim.uv.fs_realpath(layout[2].path)",
    "assert(vim.wait(3000, function() return vim.fn.getcwd() == target end), 'did not switch to the folder: ' .. vim.fn.getcwd())",
    "assert(vim.wait(3000, function()",
    "  return vim.b.luanphan_view_kind == agent and vim.b.luanphan_view_thread_id == layout[2].ids[1]",
    "end), 'the agent of the folder did not get the focus: ' .. tostring(vim.b.luanphan_view_kind) .. ' ' .. tostring(vim.b.luanphan_view_thread_id))",
    "assert(agents.has_focus(), 'focus left the agents float')",
    "local empty = root .. '/no-agents'",
    "vim.fn.mkdir(empty, 'p')",
    "worktree.activate_folder(empty, agents)",
    "assert(vim.wait(3000, function() return vim.fn.getcwd() == vim.uv.fs_realpath(empty) end), 'did not switch to the folder without agents')",
    "assert(not agents.has_focus() and vim.bo.buftype ~= 'terminal', 'a folder without agents kept the focus in the agents float')",
  })
  stop_backend()
end

local function test_panel_shell_sessions(repo)
  local root = temp_root .. "/panel-shell"
  write_executable(root .. "/bin/mcodex", {
    "#!/bin/sh",
    [[printf 'pty=%s/%s/%s/%s/%s/%s\n' "$TERM" "$COLORTERM" "${NO_COLOR-unset}" "${TMUX-unset}" "${TMUX_PANE-unset}" "${TERM_PROGRAM-unset}"]],
    "exec cat",
  })
  local editor_lines = { "first", "second", "third" }
  for line = 4, 80 do editor_lines[line] = "line " .. line end
  write(root .. "/editor-source.txt", editor_lines)
  write(root .. "/editor-linked.txt", { "example", "reference" })
  local script = root .. "/session.lua"
  local terminal_socket = agent_socket(root .. "/floating")
  local setup = {
    "local root = " .. string.format("%q", root),
    "local terminal_socket = " .. string.format("%q", terminal_socket),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_codex_sessions_dir = root .. '/codex-state'",
    "vim.g.luanphan_cursor_sessions_dir = root .. '/cursor-state'",
    "vim.g.luanphan_claude_sessions_dir = root .. '/claude-state'",
    "vim.g.luanphan_grok_sessions_dir = root .. '/grok-state'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.env.PATH = root .. '/bin:' .. vim.env.PATH",
    "vim.env.ENV = nil",
    "vim.env.COLORTERM = nil",
    "vim.env.NO_COLOR = '1'",
    "vim.env.TMUX = '/example/socket,1,0'",
    "vim.env.TMUX_PANE = '%0'",
    "vim.env.TERM_PROGRAM = 'tmux'",
    "vim.env.TERM_PROGRAM_VERSION = '3.8'",
    "vim.o.termguicolors = true",
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns = 160",
    "vim.o.lines = 48",
    "vim.cmd.cd(root)",
    "local agents = require('luanphan.agents.main')",
    "local sessions = require('luanphan.agents.main').sessions",
    "local terminal = require('luanphan.view_container.terminal')",
    "local agent_id = '00000000-0000-4000-8000-000000000001'",
    "local function press(key) vim.fn.maparg(key, 'n', false, true).callback() end",
  }
  local function run(body)
    write(script, vim.list_extend(vim.list_slice(setup), vim.split(body, "\n", { plain = true })))
    local output = vim.fn.systemlist(child_nvim_luafile_command(repo, script))
    assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  end
  run([=[
local api = vim.api
local main_win = api.nvim_get_current_win()
local original_path = vim.fn.getcwd() .. '/editor-source.txt'
vim.cmd.edit(vim.fn.fnameescape(original_path))
local main_buf = api.nvim_get_current_buf()
api.nvim_win_set_cursor(main_win, { 2, 1 })
vim.wo[main_win].number, vim.wo[main_win].relativenumber, vim.wo[main_win].cursorline = true, true, true
vim.wo[main_win].signcolumn, vim.wo[main_win].statuscolumn = 'yes:2', '%s%l '
vim.wo[main_win].winhighlight = 'Normal:Visual'
local editors = require('luanphan.editor_window')
local main_appearance = editors.appearance(main_win)
local function check_tile_appearance(win)
  local appearance = editors.appearance(win)
  for _, option in ipairs({ 'number', 'relativenumber', 'cursorline', 'signcolumn', 'statuscolumn' }) do
    assert(appearance[option] == main_appearance[option], 'editor tile lost ' .. option)
  end
  assert(appearance.winhighlight:find('NormalFloat:Visual', 1, true), 'editor tile lost its editor background')
  local title = api.nvim_win_get_config(win).title
  local name = vim.fs.basename(api.nvim_buf_get_name(api.nvim_win_get_buf(win)))
  assert(appearance.winbar == '' and title and title[#title][1] == '[' .. name .. ']',
    'the border does not name the editor tile: ' .. vim.inspect(title))
end
local function feed(lhs)
  api.nvim_feedkeys(vim.keycode((lhs:gsub('<leader>', vim.g.mapleader))), 'xt', false)
end
-- <leader>np from a code buffer opens the agents panel with a fresh terminal pane (and no extra agent).
feed('<leader>np')
assert(vim.wait(3000, function() return vim.b[api.nvim_get_current_buf()].luanphan_view_kind == 'terminal' end),
  'leader-np from a code buffer did not open a terminal pane in the agents panel')
local cold_shell = api.nvim_get_current_buf()
assert(#agents.instances(false) == 1, 'leader-np from a code buffer opened more than one pane: ' .. #agents.instances(false))
vim.cmd.stopinsert()
feed('<leader>a')
assert(api.nvim_get_current_win() == main_win and vim.fn.bufwinid(cold_shell) == -1,
  'leader-a did not hide the agents panel opened by leader-np and return to the code buffer')
terminal.stop(cold_shell)
assert(vim.wait(3000, function() return not api.nvim_buf_is_valid(cold_shell) end), 'cold shell did not close')
local agent = assert(agents.new('codex', { thread_id = agent_id, view_mode = true }))
assert(vim.wait(3000, function()
  return vim.tbl_contains(vim.api.nvim_buf_get_lines(agent, 0, -1, false),
    'pty=xterm-256color/truecolor/unset/unset/unset/unset')
end), 'the native agent inherited the GUI launcher terminal environment')
assert(vim.env.NO_COLOR == '1' and vim.env.TMUX == '/example/socket,1,0', 'starting an agent changed the editor environment')
vim.defer_fn(function() api.nvim_input('CTRL_L_PROBE<C-l>_KEPT<CR><Esc>') end, 20)
api.nvim_feedkeys('i', 'xt!', false)
assert(vim.wait(3000, function()
  return vim.tbl_contains(api.nvim_buf_get_lines(agent, 0, -1, false), 'CTRL_L_PROBE_KEPT')
end), 'Ctrl+L reached the agent in terminal input mode')
vim.cmd("normal! m'")
api.nvim_win_call(main_win, function()
  vim.cmd("normal! 4Gm'")
  api.nvim_win_set_cursor(0, { 2, 1 })
end)
press('<leader>ne')
local editor = api.nvim_get_current_win()
assert(editor ~= main_win and api.nvim_get_current_buf() == main_buf, 'editor tile did not share the main buffer')
-- The tile goes on from the editor's jump list, not from the agent terminal's.
api.nvim_feedkeys(vim.keycode('<C-o>'), 'xt', false)
assert(api.nvim_get_current_win() == editor and api.nvim_get_current_buf() == main_buf
  and api.nvim_win_get_cursor(editor)[1] == 4, 'Ctrl+O in the editor tile did not follow the editor jump list')
-- The key as a GUI sends it: Ctrl+I, apart from Tab, which goes to the next tab.
api.nvim_feedkeys(api.nvim_eval([["\<*C-i>"]]), 'xt', false)
assert(api.nvim_get_current_win() == editor and vim.deep_equal(api.nvim_win_get_cursor(editor), { 2, 1 }),
  'Ctrl+I in the editor tile did not return from the editor jump')
assert(vim.deep_equal(api.nvim_win_get_cursor(main_win), { 2, 1 }), 'a jump in the editor tile moved the editor')
vim.cmd.edit(vim.fn.fnameescape(vim.fn.getcwd() .. '/editor-linked.txt'))
local jumped_buf = api.nvim_get_current_buf()
api.nvim_feedkeys(vim.keycode('<C-o>'), 'xt', false)
assert(api.nvim_get_current_win() == editor and api.nvim_get_current_buf() == main_buf
  and vim.deep_equal(api.nvim_win_get_cursor(editor), { 2, 1 }), 'Ctrl+O in the editor tile did not return from another file')
vim.cmd('normal! G')
api.nvim_feedkeys(vim.keycode('<C-o>'), 'xt', false)
assert(vim.wo[editor].number and vim.deep_equal(api.nvim_win_get_cursor(editor), { 2, 1 }), 'editor tile lost source options or position')
check_tile_appearance(editor)
assert(api.nvim_win_get_config(editor).border[1][2] == 'DiagnosticOk', 'focused editor tile has no green border')
local function tile_key(key, condition)
  api.nvim_feedkeys(vim.keycode(key), 'xt', false)
  assert(vim.wait(1000, condition), 'editor tile did not handle ' .. key)
end
tile_key('<C-h>', function() return api.nvim_get_current_buf() == agent end)
assert(api.nvim_win_get_config(editor).border[1] == '┌', 'unfocused editor tile kept its focus border')
-- The jumps made in the tile are in the editor's list too, and the editor looks as before.
local function jumps(win)
  return vim.tbl_map(function(jump) return jump.bufnr .. ':' .. jump.lnum end, vim.fn.getjumplist(win)[1])
end
assert(vim.tbl_contains(jumps(editor), jumped_buf .. ':1') and vim.deep_equal(jumps(main_win), jumps(editor)),
  'leaving the editor tile did not share its jumps with the editor')
assert(api.nvim_win_get_buf(main_win) == main_buf and vim.deep_equal(api.nvim_win_get_cursor(main_win), { 2, 1 })
  and vim.deep_equal(editors.appearance(main_win), main_appearance), 'sharing the tile jumps moved or restyled the editor')
api.nvim_win_call(main_win, function()
  local view = vim.fn.winsaveview()
  vim.cmd('keepjumps keepalt buffer ' .. jumped_buf)
  local shown = editors.appearance(main_win)
  vim.cmd('keepjumps keepalt buffer ' .. main_buf)
  vim.fn.winrestview(view)
  assert(vim.deep_equal(shown, main_appearance), 'a file from the tile jumps took tile options into the editor')
end)
tile_key('<C-l>', function() return api.nvim_get_current_win() == editor end)
local function editor_sidebar_row()
  local anchor = require('luanphan.view_container').group_anchor(vim.fn.bufwinid(agent))
  local bar = vim.w[anchor].luanphan_window_bar
  local lines = api.nvim_buf_get_lines(api.nvim_win_get_buf(bar), 0, -1, false)
  for index, line in ipairs(lines) do
    if vim.trim(line) == 'Editor · editor-source.txt' then return index, bar end
  end
end
local row, bar = editor_sidebar_row()
assert(row and api.nvim_win_get_cursor(bar)[1] == row, 'agent sidebar did not follow the editor tile')
tile_key('<C-h>', function() return api.nvim_get_current_buf() == agent end)
press('<leader>e')
api.nvim_win_set_cursor(bar, { row, 0 })
press('<CR>')
assert(api.nvim_get_current_win() == editor, 'agent sidebar row did not focus the editor tile')
local right = api.nvim_win_get_config(editor).col
tile_key('<C-S-h>', function() return api.nvim_win_get_config(editor).col < right end)
assert(api.nvim_get_current_win() == editor, 'moving editor tile lost focus')
tile_key('<C-S-l>', function() return api.nvim_win_get_config(editor).col == right end)
-- The panel's tabs, from the editor tile too: another tab, and back to this one with its editor tile.
local agent_page = vim.b[agent].luanphan_view_page
press('<leader>ntp')
local other_tab = api.nvim_get_current_buf()
assert(vim.b[other_tab].luanphan_view_page ~= agent_page and vim.fn.bufwinid(agent) == -1, 'leader-ntp on the editor tile opened no tab')
press('gt')
assert(api.nvim_get_current_buf() == agent and vim.fn.bufwinid(other_tab) == -1, 'gt did not return to the first tab')
editor = assert(require('luanphan.view_container.editor').window(require('luanphan.view_container').group_anchor(api.nvim_get_current_win())),
  'the tab came back without its editor tile')
api.nvim_set_current_win(editor)
for _, key in ipairs({ '<Tab>', '<S-Tab>', 'gt', 'gT', '<D-S-h>', '<D-S-l>', 'g2' }) do
  tile_key(key, function() return api.nvim_get_current_buf() == other_tab end)
  press('gt')
  assert(api.nvim_get_current_buf() == agent)
  editor = assert(require('luanphan.view_container.editor').window(require('luanphan.view_container').group_anchor(api.nvim_get_current_win())))
  api.nvim_set_current_win(editor)
end
terminal.stop(other_tab)
assert(vim.wait(3000, function() return not api.nvim_buf_is_valid(other_tab) end), 'the shell of the other tab did not close')
assert(api.nvim_get_current_win() == editor, 'closing a tab that is not on screen moved the focus')
local insert_border
vim.defer_fn(function()
  insert_border = api.nvim_win_get_config(editor).border[1][2]
  api.nvim_input('<Esc>')
end, 20)
api.nvim_feedkeys('i', 'xt!', false)
assert(insert_border == 'LuanphanTileInputBorder', 'editor insert mode has no orange border')
api.nvim_buf_set_lines(main_buf, 2, 3, false, { 'shared edit' })
vim.fn.winrestview({ lnum = 20, col = 1, topline = 15 })
local saved_view = vim.fn.winsaveview()
agents.toggle()
assert(api.nvim_get_current_win() == main_win and not api.nvim_win_is_valid(editor), 'hiding agents left its editor tile open')
assert(vim.deep_equal(api.nvim_win_get_cursor(main_win), { 2, 1 }) and api.nvim_get_current_line() == 'second',
  'editor tile moved the main cursor')
assert(api.nvim_buf_get_lines(main_buf, 2, 3, false)[1] == 'shared edit', 'editor tile did not share edits')
local editor_tiles = require('luanphan.view_container.editor')
local views = require('luanphan.view_container')
local function current_editor_tile()
  local term_win = vim.fn.bufwinid(agent)
  if term_win ~= -1 then return editor_tiles.window(views.group_anchor(term_win)) end
end
agents.toggle()
local reopened = assert(current_editor_tile(), 'reopening agents did not restore the editor tile')
local reopened_view = api.nvim_win_call(reopened, vim.fn.winsaveview)
assert(api.nvim_win_get_buf(reopened) == main_buf and reopened_view.lnum == saved_view.lnum
  and reopened_view.col == saved_view.col and reopened_view.topline == saved_view.topline,
  'reopening agents lost the editor file, cursor, or scroll position')
api.nvim_set_current_win(reopened)
-- The panel's <leader>n and tile-size keys work on the editor tile, and the file keeps none of them elsewhere.
assert(vim.fn.maparg('<leader>na', 'n', false, true).buffer == 1 and vim.fn.maparg('<leader>nA', 'n', false, true).buffer == 1,
  'the editor tile has no keys for a new agent')
local even_width = api.nvim_win_get_width(reopened)
press('->')
local shifted_right = api.nvim_win_get_width(reopened)
assert(shifted_right ~= even_width, '-> on the editor tile did not shift tile widths')
press('-<lt>')
local shifted_left = api.nvim_win_get_width(reopened)
assert(shifted_left ~= shifted_right, '-< on the editor tile did not shift tile widths')
press('-=')
assert(api.nvim_win_get_width(reopened) == even_width, '-= on the editor tile did not restore equal tile widths')
press('<leader>np')
local tile_shell = api.nvim_get_current_buf()
assert(tile_shell ~= agent and vim.bo[tile_shell].buftype == 'terminal' and current_editor_tile() == reopened,
  'leader-np on the editor tile did not open a terminal tile beside it')
for _, key in ipairs({ '<leader>np', '<leader>ntp', '<leader>nta', '<leader>ntA', '<leader>na', '<leader>nA', '<leader>nr', '-=', '->', '-<lt>' }) do
  local mapped = api.nvim_buf_call(main_buf, function() return vim.fn.maparg(key, 'n', false, true) end)
  assert((key == '<leader>np' and mapped.buffer ~= 1) or vim.tbl_isempty(mapped),
    'the file kept the panel key ' .. key .. ' off the editor tile')
end
terminal.stop(tile_shell)
assert(vim.wait(3000, function() return not api.nvim_buf_is_valid(tile_shell) end), 'the terminal opened from the editor tile did not close')
api.nvim_set_current_win((assert(current_editor_tile(), 'closing a terminal tile closed the editor tile')))
vim.cmd.quit()
vim.wait(30, function() return false end)
assert(not current_editor_tile(), 'closing the editor tile immediately recreated it')
assert(not editor_sidebar_row(), 'closing the editor tile left its sidebar entry behind')
agents.toggle()
assert(api.nvim_get_current_win() == main_win and vim.fn.bufwinid(agent) == -1, 'hiding agents did not return to the editor')
-- <leader>np from a code buffer while an agent is already running toggles agents up and tiles a terminal beside it.
feed('<leader>np')
assert(vim.wait(3000, function() return vim.b[api.nvim_get_current_buf()].luanphan_view_kind == 'terminal' end),
  'leader-np from a code buffer did not launch a terminal pane beside the running agent')
local from_code = api.nvim_get_current_buf()
assert(from_code ~= agent and vim.fn.bufwinid(agent) ~= -1
  and vim.b[from_code].luanphan_view_page == vim.b[agent].luanphan_view_page,
  'leader-np from a code buffer did not toggle agents up and tile a terminal on the agent tab')
vim.cmd.stopinsert()
feed('<leader>a')
assert(api.nvim_get_current_win() == main_win and vim.fn.bufwinid(from_code) == -1,
  'leader-a did not return to the code buffer after leader-np')
terminal.stop(from_code)
assert(vim.wait(3000, function() return not api.nvim_buf_is_valid(from_code) end), 'terminal opened from code buffer did not close')
local unnamed = api.nvim_create_buf(true, false)
api.nvim_set_current_buf(unnamed)
agents.toggle()
press('<leader>ne')
assert(api.nvim_get_current_buf() == unnamed and current_editor_tile(), 'could not open an unnamed editor tile')
agents.toggle()
api.nvim_win_set_buf(main_win, main_buf)
api.nvim_buf_delete(unnamed, {})
agents.toggle()
assert(not current_editor_tile(), 'a deleted unnamed buffer restored an editor tile')
-- <leader>o goes from the agents to the editor, and from the editor back to the agents with its
-- file in the editor tile; there it takes the file back to the editor.
api.nvim_set_current_win(vim.fn.bufwinid(agent))
press('<leader>o')
assert(api.nvim_get_current_win() == main_win and vim.fn.bufwinid(agent) == -1, 'leader-o on the agent did not go to the editor')
api.nvim_win_set_cursor(main_win, { 3, 0 })
press('<leader>o')
local swapped = current_editor_tile()
assert(swapped and api.nvim_get_current_win() == swapped and api.nvim_win_get_buf(swapped) == main_buf
  and api.nvim_win_get_cursor(swapped)[1] == 3, 'leader-o in the editor did not bring its file to the agents editor tile')
press('<leader>o')
assert(api.nvim_get_current_win() == main_win and vim.fn.bufwinid(agent) == -1 and api.nvim_win_get_buf(main_win) == main_buf,
  'leader-o on the editor tile did not take the file back to the editor')
agents.toggle()
if current_editor_tile() then
  api.nvim_set_current_win(current_editor_tile())
  vim.cmd.quit()
  vim.wait(30, function() return false end)
end
local sidebar = vim.w[views.group_anchor(vim.fn.bufwinid(agent))].luanphan_window_bar
for _, text in ipairs(api.nvim_buf_get_lines(api.nvim_win_get_buf(sidebar), 0, -1, false)) do
  assert(vim.trim(text) ~= 'Editor', 'a deleted unnamed buffer left an editor row in the sidebar')
end
-- <leader>kW on the agents closes every file, the editor tile's too: the tile goes, the terminal
-- takes its room back, and the tile does not return with the agents.
api.nvim_set_current_win(vim.fn.bufwinid(agent))
local function agent_area()
  local win = vim.fn.bufwinid(agent)
  return api.nvim_win_get_width(win) * api.nvim_win_get_height(win)
end
local full_area = agent_area()
press('<leader>ne')
assert(current_editor_tile() and agent_area() < full_area, 'could not open an editor tile beside the agent')
api.nvim_set_current_win(vim.fn.bufwinid(agent))
press('<leader>kW')
assert(vim.wait(1000, function() return not current_editor_tile() and agent_area() == full_area end),
  'closing the editor file left its tile or its room behind')
agents.toggle()
agents.toggle()
assert(not current_editor_tile(), 'a closed editor file brought its tile back')
local linked = vim.fn.getcwd() .. '/editor-linked.txt'
local function command_click(path, line, col)
  assert(agents.focus('codex', agent, { view_mode = true }))
  local term_win = api.nvim_get_current_win()
  local reference = ('./%s:%d:%d'):format(vim.fs.basename(path), line, col)
  require('luanphan.view_container.terminal').send(agent, '\n' .. reference .. '\n')
  local row
  assert(vim.wait(3000, function()
    for index, text in ipairs(api.nvim_buf_get_lines(agent, 0, -1, false)) do
      if vim.trim(text) == reference then row = index end
    end
    return row ~= nil
  end), 'terminal did not print a reference')
  local mouse = vim.fn.getmousepos
  vim.fn.getmousepos = function() return { winid = term_win, line = row, column = 1 } end
  local result = vim.fn.maparg('<D-LeftMouse>', 'n', false, true).callback()
  vim.fn.getmousepos = mouse
  assert(result == '<Ignore>', 'Cmd+click did not consume the terminal reference')
  assert(vim.wait(3000, function() return api.nvim_buf_get_name(0) == path end), 'file link did not open')
  assert(api.nvim_win_get_config(0).relative == 'editor' and api.nvim_win_is_valid(term_win), 'file link closed the agents')
  assert(vim.deep_equal(api.nvim_win_get_cursor(0), { line, col - 1 }), 'file link lost its location')
  check_tile_appearance(api.nvim_get_current_win())
  return api.nvim_get_current_win()
end
local linked_tile = command_click(linked, 2, 3)
assert(command_click(original_path, 1, 2) == linked_tile, 'Cmd+click opened a second editor tile')
assert(command_click(linked, 2, 3) == linked_tile)
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. 'o'), 'xt', false)
assert(api.nvim_get_current_win() == main_win and api.nvim_buf_get_name(0) == linked
  and vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 2 }), 'open in main editor lost the tile file or position')
assert(not api.nvim_win_is_valid(linked_tile), 'open in main editor left the tile visible')
assert(vim.deep_equal(editors.appearance(main_win), main_appearance), 'the reused editor window took on tile options')
agents.toggle()
local returned = assert(current_editor_tile(), 'open in main editor discarded the saved tile')
assert(api.nvim_win_get_buf(returned) == vim.fn.bufnr(linked)
  and vim.deep_equal(api.nvim_win_get_cursor(returned), { 2, 2 }), 'open in main editor lost the tile file or cursor')
agents.toggle()
local special = api.nvim_create_buf(false, true)
api.nvim_open_win(special, false, { split = 'left', win = main_win })
vim.cmd.quit()
assert(not api.nvim_win_is_valid(main_win), 'fixture did not close the last regular editor window')
agents.toggle()
api.nvim_set_current_win(assert(current_editor_tile()))
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. 'o'), 'xt', false)
assert(require('luanphan.editor_window').is_editor(api.nvim_get_current_win())
  and api.nvim_buf_get_name(0) == linked and vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 2 }),
  'open in main editor did not create a regular editor window')
assert(vim.deep_equal(editors.appearance(api.nvim_get_current_win()), main_appearance), 'the new split took on tile options')
agents.toggle()
api.nvim_set_current_win(assert(current_editor_tile()))
vim.cmd.quit()
assert(vim.wait(1000, function() return not current_editor_tile() end))
-- A tile opened from a terminal reference or from the file picker closes with <leader>kw pressed
-- on the agent. Pressed on the tile, it keeps the tile's file and closes the others.
local function close_files_from(win, label)
  api.nvim_set_current_win(win)
  press('<leader>kW')
  assert(vim.wait(1000, function() return not current_editor_tile() and agent_area() == full_area end),
    label .. ': closing the files left the editor tile open')
  agents.toggle()
  agents.toggle()
  assert(not current_editor_tile(), label .. ': a closed editor file brought its tile back')
end
local function pick_file(path)
  assert(agents.focus('codex', agent, { view_mode = true }))
  vim.cmd.edit(vim.fn.fnameescape(path))
  return assert(vim.wait(1000, function() return current_editor_tile() ~= nil end) and current_editor_tile(),
    'the picked file did not open in an editor tile')
end
local other_file = vim.fn.getcwd() .. '/editor-other.txt'
vim.fn.writefile({ 'other' }, other_file)
local function keep_tile_file(tile_win, label)
  local other = vim.fn.bufadd(other_file)
  vim.bo[other].buflisted = true
  vim.fn.bufload(other)
  local tile_buf = api.nvim_win_get_buf(tile_win)
  api.nvim_set_current_win(tile_win)
  press('<leader>kW')
  assert(current_editor_tile() == tile_win and api.nvim_win_get_buf(tile_win) == tile_buf and api.nvim_buf_is_valid(tile_buf),
    label .. ': closing other files on the tile closed its own file')
  assert(not api.nvim_buf_is_valid(other), label .. ': closing other files on the tile kept another file')
end
command_click(linked, 2, 3)
close_files_from(vim.fn.bufwinid(agent), 'reference')
keep_tile_file(command_click(linked, 2, 3), 'reference')
close_files_from(vim.fn.bufwinid(agent), 'reference, after the tile')
pick_file(linked)
close_files_from(vim.fn.bufwinid(agent), 'picker')
keep_tile_file(pick_file(linked), 'picker')
close_files_from(vim.fn.bufwinid(agent), 'picker, after the tile')
press('<leader>np')
local first = vim.api.nvim_get_current_buf()
assert(vim.b[first].luanphan_view_kind == 'terminal', 'new terminal did not create a shell')
press('<leader>e')
assert(vim.bo.filetype == 'agent-window-bar', 'could not focus the sidebar from the shell')
press('<leader>np')
local second = vim.api.nvim_get_current_buf()
assert(first ~= second and vim.b[second].luanphan_view_kind == 'terminal', 'sidebar reused the first shell')
for _, buf in ipairs({ agent, first, second }) do
  local win = vim.fn.bufwinid(buf)
  assert(win ~= -1 and vim.w[win].luanphan_view_anchor, 'shell and agent do not share the tiled panel')
end
local function tile(buf) return api.nvim_win_get_config(vim.fn.bufwinid(buf)) end
assert(tile(agent).col < tile(first).col and tile(first).col == tile(second).col and tile(first).row < tile(second).row,
  'the tiles are not in the order the agent and shells were opened')
assert(agents.send_selection('terminal') == false, 'shell was accepted as an agent prompt destination')
local marker = 'PANEL_SHELL_OUTPUT'
local send = require('luanphan.view_container.terminal').send
send(first, [==[stty -icanon min 1 time 0 -echo; printf '\neditor-runtime=%s/%s\n' "${VIM-unset}" "${VIMRUNTIME-unset}"; dd bs=1 count=1 2>/dev/null | od -An -tu1; stty icanon echo]==] .. '\n')
assert(vim.wait(3000, function()
  return vim.tbl_contains(api.nvim_buf_get_lines(first, 0, -1, false), 'editor-runtime=unset/unset')
end), 'plain shell inherited the parent editor runtime')
api.nvim_set_current_win(vim.fn.bufwinid(first))
vim.defer_fn(function() api.nvim_input('<C-l><Esc>') end, 20)
api.nvim_feedkeys('i', 'xt!', false)
assert(vim.wait(3000, function()
  return vim.iter(api.nvim_buf_get_lines(first, 0, -1, false)):any(function(line) return vim.trim(line) == '12' end)
end), 'Ctrl+L did not reach the plain shell')
send(first,
  "printf '\\n%s\\n' " .. marker .. "; seq 1 150 | sed 's/^/history-line-/'\n")
assert(vim.wait(3000, function()
  return vim.tbl_contains(vim.api.nvim_buf_get_lines(first, 0, -1, false), 'history-line-150')
end, 20), 'plain shell could not execute a command')
send(second, [[seq 1 60 | sed 's/^/primary-line-/'; printf '\033[?1049h\033[2J\033[H%s\n' alternate-view]] .. '\n')
assert(vim.wait(3000, function()
  return vim.tbl_contains(vim.api.nvim_buf_get_lines(second, 0, -1, false), 'alternate-view')
end, 20), 'shell did not switch to its alternate screen')
local ids = { vim.b[first].luanphan_view_thread_id, vim.b[second].luanphan_view_thread_id }
assert(#sessions.list('terminal') == 2 and ids[1] ~= ids[2], 'shell slots were not saved independently')
local session_file = vim.g.luanphan_terminal_sessions_dir .. '/' .. ids[1] .. '.json'
local function saved_use()
  return vim.json.decode(vim.fn.readfile(session_file)[1]).last_used
end
local initial_use = saved_use()
assert(agents.focus('terminal', first, { view_mode = true }))
assert(agents.focus('terminal', second, { view_mode = true }))
assert(agents.focus('terminal', first, { view_mode = true }))
local last_focus = vim.b[first].luanphan_view_used_at
assert(saved_use() == initial_use, 'moving tile focus wrote the session file inline')
assert(vim.wait(2000, function() return saved_use() == last_focus end), 'last tile focus was not persisted')
local previous_use = vim.b[second].luanphan_view_last_used
api.nvim_set_current_win(vim.fn.bufwinid(second))
assert(vim.wait(1000, function() return vim.b[second].luanphan_view_last_used > previous_use end),
  'native window focus did not record the selected tile')
local second_file = vim.g.luanphan_terminal_sessions_dir .. '/' .. ids[2] .. '.json'
local function saved_position()
  return vim.json.decode(vim.fn.readfile(second_file)[1]).pane_order
end
local initial_position = saved_position()
press('<C-S-k>')
press('<C-S-h>')
assert(api.nvim_win_get_config(vim.fn.bufwinid(second)).col < api.nvim_win_get_config(vim.fn.bufwinid(agent)).col,
  'reordering did not move the shell to the left tile')
assert(saved_position() == initial_position, 'moving tiles saved their positions inline')
vim.fn.writefile(ids, root .. '/ids')
assert(agents.open('codex', agent, { view_mode = true }))
vim.cmd('qa!')
]=])
  local positions = vim.system({ "tmux", "-S", agent_socket(script), "list-panes", "-a", "-F", "#{@luanphan-pane-order}" },
    { text = true }):wait()
  assert_true(positions.code == 0 and vim.deep_equal(vim.fn.sort(vim.split(vim.trim(positions.stdout), "\n")), { "1", "2", "3" }),
    "quitting before the debounce did not save all three pane positions to tmux")
  run([=[
agents.toggle()
assert(vim.b.luanphan_view_thread_id == agent_id, 'restored shells took focus from the agent')
local shells = {}
for _, item in ipairs(sessions.instances(false)) do
  if item.kind == 'terminal' then shells[vim.b[item.bufnr].luanphan_view_thread_id] = item end
end
local ids = vim.fn.readfile(root .. '/ids')
assert(vim.tbl_count(shells) == 2, 'panel did not recreate both shell slots')
local function is_left_of_agent(buf)
  local shell = vim.api.nvim_win_get_config(vim.fn.bufwinid(buf))
  return shell.col < vim.api.nvim_win_get_config(0).col
end
assert(is_left_of_agent(assert(shells[ids[2]]).bufnr), 'reattach lost the shell tile position')
for _, id in ipairs(ids) do
  local item = assert(shells[id], 'restored shell lost its saved ID')
  assert(item.path == vim.fn.getcwd() and terminal.running(item.bufnr), 'restored shell has the wrong working directory')
  assert(vim.fn.bufwinid(item.bufnr) ~= -1, 'restored shell was missing from the tiled panel')
  if id == ids[1] then
    assert(vim.wait(4000, function()
      local lines = vim.tbl_map(vim.trim, vim.api.nvim_buf_get_lines(item.bufnr, 0, -1, false))
      return vim.tbl_contains(lines, 'PANEL_SHELL_OUTPUT') and vim.tbl_contains(lines, 'history-line-150')
    end), 'reattaching lost shell scrollback')
  else
    local function has_line(text)
      local lines = vim.tbl_map(vim.trim, vim.api.nvim_buf_get_lines(item.bufnr, 0, -1, false))
      return vim.tbl_contains(lines, text)
    end
    assert(vim.wait(4000, function() return has_line('alternate-view') end), 'reattaching lost the alternate screen')
    require('luanphan.view_container.terminal').send(item.bufnr, [[printf '\033[?1049l']] .. '\n')
    assert(vim.wait(4000, function() return has_line('primary-line-1') and has_line('primary-line-60') end),
      'reattaching while in the alternate screen lost primary scrollback')
  end
end
require('luanphan.view_container.terminal').send(shells[ids[1]].bufnr, 'exit\n')
assert(vim.wait(3000, function() return #sessions.list('terminal') == 1 end, 20),
  'exiting a shell did not remove its saved slot')

vim.g.luanphan_floating_tmux_socket = terminal_socket
vim.g.luanphan_floating_tmux_config = '/dev/null'
local floating = require('luanphan.view_container.floating')
floating.toggle()
-- tmux paints after its server answers; until then Agents stays on screen instead of the editor.
assert(vim.iter(sessions.instances(false)):any(function(item) return vim.fn.bufwinid(item.bufnr) ~= -1 end),
  'Agents closed before Floating Terminal painted')
assert(vim.wait(3000, function() return vim.b.luanphan_floating_terminal and vim.b.luanphan_tmux_pane ~= nil end),
  'floating terminal did not attach')
local floating_win = vim.api.nvim_get_current_win()
for _, item in ipairs(sessions.instances(false)) do
  assert(vim.fn.bufwinid(item.bufnr) == -1, 'opening Floating Terminal left an Agents window visible')
end
local function tmux(socket, ...)
  local result = vim.system(vim.list_extend({ 'tmux', '-S', socket }, { ... }), { text = true }):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
local terminal_pid = tmux(terminal_socket, 'list-panes', '-a', '-F', '#{pane_pid}')
assert(terminal_pid:match('^%d+$'), 'agent processes appeared in the floating terminal server')
agents.toggle()
assert(vim.b.luanphan_view_thread_id == agent_id, 'could not reopen the agent panel')
assert(not vim.api.nvim_win_is_valid(floating_win), 'opening Agents left a Floating Terminal window visible')
tmux(vim.env.LUANPHAN_AGENT_TMUX_SOCKET, 'kill-server')
assert(vim.wait(3000, function()
  return #sessions.instances(false) == 0 and vim.api.nvim_win_get_config(0).relative == ''
end), 'server loss left stale agent panes')
assert(#sessions.list('codex') == 1 and #sessions.list('terminal') == 1, 'server loss removed active session records')
assert(tmux(terminal_socket, 'list-panes', '-a', '-F', '#{pane_pid}') == terminal_pid, 'server loss affected the floating terminal')
agents.toggle()
assert(vim.wait(3000, function()
  return #sessions.instances(false) == 2 and vim.b.luanphan_view_thread_id == agent_id
end), 'same editor could not recover the original agent and shell slots')
local shell = assert(vim.iter(sessions.instances(false)):find(function(item) return item.kind == 'terminal' end))
assert(is_left_of_agent(shell.bufnr), 'recovering the server lost the shell tile position')
]=])
end

-- An isolated hc core for one test, and a Neovim child with its agents panel on it. Nothing when hc
-- is not installed.
local function herdr_fixture(repo, name, session_prefix)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if vim.fn.executable(hc) == 0 then
    print("skip " .. name .. ": herdr-core is not installed")
    return
  end
  local root = temp_root .. "/" .. name
  -- Each herdr test gets its own short XDG_STATE_HOME (hc limits socket path length, and the runner
  -- cleans up $SMOKE_TMP/state-*/herdr-core/* on exit) so saved panes/workspaces from an earlier
  -- test in the same shard never leak into the next test's sidebar.
  local state_dir = uv.fs_realpath(assert(uv.fs_mkdtemp((vim.env.SMOKE_TMP or "/tmp") .. "/state-XXXXXX")))
  local session = session_prefix .. uv.os_getpid()
  local script = root .. "/session.lua"
  local setup = {
    -- The test's own settings, not the user's.
    "vim.g.luanphan_global_settings_path = " .. string.format("%q", root .. "/settings.toml"),
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns, vim.o.lines = 120, 40",
    "vim.env.FROM_NVIM = 'nvim-env'",
    "vim.cmd.cd(" .. string.format("%q", root) .. ")",
    "local herdr = require('luanphan.agents.main')",
    "local terminal = require('luanphan.view_container.terminal')",
    "local hc = " .. string.format("%q", hc),
    "local function text(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\\n') end",
    "local function wait(label, check) assert(vim.wait(10000, check, 50), 'timeout waiting for ' .. label) end",
    "local function app_layout()",
    "  local request = vim.json.encode({ jsonrpc = '2.0', id = 1, method = 'doc.get', params = { name = 'herdr-app' } }) .. '\\n'",
    "  local out = vim.system({ hc, 'connect' }, { text = true, stdin = request, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait().stdout",
    "  return vim.json.encode(vim.json.decode(vim.split(out, '\\n')[1]).result.value or vim.NIL)",
    "end",
  }
  local function child(body)
    write(script, vim.list_extend(vim.list_slice(setup), vim.split(body, "\n", { plain = true })))
    local env = "export XDG_STATE_HOME=" .. vim.fn.shellescape(state_dir)
      .. " NVIM_RECENT_PATHS_FILE=" .. vim.fn.shellescape(root .. "/recent-paths.json")
      .. " LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. session
      .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc) .. "; "
    local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
    return vim.v.shell_error == 0, table.concat(output, "\n")
  end
  local function stop()
    vim.system({ hc, "server", "stop" }, { env = { HC_SESSION = session, XDG_STATE_HOME = state_dir } }):wait()
    vim.fn.delete(state_dir, "rf")
  end
  vim.fn.mkdir(root, "p")
  write(root .. "/settings.toml", { "[agents]", 'backend = "herdr"' })
  return root, session, hc, child, stop
end

-- The agents panel on a real herdr-core (hc) server, picked by [agents] backend: the program gets Neovim's environment and
-- the window's size; titles and scrollback come through hc's raw stream; the terminal lives in hc,
-- where other clients see it; a second Neovim adopts it with its history; stopping removes it.
local function test_herdr_agents_panel(repo)
  local root, _, _, child, stop = herdr_fixture(repo, "herdr-panel", "smk")
  if not root then return end
  -- Asks its terminal for the background and text colors, and prints the answer.
  write(root .. "/ask-colors.py", {
    "import os, sys, tty, termios, select, time",
    "fd = sys.stdin.fileno(); old = termios.tcgetattr(fd); tty.setraw(fd)",
    [[os.write(1, b"\033]11;?\033\\\033]10;?\007")]],
    "got = b''; end = time.time() + 1",
    "while time.time() < end:",
    "    r, _, _ = select.select([fd], [], [], 0.05)",
    "    if r: got += os.read(fd, 200)",
    "termios.tcsetattr(fd, termios.TCSADRAIN, old)",
    [[print('ANSWER=' + got.decode().replace('\x1b', 'ESC').replace('\x07', 'BEL'))]],
  })
  -- The setting: herdr unless the file says tmux; a file without it gets the line added.
  local settings = require("luanphan.global_settings")
  assert_true(settings.read(root .. "/new.toml").agents.backend == "herdr", "default backend")
  assert_true(table.concat(vim.fn.readfile(root .. "/new.toml"), "\n"):find('backend = "herdr"', 1, true) ~= nil, "backend line not added")
  write(root .. "/tmux.toml", { "[agents]", 'backend = "tmux"' })
  assert_true(settings.read(root .. "/tmux.toml").agents.backend == "tmux", "tmux backend setting")
  assert_true(settings.read(root .. "/new.toml").agents.prioritize_tasks == true, "agent tasks first by default")
  assert_true(table.concat(vim.fn.readfile(root .. "/tmux.toml"), "\n"):find("prioritize_tasks = true", 1, true) ~= nil,
    "the prioritize_tasks line was not added")
  write(root .. "/off.toml", { "[agents]", "prioritize_tasks = false" })
  assert_true(settings.read(root .. "/off.toml").agents.prioritize_tasks == false, "agent-task setting off")
  -- Nested dotted subtables preserve custom values and fill missing defaults.
  write(root .. "/usage.toml", { "[navigation]", "jump_history = true", "", "[agents]", 'backend = "tmux"', "",
    "[agents.usage.codex]", "enabled = false", "", "[agents.usage.cursor]", "detail = false" })
  local parsed = settings.read(root .. "/usage.toml")
  assert_true(parsed.navigation.jump_history == true and parsed.agents.backend == "tmux",
    "settings around nested sections were lost")
  assert_true(parsed.agents.usage.codex.enabled == false and parsed.agents.usage.cursor.detail == false
    and parsed.agents.usage.cursor.enabled == true and parsed.agents.usage.claude.enabled == true,
    "nested usage settings were wrong: " .. vim.inspect(parsed.agents.usage))
  assert_true(parsed.agents.usage.codex.session == true and parsed.agents.usage.claude.show == "used",
    "nested usage defaults missing: " .. vim.inspect(parsed.agents.usage))
  local ok, output = child([=[
assert(herdr.new("terminal"))
local buf = vim.api.nvim_get_current_buf()
local address = vim.b[buf].luanphan_hc_terminal
assert(address and terminal.running(buf), "hc pane buffer")
-- A prompt is the screen ending in `$`: bash as sh prints `sh-5.2$`, dash (Ubuntu's sh) just `$`.
wait("shell prompt", function() return text(buf):find("%$%s*$") ~= nil end)
terminal.send(buf, "printf '\\033]0;hc-title\\007'; echo env=$FROM_NVIM; stty size; for i in $(seq 1 120); do echo row-$i; done\r")
wait("output", function() return text(buf):find("row%-120") ~= nil end)
wait("title", function() return vim.b[buf].term_title == "hc-title" end)
-- hc answers its programs' color questions with what Neovim told it: the colorscheme's colors,
-- not hc's own.
local colors = require("luanphan.terminal_colors")
assert(vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg, "the colorscheme sets no background")
local expected = (colors.answer("\27]11;?", "\27\\"):gsub("\27", "ESC")) .. (colors.answer("\27]10;?", "\7"):gsub("\27", "ESC"):gsub("\7", "BEL"))
terminal.send(buf, "python3 ask-colors.py\r")
wait("the colors a program gets", function() return text(buf):find("ANSWER=%S") ~= nil end)
assert(text(buf):match("ANSWER=(%S*)") == expected, "a program got the colors " .. text(buf):match("ANSWER=(%S*)") .. ", not " .. expected)
assert(text(buf):find("\nenv=nvim%-env%s*\n"), "the program did not get Neovim's environment")
-- The launcher deletes its launch file (it holds Neovim's environment), and nothing else.
local launch_files = vim.fn.glob(vim.fs.dirname(vim.fn.tempname()) .. "/*-hc-launch*", false, true)
assert(#launch_files == 0, "launch file left behind: " .. table.concat(launch_files, ", "))
local win = vim.fn.win_findbuf(buf)[1]
local size = (vim.api.nvim_win_get_height(win) - (vim.wo[win].winbar == "" and 0 or 1)) .. " " .. vim.api.nvim_win_get_width(win)
assert(text(buf):find("\n" .. size .. "%s*\n"), "terminal size is not " .. size)
assert(text(buf):find("\nrow%-1%s*\n"), "scrollback is missing row-1")
-- Unsynchronized full-screen+scrollback reprints (`CSI 2 J CSI 3 J CSI H` + large history, as
-- emitted by inline Ink TUIs like cursor-agent) are coalesced and collapsed into one atomic write
-- so Neovim never paints a superseded frame or streams old lines top-to-bottom.
local saw_frame1, saw_torn = false, false
local check_frames = true
local function inspect_frame()
  if not check_frames then return end
  local snapshot = text(buf)
  if snapshot:find("FRAME1_ONLY", 1, true) then saw_frame1 = true end
  if snapshot:find("FRAME2_TOP", 1, true) and not snapshot:find("FRAME2_END", 1, true) then saw_torn = true end
end
vim.api.nvim_buf_attach(buf, false, {
  on_lines = function()
    if not check_frames then return true end
    vim.schedule(inspect_frame)
  end,
})
local frame_ns = vim.api.nvim_create_namespace("test_clear_coalesce")
vim.api.nvim_set_decoration_provider(frame_ns, {
  on_win = function(_, _, b)
    if b == buf then inspect_frame() end
    return false
  end,
})
terminal.send(buf, "python3 -c \"import sys; pad='x'*80; m1='FRAME1'+'_ONLY'; m2='FRAME2'+'_TOP'; m3='FRAME2'+'_END'; f1='\\x1b[2J\\x1b[3J\\x1b[H\\x1b]0;frame-1\\x07'+m1+'\\n'+'\\n'.join(f'f1-{i:03d} '+pad for i in range(200))+'\\n'; f2='\\x1b[2J\\x1b[3J\\x1b[H\\x1b]0;frame-2\\x07'+m2+'\\n'+'\\n'.join(f'f2-{i:03d} '+pad for i in range(200))+'\\n'+m3+'\\n'; sys.stdout.write(f1+f2); sys.stdout.flush()\"\r")
wait("coalesced full-clear reprint", function() return text(buf):find("FRAME2_END", 1, true) ~= nil end)
wait("title from collapsed reprint", function() return vim.b[buf].term_title == "frame-2" end)
check_frames = false
vim.api.nvim_set_decoration_provider(frame_ns, {})
assert(not saw_frame1, "superseded full-clear frame was painted before being collapsed")
assert(not saw_torn, "full-clear reprint was painted mid-stream before FRAME2_END arrived")
-- A live-following window whose cursor sits a few lines above the bottom (like an inline TUI
-- input prompt) must stay at the bottom across `CSI 2 J CSI 3 J CSI H` reprints instead of
-- snapping back to line 1, and a 35 ms mid-reprint stall must not flush a torn top half.
local saw_top_snap, saw_slow_torn = false, false
local check_slow = true
local function inspect_slow()
  if not check_slow then return end
  local snapshot = text(buf)
  if snapshot:find("SLOW_TOP", 1, true) and not snapshot:find("SLOW_END", 1, true) then saw_slow_torn = true end
  local v = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  if v.topline == 1 and vim.api.nvim_buf_line_count(buf) > vim.api.nvim_win_get_height(win) then
    saw_top_snap = true
  end
end
local slow_ns = vim.api.nvim_create_namespace("test_clear_view_pin")
vim.api.nvim_set_decoration_provider(slow_ns, {
  on_win = function(_, w, b)
    if w == win and b == buf then inspect_slow() end
    return false
  end,
})
terminal.send(buf, "python3 -c \"import sys, time; print('SLOW'+'_ARMED', flush=True); time.sleep(0.15); pad='y'*80; a='\\x1b[2J\\x1b[3J\\x1b[H'+'SLOW'+'_TOP\\n'+'\\n'.join(f's-{i:03d} '+pad for i in range(120))+'\\n'; b='\\n'.join(f's-{i:03d} '+pad for i in range(120,220))+'\\n'+'SLOW'+'_END\\n'; sys.stdout.write(a); sys.stdout.flush(); time.sleep(0.035); sys.stdout.write(b); sys.stdout.flush()\"\r")
wait("slow reprint armed", function() return text(buf):find("SLOW_ARMED", 1, true) ~= nil end)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-\\><C-n>", true, false, true), "nx", false)
local pre_lines = vim.api.nvim_buf_line_count(buf)
local pre_top = math.max(1, pre_lines - vim.api.nvim_win_get_height(win) + 1)
vim.api.nvim_win_call(win, function()
  vim.fn.winrestview({ topline = pre_top, lnum = math.max(1, pre_lines - 5), col = 0, leftcol = 0 })
end)
terminal.save_view(win, buf)
assert(not terminal.is_scrolled(buf), "bottom viewport with cursor above last line was marked scrolled")
wait("slow full-clear reprint finished", function() return text(buf):find("SLOW_END", 1, true) ~= nil end)
vim.wait(30)
vim.cmd("redraw")
inspect_slow()
check_slow = false
vim.api.nvim_set_decoration_provider(slow_ns, {})
local post_view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
local win_h = vim.api.nvim_win_get_height(win)
local slow_end_line
for idx, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
  if line:find("SLOW_END", 1, true) then slow_end_line = idx end
end
assert(not saw_slow_torn, "slow full-clear reprint with 35 ms pause was painted mid-stream")
assert(not saw_top_snap and slow_end_line and post_view.topline <= slow_end_line and slow_end_line < post_view.topline + win_h,
  "full-clear reprint lost the bottom viewport: " .. vim.inspect({
    mode = vim.api.nvim_get_mode().mode,
    pre_lines = pre_lines,
    pre_top = pre_top,
    live_top_pre = terminal.live_topline(win, buf),
    post_lines = vim.api.nvim_buf_line_count(buf),
    post_view = post_view,
    slow_end_line = slow_end_line,
    win_h = win_h,
  }))
-- The status is hc's own. This report puts the state last, which the panel's own decoder cannot
-- read, so the status can only have come from hc; hc drops it when the program ends.
terminal.send(buf, "sh -c 'printf \"\\033]7501;app=demo:state=blocked:kind=question\\007\"; sleep 30'\r")
wait("the status hc reports", function() return vim.b[buf].luanphan_view_status == "blocked" end)
terminal.send(buf, "\3")
wait("the status cleared when the program ended", function() return vim.b[buf].luanphan_view_status == "clear" end)
-- A shell says when a command starts and how it ended (prompt marks): hc keeps no status for a
-- shell at its prompt, so the pane reads the marks itself.
terminal.send(buf, "printf '\\033]133;C\\007'; read x; printf '\\033]133;D;3\\007'\r")
wait("a running command's status", function() return vim.b[buf].luanphan_view_status == "working" end)
terminal.send(buf, "\r")
wait("a failed command's status", function() return vim.b[buf].luanphan_view_status == "error" end)
-- A program in that command reports its own status through hc. When it ends, hc's status ends
-- too, before or after the shell's word arrives: the pane is left with how the command went.
terminal.send(buf, "printf '\\033]133;C\\007'; sh -c 'printf \"\\033]7501;app=demo:state=blocked\\007\"; read x'; printf '\\033]133;D;0\\007'\r")
wait("the status of a program in the command", function() return vim.b[buf].luanphan_view_status == "blocked" end)
terminal.send(buf, "\r")
wait("the command's result after its program ended", function() return vim.b[buf].luanphan_view_status == "done" end)
vim.wait(200)
assert(vim.b[buf].luanphan_view_status == "done", "the command's result was lost: " .. tostring(vim.b[buf].luanphan_view_status))
-- A pane that finishes while another window has focus: only its row turns green and its
-- workspace moves to the top of the bar. Focus stays where it was; looking at the pane clears it.
assert(vim.b[buf].luanphan_view_finished, "a pane that finished in focus was not marked")
local bar = herdr.window_bar().bar
local root_dir = vim.fn.getcwd()
local finished_dir = root_dir .. "/finished-ws"
vim.fn.mkdir(finished_dir, "p")
vim.cmd.cd(finished_dir)
assert(herdr.new("terminal"))
local sibling_buf = vim.api.nvim_get_current_buf()
assert(herdr.new("terminal"))
local done_buf = vim.api.nvim_get_current_buf()
assert(sibling_buf ~= done_buf, "the second pane is the first one")
wait("the finishing pane's prompt", function() return text(done_buf):find("%$%s*$") ~= nil end)
vim.cmd.cd("..")
bar:refresh()
wait("both workspaces in the bar", function()
  return bar.rows[1] and bar.rows[1].group.id ~= finished_dir and bar.rows_by_buffer[done_buf] ~= nil
end)
vim.cmd.stopinsert()
vim.api.nvim_set_current_win(bar.win)
terminal.send(done_buf, "printf '\\033]133;C\\007'; read x; printf '\\033]133;D;0\\007'\r")
wait("the out-of-focus pane working", function() return vim.b[done_buf].luanphan_view_status == "working" end)
terminal.send(done_buf, "\r")
wait("the out-of-focus pane marked finished", function() return vim.b[done_buf].luanphan_view_finished == true end)
assert(vim.api.nvim_get_current_win() == bar.win, "finishing moved the focus")
assert(bar.rows[1].group.id == finished_dir, "the finished pane's workspace is not on top: " .. bar.rows[1].group.id)
local finished_ns = vim.api.nvim_create_namespace("LuanphanWindowBarFinished")
local function green(pane)
  local index = bar.rows_by_buffer[pane]
  local marks = vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(bar.win), finished_ns,
    { index - 1, 0 }, { index - 1, -1 }, { details = true })
  return marks[1] ~= nil and marks[1][4].line_hl_group == "LuanphanWindowBarFinished"
end
assert(green(done_buf), "the finished pane's row is not highlighted")
assert(not green(sibling_buf), "the other pane in the workspace is highlighted too")
assert(not vim.b[sibling_buf].luanphan_view_finished, "the other pane in the workspace is marked")
-- Going to the workspace through its other pane keeps the mark: only entering the pane clears it.
bar:select(bar.rows[bar.rows_by_buffer[sibling_buf]])
wait("the other pane focused", function() return vim.api.nvim_get_current_buf() == sibling_buf end)
vim.wait(150)
assert(vim.b[done_buf].luanphan_view_finished and green(done_buf), "focusing the other pane cleared the mark")
bar:select(bar.rows[bar.rows_by_buffer[done_buf]])
wait("the finished pane focused", function() return vim.api.nvim_get_current_buf() == done_buf end)
wait("the mark cleared once looked at", function() return not vim.b[done_buf].luanphan_view_finished and not green(done_buf) end)
assert(bar.rows[1].group.id == finished_dir, "the workspace moved back after the mark cleared")
-- Starting to work moves a workspace to the top too, without the mark; the latest start or
-- finish wins. B starts (B, A), A starts (A, B), B finishes (B, A).
terminal.send(done_buf, "printf '\\033]133;C\\007'; read x; printf '\\033]133;D;0\\007'\r")
wait("B working", function() return vim.b[done_buf].luanphan_view_status == "working" end)
assert(bar.rows[1].group.id == finished_dir, "B's workspace left the top")
terminal.send(buf, "printf '\\033]133;C\\007'; read x; printf '\\033]133;D;0\\007'\r")
wait("A's workspace on top once working", function()
  return vim.b[buf].luanphan_view_status == "working" and bar.rows[1].group.id == root_dir
end)
assert(not vim.b[buf].luanphan_view_finished and not green(buf), "a working pane is marked")
terminal.send(done_buf, "\r")
wait("B's workspace back on top once finished", function()
  return vim.b[done_buf].luanphan_view_status == "done" and bar.rows[1].group.id == finished_dir
end)
assert(vim.b[buf].luanphan_view_status == "working", "A finished before B")
terminal.send(buf, "\r")
wait("A finished", function() return vim.b[buf].luanphan_view_status == "done" end)
for _, pane in ipairs({ sibling_buf, done_buf }) do
  vim.system({ hc, "kill", vim.b[pane].luanphan_hc_terminal }, { env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait()
  vim.system({ hc, "rm", vim.b[pane].luanphan_hc_terminal }, { env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait()
end
wait("the finished workspace's panes gone", function()
  return not vim.api.nvim_buf_is_valid(done_buf) or not terminal.running(done_buf)
end)
vim.api.nvim_set_current_win(vim.fn.win_findbuf(buf)[1] or vim.api.nvim_get_current_win())
-- The same for an agent whose status hc reports, while focus is in another pane's tile.
local agent_dir = vim.fn.getcwd() .. "/agent-ws"
vim.fn.mkdir(agent_dir, "p")
local agent_env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION }
local function hc_pane(address)
  for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[candidate].luanphan_hc_terminal == address then return candidate end
  end
end
local reporter = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", agent_dir,
  "--", "/bin/sh", "-c", "printf '\\033]7501;app=codex:state=working\\007'; read line; printf '\\033]7501;app=codex:state=done\\007'; sleep 30" },
  { text = true, env = agent_env }):wait().stdout)
wait("the reporting agent as a pane", function() return hc_pane(reporter.address) ~= nil end)
local agent_buf = hc_pane(reporter.address)
wait("the reporting agent working", function() return vim.b[agent_buf].luanphan_view_status == "working" end)
herdr.toggle()
if not vim.fn.win_findbuf(buf)[1] then herdr.toggle() end
wait("the first pane's tile", function() return vim.fn.win_findbuf(buf)[1] ~= nil end)
vim.api.nvim_set_current_win(vim.fn.win_findbuf(buf)[1])
terminal.send(agent_buf, "\r")
wait("the reporting agent marked finished", function() return vim.b[agent_buf].luanphan_view_finished == true end)
assert(vim.api.nvim_get_current_buf() == buf, "finishing moved the focus")
wait("the reporting agent's workspace on top", function() return bar.rows[1] and bar.rows[1].group.id == agent_dir end)
assert(green(agent_buf), "the reporting agent's row is not highlighted")
-- A pane that finishes in focus is marked and moved to the top too; the mark stays until focus
-- leaves the pane and comes back.
terminal.send(buf, "printf '\\033]133;C\\007'; read x; printf '\\033]133;D;0\\007'\r")
wait("the focused pane working", function() return vim.b[buf].luanphan_view_status == "working" end)
terminal.send(buf, "\r")
wait("the focused pane's workspace on top", function() return bar.rows[1] and bar.rows[1].group.id == root_dir end)
wait("the focused pane marked", function() return vim.b[buf].luanphan_view_finished == true and green(buf) end)
local buf_win = vim.api.nvim_get_current_win()
vim.cmd.stopinsert()
vim.api.nvim_set_current_win(bar.win)
assert(vim.b[buf].luanphan_view_finished and green(buf), "leaving the pane cleared its mark")
vim.api.nvim_set_current_win(buf_win)
wait("the mark cleared on coming back", function() return not vim.b[buf].luanphan_view_finished and not green(buf) end)
vim.system({ hc, "kill", reporter.address }, { env = agent_env }):wait()
vim.system({ hc, "rm", reporter.address }, { env = agent_env }):wait()
-- A workspace switch hides it, as it does the tmux panel, and it opens for the new folder.
local other = vim.fn.getcwd() .. "/other"
vim.fn.mkdir(other, "p")
require("luanphan.plugins.worktree").config()
assert(_G._luanphan_wt_test.switch_to(other, "folder"), "switch folder")
assert(herdr.panel.visible() == nil, "herdr panel still visible after a workspace switch")
assert(herdr.container:context() == other, "herdr panel context " .. herdr.container:context())
]=])
  stop()
  assert_true(ok, output)
end

-- External terminals from the herdr app, helper agents, app layout RPC, and cursor-painting
-- programs (drawn_cursor) running in the agents panel on herdr-core.
local function test_herdr_external_and_drawn_cursor(repo)
  local root, _, _, child, stop = herdr_fixture(repo, "herdr-ext", "sme")
  if not root then return end
  local ok, output = child([=[
assert(herdr.new("terminal"))
local buf = vim.api.nvim_get_current_buf()
local address = vim.b[buf].luanphan_hc_terminal
assert(address and terminal.running(buf), "hc pane buffer")
local bar = herdr.window_bar().bar
-- A terminal the herdr app starts in a space joins the panel while Neovim runs. Its kind (and so
-- its icon) is the program hc sees in it: a shell first, then the agent that reports itself.
local app_env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION }
local started = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", vim.fn.getcwd(),
  "--label", "herdr.space=sp1", "--label", "herdr.tab=tb1", "--", "/bin/sh", "-c",
  "read line; printf '\\033]7501;app=codex:state=working\\007'; sleep 30" }, { text = true, env = app_env }):wait().stdout)
local function app_pane()
  for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[candidate].luanphan_hc_terminal == started.address then return candidate end
  end
end
wait("the app's terminal as a pane", function() return app_pane() ~= nil end)
local app_buf = app_pane()
assert(terminal.running(app_buf), "the app's terminal is not attached")
assert(vim.b[app_buf].luanphan_view_kind == "terminal", "a shell from the app is a " .. tostring(vim.b[app_buf].luanphan_view_kind))
local function listed_as(kind)
  return vim.iter(herdr.instances()):any(function(item) return item.bufnr == app_buf and item.kind == kind end)
end
assert(listed_as("terminal"), "the app's terminal is not listed in the panel")
-- The key is pressed until it lands: one sent while the attach is still starting is lost.
wait("the pane's kind following its program", function()
  if vim.b[app_buf].luanphan_view_kind == "codex" and listed_as("codex") then return true end
  terminal.send(app_buf, "\r")
end)
wait("the app terminal's status", function() return vim.b[app_buf].luanphan_view_status == "working" end)
wait("the panel's labels on the app's terminal", function()
  local labels = vim.json.decode(vim.system({ hc, "get", started.address, "--json" }, { text = true, env = app_env }):wait().stdout).labels
  local ok, data = pcall(vim.json.decode, labels.luanphan or "")
  return labels["luanphan-panel"] == "agents" and ok and data.kind == "codex" and data.external == true
end)
-- An agent another agent starts with a plain `hc run`, in no app space, joins the panel too; a
-- plain program started that way does not.
local function pane_of(address)
  for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[candidate].luanphan_hc_terminal == address then return candidate end
  end
end
local helper = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", vim.fn.getcwd(),
  "--", "/bin/sh", "-c", "printf '\\033]7501;app=codex:state=working\\007'; sleep 30" }, { text = true, env = app_env }):wait().stdout)
local plain = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", vim.fn.getcwd(),
  "--", "/bin/sh", "-c", "sleep 30" }, { text = true, env = app_env }):wait().stdout)
wait("the helper agent as a pane", function() return pane_of(helper.address) ~= nil end)
assert(vim.b[pane_of(helper.address)].luanphan_view_kind == "codex",
  "the helper agent is a " .. tostring(vim.b[pane_of(helper.address)].luanphan_view_kind))
vim.wait(300)
assert(pane_of(plain.address) == nil, "a plain program outside the app joined the panel")
for _, started_here in ipairs({ helper, plain }) do
  vim.system({ hc, "kill", started_here.address }, { env = app_env }):wait()
  vim.system({ hc, "rm", started_here.address }, { env = app_env }):wait()
end
wait("the helper agent's pane gone", function() return pane_of(helper.address) == nil end)
-- A shell the app opens with no `herdr.space` label joins once the app's layout lists it in a
-- space; one of another machine's space does not (its address names that machine's terminal).
local function layout_rpc(method, params)
  local request = vim.json.encode({ jsonrpc = "2.0", id = 1, method = method, params = params }) .. "\n"
  local out = vim.system({ hc, "connect" }, { text = true, stdin = request, env = app_env }):wait().stdout
  return vim.json.decode(vim.split(out, "\n")[1])
end
local function add_to_layout(address, machine)
  for _ = 1, 5 do
    local current = layout_rpc("doc.get", { name = "herdr-app" }).result
    local layout = type(current.value) == "table" and current.value or {}
    layout.spaces = type(layout.spaces) == "table" and layout.spaces or {}
    table.insert(layout.spaces, { id = "sp-" .. address, name = "", folder = vim.fn.getcwd(), machine = machine, tabs = {
      { id = "tb-" .. address, name = "", root = { id = "tb-" .. address, type = "row", children = {
        { id = "pd-" .. address, type = "block", content = { terminal = address } },
      } } },
    } })
    if not layout_rpc("doc.set", { name = "herdr-app", value = layout, version = current.version }).error then return end
  end
  error("could not add " .. address .. " to the app layout")
end
local app_shell = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", vim.fn.getcwd(),
  "--", "/bin/sh", "-c", "sleep 30" }, { text = true, env = app_env }):wait().stdout)
local remote_shell = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", vim.fn.getcwd(),
  "--", "/bin/sh", "-c", "sleep 30" }, { text = true, env = app_env }):wait().stdout)
vim.wait(200)
assert(pane_of(app_shell.address) == nil, "a shell outside the app layout joined the panel")
add_to_layout(remote_shell.address, "other-machine")
add_to_layout(app_shell.address)
wait("the app layout's shell as a pane", function() return pane_of(app_shell.address) ~= nil end)
assert(vim.b[pane_of(app_shell.address)].luanphan_view_kind == "terminal",
  "the app layout's shell is a " .. tostring(vim.b[pane_of(app_shell.address)].luanphan_view_kind))
assert(pane_of(remote_shell.address) == nil, "a terminal of another machine's space joined the panel")
for _, started_here in ipairs({ app_shell, remote_shell }) do
  vim.system({ hc, "kill", started_here.address }, { env = app_env }):wait()
  vim.system({ hc, "rm", started_here.address }, { env = app_env }):wait()
end
wait("the app layout shell's pane gone", function() return pane_of(app_shell.address) == nil end)
-- A program that hides the terminal's cursor and paints its own, one cell in reverse video (the
-- cursor agent does): the terminal's real cursor sits on that cell, follows it, and leaves when
-- an update paints none. The program draws from where it left the cursor, so its lines stay whole.
-- It also counts the times its terminal changed size (the cursor agent draws its whole chat again
-- on each one).
local painter = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", vim.fn.getcwd(),
  "--label", "herdr.space=sp1", "--label", "herdr.tab=tb1", "--", "/bin/sh", "-c", [[stty -echo
resized=0 failed=0
trap 'resized=$((resized + 1))' WINCH
printf '\033]7501;app=cursor-agent:state=idle\007\033[?25l'
printf 'intro\r\n> ab\033[7m \033[27m\r\n'
while [ "$failed" -lt 100 ]; do
  if ! read line; then failed=$((failed + 1)); continue; fi
  case "$line" in
    type) printf '\033[1A\033[2K> abc\033[7m \033[27m\r\n' ;;
    plain) printf '\033[1A\033[2K> abc\r\n' ;;
    before) printf 'BEFORE %s.\r\n' "$resized" ;;
    after) printf 'AFTER %s.\r\n' "$resized" ;;
    end) printf 'END\r\n' ;;
    ?*) printf 'STRAY\r\n' ;;
  esac
done]] }, { text = true, env = app_env }):wait().stdout)
local function painter_pane()
  for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[candidate].luanphan_hc_terminal == painter.address then return candidate end
  end
end
wait("the painting program as a pane", function() return painter_pane() ~= nil end)
local paint_buf = painter_pane()
wait("the painting program's kind", function() return vim.b[paint_buf].luanphan_view_kind == "cursor" end)
-- It came with a tab of its own, which is not on screen.
assert(vim.fn.bufwinid(paint_buf) == -1 and vim.b[paint_buf].luanphan_view_page ~= vim.b[buf].luanphan_view_page,
  "a terminal of another program did not get a tab of its own")
bar:select(bar.rows[bar.rows_by_buffer[paint_buf]], true)
wait("the painting program's window", function() return vim.fn.win_findbuf(paint_buf)[1] ~= nil end)
vim.wait(100) -- opening it in view mode leaves terminal mode a moment later
local paint_win = vim.fn.win_findbuf(paint_buf)[1]
vim.api.nvim_set_current_win(paint_win)
-- In terminal mode the window's cursor is the terminal's: the row it is on, and the cell.
local function terminal_cursor()
  if vim.api.nvim_get_mode().mode ~= "t" then return "" end
  local row, column = unpack(vim.api.nvim_win_get_cursor(paint_win))
  return (vim.api.nvim_buf_get_lines(paint_buf, row - 1, row, false)[1] or "") .. "|" .. column
end
-- Neovim stays in terminal mode only while it waits for keys, so the steps run from a timer and
-- the last one leaves the mode. Each step: a check, and a line for the program (or none), sent
-- again every half second until the check holds (one sent while the attach starts is lost; not
-- more often, as each line makes output).
local function in_terminal_mode(steps)
  local step, failed, since, asked = 1, nil, vim.uv.now(), 0
  local watcher = assert(vim.uv.new_timer())
  watcher:start(50, 50, vim.schedule_wrap(function()
    if watcher:is_closing() then return end
    if steps[step] and steps[step][3]() then step, since, asked = step + 1, vim.uv.now(), 0 end
    local current = steps[step]
    if current and vim.uv.now() - since > 10000 then
      failed = "timeout waiting for " .. current[1] .. ": the cursor is at " .. vim.inspect(terminal_cursor())
    end
    if not current or failed then
      watcher:stop()
      watcher:close()
      return vim.api.nvim_input("<C-\\><C-n>")
    end
    if current[2] and vim.uv.now() - asked >= 500 then
      asked = vim.uv.now()
      terminal.send(paint_buf, current[2] .. "\r")
    end
  end))
  vim.api.nvim_feedkeys("i", "xt!", false)
  assert(not failed, failed)
  assert(step > #steps, "left terminal mode at step " .. step)
end
in_terminal_mode({
  { "the real cursor on the painted cell", "type", function() return terminal_cursor() == "> abc |5" end },
  { "the real cursor back at the program's own place", "plain", function()
    return terminal_cursor() == "|0" and text(paint_buf):find("\n> abc%s*\n") ~= nil
  end },
  { "the real cursor on the painted cell again", "type", function() return terminal_cursor() == "> abc |5" end },
})
assert(text(paint_buf):find("intro%s*\n> abc %s*\n%s*$"), "the painting program's lines are broken: " .. vim.inspect(text(paint_buf)))
-- A workspace switch (the window shrinks, shows another buffer, and comes back) attaches the
-- pane again: its screen is written afresh, and the real cursor is on the painted cell again
-- though the program wrote nothing. The program's terminal keeps its size through it all: a
-- terminal left without a client for a moment would go to hc's own size and back.
in_terminal_mode({ { "the program's count of size changes", "before", function() return text(paint_buf):find("BEFORE %d+%.") ~= nil end } })
for round = 1, 2 do
  local paint_job, paint_width = vim.luanphan_agent_hc.buffers[paint_buf].job, vim.api.nvim_win_get_width(paint_win)
  local blank = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_width(paint_win, 20); vim.api.nvim_win_set_buf(paint_win, blank)
  vim.wait(150)
  vim.api.nvim_win_set_width(paint_win, paint_width); vim.api.nvim_win_set_buf(paint_win, paint_buf)
  wait("the painting program's pane attached again", function()
    local pane = vim.luanphan_agent_hc.buffers[paint_buf]
    return pane.job ~= nil and pane.job ~= paint_job and pane.whole == pane.job
  end)
  vim.wait(150)
  in_terminal_mode({
    { "the real cursor on the painted cell after switch " .. round, nil, function() return terminal_cursor() == "> abc |5" end },
  })
end
-- Putting the cursor there takes asking the terminal where it is. The answers are not input for
-- the program: its next line arrives clean.
in_terminal_mode({ { "the program's count of size changes", "after", function() return text(paint_buf):find("AFTER %d+%.") ~= nil end } })
local sizes_before, sizes_after = text(paint_buf):match("BEFORE (%d+)%."), text(paint_buf):match("AFTER (%d+)%.")
assert(sizes_before == sizes_after, ("attaching again changed the program's terminal size %d times"):format(sizes_after - sizes_before))
in_terminal_mode({ { "the program's answer to a line", "end", function() return text(paint_buf):find("END") ~= nil end } })
assert(not text(paint_buf):find("STRAY"), "the program was sent something it did not ask for: " .. vim.inspect(text(paint_buf)))
herdr.focus("terminal", buf, { view_mode = true })
vim.system({ hc, "kill", painter.address }, { env = app_env }):wait()
wait("the painting program's pane closing", function() return painter_pane() == nil or not terminal.running(paint_buf) end)
vim.system({ hc, "kill", started.address }, { env = app_env }):wait()
wait("the pane closing with the app's terminal", function() return app_pane() == nil or not terminal.running(app_buf) end)
-- Its tile is gone: the first pane has the panel to itself again, at its window's size.
wait("the first pane's size after the app's tile closed", function()
  local shown = vim.fn.win_findbuf(buf)[1]
  if not shown then return false end
  local info = vim.json.decode(vim.system({ hc, "get", address, "--json" }, { text = true, env = app_env }):wait().stdout)
  local rows = vim.api.nvim_win_get_height(shown) - (vim.wo[shown].winbar == "" and 0 or 1)
  return info.cols == vim.api.nvim_win_get_width(shown) and info.rows == rows
end)
]=])
  stop()
  assert_true(ok, output)
end

-- Resize handling, flicker-free re-attach, OSC 8 labelled links, panel/jump switches, and
-- restart adoption on herdr-core.
local function test_herdr_resize_links_and_adoption(repo)
  local root, _, _, child, stop = herdr_fixture(repo, "herdr-adopt", "sma")
  if not root then return end
  local ok, output = child([=[
assert(herdr.new("terminal"))
local buf = vim.api.nvim_get_current_buf()
local address = vim.b[buf].luanphan_hc_terminal
assert(address and terminal.running(buf), "hc pane buffer")
wait("shell prompt", function() return text(buf):find("%$%s*$") ~= nil end)
terminal.send(buf, "printf '\\033]0;hc-title\\007'; for i in $(seq 1 120); do echo row-$i; done\r")
wait("output", function() return text(buf):find("row%-120") ~= nil end)
wait("title", function() return vim.b[buf].term_title == "hc-title" end)
local win = vim.fn.win_findbuf(buf)[1]
-- Another client (the herdr app) takes the terminal's size; refocusing Neovim gives it back.
local hc_env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION }
local function hc_size()
  local info = vim.json.decode(vim.system({ hc, "get", address, "--json" }, { text = true, env = hc_env }):wait().stdout)
  return info.cols .. " " .. info.rows
end
local own = hc_size()
local other = vim.fn.jobstart({ hc, "attach", address }, { pty = true, width = 50, height = 20, env = hc_env })
wait("the other client's size", function() return hc_size() == "50 20" end)
vim.fn.chansend(other, "\27[I")
vim.wait(150)
assert(hc_size() == "50 20", "the other client did not keep the size")
vim.api.nvim_exec_autocmds("FocusGained", {})
wait("nvim's size back", function() return hc_size() == own end)
vim.fn.jobstop(other)
-- A size change that reverts within one redraw (a layout switch) rewraps Neovim's copy of the
-- screen; the pane attaches again and shows the whole screen.
local function marker_at_edge()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local width = vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff
  for _, line in ipairs(lines) do
    if line:find("END$") and vim.fn.strdisplaywidth(line) == width then return true end
  end
end
terminal.send(buf, "nvim -u NONE -i NONE -c 'set laststatus=2 statusline=%=END'\r")
wait("a full-screen program's status line", marker_at_edge)
local width = vim.api.nvim_win_get_width(win)
vim.api.nvim_win_set_width(win, 20); vim.cmd("redraw")
vim.api.nvim_win_set_width(win, width); vim.cmd("redraw")
wait("the status line after a brief resize", marker_at_edge)
-- A workspace switch: the pane's window shrinks and shows another buffer in the same tick, then
-- the pane comes back at its old size. Neovim rewrapped it while it was hidden.
local other_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_width(win, 20); vim.api.nvim_win_set_buf(win, other_buf)
vim.wait(150)
vim.api.nvim_win_set_width(win, width); vim.api.nvim_win_set_buf(win, buf)
wait("the status line after the pane is shown again", marker_at_edge)
-- A pane that only goes out of view and comes back at its size is untouched: showing it starts
-- no new attach, so a workspace switch costs nothing.
vim.wait(150)
local attach_job = vim.luanphan_agent_hc.buffers[buf].job
vim.api.nvim_win_set_buf(win, other_buf)
vim.wait(120)
vim.api.nvim_win_set_buf(win, buf)
vim.wait(220)
assert(vim.luanphan_agent_hc.buffers[buf].job == attach_job, "showing an untouched pane attached again")
assert(marker_at_edge(), "the pane lost its screen after it was hidden and shown")
-- A re-attach must swap the whole screen in at once. hc sends a fresh screen as a clear and then
-- the rows over several reads; shown one read at a time it is blank or half-filled for a frame (a
-- flicker). Force several re-attaches (each window resize settles into one) and sample the buffer
-- at a high rate: it must never drop to a partly filled screen.
local function filled_rows()
  local n = 0
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find("%S") then n = n + 1 end
  end
  return n
end
local baseline = filled_rows()
local worst = baseline
local sampler = assert(vim.uv.new_timer())
sampler:start(0, 3, vim.schedule_wrap(function()
  if vim.fn.bufwinid(buf) == -1 then return end
  local n = filled_rows()
  if n < worst then worst = n end
end))
for _, w in ipairs({ width - 8, width, width - 8, width }) do
  local prev = vim.luanphan_agent_hc.buffers[buf].job
  vim.api.nvim_win_set_width(win, w)
  vim.cmd("redraw")
  wait("re-attach at width " .. w, function()
    local pane = vim.luanphan_agent_hc.buffers[buf]
    return pane.job ~= nil and pane.job ~= prev and pane.whole == pane.job
  end)
  vim.wait(60)
end
sampler:stop()
sampler:close()
assert(worst >= baseline - 2, "flicker during re-attach: the screen dropped to " .. worst
  .. " filled rows from " .. baseline)
vim.api.nvim_win_set_width(win, width)
vim.cmd("redraw")
wait("the status line after the resize test", function()
  return filled_rows() >= baseline - 2
end)
terminal.send(buf, "\27")
vim.wait(100)
terminal.send(buf, ":qa!\r")
assert(vim.wait(10000, function() return text(buf):find("%$%s*$") ~= nil end, 50), "the shell is not back:\n" .. text(buf):sub(-600))
-- The terminal lives in hc, where any client reads the same output.
local read = vim.system({ hc, "read", address, "--lines", "200" }, { text = true, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait()
assert(read.stdout:find("row%-120"), "hc does not have the output: " .. read.stdout)
-- A link with a label: the label's cells carry the address. A click on the label opens it, also
-- after the pane attached again, when hc no longer sends the link.
local references = require("luanphan.terminal_references")
local opened_url
references.open_url = function(url) opened_url = url end
terminal.send(buf, "printf 'see \\033]8;;https://example.com/acl?region=a\\033\\\\\\033[4mThe Label\\033[24m\\033]8;;\\033\\\\ plain\\n'\r")
local function label_position()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for row = #lines, 1, -1 do
    local column = lines[row]:find("see The Label plain", 1, true)
    if column then return row, column + 4 end
  end
end
wait("the labelled link", function() return label_position() ~= nil end)
local function click(offset)
  local row, column = label_position()
  local getmousepos = vim.fn.getmousepos
  vim.fn.getmousepos = function() return { winid = vim.fn.bufwinid(buf), line = row, column = column + offset } end
  opened_url = nil
  local result = vim.fn.maparg("<M-LeftMouse>", "n", false, true).callback()
  vim.fn.getmousepos = getmousepos
  vim.wait(200, function() return opened_url ~= nil end)
  return result
end
vim.wait(150)
assert(click(5) == "<Ignore>" and opened_url == "https://example.com/acl?region=a",
  "a click on a link's label did not open its address: " .. tostring(opened_url))
assert(click(10) == "<M-LeftMouse>" and opened_url == nil, "a click beside a link's label opened " .. tostring(opened_url))
local attached_for_link = vim.luanphan_agent_hc.buffers[buf].job
vim.api.nvim_win_set_width(win, width - 8); vim.cmd("redraw")
wait("an attach at the new size", function() return vim.luanphan_agent_hc.buffers[buf].job ~= attached_for_link end)
local resized_link_job = vim.luanphan_agent_hc.buffers[buf].job
vim.api.nvim_win_set_width(win, width); vim.cmd("redraw")
wait("the labelled link after the resize", function()
  local pane = vim.luanphan_agent_hc.buffers[buf]
  return pane.job ~= resized_link_job and pane.whole == pane.job and label_position() ~= nil
end)
vim.wait(150)
assert(click(0) == "<Ignore>" and opened_url == "https://example.com/acl?region=a",
  "a link's label lost its address after the pane attached again: " .. tostring(opened_url))
-- A long colored history for the restart below: an attach sends it in large pieces.
terminal.send(buf, "i=0; while [ $i -lt 3000 ]; do printf '\\033[32mbulk-%d of colored output, wide enough to add up to a large history .....\\033[0m\\n' $i; i=$((i+1)); done\r")
wait("the long history", function() return text(buf):find("bulk%-2999") ~= nil end)
-- Hiding the panel and showing it again leaves every pane as it is: none attaches again, the
-- focused tile included. (A new attach paints the whole screen again, which shows as a flicker.)
assert(herdr.new("terminal"))
local second = vim.api.nvim_get_current_buf()
assert(second ~= buf and vim.fn.bufwinid(buf) ~= -1, "the second terminal did not open as a tile next to the first")
wait("the second tile's prompt", function() return text(second):find("%$%s*$") ~= nil end)
vim.wait(250)
local panes = vim.luanphan_agent_hc.buffers
local attached = { [buf] = panes[buf].job, [second] = panes[second].job }
local focused = vim.api.nvim_get_current_buf()
herdr.toggle()
wait("the panel hidden", function() return vim.fn.bufwinid(buf) == -1 and vim.fn.bufwinid(second) == -1 end)
herdr.toggle()
wait("the panel shown again", function() return vim.fn.bufwinid(buf) ~= -1 and vim.fn.bufwinid(second) ~= -1 end)
vim.wait(250)
for pane_buf, job in pairs(attached) do
  assert(panes[pane_buf].job == job, "showing the panel again attached the "
    .. (pane_buf == focused and "focused" or "other") .. " tile again")
end
assert(terminal.stop(second), "could not stop the second tile")
wait("the second tile closed", function() return vim.fn.bufwinid(second) == -1 end)
vim.wait(150)
-- A positive idle_detach_minutes detaches hidden panes after they stay off-screen and re-attaches
-- them seamlessly on show; 0 disables idle detach live without a restart. The idle timer only runs
-- while at least one attached pane is hidden.
assert(vim.luanphan_agent_hc.idle_timer == nil, "idle_timer ran with no hidden panes")
vim.fn.writefile({ "[agents]", "idle_detach_minutes = 0.005" }, vim.g.luanphan_global_settings_path)
herdr.toggle()
wait("hidden pane detached after idle_detach_minutes", function() return panes[buf].job == nil and panes[buf].pending_attach == true end)
assert(vim.luanphan_agent_hc.idle_timer == nil, "idle_timer stayed running after detaching the last hidden pane")
herdr.toggle()
wait("re-attached pane after idle detach", function() return vim.fn.bufwinid(buf) ~= -1 and panes[buf].job ~= nil and text(buf):find("bulk%-2999") ~= nil end)
assert(vim.luanphan_agent_hc.idle_timer == nil, "idle_timer ran while pane was visible")
local reattached_job = panes[buf].job
vim.fn.writefile({ "[agents]", "idle_detach_minutes = 0" }, vim.g.luanphan_global_settings_path)
herdr.toggle()
wait("the panel hidden with idle detach disabled", function() return vim.fn.bufwinid(buf) == -1 end)
vim.wait(450)
herdr.toggle()
wait("the panel shown again with idle detach disabled", function() return vim.fn.bufwinid(buf) ~= -1 end)
assert(panes[buf].job == reattached_job, "idle_detach_minutes = 0 still detached a hidden pane")
-- A switch to a workspace with more tiles opens windows while this terminal is the current
-- buffer. A new window shows the current buffer until its own is set: a larger one resized this
-- terminal for a moment, so coming back attached it again, and its program saw two resizes.
local here, there = vim.fn.getcwd(), vim.fn.getcwd() .. "/tiles"
vim.fn.mkdir(there, "p")
local function jump(lhs, shown, cwd)
  local map = vim.fn.maparg(lhs, "n", false, true)
  assert(map and map.callback, "missing jump mapping for " .. lhs .. " on buf " .. vim.api.nvim_get_current_buf())
  local before = herdr.window_bar().bar.history.state()
  local ret = map.callback()
  local ok = vim.wait(10000, function() return vim.fn.bufwinid(shown) ~= -1 and vim.fn.getcwd() == cwd end, 50)
  if not ok then
    local bar = herdr.window_bar().bar
    local after = bar.history.state()
    local groups = vim.tbl_map(function(g)
      return { id = g.id, pages = vim.tbl_map(function(p) return { id = p.id, item = p.item and p.item.bufnr } end, g.pages or {}) }
    end, bar:groups())
    error(string.format(
      "timeout waiting for %s to %s (cwd=%s, shown=%d win=%d running=%s cur=%d count1=%d ret=%s jump_history=%s before=%s after=%s groups=%s)",
      lhs, cwd, vim.fn.getcwd(), shown, vim.fn.bufwinid(shown), tostring(terminal.running(shown)),
      vim.api.nvim_get_current_buf(), vim.v.count1, tostring(ret),
      tostring(require("luanphan.global_settings").current().navigation.jump_history),
      vim.inspect(before), vim.inspect(after), vim.inspect(groups)
    ))
  end
  vim.wait(200)
end
vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
vim.cmd.stopinsert()
local attach = panes[buf].job
vim.cmd.cd(there)
assert(herdr.new("terminal", { view_mode = true }))
local third = vim.api.nvim_get_current_buf()
assert(herdr.new("terminal", { view_mode = true }))
local fourth = vim.api.nvim_get_current_buf()
assert(vim.fn.bufwinid(third) ~= -1 and vim.fn.bufwinid(fourth) ~= -1, "the other workspace does not show two tiles")
assert(vim.bo[buf].scrollback == 3000, "default agent scrollback is " .. tostring(vim.bo[buf].scrollback))
vim.fn.writefile({ "[navigation]", "jump_history = true", "", "[agents]", "scrollback = 10000" }, vim.g.luanphan_global_settings_path)
jump("<C-o>", buf, here)
jump("<C-i>", fourth, there)
jump("<C-o>", buf, here)
assert(panes[buf].job == attach, "a switch to a workspace with more tiles and back attached the terminal again")
for _, pane_buf in ipairs({ third, fourth }) do assert(terminal.stop(pane_buf), "could not stop a tile of the other workspace") end
wait("the other workspace's tiles closed", function() return not panes[third] and not panes[fourth] end)
-- The herdr app shows it: a tab in the space for its folder.
local layout = app_layout()
assert(layout:find('"terminal":"' .. address .. '"', 1, true), "terminal is not in the app layout: " .. layout)
assert(layout:find('"folder":"' .. vim.fn.getcwd() .. '"', 1, true), "no app space for the folder: " .. layout)
]=])
  local adopted_ok, adopted = false, ""
  if ok then
    adopted_ok, adopted = child([=[
-- Reading the history back must not stall Neovim: a timer due every 50ms shows how long the
-- main loop was stuck. (A slow check on each piece of output once froze it for seconds.)
local last_beat, longest_stall = vim.uv.hrtime(), 0
local beat = assert(vim.uv.new_timer())
beat:start(50, 50, function()
  local now = vim.uv.hrtime()
  longest_stall = math.max(longest_stall, (now - last_beat) / 1e6)
  last_beat = now
end)
-- A start adopts the running terminals out of view without spawning a background attach at hc's
-- unattached 200x120 size; the first window attaches once at its exact size and keeps the view at
-- the bottom of scrollback.
local adopted = herdr.instances()[1]
assert(adopted and adopted.bufnr and vim.fn.bufwinid(adopted.bufnr) == -1, "the running terminal was not adopted out of view")
local buf = adopted.bufnr
local address = vim.b[buf].luanphan_hc_terminal
local pane = vim.luanphan_agent_hc.buffers[buf]
assert(pane and pane.job == nil and pane.pending_attach, "adopted terminal eagerly attached before being shown")
assert(vim.b[buf].term_title == "hc-title", "adopted title before attach: " .. tostring(vim.b[buf].term_title))
assert(herdr.open("terminal", nil, { view_mode = true }) and vim.api.nvim_get_current_buf() == buf, "the adopted terminal did not open")
local shown_with = assert(pane.job, "opening the adopted terminal did not attach it")
assert(vim.bo[buf].scrollback == 10000, "configured agent scrollback is " .. tostring(vim.bo[buf].scrollback))
wait("adopted history", function() return text(buf):find("\nrow%-1%s*\n") ~= nil and text(buf):find("bulk%-2999") ~= nil end)
vim.wait(220)
assert(pane.job == shown_with, "the first show of an adopted terminal attached more than once")
local win = vim.fn.bufwinid(buf)
local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
local live_top = math.max(1, vim.api.nvim_buf_line_count(buf) - vim.api.nvim_win_get_height(win) + 1)
assert(view.topline >= live_top and view.lnum >= live_top,
  "first show of an adopted terminal jumped to the top: " .. vim.inspect({ view = view, live_top = live_top }))
beat:stop()
beat:close()
assert(longest_stall < 1500, ("reading the history back stalled Neovim for %.0f ms"):format(longest_stall))
assert(vim.b[buf].term_title == "hc-title", "adopted title " .. tostring(vim.b[buf].term_title))
assert(terminal.stop(buf), "stop")
local list = vim.system({ hc, "ls", "--all", "--json" }, { text = true, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait()
assert(not list.stdout:find('"' .. address .. '"', 1, true), "hc terminal still listed: " .. list.stdout)
wait("the stopped terminal gone from the app layout", function()
  return not app_layout():find('"terminal":"' .. address .. '"', 1, true)
end)
]=])
  end
  stop()
  assert_true(ok, output)
  assert_true(adopted_ok, adopted)
end

-- A delayed greeting (>50ms before the clear) or a mid-screen pause (>5ms between the clear
-- and the rows) must still land as one paint without dropping filled rows.
local function test_herdr_reattach_coalesces_delayed_split_screen(repo)
  require_command("python3", { "python3", "--version" })
  local root = temp_root .. "/herdr-split-screen"
  vim.fn.mkdir(root, "p")
  local fake_hc = root .. "/fake-hc"
  write_executable(fake_hc, {
    "#!/usr/bin/env python3",
    "import sys, time",
    "cmd = sys.argv[1] if len(sys.argv) > 1 else ''",
    "if cmd == 'events':",
    "    sys.stdout.write('{\"terminals\":[]}\\n')",
    "    sys.stdout.flush()",
    "    time.sleep(15)",
    "    sys.exit(0)",
    "if cmd == 'attach':",
    "    out = sys.stdout.buffer",
    "    out.write(b'\\x1b]10;?\\x1b\\\\')",
    "    out.flush()",
    "    time.sleep(0.065)",
    "    out.write(b'\\x18\\x1b[!')",
    "    out.flush()",
    "    time.sleep(0.008)",
    "    out.write(b'p\\x1b[?1049l\\x1b[H\\x1b[2J\\x1b[?1049h' + b' ' * 50 + b'\\r\\n')",
    "    out.flush()",
    "    for i in range(2, 22):",
    "        out.write(f'~ row-{i}\\r\\n'.encode())",
    "        out.flush()",
    "    out.write(b'\\x1b[1;1H')",
    "    out.flush()",
    "    time.sleep(10)",
    "    sys.exit(0)",
    "sys.stdout.write('{}\\n')",
  })
  local script = root .. "/session.lua"
  write(script, {
    "local root = " .. string.format("%q", root),
    "vim.o.columns = 100",
    "vim.o.lines = 30",
    "vim.cmd('vsplit')",
    "local win = vim.api.nvim_get_current_win()",
    "vim.api.nvim_win_set_width(win, 60)",
    "local managed = require('luanphan.view_container.hc.managed')",
    "local backend = managed.create({",
    "  binary = " .. string.format("%q", fake_hc) .. ",",
    "  panel = 'test-split-screen',",
    "  augroup = 'TestHcSplitScreen',",
    "  state_key = 'test_hc_split_screen',",
    "  on_title = function() end,",
    "  on_status = function() end,",
    "  on_detached = function() end,",
    "})",
    "local buf = vim.api.nvim_create_buf(false, true)",
    "vim.api.nvim_win_set_buf(win, buf)",
    "local function filled_rows()",
    "  local n = 0",
    "  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do",
    "    if line:find('%S') then n = n + 1 end",
    "  end",
    "  return n",
    "end",
    "assert(backend.adopt(buf, {",
    "  address = 'term-1', width = 60, height = 24,",
    "  data = { cwd = root, kind = 'shell' },",
    "}))",
    "backend.show_view(win, buf, true)",
    "assert(vim.wait(2000, function() return filled_rows() >= 20 end, 10), 'initial paint failed: ' .. filled_rows())",
    "local baseline = filled_rows()",
    "local worst = baseline",
    "local sampler = assert(vim.uv.new_timer())",
    "sampler:start(0, 2, vim.schedule_wrap(function()",
    "  local n = filled_rows()",
    "  if n < worst then worst = n end",
    "end))",
    "for _, w in ipairs({ 52, 60, 52, 60 }) do",
    "  local prev = vim.test_hc_split_screen.buffers[buf].job",
    "  vim.api.nvim_win_set_width(win, w)",
    "  vim.cmd('redraw')",
    "  assert(vim.wait(2000, function()",
    "    local pane = vim.test_hc_split_screen.buffers[buf]",
    "    return pane and pane.job ~= prev and pane.whole == pane.job",
    "  end, 10), 're-attach did not complete at width ' .. w)",
    "  vim.wait(60)",
    "end",
    "sampler:stop()",
    "sampler:close()",
    "assert(worst >= baseline, 'flicker during delayed split re-attach: dropped to ' .. worst .. ' from ' .. baseline)",
    "os.exit(0)",
  })
  local output = vim.fn.systemlist("export HC_SESSION=fake-split-screen; " .. child_nvim_luafile_command(repo, script))
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

-- The panel's tabs on herdr-core are the herdr app's: they live in its layout document, and a
-- change made on either side shows on the other.
local function test_herdr_tabs(repo)
  local root, _, _, child, stop = herdr_fixture(repo, "herdr-tabs", "smt")
  if not root then return end
  local helpers = [=[
local api = vim.api
local env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION }
local bar = herdr.window_bar().bar
-- As typed: a key called through its callback would take the count of the key before it.
local function press(lhs) api.nvim_feedkeys(vim.keycode((lhs:gsub("<leader>", vim.g.mapleader))), "xt", false) end
local function row() return (dofile(vim.env.SMOKE_TAB_ROW)(bar.page_win)) end
local function address(buf) return vim.b[buf].luanphan_hc_terminal end
local function page(buf) return vim.b[buf].luanphan_view_page end
local function shown(...)
  for _, buf in ipairs({ ... }) do if vim.fn.bufwinid(buf) == -1 then return false end end
  local tiles = 0
  for _, win in ipairs(api.nvim_list_wins()) do
    if vim.b[api.nvim_win_get_buf(win)].luanphan_hc_terminal then tiles = tiles + 1 end
  end
  return tiles == select("#", ...)
end
local function rpc(method, params)
  local request = vim.json.encode({ jsonrpc = "2.0", id = 1, method = method, params = params }) .. "\n"
  local out = vim.system({ hc, "connect" }, { text = true, stdin = request, env = env }):wait().stdout
  return vim.json.decode(vim.split(out, "\n")[1])
end
local function spaces()
  local layout = rpc("doc.get", { name = "herdr-app" }).result.value
  return type(layout) == "table" and layout.spaces or {}
end
-- The tree of a tab: "a" for a pane, "row(a b)" for a split.
local function tree(node)
  if node.type == "block" then return node.content.terminal end
  return node.type .. "(" .. table.concat(vim.tbl_map(tree, node.children), " ") .. ")"
end
local function app_tabs()
  local space = spaces()[1]
  return space and vim.tbl_map(function(tab) return { id = tab.id, name = tab.name, tree = tree(tab.root) } end, space.tabs) or {}
end
-- Waits until the app's tabs are { page, tree } in this order.
local function app_has(label, wanted)
  local seen
  local ok = vim.wait(5000, function()
    seen = app_tabs()
    if #seen ~= #wanted then return false end
    for index, tab in ipairs(wanted) do
      if seen[index].id ~= tab[1] or seen[index].tree ~= tab[2] or (tab[3] and seen[index].name ~= tab[3]) then return false end
    end
    return true
  end, 50)
  assert(ok, label .. ": the app has " .. vim.inspect(seen) .. ", not " .. vim.inspect(wanted))
end
-- Another program changes the layout.
local function app_edit(change)
  for _ = 1, 10 do
    local current = rpc("doc.get", { name = "herdr-app" }).result
    change(current.value.spaces[1])
    if not rpc("doc.set", { name = "herdr-app", value = current.value, version = current.version }).error then return end
  end
  error("could not change the app layout")
end
]=]
  local ok, output = child(helpers .. [=[
assert(herdr.new("terminal", { view_mode = true }))
local a = api.nvim_get_current_buf()
app_has("the first pane", { { page(a), "row(" .. address(a) .. ")" } })
assert(spaces()[1].folder == vim.fn.getcwd(), "the space is not the folder's")
press("<leader>np")
local b = api.nvim_get_current_buf()
assert(b ~= a and page(b) == page(a) and shown(a, b), "leader-np did not open a tile in this tab")
app_has("a pane in the same tab", { { page(a), "row(" .. address(a) .. " " .. address(b) .. ")" } })
for _, block in ipairs(spaces()[1].tabs[1].root.children) do
  assert(math.abs(block.size.weight - 0.5) < 0.001, "the panes of the app's tab are not equally large")
end
press("<leader>ntp")
local c = api.nvim_get_current_buf()
assert(page(c) ~= page(a) and shown(c), "leader-ntp did not open a tab")
press("<leader>ntp")
local d = api.nvim_get_current_buf()
app_has("two more tabs", {
  { page(a), "row(" .. address(a) .. " " .. address(b) .. ")" },
  { page(c), "row(" .. address(c) .. ")" }, { page(d), "row(" .. address(d) .. ")" } })
assert(row():find("^ 1 .* 2 .*%[3 "), "the row of tabs: " .. row())

-- Going round the tabs changes no pane's size: none attaches again, and its program sees no resize.
-- The panes opened within a moment of each other: each first settles at its size on screen.
local panes = vim.luanphan_agent_hc.buffers
for _ = 1, 3 do
  press("gt")
  vim.wait(400)
end
local jobs, sizes, resized = {}, {}, 0
for _, buf in ipairs({ a, b, c, d }) do jobs[buf], sizes[buf] = panes[buf].job, panes[buf].width .. "x" .. panes[buf].height end
for round = 1, 2 do
  for _, tab in ipairs({ { b, a, b }, { c, c }, { d, d } }) do
    press("gt")
    assert(api.nvim_get_current_buf() == tab[1] and shown(unpack(tab, 2)), "gt did not show the next tab with its panes")
    vim.wait(150)
  end
end
press("gT")
assert(api.nvim_get_current_buf() == c, "gT did not go back a tab")
api.nvim_feedkeys("3gt", "xt", false)
assert(api.nvim_get_current_buf() == d, "3gt did not go to the third tab")
for _, move in ipairs({ { "<M-2>", c }, { "<M-3>", d }, { "<S-Tab>", c }, { "<Tab>", d }, { "<D-S-h>", c }, { "<D-S-l>", d } }) do
  press(move[1])
  assert(api.nvim_get_current_buf() == move[2], move[1] .. " went to the wrong tab")
end
vim.wait(300)
for buf, job in pairs(jobs) do
  assert(panes[buf].job == job, "going round the tabs attached a pane again: " .. sizes[buf])
end

local input = vim.ui.input
vim.ui.input = function(_, callback) callback("logs") end
press("<leader>nr")
vim.ui.input = input
app_has("the new name", { { page(a), "row(" .. address(a) .. " " .. address(b) .. ")", "" },
  { page(c), "row(" .. address(c) .. ")", "" }, { page(d), "row(" .. address(d) .. ")", "logs" } })
wait("the new name in the row", function() return row():find("[3 logs", 1, true) end)
press("<leader>n<lt>")
app_has("the moved tab", { { page(a), "row(" .. address(a) .. " " .. address(b) .. ")" },
  { page(d), "row(" .. address(d) .. ")" }, { page(c), "row(" .. address(c) .. ")" } })
wait("the moved tab in the row", function() return row():find("[2 logs", 1, true) end)

-- The sidebar lists the panes under their tabs, and its keys work on the tab under the cursor.
-- A tab with one pane is a single line, written here as "tab ID pane BUFFER".
local function only(buf) return "tab " .. page(buf) .. " pane " .. buf end
local function listed()
  local rows = {}
  for _, line in ipairs(bar.rows) do
    rows[#rows + 1] = line.tab and "tab " .. line.tab.id or line.only_of and only(line.item.bufnr)
      or line.item and line.item.bufnr or "workspace"
  end
  return rows
end
local function lists(...)
  local wanted = { ... }
  assert(vim.wait(10000, function() return vim.deep_equal(listed(), wanted) end, 50),
    "timeout waiting for the sidebar's rows: got " .. vim.inspect(listed()) .. ", wanted " .. vim.inspect(wanted))
end
local function heading(id)
  local index = vim.iter(bar.rows):enumerate():find(function(_, line)
    local tab = line.tab or line.only_of
    return tab and tab.id == id
  end)
  return index, api.nvim_buf_get_lines(api.nvim_win_get_buf(bar.win), index - 1, index, false)[1]
end
local A, C, D = "tab " .. page(a), only(c), only(d)
lists("workspace", A, a, b, D, C)
assert(select(2, heading(page(d))):find("^  logs %- terminal"), "the tab's heading: " .. select(2, heading(page(d))))
bar:focus()
api.nvim_win_set_cursor(bar.win, { (heading(page(c))), 0 })
press("<C-S-k>")
lists("workspace", A, a, b, C, D)
assert(api.nvim_win_get_cursor(bar.win)[1] == heading(page(c)), "the cursor did not stay on the moved tab")
press("<C-S-j>")
lists("workspace", A, a, b, D, C)
vim.ui.input = function(_, callback) callback("extra") end
press("e")
wait("the renamed heading", function() return select(2, heading(page(c))):find("^  extra %- terminal") end)
assert(row():find("[2 logs", 1, true), "renaming a tab in the sidebar renamed the one on screen")
-- The same key names a pane, over its program's title; an empty name brings the title back.
local function pane_row(buf)
  local index = bar.rows_by_buffer[buf]
  return vim.trim(api.nvim_buf_get_lines(api.nvim_win_get_buf(bar.win), index - 1, index, false)[1])
end
local function name_pane(buf, name)
  api.nvim_win_set_cursor(bar.win, { bar.rows_by_buffer[buf], 0 })
  vim.ui.input = function(_, callback) callback(name) end
  press("e")
end
-- A tab without a name follows its first pane's title, and keeps its own color.
local first_label = pane_row(a)
bar:update_title(a, "First title")
assert(select(2, heading(page(a))) == "  First title" and pane_row(a) == "First title", "the tab's heading: " .. select(2, heading(page(a))))
local function color(line)
  local top = {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(api.nvim_win_get_buf(bar.win), -1, { line - 1, 0 }, { line - 1, -1 }, { details = true })) do
    if mark[4].line_hl_group and mark[4].priority >= (top.priority or 0) then top = mark[4] end
  end
  return top.line_hl_group
end
assert(color(heading(page(a))) == "LuanphanWindowBarTab" and color(bar.rows_by_buffer[a]) == "LuanphanWindowBarTabPane",
  "a new title gave the pane its tab's color: " .. vim.inspect({ color(heading(page(a))), color(bar.rows_by_buffer[a]) }))
bar:update_title(a, first_label)
local own = pane_row(b)
name_pane(b, "worker")
assert(pane_row(b) == "worker" and pane_row(a) ~= "worker", "the pane did not get its name: " .. pane_row(b))
local function title(buf)
  local chunks = api.nvim_win_get_config(vim.fn.bufwinid(buf)).title
  return chunks[#chunks][1]
end
assert(title(d) ~= "[worker]", "another pane's title shows the name")
name_pane(b, "")
assert(pane_row(b) == own, "an empty name did not bring the title back: " .. pane_row(b))
-- A tab's only pane has its name in the tab's line, and keeps it over a restart.
bar.opts.rename_pane(bar.rows[bar.rows_by_buffer[c]].item, "server log")
assert(pane_row(c) == "extra - server log", "the tab's line does not show its pane's name: " .. pane_row(c))
vim.ui.input = input
-- A pane moves within its tab only.
api.nvim_win_set_cursor(bar.win, { bar.rows_by_buffer[b], 0 })
press("<C-S-j>")
lists("workspace", A, b, a, D, C)
press("<C-S-j>")
lists("workspace", A, a, b, D, C)
api.nvim_win_set_cursor(bar.win, { (heading(page(a))), 0 })
press("<CR>")
assert(shown(a, b), "Enter on a tab's heading did not open the tab")
press("2gt")
assert(api.nvim_get_current_buf() == d, "2gt did not go back to the second tab")

-- The other way: the app renames a tab, moves one, and moves a pane to another tab, in a split.
app_edit(function(space)
  local first, logs, last = unpack(space.tabs)
  last.name = "build"
  local moved = table.remove(first.root.children, 2)
  moved.size = { weight = 0.5 }
  logs.root.children = { { id = "pd-split", type = "column", children = {
    { id = "pd-one", type = "block", content = logs.root.children[1].content, size = { weight = 0.5 } }, moved } } }
  space.tabs = { last, first, logs }
end)
wait("the app's changes", function()
  return page(b) == page(d) and shown(d, b) and row():find("^ 1 build.* 2 .*%[3 logs")
end)
assert(api.nvim_get_current_buf() == d, "the app's changes moved the focus")

-- A shell the app opens in a tab joins that tab.
local started = vim.json.decode(vim.system({ hc, "run", "--bg", "--json", "--no-parent", "--no-notify", "--cwd", vim.fn.getcwd(),
  "--label", "herdr.space=x", "--", "/bin/sh", "-c", "sleep 60" }, { text = true, env = env }):wait().stdout)
app_edit(function(space)
  table.insert(space.tabs[1].root.children, { id = "pd-new", type = "block", content = { terminal = started.address } })
end)
local function app_pane()
  return vim.iter(api.nvim_list_bufs()):find(function(buf) return address(buf) == started.address end)
end
wait("the app's shell in its tab", function() return app_pane() and page(app_pane()) == page(c) end)
assert(shown(d, b), "a pane of another tab came on screen")
app_has("the app's own place for its shell", {
  { page(c), "row(" .. address(c) .. " " .. started.address .. ")" }, { page(a), "row(" .. address(a) .. ")" },
  { page(d), "row(column(" .. address(d) .. " " .. address(b) .. "))" } })

-- Closing a pane of a split leaves the other one; closing a tab's last pane closes the tab.
assert(terminal.stop(b))
app_has("a closed pane", {
  { page(c), "row(" .. address(c) .. " " .. started.address .. ")" }, { page(a), "row(" .. address(a) .. ")" },
  { page(d), "row(" .. address(d) .. ")" } })
wait("the closed pane's tile", function() return shown(d) end)
local before = row()
press("gT")
assert(api.nvim_get_current_buf() == a, "gT went to the wrong tab: " .. before .. " -> " .. row())
local kept = { page(c), page(d) }
assert(terminal.stop(a))
wait("the tab before the closed one", function() return shown(c, app_pane()) end)
app_has("a closed tab", { { kept[1], "row(" .. address(c) .. " " .. started.address .. ")" }, { kept[2], "row(" .. address(d) .. ")" } })
assert(row():find("^%[1 build.* 2 logs"), "the row after closing a tab: " .. row())
-- Leaving right after a change does not lose it.
press("<leader>n>")
vim.fn.writefile({ address(c), address(d), started.address }, "tabs")
-- A pane that was just resized attaches again a moment later. Due only once Neovim is ending its
-- jobs, that attach must not start: Neovim would wait for it forever.
api.nvim_create_autocmd("VimLeave", { callback = function()
  api.nvim_win_set_width(vim.fn.bufwinid(c), 30)
  vim.cmd.redraw()
  vim.wait(10)
  vim.uv.sleep(150)
end })
vim.cmd("qa!")
]=])
  local again, reopened = false, ""
  if ok then
    again, reopened = child(helpers .. [=[
local c, d, e = unpack(vim.fn.readfile("tabs"))
herdr.toggle()
wait("the panel", function() return bar.page_win and address(api.nvim_get_current_buf()) end)
wait("the tabs of the earlier Neovim", function() return row():find("^ 1 logs.*%[2 build") end)
local bufs = {}
for _, buf in ipairs(api.nvim_list_bufs()) do if address(buf) then bufs[address(buf)] = buf end end
assert(bufs[c] and bufs[d] and bufs[e] and shown(bufs[c], bufs[e]), "the tab came back without its two panes")
local title = api.nvim_win_get_config(vim.fn.bufwinid(bufs[c])).title
title = title[#title][1]
assert(title == "[server log]" and bar.rows[bar.rows_by_buffer[bufs[c]]].item.label == "server log",
  "a restart lost the pane's name: " .. title)
press("gt")
assert(shown(bufs[d]), "the other tab lost its pane")
app_has("the layout after a restart", { { page(bufs[d]), "row(" .. d .. ")", "logs" }, { page(bufs[c]), "row(" .. c .. " " .. e .. ")", "build" } })
]=])
  end
  stop()
  assert_true(ok, output)
  assert_true(again, reopened)
end

local function test_usage_overlapping_refreshes_display_newest()
  package.loaded["luanphan.agents.usage"] = nil
  local usage = require("luanphan.agents.usage")
  local pending = {}
  local provider = {
    icon = "E",
    usage = {
      keep = 60,
      read = function(done, ctx)
        pending[#pending + 1] = { done = done, ctx = ctx }
      end,
    },
  }
  local changes = 0
  usage.on_change(function() changes = changes + 1 end)

  -- Start refresh #1 while shown; while it is in flight, turn #2 ends and triggers refresh #2.
  usage.refresh("codex", provider, { thread_id = "turn-1" }, true)
  assert_true(#pending == 1, "first usage read did not start")
  usage.refresh("codex", provider, { thread_id = "turn-2" }, true)
  assert_true(#pending == 1, "second refresh should coalesce while first read is busy")

  -- First read finishes with old percentage: must automatically trigger follow-up read for turn #2.
  pending[1].done({ session = { percent = 10 } })
  assert_true(vim.wait(1000, function() return #pending == 2 end, 10),
    "follow-up usage read did not start after overlapping refresh")
  assert_true(pending[2].ctx.thread_id == "turn-2", "follow-up read lost newest context")

  -- Second read finishes with newest percentage; a late stale callback must not overwrite it.
  pending[2].done({ session = { percent = 42 } })
  pending[1].done({ session = { percent = 5 } })

  local chunks = usage.chunks({ "codex" }, { codex = provider }, function() return "Normal" end, 80, false)
  local rendered = table.concat(vim.tbl_map(function(c) return c[1] end, chunks))
  assert_true(rendered:find("42%%") ~= nil, "usage row did not display newest percentage: " .. rendered)
  assert_true(changes >= 2, "expected usage change notifications, got " .. tostring(changes))
  package.loaded["luanphan.agents.usage"] = nil
end

return {
  test_active_agent_discovery = test_active_agent_discovery,
  test_agent_switch_replaces_visible_repo_buffer = test_agent_switch_replaces_visible_repo_buffer,
  test_default_agent_setting = test_default_agent_setting,
  test_filetype_refire_uses_target_buffer = test_filetype_refire_uses_target_buffer,
  test_agent_cli_commands_available = test_agent_cli_commands_available,
  test_neovide_command_v_pastes_text_without_image_probe = test_neovide_command_v_pastes_text_without_image_probe,
  test_remote_clipboard_references = test_remote_clipboard_references,
  test_terminal_reference_links = test_terminal_reference_links,
  test_agent_terminal_reference_restores_view = test_agent_terminal_reference_restores_view,
  test_agent_keys_invoke_cli_commands = test_agent_keys_invoke_cli_commands,
  test_leader_a_sends_visual_selection_to_active_agent = test_leader_a_sends_visual_selection_to_active_agent,
  test_agent_sidebar_restore = test_agent_sidebar_restore,
  test_agent_workspaces_resume = test_agent_workspaces_resume,
  test_reports_kept_while_reattaching = test_reports_kept_while_reattaching,
  test_agent_usage_row = test_agent_usage_row,
  test_terminal_repeat_at_edge = test_terminal_repeat_at_edge,
  test_refused_quit_all_keeps_agent = test_refused_quit_all_keeps_agent,
  test_running_command_status_after_reopen = test_running_command_status_after_reopen,
  test_panel_shell_sessions = test_panel_shell_sessions,
  test_herdr_agents_panel = test_herdr_agents_panel,
  test_herdr_external_and_drawn_cursor = test_herdr_external_and_drawn_cursor,
  test_herdr_resize_links_and_adoption = test_herdr_resize_links_and_adoption,
  test_herdr_reattach_coalesces_delayed_split_screen = test_herdr_reattach_coalesces_delayed_split_screen,
  test_herdr_tabs = test_herdr_tabs,
  test_usage_overlapping_refreshes_display_newest = test_usage_overlapping_refreshes_display_newest,
}
