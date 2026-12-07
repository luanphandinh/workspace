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
      local instances = api.list_agent_sessions()
      assert_true(#instances == 3, "agent session discovery returned an unexpected instance count")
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
      assert_true(#choices == 3, "default-agent picker did not list every agent")
      assert_true(choices[1].id == "codex", "default-agent picker did not list Codex first")
      assert_true(choices[2].id == "cursor", "default-agent picker omitted Cursor")
      assert_true(choices[3].id == "claude", "default-agent picker omitted Claude")
      assert_true(choices[1].display == "codex (current)", "default-agent picker did not mark the current agent")
      selected = true
      on_select(choices[2])
    end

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

local function test_neovide_detach_clears_option_callbacks()
  local original_neovide = vim.g.neovide
  local original_channel = vim.g.neovide_channel_id
  local original_mousemoveevent = vim.o.mousemoveevent
  local group = vim.api.nvim_create_augroup("NvimSmokeNeovideDetach", { clear = true })
  local unrelated_id = vim.api.nvim_create_autocmd("OptionSet", {
    group = group,
    pattern = "mousemoveevent",
    callback = function() end,
  })

  vim.g.neovide = true
  vim.g.neovide_channel_id = 424242
  local injected = assert(loadstring([[
    local option_setting = "mousemoveevent"
    local function rpcnotify(method, ...)
      vim.rpcnotify(vim.g.neovide_channel_id, method, ...)
    end
    return vim.api.nvim_create_autocmd("OptionSet", {
      pattern = option_setting,
      callback = function()
        rpcnotify("option_changed", option_setting, vim.o[option_setting])
      end,
    })
  ]], "<nvim>"))
  local injected_id = injected()

  vim.api.nvim_exec_autocmds("UILeave", { data = { chan = 434343 } })
  local other_ui_preserved = vim.g.neovide
    and vim.g.neovide_channel_id == 424242
    and #vim.api.nvim_get_autocmds({ id = injected_id }) == 1
  vim.api.nvim_exec_autocmds("UILeave", { data = { chan = 424242 } })
  local lifecycle_cleared = not vim.g.neovide and vim.g.neovide_channel_id == nil
  local injected_removed = #vim.api.nvim_get_autocmds({ id = injected_id }) == 0
  local unrelated_survived = #vim.api.nvim_get_autocmds({ id = unrelated_id }) == 1
  local changed, change_error = pcall(function()
    vim.o.mousemoveevent = not original_mousemoveevent
  end)
  pcall(function()
    vim.o.mousemoveevent = original_mousemoveevent
  end)

  pcall(vim.api.nvim_del_autocmd, injected_id)
  pcall(vim.api.nvim_del_augroup_by_id, group)
  vim.g.neovide = original_neovide
  vim.g.neovide_channel_id = original_channel

  assert_true(other_ui_preserved, "another UI detach cleared the active Neovide callbacks")
  assert_true(lifecycle_cleared, "Neovide detach left stale UI state")
  assert_true(injected_removed, "Neovide detach left its OptionSet callback registered")
  assert_true(changed, "detached Neovide callback survived: " .. tostring(change_error))
  assert_true(unrelated_survived, "Neovide detach removed an unrelated OptionSet callback")
end

local function test_neovide_detach_restores_tmux_clipboard()
  local original_clipboard = vim.g.clipboard
  local original_neovide = vim.g.neovide
  local original_channel = vim.g.neovide_channel_id
  local original_env = {}
  for _, name in ipairs({ "HOME", "PATH", "SSH_CONNECTION", "TMUX" }) do
    original_env[name] = vim.env[name]
  end
  local fixture = temp_root .. "/clipboard-detach"
  local copied = fixture .. "/copied"
  write_executable(fixture .. "/bin/tmux-copy-osc52", {
    "#!/bin/sh",
    "cat > " .. vim.fn.shellescape(copied),
  })
  write_executable(fixture .. "/bin/tmux", {
    "#!/bin/sh",
    '[ "$1" = save-buffer ] || exit 1',
    "printf 'terminal clipboard\\n'",
  })

  local ok, err = xpcall(function()
    vim.env.HOME = fixture
    vim.env.PATH = fixture .. "/bin:" .. original_env.PATH
    vim.env.SSH_CONNECTION = "127.0.0.1 10000 127.0.0.1 22"
    vim.env.TMUX = fixture .. "/socket,1,0"
    local gui_copies = 0
    local function attach()
      vim.g.neovide = true
      vim.g.neovide_channel_id = 424242
      local function copy()
        assert_true(vim.g.neovide_channel_id == 424242, "copy called a detached Neovide channel")
        gui_copies = gui_copies + 1
      end
      vim.g.clipboard = {
        name = "neovide",
        copy = { ["+"] = copy, ["*"] = copy },
        paste = { ["+"] = function() return { "GUI clipboard" } end, ["*"] = function() return {} end },
        cache_enabled = 0,
      }
      vim.g.loaded_clipboard_provider = nil
      vim.cmd.runtime("autoload/provider/clipboard.vim")
      vim.api.nvim_exec_autocmds("UIEnter", { data = { chan = 424242 } })
    end

    for cycle = 1, 2 do
      attach()
      vim.api.nvim_exec_autocmds("UILeave", { data = { chan = 434343 } })
      vim.fn.setreg("+", "GUI yank")
      assert_true(gui_copies == cycle, "another UI detach replaced the Neovide provider")
      vim.api.nvim_exec_autocmds("UILeave", { data = { chan = 424242 } })
      for _, register in ipairs({ "+", "*" }) do
        local text = "terminal yank " .. cycle .. register
        vim.fn.setreg(register, text)
        assert_true(table.concat(read_lines(copied), "\n") == text, "terminal yank did not reach the copy helper")
      end
      assert_true(vim.trim(vim.fn.getreg("+")) == "terminal clipboard", "terminal paste retained the GUI callback")
      assert_true(gui_copies == cycle, "terminal yank called the stale Neovide provider")
    end
  end, debug.traceback)

  for _, name in ipairs({ "HOME", "PATH", "SSH_CONNECTION", "TMUX" }) do
    vim.env[name] = original_env[name]
  end
  vim.g.clipboard = original_clipboard
  vim.g.neovide = original_neovide
  vim.g.neovide_channel_id = original_channel
  vim.g.loaded_clipboard_provider = nil
  vim.cmd.runtime("autoload/provider/clipboard.vim")
  assert_true(ok, err)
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
  local namespace = references.attach(buf, root)
  local previous_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_buf(0, buf)
  assert_true(
    #vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, {}) == 0,
    "terminal references scanned output before a click"
  )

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

  for index = 1, 20 do
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "update-" .. index .. " example-repo/other.go:1:1",
    })
  end
  assert_true(
    #vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, {}) == 0,
    "terminal output updates created reference extmarks"
  )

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
  assert_true(
    #vim.api.nvim_buf_get_extmarks(buf, namespace, 0, -1, {}) == 0,
    "enabling terminal references scanned existing output"
  )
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
  local default_file = temp_root .. "/agent-cli-default"
  vim.env.PATH = shim_dir .. ":" .. old_path
  vim.env.NVIM_AGENT_SMOKE_LOG = log
  vim.g.luanphan_default_agent_file = default_file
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
local function test_agent_sidebar_restore(repo, agent, backend)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if backend == "herdr" and vim.fn.executable(hc) ~= 1 then return end
  local hc_session = "sr" .. uv.os_getpid()
  local hc_env = { HC_SESSION = hc_session }
  local root = temp_root .. "/" .. agent .. "-sidebar" .. (backend == "herdr" and "-hc" or "")
  local first = "00000000-0001-4000-8000-000000000001"
  local second = "00000000-0002-4000-8000-000000000002"
  if agent == "codex" then
    for _, id in ipairs({ first, second }) do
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
  else
    write_executable(root .. "/bin/cursor-agent", {
      "#!/bin/sh",
      '[ "$1" = "--plugin-dir" ] || exit 1',
      'hook="$2/hooks/record-session"',
      "shift 2",
      'id="${2:-$TEST_AGENT_THREAD}"',
      'printf "%s|%s|%s\\n" "$1" "$(pwd -P)" "$2" >> "$TEST_AGENT_LOG"',
      'printf "\\033]0;Example %s - ✅ Ready\\007" "${id##*-}"',
      [[printf '{"conversation_id":"%s"}\n' "$id" | "$hook" >/dev/null]],
      "while IFS= read -r phase; do",
      [[  case "$phase" in submit) state="⏳ Working ..." ;; stop) state="✅ Ready" ;; esac]],
      '  printf "\\033]0;Example %s - %s\\007" "${id##*-}" "$state"',
      "done",
    })
  end
  local script = root .. "/session.lua"
  local setup = {
    "local root = " .. string.format("%q", root),
    "local agent = " .. string.format("%q", agent),
    "local resume = " .. string.format("%q", agent == "codex" and "resume" or "--resume"),
    "local first, second = " .. string.format("%q, %q", first, second),
    "vim.g.luanphan_codex_sessions_dir = root .. '/codex-state'",
    "vim.g.luanphan_cursor_sessions_dir = root .. '/cursor-state'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_default_agent_file = root .. '/default'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.env.CODEX_HOME = root .. '/codex'",
    "vim.env.CODEX_SQLITE_HOME = root .. '/codex'",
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
      vim.fn.delete(vim.fn.expand("~/.local/state/herdr-core/") .. hc_session, "rf")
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
    "for _, id in ipairs({ first, second }) do",
    "  vim.env.TEST_AGENT_THREAD = id",
    "  local buf = assert(agents.new(agent))",
    "  assert(vim.wait(3000, function() return vim.b[buf].luanphan_view_thread_id == id end), 'missing exact thread ID')",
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
    "for i, line in ipairs(rows) do",
    "  if vim.trim(line) == 'Example 000000000001' then selected = i end",
    "end",
    "assert(selected, 'saved thread was missing from the sidebar')",
    "vim.cmd.stopinsert()",
    "vim.api.nvim_set_current_win(sidebar)",
    "vim.api.nvim_win_set_cursor(sidebar, { selected, 0 })",
    "vim.fn.maparg('o', 'n', false, true).callback()",
    "assert(vim.api.nvim_get_current_win() == main and vim.b.luanphan_view_thread_id == first, 'wrong sidebar thread resumed')",
    "assert(vim.wait(3000, function()",
    "  return (vim.b.term_title or ''):find('Example', 1, true)",
    "end), 'missing agent title')",
    "assert(require('luanphan.view_container').tab_label(vim.api.nvim_get_current_buf()) == 'Example 000000000001', 'unexpected agent tab label')",
    "if agent == 'cursor' then",
    "  local send = require('luanphan.view_container.terminal').send",
    "  local buf = vim.api.nvim_get_current_buf()",
    "  assert(vim.wait(3000, function() return vim.b.luanphan_view_status == 'idle' end), 'Cursor has no startup status')",
    "  send(buf, 'submit\\n')",
    "  assert(vim.wait(3000, function() return vim.b.luanphan_view_status == 'working' end), 'Cursor has no working status')",
    "  assert(vim.b[second_buf].luanphan_view_status == 'idle', 'another Cursor terminal was marked working')",
    "  send(buf, 'stop\\n')",
    "  assert(vim.wait(3000, function() return vim.b.luanphan_view_status == 'done' end), 'Cursor kept its working status')",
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
  })
  if backend == "herdr" then
    vim.system({ hc, "server", "stop" }, { env = hc_env }):wait()
    vim.fn.delete(vim.fn.expand("~/.local/state/herdr-core/") .. hc_session, "rf")
    return
  end
  if agent == "cursor" then
    write(root .. "/settings.toml", { "[agent_float]", 'display_style = "tile"' })
    write(script, vim.list_extend(vim.list_slice(setup), {
      "local open = agents.open",
      "agents.open = function(...) vim.g.smoke_shared_agent_open = 1; return open(...) end",
    }))
    local reference = repo .. "/local_workspaces/example-workspace/logs/example.json"
    write(reference, { '{"fixture": true}' })
    local socket = vim.fn.tempname() .. ".sock"
    local child = vim.fn.jobstart({
      "nvim", "--headless", "--embed", "--listen", socket, "-c", "luafile " .. vim.fn.fnameescape(script),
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
        assert(views.group_anchor(vim.fn.bufwinid(peer)) == anchor and #views.group_windows(anchor) == 4,
          'opening the reference lost a pane or the sidebar')
      ]], { reference, first })
    end, debug.traceback)
    pcall(vim.api.nvim_chan_send, child, vim.mpack.encode({ 2, "nvim_command", { "qa!" } }))
    if vim.fn.jobwait({ child }, 1000)[1] == -1 then vim.fn.jobstop(child) end
    assert_true(ok, tostring(err))
  end
end

local function test_panel_shell_sessions(repo)
  local root = temp_root .. "/panel-shell"
  write_executable(root .. "/bin/mcodex", {
    "#!/bin/sh",
    [[printf 'pty=%s/%s/%s/%s/%s/%s\n' "$TERM" "$COLORTERM" "${NO_COLOR-unset}" "${TMUX-unset}" "${TMUX_PANE-unset}" "${TERM_PROGRAM-unset}"]],
    "exec cat",
  })
  write(root .. "/settings.toml", { "[agent_float]", 'display_style = "tile"' })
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
  assert(appearance.winbar ~= '' and appearance.winbar:find(vim.fs.basename(api.nvim_buf_get_name(api.nvim_win_get_buf(win))), 1, true),
    'editor tile lost its filename bar')
end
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
press('<leader>ne')
local editor = api.nvim_get_current_win()
assert(editor ~= main_win and api.nvim_get_current_buf() == main_buf, 'editor tile did not share the main buffer')
api.nvim_feedkeys(vim.keycode('<C-o>'), 'xt', false)
assert(api.nvim_get_current_win() == editor and api.nvim_get_current_buf() == main_buf,
  'Ctrl+O followed an inherited jump out of the editor buffer')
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
tile_key('<Tab>', function() return api.nvim_get_current_buf() == agent end)
tile_key('<S-Tab>', function() return api.nvim_get_current_win() == editor end)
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
vim.cmd.quit()
vim.wait(30, function() return false end)
assert(not current_editor_tile(), 'closing the editor tile immediately recreated it')
assert(not editor_sidebar_row(), 'closing the editor tile left its sidebar entry behind')
agents.toggle()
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
local sidebar = vim.w[views.group_anchor(vim.fn.bufwinid(agent))].luanphan_window_bar
for _, text in ipairs(api.nvim_buf_get_lines(api.nvim_win_get_buf(sidebar), 0, -1, false)) do
  assert(vim.trim(text) ~= 'Editor', 'a deleted unnamed buffer left an editor row in the sidebar')
end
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
press('<leader>nt')
local first = vim.api.nvim_get_current_buf()
assert(vim.b[first].luanphan_view_kind == 'terminal', 'new terminal did not create a shell')
press('<leader>e')
assert(vim.bo.filetype == 'agent-window-bar', 'could not focus the sidebar from the shell')
press('<leader>nt')
local second = vim.api.nvim_get_current_buf()
assert(first ~= second and vim.b[second].luanphan_view_kind == 'terminal', 'sidebar reused the first shell')
for _, buf in ipairs({ agent, first, second }) do
  local win = vim.fn.bufwinid(buf)
  assert(win ~= -1 and vim.w[win].luanphan_view_anchor, 'shell and agent do not share the tiled panel')
  press('<Tab>')
  assert(vim.api.nvim_get_current_buf() == buf, 'Tab did not follow shell and agent order')
end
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
assert(vim.wait(3000, function() return #sessions.instances(false) == 0 end), 'server loss left stale agent panes')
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

-- Agents on a remote host: a fake ssh runs the remote command on this machine, with its own tmux dir.
local function test_remote_host_agents(repo)
  if vim.fn.executable("tmux") == 0 then return end
  local root = temp_root .. "/remote-host"
  local remote_tmux = uv.fs_mkdtemp("/tmp/rtmux-XXXXXX")
  local remote_dir = root .. "/remote-home/ws"
  vim.fn.mkdir(remote_dir, "p")
  write_executable(root .. "/bin/fake-ssh", {
    "#!/bin/sh",
    [[while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do case "$1" in -o) shift 2 ;; -T) shift ;; -O) control=$2; shift 2 ;; *) host=$1; shift ;; esac; done]],
    -- Closing the shared connection, as a disconnect does.
    [[if [ -n "$control" ]; then printf 'control %s %s\n' "$control" "$host" >> "$FAKE_SSH_LOG"; exit 0; fi]],
    "shift",
    [[printf '%s\n' "$host" >> "$FAKE_SSH_LOG"]],
    -- Like a host whose login PATH lists only system folders; its tools live under $HOME.
    [[home="$FAKE_REMOTE_HOME"; [ "$host" = example-broken ] && home="$FAKE_REMOTE_HOME/../broken-home"]],
    [[export HOME="$home" PATH=/usr/bin:/bin SHELL="${0%/*}/fake-login-shell" TMUX_TMPDIR="$FAKE_REMOTE_TMUX"]],
    "unset TMUX TMUX_PANE",
    -- A network round trip: the control connection is ready only after the panel has shown its panes.
    [[case "$1" in *attach-session*) sleep 0.5 ;; esac]],
    [[exec /bin/sh -c "$1"]],
  })
  -- The host's login shell. A real `sh -l` would reorder PATH and skip the test's mcodex.
  write_executable(root .. "/bin/fake-login-shell", {
    "#!/bin/sh", [[[ "$1" = -lc ] || exec /bin/sh "$@"]], "shift", [[exec /bin/sh -c "$@"]],
  })
  local remote_home = root .. "/remote-home"
  vim.fn.mkdir(remote_home .. "/.nix-profile/bin", "p")
  vim.fn.mkdir(root .. "/broken-home", "p")
  assert_true(vim.uv.fs_symlink(vim.fn.exepath("tmux"), remote_home .. "/.nix-profile/bin/tmux"), "could not link tmux")
  write_executable(remote_home .. "/bin/mclaude", { "#!/bin/sh", [[printf 'remote-claude cwd=%s\n' "$PWD"]], "exec cat" })
  write_executable(remote_home .. "/bin/mcodex", {
    "#!/bin/sh",
    [[printf 'remote-agent cwd=%s term=%s/%s\n' "$PWD" "$TERM" "$COLORTERM"]],
    "exec cat",
  })
  write(root .. "/ssh_config", {
    "Host example-host-b", "  HostName 192.0.2.10", "  User example-user",
    "Host example-host-c", "  HostName 192.0.2.11",
    "Host *", "  ServerAliveInterval 15",
  })
  local key = "example-host:" .. remote_dir
  local script = root .. "/session.lua"
  local setup = {
    "local root, key, remote_dir = " .. string.format("%q, %q, %q", root, key, remote_dir),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_codex_sessions_dir = root .. '/codex-state'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_ssh_command = root .. '/bin/fake-ssh'",
    "vim.g.luanphan_ssh_config = root .. '/ssh_config'",
    "vim.g.luanphan_remote_hosts_file = root .. '/remote-hosts.json'",
    "vim.g.luanphan_remote_folders_file = root .. '/remote-folders.json'",
    "vim.env.FAKE_SSH_LOG = root .. '/ssh.log'",
    "vim.env.FAKE_REMOTE_TMUX = " .. string.format("%q", remote_tmux),
    "vim.env.FAKE_REMOTE_HOME = " .. string.format("%q", remote_home),
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns, vim.o.lines = 160, 48",
    "vim.cmd.cd(root)",
    "local agents = require('luanphan.agents.main')",
    "local location = require('luanphan.host_container')",
    "local function has_line(buf, text) return vim.iter(vim.api.nvim_buf_get_lines(buf, 0, -1, false)):any(function(line) return line:find(text, 1, true) end) end",
    "local function remote_panes() return vim.system({ 'tmux', '-L', 'luanphan-agents', 'list-panes', '-a', '-F', '#{pane_current_path}' }, { env = { TMUX_TMPDIR = vim.env.FAKE_REMOTE_TMUX }, text = true }):wait() end",
  }
  local function run_child(body)
    write(script, vim.list_extend(vim.list_slice(setup), vim.split(body, "\n", { plain = true })))
    local output = vim.fn.systemlist(child_nvim_luafile_command(repo, script))
    assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  end
  local ok, err = xpcall(function()
    run_child([=[
vim.cmd('Host ' .. key)
assert(location.current() == key, 'Host did not set the remote location')
local buf = agents.new('codex')
assert(buf and vim.b[buf].luanphan_view_cwd == key, 'remote agent did not keep its location')
assert(vim.wait(8000, function() return has_line(buf, 'remote-agent cwd=') end, 50), 'remote agent output did not reach Neovim')
assert(has_line(buf, '/remote-home/ws term='), 'remote agent did not start in the remote directory')
assert(has_line(buf, 'term=xterm-256color/truecolor'), 'remote agent did not get a color terminal')
local listed = remote_panes()
assert(listed.code == 0 and listed.stdout:find(remote_dir, 1, true), 'agent did not run on the remote tmux server')
assert(vim.fn.readfile(root .. '/ssh.log')[1] == 'example-host', 'tmux did not go through ssh to the host')
assert(require('luanphan.view_container.terminal').send(buf, 'typed-over-ssh\r'), 'remote agent rejected input')
assert(vim.wait(4000, function() return has_line(buf, 'typed-over-ssh') end, 50), 'input did not reach the remote agent')
vim.cmd('Host')
assert(location.current() == vim.fn.getcwd(), 'Host without a location did not return to this machine')

-- A host without tmux is refused with a reason, and agents stay on this machine.
local notes = {}
local notify = vim.notify
vim.notify = function(message, level) notes[#notes + 1] = { message, level } end
local asked = false
vim.ui.input = function(_, done) asked = true; done(remote_dir) end
require('luanphan.host_container.picker').connect('example-broken')
vim.notify = notify
assert(not asked and location.host() == nil, 'connected to a host without tmux')
assert(vim.iter(notes):any(function(note) return note[1]:find('no tmux', 1, true) and note[2] == vim.log.levels.ERROR end),
  'host without tmux gave no error: ' .. vim.inspect(notes))

-- <leader>wc lists SSH config hosts with their address, then asks for the folder in the folder picker.
vim.fn.maparg('<leader>wc', 'n', false, true).callback()
local action_state, actions = require('telescope.actions.state'), require('telescope.actions')
local prompt_bufnr = vim.api.nvim_get_current_buf()
local picker = assert(action_state.get_current_picker(prompt_bufnr), '<leader>wc did not open the host picker')
local labels = vim.tbl_map(function(entry) return entry.display end, picker.finder.results)
assert(vim.tbl_contains(labels, 'example-host-b (192.0.2.10)  · disconnected') and vim.tbl_contains(labels, 'example-host-c (192.0.2.11)  · disconnected'),
  'host picker did not list SSH config hosts with addresses: ' .. vim.inspect(labels))
picker:set_prompt('example-host-b')
assert(vim.wait(3000, function() local entry = action_state.get_selected_entry(); return entry and entry.value.id == 'example-host-b' end, 20),
  'host picker did not select the typed host')
actions.select_default(prompt_bufnr)
-- Picking a host opens it in a window of its own (tested on its own); this host has no Neovim.
assert(vim.wait(8000, function() return vim.fn.execute('messages'):find('Could not start Neovim on example-host-b', 1, true) ~= nil end, 50),
  'picking a host did not try to open its window: ' .. vim.fn.execute('messages'))
-- The host's folders and agents inside this Neovim: the earlier way, still a command.
vim.cmd('HostConnectHere example-host-b')
local folder_picker
assert(vim.wait(8000, function()
  folder_picker = action_state.get_current_picker(vim.api.nvim_get_current_buf())
  return folder_picker ~= nil and folder_picker.prompt_title == 'Folder on example-host-b'
end, 50), 'connecting did not open the folder picker of the host')
assert(not asked, 'connecting asked for the folder in a plain prompt')
-- It starts where the host's login shell does and lists that host's folders.
local function folder_lines()
  local lines = {}
  if folder_picker.manager then for entry in folder_picker.manager:iter() do lines[#lines + 1] = entry.display end end
  return lines
end
assert(vim.wait(3000, function() return vim.tbl_contains(folder_lines(), '  remote-home/') end, 20),
  'folder picker did not list the folders of the host: ' .. vim.inspect(folder_lines()))
folder_picker:set_prompt(remote_dir)
assert(vim.wait(3000, function()
  local entry = action_state.get_selected_entry()
  return entry and entry.value.exact and entry.value.path == remote_dir
end, 20), 'typing a folder of the host did not select it')
actions.select_default(vim.api.nvim_get_current_buf())
local second_host = 'example-host-b:' .. remote_dir
assert(vim.wait(8000, function() return location.current() == second_host and agents.panel.visible() ~= nil end, 50),
  'connecting from the picker did not show agents on the host')
local bar = require('luanphan.agents.window_bar').bar
local function header_line()
  local header = require('luanphan.host_container').header('agents')
  if not (header and header.win and vim.api.nvim_win_is_valid(header.win) and bar.win and vim.api.nvim_win_is_valid(bar.win)) then return '' end
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(header.win), 0, 1, false)[1]
end
assert(vim.wait(3000, function() return header_line() == ' local  example-host  [example-host-b] ' end, 20),
  'host header does not show the host tabs: ' .. vim.inspect(header_line()))
local header_cfg, bar_cfg = vim.api.nvim_win_get_config(require('luanphan.host_container').header('agents').win), vim.api.nvim_win_get_config(bar.win)
assert(header_cfg.row == 0 and bar_cfg.row >= 1 and header_cfg.col <= bar_cfg.col, 'host header is not above the panel')
local function shown_hosts()
  bar:refresh()
  local hosts = {}
  for _, group in ipairs(bar.cached_groups or {}) do
    for _, item in ipairs(group.items) do hosts[location.parse(item.thread.path) or 'local'] = true end
  end
  return hosts
end
assert(vim.deep_equal(shown_hosts(), { ['example-host-b'] = true }), 'sidebar listed sessions from another host')
-- Up from the sidebar reaches the header; h shows the previous host.
vim.api.nvim_set_current_win(bar.win)
vim.fn.maparg('<C-k>', 'n', false, true).callback()
assert(vim.api.nvim_get_current_win() == require('luanphan.host_container').header('agents').win, '<C-k> from the sidebar did not focus the host header')
vim.fn.maparg('h', 'n', false, true).callback()
assert(vim.wait(8000, function() return location.current() == key and agents.panel.visible() ~= nil end, 50),
  'h in the host header did not show the previous host')
assert(vim.wait(3000, function() return header_line() == ' local  [example-host]  example-host-b ' end, 20),
  'host tabs did not follow the switch: ' .. vim.inspect(header_line()))
assert(vim.deep_equal(shown_hosts(), { ['example-host'] = true }), 'sidebar did not switch to the host sessions')
-- <leader>E from an agent pane focuses the host header; <Tab> shows the next host and stays there.
local pane_win = agents.container.layout_anchor
vim.api.nvim_set_current_win(pane_win)
vim.fn.maparg('<leader>E', 'n', false, true).callback()
assert(vim.api.nvim_get_current_win() == require('luanphan.host_container').header('agents').win, '<leader>E from an agent pane did not focus the host header')
vim.fn.maparg('<Tab>', 'n', false, true).callback()
assert(vim.wait(8000, function()
  return location.current() == second_host and agents.panel.visible() ~= nil and vim.api.nvim_get_current_win() == require('luanphan.host_container').header('agents').win
end, 50), '<Tab> in the host header did not show the next host and keep focus there')
assert(header_line() == ' local  example-host  [example-host-b] ', 'host header did not follow <Tab>: ' .. vim.inspect(header_line()))
vim.fn.maparg('<CR>', 'n', false, true).callback()
assert(vim.api.nvim_get_current_win() == agents.container.layout_anchor, '<CR> in the host header did not go back to the panel')
vim.fn.maparg('<leader>E', 'n', false, true).callback()
vim.fn.maparg('<leader>e', 'n', false, true).callback()
assert(vim.api.nvim_get_current_win() == bar.win, '<leader>e in the host header did not focus the sidebar')
vim.fn.maparg('<leader>E', 'n', false, true).callback()
vim.fn.maparg('<leader>E', 'n', false, true).callback()
assert(vim.api.nvim_get_current_win() == bar.win, '<leader>E in the host header did not go back to the sidebar')
-- <Tab> in the sidebar goes back to the agent pane.
vim.fn.maparg('<Tab>', 'n', false, true).callback()
assert(vim.api.nvim_get_current_win() ~= bar.win and vim.b.luanphan_view_cwd == second_host,
  '<Tab> in the sidebar did not focus the agent pane')

-- The floating terminal follows the shown host, on that host's tmux server, with the same host tabs.
local hosts = require('luanphan.host_container')
local floating = require('luanphan.view_container.floating')
local function remote_terminal_panes()
  local result = vim.system({ 'env', '-u', 'TMUX', 'tmux', 'list-panes', '-a', '-F', '#{session_name}\t#{pane_current_path}' },
    { env = { TMUX_TMPDIR = vim.env.FAKE_REMOTE_TMUX }, text = true }):wait()
  return result.code == 0 and result.stdout or ''
end
local function floating_header()
  local header = hosts.header('floating')
  if not (header.win and vim.api.nvim_win_is_valid(header.win)) then return '' end
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(header.win), 0, 1, false)[1]
end
floating.toggle()
assert(vim.wait(8000, function() return floating.visible() and floating_header() == ' local  example-host  [example-host-b] ' end, 50),
  'floating terminal did not open with the host tabs: ' .. vim.inspect(floating_header()))
assert(remote_terminal_panes():find('^terminal\t[^\n]*/remote%-home/ws\n'), 'floating terminal did not run on the host: ' .. remote_terminal_panes())
assert(agents.panel.visible() == nil, 'agents stayed shown under the floating terminal')
-- Hiding keeps the connection: showing again makes no SSH call and shows the same pane buffer.
local floating_buf = vim.api.nvim_get_current_buf()
floating.toggle()
assert(vim.wait(3000, function() return not floating.visible() end, 20), 'floating terminal did not hide')
assert(vim.api.nvim_buf_is_valid(floating_buf), 'hiding the floating terminal dropped its pane buffer')
local calls = #vim.fn.readfile(root .. '/ssh.log')
floating.toggle()
assert(floating.visible() and vim.api.nvim_get_current_buf() == floating_buf, 'floating terminal did not show its pane again right away')
assert(#vim.fn.readfile(root .. '/ssh.log') == calls, 'showing the floating terminal again went over SSH')
-- Switching host from the floating terminal keeps the floating terminal in front, on the new host.
assert(hosts.header('floating'):focus(), 'floating terminal has no host tabs to focus')
vim.fn.maparg('h', 'n', false, true).callback()
assert(vim.wait(8000, function()
  return location.current() == key and floating.visible() and vim.api.nvim_get_current_win() == hosts.header('floating').win
    and floating_header() == ' local  [example-host]  example-host-b '
end, 50), 'h in the floating host tabs did not switch host and keep focus: ' .. vim.inspect(floating_header()))
assert(agents.panel.visible() == nil, 'switching host from the floating terminal showed agents')
floating.toggle()
assert(vim.wait(3000, function() return not floating.visible() end, 20), 'floating terminal did not close')

-- Picking a connected host disconnects it: its tab and panes leave this Neovim, and keep running there.
location.switch(second_host)
assert(vim.wait(8000, function() return location.current() == second_host and agents.panel.visible() ~= nil end, 50),
  'could not show the second host again')
vim.fn.maparg('<leader>wc', 'n', false, true).callback()
prompt_bufnr = vim.api.nvim_get_current_buf()
picker = assert(action_state.get_current_picker(prompt_bufnr), '<leader>wc did not open the host picker')
labels = vim.tbl_map(function(entry) return entry.display end, picker.finder.results)
assert(vim.tbl_contains(labels, 'example-host  · connected'), 'host picker did not mark the connected host: ' .. vim.inspect(labels))
assert(vim.wait(3000, function()
  local entry = action_state.get_selected_entry()
  if entry and entry.value.id == 'example-host' then return true end
  actions.move_selection_next(prompt_bufnr)
end, 50), 'host picker did not select the connected host')
actions.select_default(prompt_bufnr)
assert(vim.wait(3000, function() return not vim.tbl_contains(location.connected(), 'example-host') end, 20), 'picking a connected host did not disconnect it')
assert(vim.wait(3000, function() return header_line() == ' local  [example-host-b] ' end, 20),
  'disconnected host kept its tab: ' .. vim.inspect(header_line()))
assert(not vim.iter(vim.api.nvim_list_bufs()):any(function(b) return vim.api.nvim_buf_is_valid(b) and vim.b[b].luanphan_view_cwd == key end),
  'disconnected host kept its panes in Neovim')
assert(remote_panes().stdout:find(remote_dir, 1, true), 'disconnecting stopped the panes on the host')
-- Host tabs by position: 1 is this machine, 2 the first connected host.
location.switch_tab(1)
assert(vim.wait(8000, function() return location.host() == nil and agents.panel.visible() ~= nil end, 50), 'host tab 1 did not show this machine')
location.switch_tab(2)
assert(vim.wait(8000, function() return location.current() == second_host and agents.panel.visible() ~= nil end, 50),
  'host tab 2 did not show the first connected host')
assert(vim.iter(vim.fn.readfile(root .. '/ssh.log')):any(function(line) return line == 'control exit example-host' end),
  'disconnecting did not close the shared SSH connection')
-- Connecting again shows its running agent.
location.switch(key)
local again
assert(vim.wait(8000, function()
  again = vim.iter(vim.api.nvim_list_bufs()):find(function(b) return vim.api.nvim_buf_is_valid(b) and vim.b[b].luanphan_view_cwd == key end)
  return again and has_line(again, 'typed-over-ssh')
end, 50), 'reconnecting did not show the running agent')
assert(vim.json.decode(table.concat(vim.fn.readfile(root .. '/remote-hosts.json'), ''))['example-host-b'] == remote_dir,
  'connected folder was not remembered')
vim.cmd('Host')
]=])
    -- A restarted editor, at another size, finds the agent still running on the host and paints it.
    run_child([=[
vim.o.columns, vim.o.lines = 132, 40
vim.cmd('Host ' .. key)
agents.toggle()
local buf
assert(vim.wait(8000, function()
  buf = vim.api.nvim_get_current_buf()
  return vim.b[buf].luanphan_view_cwd == key and has_line(buf, 'typed-over-ssh')
end, 50), 'restart did not restore the remote agent and its output')
vim.cmd('Host')
agents.hide()
assert(agents.panel.visible() == nil, 'switching host left the remote agent shown')
]=])
  end, debug.traceback)
  vim.system({ "tmux", "-L", "luanphan-agents", "kill-server" }, { env = { TMUX_TMPDIR = remote_tmux } }):wait()
  vim.fn.delete(remote_tmux, "rf")
  assert_true(ok, tostring(err))
end

-- The agents panel on a real herdr-core (hc) server, picked by [agent_float] backend: the program gets Neovim's environment and
-- the window's size; titles and scrollback come through hc's raw stream; the terminal lives in hc,
-- where other clients see it; a second Neovim adopts it with its history; stopping removes it.
-- Agents on a remote host with the herdr-core backend: connecting sets herdr-core up there, the
-- folder comes from the folder picker browsing the host, and agents run in that host's herdr-core.
-- A fake ssh runs the remote side on this machine, with its own home and its own hc session.
local function test_remote_host_herdr(repo)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if vim.fn.executable(hc) == 0 or vim.fn.executable("tmux") == 0 then
    print("skip herdr remote host: herdr-core or tmux is not installed")
    return
  end
  local root = temp_root .. "/herdr-remote"
  -- hc keeps its socket under the home's state folder, whose path length is limited.
  local remote_home = uv.fs_realpath(uv.fs_mkdtemp("/tmp/rhc-XXXXXX"))
  local session, remote_session = "rhl" .. uv.os_getpid(), "rhr" .. uv.os_getpid()
  local remote_dir = remote_home .. "/ws"
  for _, dir in ipairs({ "ws", "projects/alpha", "projects/beta", ".hidden", ".nix-profile/bin" }) do
    vim.fn.mkdir(remote_home .. "/" .. dir, "p")
  end
  write_executable(root .. "/bin/fake-ssh", {
    "#!/bin/sh",
    -- Neovim's calls carry ssh options; herdr-core's own (`fake-ssh host -- line`) carry none.
    [[plain=1]],
    [[while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do case "$1" in -o) plain=0; shift 2 ;; -T) shift ;; -O) exit 0 ;; *) host=$1; shift ;; esac; done]],
    "shift",
    [[if [ "$host" = example-down ]; then echo "ssh: connect to host example-down port 22: Connection refused" >&2; exit 255; fi]],
    [[if [ "$host" = example-nocore ] && [ "$plain" = 1 ]; then echo "no space left on device" >&2; exit 1; fi]],
    -- Written into the script: herdr-core's server runs this too, without Neovim's environment.
    "export HOME=" .. vim.fn.shellescape(remote_home) .. " HC_SESSION=" .. remote_session
      .. [[ PATH=/usr/bin:/bin SHELL="${0%/*}/fake-login-shell"]],
    "unset TMUX TMUX_PANE XDG_STATE_HOME",
    [[cd "$HOME" || exit 1]],
    [[exec /bin/sh -c "$1"]],
  })
  write_executable(root .. "/bin/fake-login-shell", {
    "#!/bin/sh", [[[ "$1" = -lc ] || exec /bin/sh "$@"]], "shift", [[exec /bin/sh -c "$@"]],
  })
  assert_true(vim.uv.fs_symlink(vim.fn.exepath("tmux"), remote_home .. "/.nix-profile/bin/tmux"), "could not link tmux")
  write_executable(remote_home .. "/bin/mclaude", { "#!/bin/sh", "exec cat" })
  write_executable(remote_home .. "/bin/mcodex", {
    "#!/bin/sh",
    [[printf 'remote-agent cwd=%s\nterm=%s/%s\nhome=%s\n' "$PWD" "$TERM" "$COLORTERM" "$HOME"]],
    "exec cat",
  })
  -- A workstation on the host: source repositories, and workspaces holding checkouts of them.
  local station = remote_home .. "/station"
  for _, repository in ipairs({ "repo-a", "group/repo-b", "local_workspaces/feature-x/repo-a" }) do
    vim.fn.mkdir(station .. "/" .. repository, "p")
    vim.fn.system({ "git", "init", "-q", station .. "/" .. repository })
    assert_true(vim.v.shell_error == 0, "could not create the repository " .. repository)
  end
  vim.fn.mkdir(station .. "/local_workspaces/feature-y", "p")
  write_executable(remote_home .. "/bin/mkws", {
    "#!/bin/sh",
    [[case "$1" in]],
    [[  --add) name=${2#"$HOME"/station/}; mkdir -p "$name" && git init -q "$name" ;;]],
    [[  remove) rm -rf -- "$2" ;;]],
    [[  *) echo "unexpected mkws $*" >&2; exit 2 ;;]],
    "esac",
  })
  write(root .. "/ssh_config", { "Host example-host", "  HostName 192.0.2.10" })
  local script = root .. "/session.lua"
  local setup = {
    "local root, remote_home, remote_dir = " .. string.format("%q, %q, %q", root, remote_home, remote_dir),
    "local hc = " .. string.format("%q", hc),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_codex_sessions_dir = root .. '/codex-state'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-state'",
    "vim.g.luanphan_ssh_command = root .. '/bin/fake-ssh'",
    "vim.g.luanphan_ssh_config = root .. '/ssh_config'",
    "vim.g.luanphan_remote_hosts_file = root .. '/remote-hosts.json'",
    "vim.g.luanphan_remote_folders_file = root .. '/remote-folders.json'",
    "vim.env.XDG_STATE_HOME = nil",
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns, vim.o.lines = 160, 48",
    "vim.cmd.cd(root)",
    "local started_in = vim.fn.getcwd()",
    -- A folder of the host is not a folder of this machine: the config must not ask this
    -- machine's disk about one. (Here both are one disk, so a wrong lookup would even succeed;
    -- on a real host it answers nothing and can take long under an automounted folder.)
    "local disk_lookups = {}",
    "local function watch_disk(tbl, name, reads)",
    "  local original = tbl[name]",
    "  tbl[name] = function(path, ...)",
    "    if type(path) == 'string' and vim.startswith(path, remote_home) and (not reads or reads(...)) then",
    "      for level = 2, 12 do",
    "        local info = debug.getinfo(level, 'Sl')",
    "        if not info then break end",
    "        local file = info.short_src:match('luanphan/(.+)$')",
    "        if file then disk_lookups[name .. ' at ' .. file .. ':' .. info.currentline] = true break end",
    "      end",
    "    end",
    "    return original(path, ...)",
    "  end",
    "end",
    "for _, name in ipairs({ 'fs_realpath', 'fs_stat', 'fs_lstat', 'fs_scandir', 'fs_access' }) do watch_disk(vim.uv, name) end",
    "for _, name in ipairs({ 'isdirectory', 'filereadable', 'expand', 'resolve', 'getftype', 'glob', 'readdir', 'finddir', 'findfile' }) do",
    "  rawset(vim.fn, name, vim.fn[name])",
    "  watch_disk(vim.fn, name)",
    "end",
    "rawset(vim.fn, 'fnamemodify', vim.fn.fnamemodify)",
    "watch_disk(vim.fn, 'fnamemodify', function(mods) return type(mods) == 'string' and mods:find(':p', 1, true) ~= nil end)",
    "local agents = require('luanphan.agents.main')",
    "local location = require('luanphan.host_container')",
    "local connect = require('luanphan.host_container.picker').connect",
    "local action_state, actions = require('telescope.actions.state'), require('telescope.actions')",
    "local function has_line(buf, text) return vim.iter(vim.api.nvim_buf_get_lines(buf, 0, -1, false)):any(function(line) return line:find(text, 1, true) end) end",
    "local notes = {}",
    "vim.notify = function(message, level) notes[#notes + 1] = { message, level or vim.log.levels.INFO } end",
    "local function noted(text, level) return vim.iter(notes):any(function(note) return note[1]:find(text, 1, true) and (not level or note[2] == level) end) end",
    "local function folder_picker(title)",
    "  local picker",
    "  assert(vim.wait(20000, function()",
    "    picker = action_state.get_current_picker(vim.api.nvim_get_current_buf())",
    "    return picker ~= nil and picker.prompt_title == title",
    "  end, 50), 'no folder picker titled ' .. title .. ': ' .. vim.inspect(notes))",
    "  return picker",
    "end",
    "local function shown(picker)",
    "  local lines = {}",
    "  if picker.manager then for entry in picker.manager:iter() do lines[#lines + 1] = entry.display end end",
    "  return lines",
    "end",
    "local function lists(picker, ...)",
    "  local wanted = { ... }",
    "  return vim.wait(3000, function()",
    "    local lines = shown(picker)",
    "    return vim.iter(wanted):all(function(line) return vim.tbl_contains(lines, line) end)",
    "  end, 20)",
    "end",
    "local function pick(picker, path)",
    "  picker:set_prompt(path)",
    "  assert(vim.wait(3000, function()",
    "    local entry = action_state.get_selected_entry()",
    "    return entry and entry.value.exact and entry.value.path == path",
    "  end, 20), 'typing ' .. path .. ' did not select it: ' .. vim.inspect(shown(picker)))",
    "  actions.select_default(vim.api.nvim_get_current_buf())",
    "end",
  }
  local function child(body)
    write(script, vim.list_extend(vim.list_slice(setup), vim.split(body, "\n", { plain = true })))
    local env = "export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. session
      .. " LUANPHAN_AGENT_HC_MACHINE_SESSION=" .. remote_session .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc)
      .. " XDG_STATE_HOME=" .. vim.fn.shellescape(root .. "/state") .. "; "
    local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
    return vim.v.shell_error == 0, table.concat(output, "\n")
  end
  local ok, output = child([=[
-- A host that cannot be reached says why, and nothing opens.
connect('example-down')
assert(noted('Could not connect to example-down', vim.log.levels.ERROR) and noted('Connection refused'),
  'unreachable host gave no reason: ' .. vim.inspect(notes))
assert(location.host() == nil and action_state.get_current_picker(vim.api.nvim_get_current_buf()) == nil,
  'an unreachable host still opened something')

-- A host herdr-core cannot be copied to says why; its folders can still be picked.
notes = {}
connect('example-nocore')
local picker = folder_picker('Folder on example-nocore')
assert(noted('herdr-core could not be set up on example-nocore', vim.log.levels.ERROR) and noted('agents will not start on example-nocore'),
  'failed herdr-core setup gave no error: ' .. vim.inspect(notes))
actions.close(vim.api.nvim_get_current_buf())

-- Connecting sets herdr-core up on the host, then opens the folder picker on the host's home.
notes = {}
connect('example-host')
picker = folder_picker('Folder on example-host')
assert(noted('Setting up herdr-core on example-host') and noted('herdr-core is ready on example-host'),
  'herdr-core setup was not announced: ' .. vim.inspect(notes))
assert(not vim.iter(notes):any(function(note) return note[2] == vim.log.levels.ERROR end), 'connect reported an error: ' .. vim.inspect(notes))
local machines = vim.json.decode(vim.system({ hc, 'machine', 'ls', '--json' },
  { text = true, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait().stdout).machines
assert(#machines == 1 and machines[1].name == 'example-host', 'host was not added as a machine: ' .. vim.inspect(machines))
assert(lists(picker, '[folders]  ' .. remote_home, '  projects/', '  ws/'), 'folder picker did not list the host home: ' .. vim.inspect(shown(picker)))
assert(not vim.iter(shown(picker)):any(function(line) return line:find('.hidden', 1, true) end), 'folder picker listed a hidden folder')
-- Typing a path browses that folder on the host.
picker:set_prompt(remote_home .. '/projects/')
assert(lists(picker, '  alpha/', '  beta/'),
  'typing a host path did not list its folders: ' .. vim.inspect(shown(picker)))
pick(picker, remote_dir)
local key = 'example-host:' .. remote_dir
assert(vim.wait(8000, function() return location.current() == key and agents.panel.visible() ~= nil end, 50),
  'picking a folder did not show agents on the host')

-- An agent there runs in the host's herdr-core, from its login shell, and takes input.
local buf = agents.new('codex')
assert(buf and vim.b[buf].luanphan_view_cwd == key, 'remote agent did not keep its location: ' .. vim.inspect(notes))
assert(vim.b[buf].luanphan_hc_terminal:match('^example%-host/'), 'agent is not a terminal of the machine: ' .. tostring(vim.b[buf].luanphan_hc_terminal))
assert(vim.wait(15000, function() return has_line(buf, 'remote-agent cwd=') end, 50), 'remote agent output did not reach Neovim: ' .. vim.inspect(notes))
local function screen() return table.concat(vim.api.nvim_buf_get_lines(buf, 0, 12, false), '\n') end
assert(has_line(buf, 'cwd=' .. remote_dir), 'remote agent did not start in the host folder: ' .. screen())
assert(vim.wait(3000, function() return has_line(buf, 'home=' .. remote_home) end, 50), 'remote agent did not get the host environment: ' .. screen())
assert(has_line(buf, 'term=xterm-256color/truecolor'), 'remote agent did not get a color terminal: ' .. screen())
-- The herdr app reads each machine's tabs from that machine's own layout: the agent is put there.
local function machine_layout()
  local request = vim.json.encode({ jsonrpc = '2.0', id = 1, method = 'doc.get', params = { name = 'herdr-app', on = 'example-host' } }) .. '\n'
  return vim.system({ hc, 'connect' }, { text = true, stdin = request, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait().stdout
end
local on_machine = (vim.b[buf].luanphan_hc_terminal:gsub('^.-/', ''))
assert(vim.wait(8000, function()
  local doc = machine_layout()
  return doc:find('"terminal":"' .. on_machine .. '"', 1, true) and doc:find('"folder":"' .. remote_dir .. '"', 1, true)
end, 100), "the agent is not in the machine's app layout: " .. machine_layout())
assert(require('luanphan.view_container.terminal').send(buf, 'typed-to-machine\r'), 'remote agent rejected input')
assert(vim.wait(5000, function() return has_line(buf, 'typed-to-machine') end, 50), 'input did not reach the remote agent')
local remote = vim.system({ hc, 'ls', '--json' }, { text = true, env = { HOME = remote_home, HC_SESSION = vim.env.LUANPHAN_AGENT_HC_MACHINE_SESSION, PATH = vim.env.PATH } }):wait()
assert(remote.stdout:find(remote_dir, 1, true), "agent is not in the host's herdr-core: " .. remote.stdout .. remote.stderr)

-- <leader>wf with a host shown browses that host and moves the panels to the picked folder.
agents.hide()
-- The first press loads the workspace plugin, which puts its own mapping in place.
require('lazy').load({ plugins = { 'luanphan-worktree' } })
vim.fn.maparg('<leader>wf', 'n', false, true).callback()
picker = folder_picker('Folder on example-host')
assert(lists(picker, '[folders]  ' .. remote_dir), '<leader>wf did not start in the shown host folder: ' .. vim.inspect(shown(picker)))
pick(picker, remote_home .. '/projects/alpha')
local moved = 'example-host:' .. remote_home .. '/projects/alpha'
assert(vim.wait(8000, function() return location.current() == moved end, 50), '<leader>wf did not switch the host folder')
assert(vim.fn.getcwd() == started_in, '<leader>wf on a host changed the local folder to ' .. vim.fn.getcwd())
-- The folder left behind is offered as a recent one.
vim.fn.maparg('<leader>wf', 'n', false, true).callback()
picker = folder_picker('Folder on example-host')
assert(vim.wait(3000, function()
  return vim.iter(shown(picker)):any(function(line) return line:find('|  ' .. remote_dir, 1, true) end)
end, 20), 'recent host folders were not listed: ' .. vim.inspect(shown(picker)))
actions.close(vim.api.nvim_get_current_buf())

-- The repository and workspace pickers list the shown host and act there.
local station = remote_home .. '/station'
local workspace = station .. '/local_workspaces/feature-x'
local function choose(key, title, name)
  vim.fn.maparg(key, 'n', false, true).callback()
  local opened = folder_picker(title)
  opened:set_prompt(name)
  -- The picker's own selection: the shared one still holds the last picker's entry for a moment.
  assert(vim.wait(3000, function()
    local entry = opened:get_selection()
    return entry and entry.value.name == name and action_state.get_selected_entry() == entry
  end, 20), key .. ' did not offer ' .. name .. ' on the host: ' .. vim.inspect(shown(opened)))
  local value = opened:get_selection().value
  actions.select_default(vim.api.nvim_get_current_buf())
  return value
end
local function shows(path, label)
  assert(vim.wait(8000, function() return location.current() == 'example-host:' .. path end, 50),
    label .. ': ' .. location.current() .. ' ' .. vim.inspect(notes))
end
location.switch('example-host:' .. workspace .. '/repo-a')
choose('<leader>wr', 'Git Projects', 'group/repo-b')
shows(station .. '/group/repo-b', '<leader>wr did not switch to the repository on the host')
choose('<leader>wp', 'Workspaces', 'feature-y')
shows(station .. '/local_workspaces/feature-y', '<leader>wp did not switch to the workspace on the host')
location.switch('example-host:' .. workspace .. '/repo-a')
notes = {}
choose('<leader>wa', 'Add Repository', 'group/repo-b')
assert(vim.wait(8000, function() return noted('Added group/repo-b to workspace') end, 50), '<leader>wa did not add the repository on the host: ' .. vim.inspect(notes))
assert(vim.fn.isdirectory(workspace .. '/group/repo-b/.git') == 1, '<leader>wa did not run in the workspace on the host')
-- Removing the repository shown moves the panels to its workspace.
location.switch('example-host:' .. workspace .. '/group/repo-b')
vim.ui.select = function(_, _, done) done('Remove') end
local removed = choose('<leader>wd', 'Remove Repository', 'group/repo-b')
assert(removed.path == workspace .. '/group/repo-b', '<leader>wd offered a repository outside the workspace: ' .. removed.path)
assert(vim.wait(8000, function() return noted('Removed group/repo-b from workspace') end, 50), '<leader>wd did not remove the repository on the host: ' .. vim.inspect(notes))
assert(vim.fn.isdirectory(workspace .. '/group/repo-b') == 0, '<leader>wd left the repository on the host')
shows(workspace, '<leader>wd did not leave the removed repository')
assert(vim.fn.getcwd() == started_in, 'a workspace picker on a host changed the local folder')

-- Switching host shows the other host in the panel's own windows: nothing closes and opens again.
local anchor = assert(agents.container:anchor(), 'agents panel was not shown before the host switch')
local shown_host = location.current()
-- The hosts whose sessions the sidebar lists.
local function sidebar_hosts()
  local hosts = {}
  for listed in pairs(require('luanphan.agents.window_bar').bar.rows_by_buffer or {}) do
    hosts[#hosts + 1] = location.parse(vim.b[listed].luanphan_view_cwd) or 'this machine'
  end
  table.sort(hosts)
  return vim.fn.uniq(hosts)
end
assert(vim.deep_equal(sidebar_hosts(), { 'example-host' }), 'the sidebar did not list the sessions of the host: ' .. vim.inspect(sidebar_hosts()))
location.switch(nil)
assert(vim.wait(8000, function() return location.host() == nil and agents.panel.visible() ~= nil end, 50), 'switching to this machine did not show its agents')
assert(vim.api.nvim_win_is_valid(anchor) and agents.container:anchor() == anchor, 'switching to this machine closed and reopened the agents panel')
assert(vim.wait(3000, function() return vim.deep_equal(sidebar_hosts(), { 'this machine' }) end, 50),
  'the sidebar kept the sessions of the host after switching to this machine: ' .. vim.inspect(sidebar_hosts()))
location.switch(shown_host)
assert(vim.wait(8000, function() return location.current() == shown_host and agents.panel.visible() ~= nil end, 50), 'switching back did not show the host')
assert(vim.api.nvim_win_is_valid(anchor) and agents.container:anchor() == anchor, 'switching to the host closed and reopened the agents panel')
assert(vim.wait(3000, function() return vim.deep_equal(sidebar_hosts(), { 'example-host' }) end, 50),
  'the sidebar kept the sessions of this machine after switching to the host: ' .. vim.inspect(sidebar_hosts()))

-- Back on this machine <leader>wf browses local folders again.
location.switch(nil)
vim.fn.maparg('<leader>wf', 'n', false, true).callback()
picker = folder_picker('Workspace Folder')
assert(vim.wait(3000, function()
  return vim.iter(shown(picker)):any(function(line) return vim.startswith(line, '[folders]  ') and line:find('herdr-remote', 1, true) end)
end, 20), '<leader>wf did not return to local folders: ' .. vim.inspect(shown(picker)))
actions.close(vim.api.nvim_get_current_buf())

-- Disconnecting drops the host's panes here and keeps them running there.
location.disconnect('example-host')
assert(not vim.api.nvim_buf_is_valid(buf), 'disconnected host kept its pane in Neovim')
remote = vim.system({ hc, 'ls', '--json' }, { text = true, env = { HOME = remote_home, HC_SESSION = vim.env.LUANPHAN_AGENT_HC_MACHINE_SESSION, PATH = vim.env.PATH } }):wait()
assert(remote.stdout:find(remote_dir, 1, true), 'disconnecting stopped the agent on the host')
assert(next(disk_lookups) == nil, "folders of the host were looked up on this machine's disk: " .. table.concat(vim.tbl_keys(disk_lookups), ', '))
]=])
  local restored_ok, restored = true, ""
  if ok then
    -- A restarted editor finds the machine already set up and shows the agent still running there.
    restored_ok, restored = child([=[
connect('example-host')
local picker = folder_picker('Folder on example-host')
assert(not noted('Setting up herdr-core'), 'a host that is already a machine was set up again')
assert(lists(picker, '[folders]  ' .. remote_home .. '/station/local_workspaces/feature-x'), 'folder picker did not start in the last folder used: ' .. vim.inspect(shown(picker)))
pick(picker, remote_dir)
local key = 'example-host:' .. remote_dir
local buf
assert(vim.wait(10000, function()
  -- The folder also has the plain shell the panel opened there.
  buf = vim.iter(vim.api.nvim_list_bufs()):find(function(b)
    return vim.api.nvim_buf_is_valid(b) and vim.b[b].luanphan_view_cwd == key and has_line(b, 'typed-to-machine')
  end)
  return buf ~= nil
end, 50), 'the agent running on the host was not shown again: ' .. vim.inspect({
  notes = notes, host = location.current(),
  listed = vim.system({ hc, 'ls', '--json' }, { text = true, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait().stdout,
}))
assert(require('luanphan.view_container.terminal').stop(buf), 'could not stop the remote agent')
]=])
  end
  for _, env in ipairs({ { HC_SESSION = session }, { HC_SESSION = remote_session, HOME = remote_home } }) do
    env.PATH = vim.env.PATH
    vim.system({ hc, "server", "stop" }, { env = env }):wait()
  end
  vim.fn.delete(vim.fn.expand("~/.local/state/herdr-core/") .. session, "rf")
  vim.fn.delete(remote_home, "rf")
  assert_true(ok, output)
  assert_true(restored_ok, restored)
end

local function test_herdr_agents_panel(repo)
  local hc = vim.fn.exepath("herdr-core")
  if hc == "" then hc = vim.fn.expand("~/.local/bin/herdr-core") end
  if vim.fn.executable(hc) == 0 then
    print("skip herdr panel: herdr-core is not installed")
    return
  end
  local root = temp_root .. "/herdr-panel"
  -- hc keeps its socket under its state folder, whose path length is limited.
  local session = "smk" .. uv.os_getpid()
  local script = root .. "/session.lua"
  local setup = {
    "vim.o.shell = '/bin/sh'",
    "vim.o.columns, vim.o.lines = 120, 40",
    "vim.env.XDG_STATE_HOME = nil",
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
    local env = "export LUANPHAN_AGENT_BACKEND=herdr LUANPHAN_AGENT_HC_SESSION=" .. session .. " LUANPHAN_HC_BINARY=" .. vim.fn.shellescape(hc)
      .. " XDG_STATE_HOME=" .. vim.fn.shellescape(root .. "/state") .. "; "
    local output = vim.fn.systemlist(env .. child_nvim_luafile_command(repo, script))
    return vim.v.shell_error == 0, table.concat(output, "\n")
  end
  vim.fn.mkdir(root, "p")
  -- The setting: herdr unless the file says tmux; a file without it gets the line added.
  local settings = require("luanphan.global_settings")
  assert_true(settings.read(root .. "/new.toml").agent_float.backend == "herdr", "default backend")
  assert_true(table.concat(vim.fn.readfile(root .. "/new.toml"), "\n"):find('backend = "herdr"', 1, true) ~= nil, "backend line not added")
  write(root .. "/tmux.toml", { "[agent_float]", 'backend = "tmux"' })
  assert_true(settings.read(root .. "/tmux.toml").agent_float.backend == "tmux", "tmux backend setting")
  local ok, output = child([=[
assert(herdr.new("terminal"))
local buf = vim.api.nvim_get_current_buf()
local address = vim.b[buf].luanphan_hc_terminal
assert(address and terminal.running(buf), "hc pane buffer")
wait("shell prompt", function() return text(buf):find("sh%-[%d.]+%$") ~= nil end)
terminal.send(buf, "printf '\\033]0;hc-title\\007'; echo env=$FROM_NVIM; stty size; for i in $(seq 1 120); do echo row-$i; done\r")
wait("output", function() return text(buf):find("row%-120") ~= nil end)
wait("title", function() return vim.b[buf].term_title == "hc-title" end)
assert(text(buf):find("\nenv=nvim%-env%s*\n"), "the program did not get Neovim's environment")
-- The launcher deletes its launch file (it holds Neovim's environment), and nothing else.
local launch_files = vim.fn.glob(vim.fs.dirname(vim.fn.tempname()) .. "/*-hc-launch*", false, true)
assert(#launch_files == 0, "launch file left behind: " .. table.concat(launch_files, ", "))
local win = vim.fn.win_findbuf(buf)[1]
local size = (vim.api.nvim_win_get_height(win) - (vim.wo[win].winbar == "" and 0 or 1)) .. " " .. vim.api.nvim_win_get_width(win)
assert(text(buf):find("\n" .. size .. "%s*\n"), "terminal size is not " .. size)
assert(text(buf):find("\nrow%-1%s*\n"), "scrollback is missing row-1")
-- The status is hc's own. This report puts the state last, which the panel's own decoder cannot
-- read, so the status can only have come from hc; hc drops it when the program ends.
terminal.send(buf, "sh -c 'printf \"\\033]7501;app=demo:state=blocked:kind=question\\007\"; sleep 30'\r")
wait("the status hc reports", function() return vim.b[buf].luanphan_view_status == "blocked" end)
terminal.send(buf, "\3")
wait("the status cleared when the program ended", function() return vim.b[buf].luanphan_view_status == "clear" end)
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
vim.wait(200)
win = vim.fn.win_findbuf(buf)[1]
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
vim.wait(300)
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
vim.wait(300)
vim.api.nvim_win_set_width(win, width); vim.api.nvim_win_set_buf(win, buf)
wait("the status line after the pane is shown again", marker_at_edge)
-- A pane that only goes out of view and comes back at its size is untouched: showing it starts
-- no new attach, so a workspace switch costs nothing.
vim.wait(300)
local attach_job = vim.luanphan_agent_hc.buffers[buf].job
vim.api.nvim_win_set_buf(win, other_buf)
vim.wait(200)
vim.api.nvim_win_set_buf(win, buf)
vim.wait(400)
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
for _, w in ipairs({ width - 8, width, width - 8, width, width - 8, width }) do
  vim.api.nvim_win_set_width(win, w)
  vim.cmd("redraw")
  vim.wait(800)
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
vim.wait(200)
terminal.send(buf, ":qa!\r")
assert(vim.wait(10000, function() return text(buf):find("sh%-[%d.]+%$%s*$") ~= nil end, 50), "the shell is not back:\n" .. text(buf):sub(-600))
-- The terminal lives in hc, where any client reads the same output.
local read = vim.system({ hc, "read", address, "--lines", "200" }, { text = true, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait()
assert(read.stdout:find("row%-120"), "hc does not have the output: " .. read.stdout)
-- A long colored history for the restart below: an attach sends it in large pieces.
terminal.send(buf, "i=0; while [ $i -lt 3000 ]; do printf '\\033[32mbulk-%d of colored output, wide enough to add up to a large history .....\\033[0m\\n' $i; i=$((i+1)); done\r")
wait("the long history", function() return text(buf):find("bulk%-2999") ~= nil end)
-- Hiding the panel and showing it again leaves every pane as it is: none attaches again, the
-- focused tile included. (A new attach paints the whole screen again, which shows as a flicker.)
assert(herdr.new("terminal"))
local second = vim.api.nvim_get_current_buf()
assert(second ~= buf and vim.fn.bufwinid(buf) ~= -1, "the second terminal did not open as a tile next to the first")
wait("the second tile's prompt", function() return text(second):find("sh%-[%d.]+%$") ~= nil end)
vim.wait(600)
local panes = vim.luanphan_agent_hc.buffers
local attached = { [buf] = panes[buf].job, [second] = panes[second].job }
local focused = vim.api.nvim_get_current_buf()
herdr.toggle()
wait("the panel hidden", function() return vim.fn.bufwinid(buf) == -1 and vim.fn.bufwinid(second) == -1 end)
herdr.toggle()
wait("the panel shown again", function() return vim.fn.bufwinid(buf) ~= -1 and vim.fn.bufwinid(second) ~= -1 end)
vim.wait(600)
for pane_buf, job in pairs(attached) do
  assert(panes[pane_buf].job == job, "showing the panel again attached the "
    .. (pane_buf == focused and "focused" or "other") .. " tile again")
end
assert(terminal.stop(second), "could not stop the second tile")
wait("the second tile closed", function() return vim.fn.bufwinid(second) == -1 end)
vim.wait(300)
-- The herdr app shows it: a tab in the space for its folder.
local layout = app_layout()
assert(layout:find('"terminal":"' .. address .. '"', 1, true), "terminal is not in the app layout: " .. layout)
assert(layout:find('"folder":"' .. vim.fn.getcwd() .. '"', 1, true), "no app space for the folder: " .. layout)
-- A workspace switch hides it, as it does the tmux panel, and it opens for the new folder.
local other = vim.fn.getcwd() .. "/other"
vim.fn.mkdir(other, "p")
require("luanphan.plugins.worktree").agent_workspace(other)
assert(_G._luanphan_wt_test.switch_to(other, "folder"), "switch folder")
assert(herdr.panel.visible() == nil, "herdr panel still visible after a workspace switch")
assert(herdr.container:context() == other, "herdr panel context " .. herdr.container:context())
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
assert(herdr.open("terminal"))
local buf = vim.api.nvim_get_current_buf()
local address = vim.b[buf].luanphan_hc_terminal
wait("adopted history", function() return text(buf):find("\nrow%-1%s*\n") ~= nil and text(buf):find("bulk%-2999") ~= nil end)
vim.wait(500)
beat:stop()
beat:close()
assert(longest_stall < 1500, ("reading the history back stalled Neovim for %.0f ms"):format(longest_stall))
assert(vim.b[buf].term_title == "hc-title", "adopted title " .. tostring(vim.b[buf].term_title))
assert(terminal.stop(buf), "stop")
local list = vim.system({ hc, "ls", "--all", "--json" }, { text = true, env = { HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION } }):wait()
assert(not list.stdout:find('"' .. address .. '"', 1, true), "hc terminal still listed: " .. list.stdout)
assert(not app_layout():find('"terminal":"' .. address .. '"', 1, true), "stopped terminal still in the app layout")
]=])
  end
  vim.system({ hc, "server", "stop" }, { env = { HC_SESSION = session, XDG_STATE_HOME = vim.env.XDG_STATE_HOME } }):wait()
  vim.fn.delete(vim.fn.expand("~/.local/state/herdr-core/") .. session, "rf")
  assert_true(ok, output)
  assert_true(adopted_ok, adopted)
end

-- <leader>wc's window: the host's own Neovim, started there once, reached through a forwarded
-- socket, and shown by Neovide. The fake ssh runs the host's side on this machine under another
-- home, and forwards a socket by linking it.
local function test_remote_window()
  local root = temp_root .. "/remote-window"
  local remote_home = uv.fs_realpath(uv.fs_mkdtemp("/tmp/rw-XXXXXX"))
  vim.fn.mkdir(root .. "/bin", "p")
  write(root .. "/bin/fake-ssh", {
    "#!/bin/sh",
    "op= forward=",
    'while [ $# -gt 0 ]; do',
    '  case "$1" in',
    '    -o) shift 2 ;;',
    '    -O) op=$2; shift 2 ;;',
    '    -L) forward=$2; shift 2 ;;',
    '    -T) shift ;;',
    '    *) break ;;',
    '  esac',
    'done',
    'host=$1; shift',
    '[ "$host" = example-down ] && { echo "connect to host example-down: connection refused" >&2; exit 255; }',
    'if [ -n "$op" ]; then',
    '  here=${forward%%:*}',
    '  case "$op" in forward) ln -s "${forward#*:}" "$here" ;; cancel) rm -f "$here" ;; esac',
    '  exit 0',
    'fi',
    '[ "$1" = -- ] && shift',
    "unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_CACHE_HOME NVIM NVIM_APPNAME",
    '[ "$host" = example-bare ] && PATH=/usr/bin:/bin',
    "HOME=" .. vim.fn.shellescape(remote_home) .. ' SHELL=/bin/sh PATH="$PATH" exec /bin/sh -c "$1"',
  })
  write(root .. "/bin/fake-neovide", { "#!/bin/sh", 'printf "%s\\n" "$@" >> ' .. vim.fn.shellescape(root .. "/neovide-args") })
  vim.fn.setfperm(root .. "/bin/fake-ssh", "rwxr-xr-x")
  vim.fn.setfperm(root .. "/bin/fake-neovide", "rwxr-xr-x")
  local saved = { vim.g.luanphan_ssh_command, vim.g.luanphan_neovide_command, vim.g.luanphan_remote_window_dir, vim.notify }
  vim.g.luanphan_ssh_command, vim.g.luanphan_neovide_command = root .. "/bin/fake-ssh", root .. "/bin/fake-neovide"
  vim.g.luanphan_remote_window_dir = remote_home .. "/here/remote-window"
  local notes = {}
  vim.notify = function(message, level) notes[#notes + 1] = { message, level or vim.log.levels.INFO } end
  local function noted(text, level)
    return vim.iter(notes):any(function(note) return note[1]:find(text, 1, true) and (not level or note[2] == level) end)
  end
  local window = require("luanphan.remote_window")
  -- Socket paths have a short length limit: this machine's side lives under the short folder too.
  local socket = remote_home .. "/here/remote-window/example-host.sock"
  local wrapper = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h") .. "/bin/neovide-nvim"
  local own_tab = vim.env.LUANPHAN_NEOVIDE_NVIM
  vim.env.LUANPHAN_NEOVIDE_NVIM = nil
  local function asked()
    return vim.fn.filereadable(root .. "/neovide-args") == 1 and vim.fn.readfile(root .. "/neovide-args") or {}
  end
  local function open(host)
    local result
    window.open(host, function(ok) result = ok end)
    assert_true(vim.wait(30000, function() return result ~= nil end, 20), "opening " .. host .. " did not finish: " .. vim.inspect(notes))
    return result
  end
  local function host_neovim()
    local channel = vim.fn.sockconnect("pipe", socket, { rpc = true })
    return channel, vim.rpcrequest(channel, "nvim_eval", "[$HOME, getpid()]")
  end
  local ok, err = pcall(function()
    -- A host that cannot be reached, or has no Neovim, is told; no window is asked for.
    assert_true(open("example-down") == false and noted("Could not connect to example-down: connect to host example-down: connection refused", vim.log.levels.ERROR),
      "unreachable host was not reported: " .. vim.inspect(notes))
    assert_true(open("example-bare") == false and noted("Could not start Neovim on example-bare: no nvim on PATH there", vim.log.levels.ERROR),
      "a host without Neovim was not reported: " .. vim.inspect(notes))
    assert_true(#asked() == 0, "a window was asked for a host that failed")
    -- The window shows the Neovim that runs on the host.
    assert_true(open("example-host") == true, "the host did not open: " .. vim.inspect(notes))
    -- Neovide starts on its own; its arguments land a moment later.
    local wanted = { "--fork", "--server", socket }
    assert_true(vim.wait(5000, function() return vim.deep_equal(asked(), wanted) end, 20), "Neovide was not asked for the host's Neovim: " .. vim.inspect(asked()))
    local channel, first = host_neovim()
    assert_true(first[1] == remote_home, "the socket does not reach a Neovim on the host: " .. vim.inspect(first))
    vim.fn.chanclose(channel)
    -- While a window shows it, opening the host again asks for no second window.
    vim.fn.delete(root .. "/neovide-args")
    local screen = vim.fn.jobstart({ "nvim", "--server", socket, "--remote-ui" }, { pty = true, width = 80, height = 24 })
    wait_until("a screen on the host's Neovim", function()
      local c = vim.fn.sockconnect("pipe", socket, { rpc = true })
      local count = vim.rpcrequest(c, "nvim_exec_lua", "return #vim.api.nvim_list_uis()", {})
      vim.fn.chanclose(c)
      return count == 1
    end)
    assert_true(open("example-host") == true and noted("example-host is already open in another window"), "an open host was not recognized: " .. vim.inspect(notes))
    vim.wait(300)
    assert_true(#asked() == 0, "a second window was asked for an open host")
    -- The window closed: the host's Neovim kept running, and opening the host shows that one.
    vim.fn.jobstop(screen)
    wait_until("the screen gone", function()
      local c = vim.fn.sockconnect("pipe", socket, { rpc = true })
      local count = vim.rpcrequest(c, "nvim_exec_lua", "return #vim.api.nvim_list_uis()", {})
      vim.fn.chanclose(c)
      return count == 0
    end)
    -- A forward that went away with the connection is made again.
    vim.fn.delete(socket)
    assert_true(open("example-host") == true, "the host did not open again: " .. vim.inspect(notes))
    assert_true(vim.wait(5000, function() return vim.deep_equal(asked(), wanted) end, 20), "Neovide was not asked again: " .. vim.inspect(asked()))
    local again, second = host_neovim()
    assert_true(second[2] == first[2], "opening the host again started another Neovim there")
    vim.fn.chanclose(again)
    -- From a Neovim that Neovide started through bin/neovide-nvim, the running Neovide is asked
    -- for a window on the socket, which that program turns into a tab on the host's Neovim.
    vim.fn.delete(root .. "/neovide-args")
    vim.env.LUANPHAN_NEOVIDE_NVIM = "1"
    assert_true(open("example-host") == true, "the host did not open as a tab: " .. vim.inspect(notes))
    local tab = { "--reuse-instance", "--new-window", socket }
    assert_true(vim.wait(5000, function() return vim.deep_equal(asked(), tab) end, 20), "the running Neovide was not asked for a tab: " .. vim.inspect(asked()))
    -- Neovide starts that program as its Neovim: with the socket it is the host's Neovim, shown
    -- with this machine's clipboard; without, a Neovim of this machine that knows about tabs.
    local bridged = vim.fn.jobstart({ wrapper, "--embed", "-p", socket }, { rpc = true })
    local there = vim.rpcrequest(bridged, "nvim_eval", "[$HOME, getpid(), $LUANPHAN_REMOTE_WINDOW]")
    assert_true(there[1] == remote_home and there[2] == first[2] and there[3] == "1", "the program did not connect to the host's Neovim: " .. vim.inspect(there))
    vim.fn.jobstop(bridged)
    local here = vim.fn.jobstart({ wrapper, "--embed", "-u", "NONE", "-i", "NONE" }, { rpc = true })
    local mine = vim.rpcrequest(here, "nvim_eval", "[$HOME, $LUANPHAN_NEOVIDE_NVIM]")
    assert_true(mine[1] == vim.env.HOME and mine[2] == "1", "the program did not start this machine's Neovim: " .. vim.inspect(mine))
    vim.rpcnotify(here, "nvim_command", "qa!")
  end)
  vim.g.luanphan_ssh_command, vim.g.luanphan_neovide_command, vim.g.luanphan_remote_window_dir, vim.notify = saved[1], saved[2], saved[3], saved[4]
  vim.env.LUANPHAN_NEOVIDE_NVIM = own_tab
  local remote_socket = remote_home .. "/.local/state/nvim/remote-window.sock"
  if uv.fs_stat(remote_socket) then
    vim.system({ "nvim", "--server", remote_socket, "--remote-expr", "execute('qa!')" }):wait(5000)
  end
  vim.fn.delete(remote_home, "rf")
  assert_true(ok, tostring(err))
end

return {
  test_remote_window = test_remote_window,
  test_active_agent_discovery = test_active_agent_discovery,
  test_agent_switch_replaces_visible_repo_buffer = test_agent_switch_replaces_visible_repo_buffer,
  test_default_agent_setting = test_default_agent_setting,
  test_filetype_refire_uses_target_buffer = test_filetype_refire_uses_target_buffer,
  test_agent_cli_commands_available = test_agent_cli_commands_available,
  test_neovide_command_v_pastes_text_without_image_probe = test_neovide_command_v_pastes_text_without_image_probe,
  test_remote_clipboard_references = test_remote_clipboard_references,
  test_neovide_detach_clears_option_callbacks = test_neovide_detach_clears_option_callbacks,
  test_neovide_detach_restores_tmux_clipboard = test_neovide_detach_restores_tmux_clipboard,
  test_terminal_reference_links = test_terminal_reference_links,
  test_agent_terminal_reference_restores_view = test_agent_terminal_reference_restores_view,
  test_agent_keys_invoke_cli_commands = test_agent_keys_invoke_cli_commands,
  test_leader_a_sends_visual_selection_to_active_agent = test_leader_a_sends_visual_selection_to_active_agent,
  test_agent_sidebar_restore = test_agent_sidebar_restore,
  test_panel_shell_sessions = test_panel_shell_sessions,
  test_remote_host_agents = test_remote_host_agents,
  test_herdr_agents_panel = test_herdr_agents_panel,
  test_remote_host_herdr = test_remote_host_herdr,
}
