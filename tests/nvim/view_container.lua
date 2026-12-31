-- View container smoke tests, loaded by tests/nvim-smoke-test.lua with the shared helpers.
local H = ...
local terminal_io = H.terminal_io
local agent_socket = H.agent_socket
local temp_root = H.temp_root
local agent_cli_commands = H.agent_cli_commands
local assert_true = H.assert_true
local assert_nonrecursive_map = H.assert_nonrecursive_map
local realpath = H.realpath
local write = H.write
local child_nvim_luafile_command = H.child_nvim_luafile_command
local write_executable = H.write_executable
local wait_until = H.wait_until
local read_log = H.read_log
local visible_agent_window_count = H.visible_agent_window_count
local assert_agent_float = H.assert_agent_float
local close_agent_terminals = H.close_agent_terminals
local invoke_map = H.invoke_map
local registered_agent_bufnrs = H.registered_agent_bufnrs
local agent_bufnr = H.agent_bufnr

local function terminal_grid_size(bufnr)
  local pane = vim.b[bufnr].luanphan_tmux_pane
  local tty
  if pane then
    local result = vim.system({ "tmux", "-S", vim.env.LUANPHAN_AGENT_TMUX_SOCKET,
      "display-message", "-p", "-t", pane, "#{pane_tty}" }, { text = true }):wait()
    tty = vim.trim(result.stdout or "")
  else
    local job = vim.b[bufnr].terminal_job_id
    if type(job) ~= "number" or job <= 0 then return nil, nil end
    local pid = vim.fn.jobpid(job)
    local result = vim.system({ "ps", "-o", "tty=", "-p", tostring(pid) }, { text = true }):wait()
    tty = vim.trim(result.stdout or "")
  end
  if tty == "" or tty == "?" then return nil, nil end

  local device = vim.startswith(tty, "/") and tty or ("/dev/" .. tty)
  local flag = vim.fn.has("macunix") == 1 and "-f" or "-F"
  local result = vim.system({ "stty", flag, device, "size" }, { text = true }):wait()
  if result.code ~= 0 then
    return nil, nil
  end
  local rows, columns = (result.stdout or ""):match("(%d+)%s+(%d+)")
  return tonumber(rows), tonumber(columns)
end

-- The panel's row of tabs: the selected tab is in brackets.
-- A tile's name, from its border.
local function tile_name(win)
  local title = vim.api.nvim_win_get_config(win).title or {}
  return title[1] and title[#title][1]
end

local function tab_row()
  local bar = require("luanphan.agents.main").window_bar().bar
  assert_true(bar.page_win and vim.api.nvim_win_is_valid(bar.page_win), "the panel has no row of tabs")
  return (dofile(vim.env.SMOKE_TAB_ROW)(bar.page_win))
end

-- A session in a tab of its own, as <leader>nta and <leader>ntp make it.
local function new_tab(kind, options)
  local page = require("luanphan.view_container.backend_panes").new_page()
  return assert(require("luanphan.agents.main").new(kind, vim.tbl_extend("force", { page = page }, options or {})))
end

local function assert_terminal_grid_matches(bufnr, win, label)
  wait_until(label .. " terminal grid", function()
    local rows, columns = terminal_grid_size(bufnr)
    local expected_rows = vim.api.nvim_win_get_height(win)
    if vim.api.nvim_get_option_value("winbar", { win = win }) ~= "" then
      expected_rows = expected_rows - 1
    end
    return rows == expected_rows and columns == vim.api.nvim_win_get_width(win)
  end, 3000)
end

local function test_agent_view_container(repo)
  local shim_dir = temp_root .. "/agent-view-shims"
  local invoke_log = temp_root .. "/agent-view-invocations.log"
  local input_log = temp_root .. "/agent-view-input"
  local source = repo .. "/agent-view.txt"
  vim.fn.mkdir(shim_dir, "p")
  write(invoke_log, {})
  for _, item in ipairs(agent_cli_commands) do
    write_executable(shim_dir .. "/" .. item.command, {
      "#!/bin/sh",
      "printf '%s|%s|%s\\n' \"$(basename \"$0\")\" \"$PWD\" \"$*\" >> \"$NVIM_AGENT_SMOKE_LOG\"",
      "stty -icanon min 1 time 0",
      "input_path=\"$NVIM_AGENT_SMOKE_INPUT.$(basename \"$0\")\"",
      "exec tee -a \"$input_path\"",
    })
  end

  local old_cwd = vim.fn.getcwd()
  local old_path = vim.env.PATH
  local old_log = vim.env.NVIM_AGENT_SMOKE_LOG
  local old_input = vim.env.NVIM_AGENT_SMOKE_INPUT
  local old_columns = vim.o.columns
  local old_lines = vim.o.lines
  local old_global_settings = vim.g.luanphan_global_settings_path
  local old_codex_sessions = vim.g.luanphan_codex_sessions_dir
  local old_cursor_sessions = vim.g.luanphan_cursor_sessions_dir
  local old_claude_sessions = vim.g.luanphan_claude_sessions_dir
  local old_grok_sessions = vim.g.luanphan_grok_sessions_dir
  local old_terminal_sessions = vim.g.luanphan_terminal_sessions_dir
  local settings_path = temp_root .. "/agent-view-settings.toml"
  local agents = require("luanphan.agents.main")
  H.load_agent_plugins()
  vim.env.PATH = shim_dir .. ":" .. old_path
  vim.env.NVIM_AGENT_SMOKE_LOG = invoke_log
  vim.env.NVIM_AGENT_SMOKE_INPUT = input_log
  vim.g.luanphan_global_settings_path = settings_path
  vim.g.luanphan_codex_sessions_dir = temp_root .. "/agent-view-codex-sessions"
  vim.g.luanphan_cursor_sessions_dir = temp_root .. "/agent-view-cursor-sessions"
  vim.g.luanphan_claude_sessions_dir = temp_root .. "/agent-view-claude-sessions"
  vim.g.luanphan_grok_sessions_dir = temp_root .. "/agent-view-grok-sessions"
  vim.g.luanphan_terminal_sessions_dir = temp_root .. "/agent-view-terminal-sessions"
  write(settings_path, { "[navigation]", "max_recent_folders = 3" })
  close_agent_terminals()

  local ok, err = xpcall(function()
    vim.cmd("cd " .. vim.fn.fnameescape(repo))
    write(source, { "send this path" })
    vim.cmd("edit " .. vim.fn.fnameescape(source))

    assert_true(agents.open("codex"), "could not open the first terminal agent")
    wait_until("first agent tab", function()
      return visible_agent_window_count() == 1
        and agent_bufnr("codex") ~= nil
    end, 3000)
    local codex_buf = agent_bufnr("codex")
    local agent_win = vim.api.nvim_get_current_win()
    assert_agent_float(agent_win, "first agent container")
    local agent_height = vim.api.nvim_win_get_height(agent_win)
    assert_true(tab_row():find("^%[1 codex.*%]$"), "the row of tabs does not show the agent: " .. tab_row())
    assert_terminal_grid_matches(codex_buf, agent_win, "first agent")
    local width = vim.api.nvim_win_get_width(agent_win)
    local columns = vim.o.columns
    vim.o.columns = columns + 20
    vim.api.nvim_exec_autocmds("VimResized", {})
    wait_until("agent panel resizes", function()
      return vim.api.nvim_win_get_width(agent_win) > width
    end, 3000)
    assert_terminal_grid_matches(codex_buf, agent_win, "resized agent")
    vim.o.columns = columns
    vim.api.nvim_exec_autocmds("VimResized", {})
    wait_until("agent panel restores its original width", function()
      return vim.api.nvim_win_get_width(agent_win) == width
    end, 3000)
    invoke_map("<S-Tab>")
    assert_true(vim.api.nvim_get_current_buf() == codex_buf, "backward cycling changed a single agent tab")
    -- Wide enough for six tabs with their full names.
    vim.o.columns = 240
    vim.api.nvim_exec_autocmds("VimResized", {})
    wait_until("the wider agent panel", function() return vim.api.nvim_win_get_width(agent_win) > width end, 3000)

    new_tab("cursor")
    wait_until("second agent tab", function()
      return visible_agent_window_count() == 1
        and agent_bufnr("cursor") ~= nil
        and vim.api.nvim_get_current_buf() == agent_bufnr("cursor")
    end, 3000)
    local cursor_buf = agent_bufnr("cursor")
    local first_cursor_buf = cursor_buf
    assert_true(vim.api.nvim_buf_is_valid(codex_buf), "opening another tab deleted the first terminal")
    assert_true(vim.api.nvim_get_current_win() == agent_win, "opening another agent replaced the container window")
    assert_true(vim.api.nvim_win_get_height(agent_win) == agent_height, "opening another agent resized the container")
    assert_terminal_grid_matches(cursor_buf, agent_win, "second agent")
    assert_true(vim.wo[agent_win].winbar == "", "the pane has a row of its own for its name")
    assert_true(tile_name(agent_win) == "[cursor]", "the border does not name the pane: " .. vim.inspect(tile_name(agent_win)))
    assert_true(tab_row():find(" 1 codex .*%[2 cursor .*%]"), "the row of tabs is wrong: " .. tab_row())

    vim.cmd("stopinsert")
    local next_map = vim.fn.maparg("gt", "n", false, true)
    local new_map = vim.fn.maparg("<leader>na", "n", false, true)
    local select_map = vim.fn.maparg("<leader>nA", "n", false, true)
    assert_nonrecursive_map("<Tab>", "n", cursor_buf)
    assert_nonrecursive_map("<S-Tab>", "n", cursor_buf)
    assert_nonrecursive_map("<leader>na", "n", cursor_buf)
    assert_nonrecursive_map("<leader>nA", "n", cursor_buf)
    for _, key in ipairs({ "<leader>np", "<leader>nta", "<leader>ntA", "<leader>ntp", "<leader>nr", "<leader>n<lt>", "<leader>n>", "gt", "gT" }) do
      assert_nonrecursive_map(key, "n", cursor_buf)
    end
    assert_true(vim.fn.maparg("<leader>nt", "n") == "", "<leader>nt is a key of its own, not a group")
    assert_true(vim.fn.maparg("<leader>fn", "n") == "" and vim.fn.maparg("<leader>fN", "n") == "",
      "old shortcuts are still active in the agent panel")
    assert_true(type(next_map) == "table" and type(next_map.callback) == "function", "agent view mode is missing tab cycling")
    assert_true(type(new_map) == "table" and type(new_map.callback) == "function" and new_map.desc == "New default terminal agent", "agent view mode is missing default-agent creation")
    assert_true(type(select_map) == "table" and type(select_map.callback) == "function" and select_map.desc == "Select terminal agent", "agent view mode is missing the new-agent picker")
    local original_default_agent = agents.default_agent
    local original_new = agents.new
    local created_agent
    agents.default_agent = function() return "cursor" end
    agents.new = function(agent_name)
      created_agent = agent_name
      return true
    end
    new_map.callback()
    agents.default_agent = original_default_agent
    agents.new = original_new
    assert_true(created_agent == "cursor", "<leader>na did not create the configured default agent")
    next_map.callback()
    wait_until("cycled agent tab", function()
      return visible_agent_window_count() == 1
        and vim.api.nvim_get_current_buf() == codex_buf
        and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
    end, 3000)
    assert_true(vim.api.nvim_buf_is_valid(cursor_buf), "cycling tabs deleted the hidden terminal")
    assert_true(vim.api.nvim_get_current_win() == agent_win, "cycling agents replaced the container window")
    assert_true(vim.api.nvim_win_get_height(agent_win) == agent_height, "cycling agents resized the container")
    assert_terminal_grid_matches(codex_buf, agent_win, "cycled agent")

    next_map = vim.fn.maparg("gt", "n", false, true)
    next_map.callback()
    wait_until("cycled mixed agent tab again", function()
      return visible_agent_window_count() == 1
        and vim.api.nvim_get_current_buf() == cursor_buf
        and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
    end, 3000)
    assert_true(vim.api.nvim_get_current_win() == agent_win, "cycling mixed agents replaced the container window")
    assert_true(vim.api.nvim_win_get_height(agent_win) == agent_height, "cycling mixed agents resized the container")

    select_map = vim.fn.maparg("<leader>nA", "n", false, true)
    select_map.callback()
    local prompt_buf = nil
    wait_until("agent tab picker", function()
      for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "TelescopePrompt" then
          prompt_buf = bufnr
          return true
        end
      end
      return false
    end, 3000)
    local action_state = require("telescope.actions.state")
    local picker = action_state.get_current_picker(prompt_buf)
    wait_until("registered agent choices", function()
      return picker.manager and picker.manager:num_results() == 4
    end, 3000)
    local prompt_win = vim.fn.bufwinid(prompt_buf)
    local results_win = -1
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "TelescopeResults" then
        results_win = vim.fn.bufwinid(bufnr)
        if results_win ~= -1 then
          break
        end
      end
    end
    assert_true(prompt_win ~= -1 and vim.api.nvim_win_get_width(prompt_win) < vim.o.columns * 0.4, "agent picker is too wide")
    assert_true(results_win ~= -1 and vim.api.nvim_win_get_height(results_win) < vim.o.lines * 0.4, "agent picker is too tall")
    local selected = action_state.get_selected_entry()
    assert_true(selected and selected.value.id == "codex", "new-tab picker did not prioritize Codex")
    require("telescope.actions").select_default(prompt_buf)
    -- The picked agent joins the current tab, as a tile.
    wait_until("the picked agent's tile", function()
      return visible_agent_window_count() == 2 and vim.fn.bufwinid(cursor_buf) ~= -1
        and #registered_agent_bufnrs("codex", repo) == 2
    end, 3000)
    assert_true(vim.api.nvim_get_current_buf() ~= cursor_buf and tab_row():find("[2 cursor", 1, true) and not tab_row():find(" 3 ", 1, true),
      "the picked agent did not open in the current tab: " .. tab_row())
    terminal_io.stop(vim.api.nvim_get_current_buf())
    wait_until("the picked agent's tile closed", function() return #registered_agent_bufnrs("codex", repo) == 1 end, 3000)

    -- <leader>ntA picks an agent and opens it in a new tab of its own.
    wait_until("return to cursor tab", function() return vim.api.nvim_get_current_buf() == cursor_buf end, 3000)
    local new_tab_select_map = vim.fn.maparg("<leader>ntA", "n", false, true)
    assert_true(type(new_tab_select_map) == "table" and type(new_tab_select_map.callback) == "function"
      and new_tab_select_map.desc == "New tab with selected terminal agent",
      "agent view mode is missing <leader>ntA")
    new_tab_select_map.callback()
    local tab_prompt_buf = nil
    wait_until("new-tab agent picker", function()
      for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "TelescopePrompt" then
          tab_prompt_buf = bufnr
          return true
        end
      end
      return false
    end, 3000)
    local tab_picker = action_state.get_current_picker(tab_prompt_buf)
    wait_until("new-tab agent choices", function()
      return tab_picker.manager and tab_picker.manager:num_results() == 4
    end, 3000)
    require("telescope.actions").select_default(tab_prompt_buf)
    wait_until("picked agent in new tab", function()
      return visible_agent_window_count() == 1 and vim.api.nvim_get_current_buf() ~= cursor_buf
        and #registered_agent_bufnrs("codex", repo) == 2
    end, 3000)
    assert_true(vim.b[vim.api.nvim_get_current_buf()].luanphan_view_page ~= vim.b[cursor_buf].luanphan_view_page
      and tab_row():find("[3 codex", 1, true),
      "<leader>ntA did not open the picked agent in a new tab: " .. tab_row())
    terminal_io.stop(vim.api.nvim_get_current_buf())
    wait_until("the new-tab picked agent closed", function() return #registered_agent_bufnrs("codex", repo) == 1 end, 3000)
    new_tab("codex")
    wait_until("second codex tab", function()
      return visible_agent_window_count() == 1
        and #registered_agent_bufnrs("codex", repo) == 2
        and vim.api.nvim_get_current_buf() == agent_bufnr("codex")
    end, 3000)
    local second_codex_buf = agent_bufnr("codex")
    assert_true(second_codex_buf ~= codex_buf, "new-tab picker reused the existing Codex terminal")
    assert_true(vim.api.nvim_get_current_win() == agent_win, "new agent tab replaced the container window")
    assert_true(vim.api.nvim_win_get_height(agent_win) == agent_height, "new agent tab resized the container")
    local function status_icon(win, bufnr)
      local sidebar = vim.w[win].luanphan_window_bar
      local sidebar_buf = vim.api.nvim_win_get_buf(sidebar)
      local ns = vim.api.nvim_create_namespace("LuanphanWindowBarStatus")
      local mark = vim.api.nvim_buf_get_extmark_by_id(sidebar_buf, ns, bufnr, { details = true })
      if mark[3] then return mark[3].virt_text[1][1], mark[3].virt_text_win_col end
    end
    terminal_io.send(codex_buf, "\27]7501;state=done:app=codex\27\\")
    terminal_io.send(second_codex_buf, "\27]7501;state=working:app=codex\27\\")
    wait_until("separate terminal status for sessions in the same folder", function()
      return vim.b[codex_buf].luanphan_view_status == "done"
        and vim.b[second_codex_buf].luanphan_view_status == "working"
    end, 3000)

    vim.cmd("stopinsert")
    for _, expected_buf in ipairs({ cursor_buf, codex_buf, second_codex_buf }) do
      invoke_map("gT")
      wait_until("backward agent tab cycle", function()
        return visible_agent_window_count() == 1
          and vim.api.nvim_get_current_buf() == expected_buf
          and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
      end, 3000)
      assert_true(vim.api.nvim_get_current_win() == agent_win, "backward cycling replaced the agent container window")
      assert_true(vim.api.nvim_win_get_height(agent_win) == agent_height, "backward cycling resized the agent container")
    end

    assert_true(agents.open("codex", codex_buf, { view_mode = true }), "could not switch to the first Codex tab")
    wait_until("same-agent tab cycle", function()
      return vim.api.nvim_get_current_buf() == codex_buf
        and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
    end, 3000)
    assert_true(vim.api.nvim_get_current_win() == agent_win, "same-agent cycle replaced the container window")
    assert_true(vim.api.nvim_win_get_height(agent_win) == agent_height, "same-agent cycle resized the container")
    assert_true(agents.open("codex", second_codex_buf, { view_mode = true }), "could not restore the second Codex tab")
    wait_until("same-agent tab restore", function()
      return vim.api.nvim_get_current_buf() == second_codex_buf
    end, 3000)

    new_tab("cursor")
    wait_until("second cursor tab", function()
      return #registered_agent_bufnrs("cursor", repo) == 2
        and vim.api.nvim_get_current_buf() == agent_bufnr("cursor")
    end, 3000)
    local second_cursor_buf = agent_bufnr("cursor")
    assert_true(second_cursor_buf ~= cursor_buf, "new Cursor tab reused the existing terminal")
    cursor_buf = second_cursor_buf

    new_tab("claude")
    assert_true(agents.new("claude"), "could not create the second Claude terminal")
    wait_until("duplicate agent tabs", function()
      return #registered_agent_bufnrs("claude", repo) == 2
        and vim.api.nvim_get_current_buf() == agent_bufnr("claude")
    end, 3000)

    -- A tab without a name is called after its first pane.
    for _, label in ipairs({ "1 codex 1", "2 cursor 1", "3 codex 2", "4 cursor 2", "[5 claude 1" }) do
      assert_true(tab_row():find(label, 1, true) ~= nil, "the row of tabs omitted " .. label .. ": " .. tab_row())
    end
    assert_true(tile_name(0) == "[claude 2]" and visible_agent_window_count() == 2,
      "the second Claude session is not a tile beside the first")
    for _, jump in ipairs({ { "1", codex_buf }, { "3", second_codex_buf }, { "5", agent_bufnr("claude") } }) do
      vim.cmd.normal({ jump[1] .. "gt" }) -- fed keys would come after any an earlier test left waiting
      assert_true(vim.api.nvim_get_current_buf() == jump[2], jump[1] .. "gt went to the wrong tab: " .. tab_row())
    end
    local active_instances = agents.instances()
    local repo_instances = 0
    for _, instance in ipairs(active_instances) do
      if realpath(instance.path) == realpath(repo) then
        repo_instances = repo_instances + 1
      end
    end
    assert_true(repo_instances == 6, "agent session discovery did not retain every terminal instance")

    local hidden = new_tab("claude", { view_mode = true })
    assert_true(agents.open("cursor"), "could not reactivate the selected terminal agent")
    wait_until("active agent before send", function()
      return vim.api.nvim_get_current_buf() == cursor_buf
    end, 3000)
    assert_true(tab_row():find("6 claude 3", 1, true), "third terminal tab did not appear")
    terminal_io.stop(hidden)
    wait_until("hidden agent exit updates tabs", function()
      return not vim.api.nvim_buf_is_valid(hidden) and not tab_row():find("claude 3", 1, true)
    end, 3000)
    assert_true(vim.api.nvim_get_current_buf() == cursor_buf, "hidden agent exit changed focus")

    local nearby = repo .. "/other-directory"
    vim.fn.mkdir(nearby, "p")
    vim.cmd.cd(nearby)
    assert_true(visible_agent_window_count() == 0, "changing directory kept the previous Agents panel visible")
    vim.cmd.cd(repo)
    wait_until("return to the same Agents pane", function()
      return visible_agent_window_count() == 1 and vim.api.nvim_get_current_buf() == cursor_buf
    end, 3000)

    agents.toggle()
    assert_true(visible_agent_window_count() == 0, "agent container did not hide")

    vim.cmd("edit " .. vim.fn.fnameescape(source))
    vim.cmd("normal! ggV")
    invoke_map("<leader>a", "x")
    local cursor_input = input_log .. ".cursor-agent"
    local codex_input = input_log .. ".mcodex"
    wait_until("active agent path delivery", function()
      return table.concat(read_log(cursor_input), ""):find("agent-view.txt:1-1", 1, true) ~= nil
    end, 3000)
    assert_true(table.concat(read_log(codex_input), ""):find("agent-view.txt:1-1", 1, true) == nil, "path was sent to the wrong agent tab")

    agents.toggle()
    assert_true(visible_agent_window_count() == 0, "shared toggle did not hide the active terminal")
    agents.toggle()
    wait_until("shared toggle restores active tab", function()
      return visible_agent_window_count() == 1
        and vim.api.nvim_get_current_buf() == cursor_buf
    end, 3000)
    local reopened_win = vim.api.nvim_get_current_win()
    assert_true(vim.api.nvim_win_get_height(reopened_win) == agent_height, "reopened agent container changed height")
    assert_agent_float(reopened_win, "toggled agent container")
    assert_true(tab_row():find("[4 cursor", 1, true), "reopened agent container lost its tabs: " .. tab_row())

    terminal_io.send(codex_buf, "\27]2;Background agent thread\7")
    wait_until("background agent title", function()
      return vim.b[codex_buf].term_title == "Background agent thread"
    end, 3000)
    assert_true(tab_row():find("1 Background agent", 1, true), "hidden agent title was not updated: " .. tab_row())
    for _, title in ipairs({ "Agent thread title", "Renamed agent thread" }) do
      terminal_io.send(cursor_buf, "\27]2;" .. title .. "\7")
      wait_until("agent terminal title", function()
        return vim.b[cursor_buf].term_title == title
      end, 3000)
      assert_true(tab_row():find("[4 " .. title, 1, true) and tile_name(reopened_win) == "[" .. title .. "]", "agent tab ignored its updated terminal title")
      assert_true(vim.api.nvim_get_current_buf() == cursor_buf, "renaming changed the active agent tab")
    end

    vim.cmd("quit")
    wait_until("agent close focuses left tab", function()
      return visible_agent_window_count() == 1
        and vim.api.nvim_get_current_buf() == second_codex_buf
    end, 3000)
    assert_true(not vim.api.nvim_buf_is_valid(cursor_buf), "agent terminal :q did not close its TUI")

    assert_true(agents.open("codex", codex_buf, { view_mode = true }), "could not focus the first agent tab before closing it")
    wait_until("first agent tab before close", function()
      return vim.api.nvim_get_current_buf() == codex_buf
    end, 3000)
    vim.cmd("quit")
    wait_until("first agent close focuses right tab", function()
      return visible_agent_window_count() == 1
        and vim.api.nvim_get_current_buf() == first_cursor_buf
    end, 3000)
    assert_true(agents.open("codex", second_codex_buf, { view_mode = true }), "could not focus the tab after it")
    assert_true(not vim.api.nvim_buf_is_valid(codex_buf), "closing the first agent tab kept its TUI")

    terminal_io.stop(second_codex_buf)
    wait_until("agent process exit focuses left tab", function()
      return visible_agent_window_count() == 1
        and vim.api.nvim_get_current_buf() == first_cursor_buf
    end, 3000)
    assert_true(not vim.api.nvim_buf_is_valid(second_codex_buf), "exited agent process kept its terminal buffer")

    do
      local bar = agents.window_bar().bar
      local claudes = registered_agent_bufnrs("claude", repo)
      local function assert_tabs(pattern, what)
        wait_until(what .. ": " .. tab_row(), function() return tab_row():find(pattern) ~= nil end, 3000)
      end
      assert_tabs("%[1 cursor.*%] 2 claude 1", "the tabs that are left")
      invoke_map("<leader>n>")
      assert_tabs("1 claude 1.*%[2 cursor.*%]", "moving the tab right")
      assert_true(vim.api.nvim_get_current_buf() == first_cursor_buf, "moving a tab changed the focus")
      -- The sidebar lists the panes in the order of their tabs.
      assert_true(bar.rows_by_buffer[claudes[1]] < bar.rows_by_buffer[first_cursor_buf], "the sidebar ignored the tab order")

      invoke_map("<Tab>")
      assert_true(vim.api.nvim_get_current_buf() == claudes[2] and visible_agent_window_count() == 2,
        "Tab did not wrap to the first tab, at its last used pane")
      invoke_map("<Tab>")
      assert_true(vim.api.nvim_get_current_buf() == first_cursor_buf, "Tab went to a tile, not to the next tab")
      invoke_map("<S-Tab>")
      assert_true(vim.api.nvim_get_current_buf() == claudes[2], "Shift-Tab did not go to the previous tab")
      invoke_map("<C-h>")
      assert_true(vim.api.nvim_get_current_buf() == claudes[1], "Ctrl+h did not go to the tile on the left")
      invoke_map("gt")
      assert_true(vim.api.nvim_get_current_buf() == first_cursor_buf, "gt did not go to the next tab")
      invoke_map("gT")
      assert_true(vim.api.nvim_get_current_buf() == claudes[1], "gT did not come back to the pane it left")

      local input = vim.ui.input
      vim.ui.input = function(options, callback)
        assert_true(options.default == "claude 1", "the prompt starts with " .. options.default)
        callback("reviews")
      end
      invoke_map("<leader>nr")
      vim.ui.input = input
      assert_tabs("%[1 reviews.*%] 2 cursor", "renaming the tab")
      invoke_map("gt")
      agents.hide()
      agents.toggle()
      assert_tabs("1 reviews.*%[2 cursor.*%]", "the tabs after the panel was hidden")
    end

    agents.hide()
    vim.o.columns = 160
    local other_workspace = temp_root .. "/local_workspaces/example-agent"
    local other_path = other_workspace .. "/nested folder"
    vim.fn.mkdir(other_path, "p")
    vim.cmd.cd({ args = { other_path } })
    local editor = vim.api.nvim_get_current_win()
    local other_buf = agents.new("codex")
    local main = vim.api.nvim_get_current_win()
    for _, key in ipairs({ "<Tab>", "<S-Tab>" }) do
      invoke_map(key)
      assert_true(vim.api.nvim_get_current_buf() == other_buf and realpath(vim.fn.getcwd()) == realpath(other_path),
        key .. " left the current agent workspace")
    end
    invoke_map("<C-h>")
    local sidebar = vim.api.nvim_get_current_win()
    local sidebar_buf = vim.api.nvim_get_current_buf()
    assert_true(sidebar ~= main and vim.bo[sidebar_buf].filetype == "agent-window-bar", "Ctrl+h did not focus the sidebar")
    -- A tile's border shows the focus: a place is compared without it.
    local function place(win)
      return vim.tbl_extend("force", vim.api.nvim_win_get_config(win), { border = "", title = "" })
    end
    local main_config = place(main)
    local sidebar_config = vim.api.nvim_win_get_config(sidebar)
    local sidebar_lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
    local ns = vim.api.nvim_create_namespace("LuanphanWindowBar")
    local marks = vim.api.nvim_buf_get_extmarks(sidebar_buf, ns, 0, -1, { details = true })
    for session, icon in pairs({ codex = "\u{ec81}", cursor = "\u{f1b2}", ["claude 1"] = "\u{ec82}", ["claude 2"] = "\u{ec82}" }) do
      assert_true(vim.iter(marks):any(function(mark)
        local details = mark[4]
        return details.virt_text_win_col == sidebar_config.width - 4 and details.virt_text[1][1] == icon
          and vim.trim(sidebar_lines[mark[2] + 1]):gsub("^-?%d+%s+", "") == session
      end), "sidebar omitted the provider icon left of the status column for " .. session)
    end
    -- One column more than its share: the panes take an even width.
    assert_true(sidebar_config.width == 44, "sidebar did not use the remaining width at 160 columns")
    assert_true(sidebar_config.row == main_config.row and sidebar_config.height == main_config.height
      and sidebar_config.title == nil, "the sidebar does not start level with the panes, under its header")
    assert_true(sidebar_config.col + sidebar_config.width + 2 == main_config.col, "agent panes left a gap at 100% combined width")
    assert_true(sidebar_config.zindex == main_config.zindex, "agent panes are on different layers")
    local overlay_width = main_config.col + main_config.width + 2 - sidebar_config.col
    assert_true(overlay_width == 144 and sidebar_config.col == 8, "combined float did not center at 90% width")
    assert_true(main_config.width == 96, "centering changed the terminal width")
    wait_until("sidebar renders an idle dot", function()
      return status_icon(main, other_buf) == "·"
    end, 3000)
    terminal_io.send(first_cursor_buf, "\27]0;cursor - 🔄 working\7")
    wait_until("sidebar reads working status from the Cursor terminal title", function()
      return vim.b[first_cursor_buf].luanphan_view_status == "working"
    end, 3000)
    terminal_io.send(first_cursor_buf, "\27]0;cursor - ✅ ready\7")
    wait_until("Cursor terminal title completion becomes a checkmark", function()
      return status_icon(main, first_cursor_buf) == "✓"
    end, 3000)
    terminal_io.send(first_cursor_buf, "\27]7501;state=clear\27\\")
    wait_until("sidebar clears the terminal status icon", function()
      return status_icon(main, first_cursor_buf) == nil
    end, 3000)
    vim.api.nvim_set_current_win(main)
    vim.defer_fn(function() vim.api.nvim_input("<CR><Esc>") end, 20)
    vim.api.nvim_feedkeys("i", "xt!", false)
    vim.api.nvim_set_current_win(sidebar)
    local idle_icon, idle_col = status_icon(main, other_buf)
    assert_true(idle_icon == "·" and idle_col == sidebar_config.width - 2, "Enter changed the Codex sidebar status")
    terminal_io.send(other_buf, "\27]7501;state=working:app=codex\27\\")
    local frame
    wait_until("sidebar shows the native Codex working status", function()
      frame = status_icon(main, other_buf)
      return frame and vim.fn.char2nr(frame) >= 0x2800 and vim.fn.char2nr(frame) <= 0x28ff
    end, 3000)
    wait_until("running status spinner animates", function()
      local next_frame = status_icon(main, other_buf)
      return next_frame and next_frame ~= frame
    end, 3000)
    terminal_io.send(other_buf, "\27]7501;state=done:app=codex\27\\")
    wait_until("spinner turns into a checkmark", function()
      return status_icon(main, other_buf) == "✓"
    end, 3000)
    -- A shell's prompt marks: a command started, failed, then one ended well.
    terminal_io.send(other_buf, "\27]133;C\7")
    wait_until("a running command shows the spinner", function()
      local icon = status_icon(main, other_buf)
      return icon and vim.fn.char2nr(icon) >= 0x2800 and vim.fn.char2nr(icon) <= 0x28ff
    end, 3000)
    terminal_io.send(other_buf, "\27]133;D;2\7")
    wait_until("a failed command shows a cross", function()
      return status_icon(main, other_buf) == "✗"
    end, 3000)
    terminal_io.send(other_buf, "\27]133;C\7\27]133;D;0\7")
    wait_until("a command that ended well shows a checkmark", function()
      return status_icon(main, other_buf) == "✓"
    end, 3000)
    assert_true(vim.api.nvim_get_current_win() == sidebar, "status update moved focus")

    local function read_sidebar()
      return vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
    end
    local function focus_sidebar_row(line)
      vim.api.nvim_win_set_cursor(sidebar, { line, 0 })
    end
    local function group_row(lines, title)
      for index, line in ipairs(lines) do
        if line:match("^ %[%d+%] (.*)$") == title then return index end
      end
    end
    local original_rows = read_sidebar()
    local example_row = assert(group_row(original_rows, "example-agent"), "sidebar fixture missing its workspace")
    local example_session = original_rows[example_row + 1]
    assert_true(example_row > 0 and example_session and example_session:match("codex$"), "sidebar fixture missing its session")
    focus_sidebar_row(example_row + 1)
    invoke_map("<C-S-j>")
    invoke_map("<C-S-k>")
    assert_true(vim.deep_equal(read_sidebar(), original_rows), "session moved outside its workspace")
    invoke_map("h")
    local folded_rows = vim.deepcopy(original_rows)
    table.remove(folded_rows, example_row + 1)
    folded_rows[example_row] = "▸" .. original_rows[example_row]
    assert_true(vim.deep_equal(read_sidebar(), folded_rows), "fold did not hide just the selected workspace's sessions")
    assert_true(vim.api.nvim_win_get_cursor(sidebar)[1] == example_row, "fold did not focus the workspace header")
    invoke_map("l")
    assert_true(vim.deep_equal(read_sidebar(), original_rows), "unfold did not restore the workspace's sessions")

    local repo_row = assert(group_row(original_rows, vim.fn.fnamemodify(repo, ":t")))
    assert_true(repo_row > 0, "sidebar fixture missing repository workspace")
    -- Its panes are listed under their tabs, and a tab with one pane is a single line. Moving a pane stays in its tab, moving a tab takes its panes.
    local tree = { "", "  reviews", "   claude 1", "   claude 2", "  cursor" }
    tree[1] = original_rows[repo_row]
    local function repo_rows() return vim.list_slice(read_sidebar(), repo_row, repo_row + 4) end
    local function assert_tree(message)
      assert_true(vim.deep_equal(repo_rows(), tree), message .. ":\n" .. table.concat(repo_rows(), "\n"))
    end
    assert_tree("the sidebar does not list the panes under their tabs")
    -- Tab names and the active pane stand out from the other panes under a tab.
    local function row_color(line)
      local top = {}
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(sidebar_buf, -1, { line - 1, 0 }, { line - 1, -1 }, { details = true })) do
        local details = mark[4]
        if details.line_hl_group and details.priority >= (top.priority or 0) then top = details end
      end
      return top.line_hl_group
    end
    assert_true(row_color(repo_row + 1) == "LuanphanWindowBarTab" and row_color(repo_row + 2) == "LuanphanWindowBarTabPane",
      "a tab and its panes have the same color")
    local bar = require("luanphan.agents.main").window_bar().bar
    focus_sidebar_row(repo_row + 2)
    invoke_map("<C-S-j>")
    bar:refresh(true)
    tree[3], tree[4] = tree[4], tree[3]
    assert_tree("session order did not survive sidebar refresh")
    assert_true(vim.api.nvim_win_get_cursor(sidebar)[1] == repo_row + 3, "cursor did not follow the moved session")
    invoke_map("<C-S-k>")
    assert_true(vim.deep_equal(read_sidebar(), original_rows), "moving the session back did not restore its order")
    focus_sidebar_row(repo_row + 1)
    invoke_map("<C-S-j>")
    bar:refresh(true)
    tree = { tree[1], "  cursor", "  reviews", "   claude 1", "   claude 2" }
    assert_tree("moving a tab did not take its panes along")
    assert_true(vim.api.nvim_win_get_cursor(sidebar)[1] == repo_row + 2, "cursor did not follow the moved tab")
    invoke_map("<C-S-k>")
    assert_true(vim.deep_equal(read_sidebar(), original_rows), "moving the tab back did not restore its order")

    local second_workspace = math.max(example_row, repo_row)
    local swapped_groups = vim.list_extend(vim.list_slice(original_rows, second_workspace),
      vim.list_slice(original_rows, 1, second_workspace - 1))
    local moved_row = #original_rows - second_workspace + 2
    swapped_groups[1] = swapped_groups[1]:gsub("^ %[%d+%]", " [1]")
    swapped_groups[moved_row] = swapped_groups[moved_row]:gsub("^ %[%d+%]", " [2]")
    focus_sidebar_row(1)
    invoke_map("<C-S-j>")
    assert_true(vim.deep_equal(read_sidebar(), swapped_groups), "workspace move did not carry all its sessions")
    assert_true(vim.api.nvim_win_get_cursor(sidebar)[1] == moved_row,
      "cursor did not follow the moved workspace")
    invoke_map("<C-S-k>")
    assert_true(vim.deep_equal(read_sidebar(), original_rows), "moving the workspace back did not restore its order")

    invoke_map("<C-l>")
    assert_true(vim.api.nvim_get_current_win() == main, "Ctrl+l did not return to the terminal")
    invoke_map("<leader>b")
    assert_true(vim.api.nvim_win_get_config(sidebar).hide, "<leader>b did not hide the sidebar")
    assert_true(vim.deep_equal(place(main), main_config), "hiding the sidebar changed the agent float")
    invoke_map("<leader>b")
    assert_true(not vim.api.nvim_win_get_config(sidebar).hide, "<leader>b did not show the sidebar")
    assert_true(vim.api.nvim_get_current_win() == main, "toggling the sidebar took focus from the terminal")
    invoke_map("<leader>e")
    assert_true(vim.api.nvim_get_current_win() == sidebar, "<leader>e did not focus the sidebar")
    -- What a window shows a highlight as: its own choice for it, else the highlight itself.
    local function shown(win, group)
      local target = group
      for from, to in vim.wo[win].winhighlight:gmatch("([^,:]+):([^,:]+)") do
        if from == group then target = to end
      end
      local highlight = vim.api.nvim_get_hl(0, { name = target })
      while highlight.link do highlight = vim.api.nvim_get_hl(0, { name = highlight.link }) end
      return highlight
    end
    -- A colorscheme that gives floats their own background: the sidebar still has the panes'.
    local float_colors, pane_background = vim.api.nvim_get_hl(0, { name = "NormalFloat" }), shown(main, "NormalFloat").bg
    vim.api.nvim_set_hl(0, "NormalFloat", { fg = 0xeeeeee, bg = 0x445566 })
    assert_true(pane_background ~= nil and pane_background ~= 0x445566, "the pane has no background of its own to compare with")
    assert_true(shown(sidebar, "FloatBorder").fg == shown(sidebar, "DiagnosticOk").fg,
      "focused sidebar did not get a green border")
    assert_true(shown(sidebar, "NormalFloat").bg == pane_background, "the focused sidebar does not have the panes' background")
    invoke_map("<leader>e")
    assert_true(vim.api.nvim_get_current_win() == main, "<leader>e did not return from the sidebar to the terminal")
    assert_true(shown(sidebar, "FloatBorder").fg ~= shown(sidebar, "DiagnosticOk").fg,
      "sidebar kept its focus color after leaving")
    assert_true(shown(sidebar, "NormalFloat").bg == pane_background and shown(sidebar, "FloatBorder").bg == pane_background,
      "the sidebar and its border do not have the panes' background: " .. vim.wo[sidebar].winhighlight)
    vim.api.nvim_set_hl(0, "NormalFloat", float_colors)

    local function edit_section(lines, target_section, updates)
      local inside
      return vim.tbl_map(function(line)
        local heading = line:match("^%[([^%]]+)%]$")
        if heading then inside = heading return line end
        if inside == target_section then
          local key = line:match("^([%w_]+)%s*=")
          if key and updates[key] ~= nil then return key .. " = " .. tostring(updates[key]) end
        end
        return line
      end, lines)
    end
    local function section_has(lines, target_section, expected)
      local inside
      for _, line in ipairs(lines) do
        local heading = line:match("^%[([^%]]+)%]$")
        if heading then inside = heading elseif inside == target_section and line == expected then return true end
      end
      return false
    end

    invoke_map("<leader>sg")
    local settings_buf = vim.api.nvim_get_current_buf()
    local defaults = vim.api.nvim_buf_get_lines(settings_buf, 0, -1, false)
    assert_true(vim.tbl_contains(defaults, "[agents.layout]") and vim.tbl_contains(defaults, "max_recent_folders = 3"),
      "settings did not add the agents layout section or preserve the existing setting")
    local custom = edit_section(defaults, "agents.layout", {
      total_width = 80, sidebar_width = 20.5, pane_width = 60,
    })
    vim.api.nvim_buf_set_lines(settings_buf, 0, -1, false, custom)
    invoke_map("q")
    local custom_main = vim.api.nvim_win_get_config(main)
    local custom_sidebar = vim.api.nvim_win_get_config(sidebar)
    assert_true(custom_sidebar.col == 16 and custom_sidebar.width == 24, "sidebar width did not use the configured percentage")
    assert_true(custom_main.col == 68 and custom_main.width == 74, "terminal width or gap did not use the configured percentages")
    assert_true(custom_main.col + custom_main.width + 2 - custom_sidebar.col == 128, "configured total width was not applied")

    local function backdrop_windows(anchor)
      local wins = {}
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if win ~= anchor and vim.w[win].luanphan_view_companion_anchor == anchor
          and vim.w[win].luanphan_view_backdrop then
          wins[#wins + 1] = win
        end
      end
      return wins
    end

    invoke_map("<leader>sg")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, edit_section(defaults, "agents.layout", { total_width = 100 }))
    invoke_map("q")
    local centered_main = vim.api.nvim_win_get_config(main)
    local centered_sidebar = vim.api.nvim_win_get_config(sidebar)
    assert_true(centered_sidebar.col == 0, "single-pane padding moved the sidebar off the left edge")
    assert_true(centered_main.width + 2 == 100
      and centered_main.col == centered_sidebar.col + centered_sidebar.width + 2 + 5,
      "wide single pane was not centered inside the body: " .. vim.inspect({ centered_sidebar, centered_main }))
    local backdrops = backdrop_windows(main)
    assert_true(#backdrops == 1, "centered single pane did not open a body backdrop")
    local backdrop_cfg = vim.api.nvim_win_get_config(backdrops[1])
    assert_true(backdrop_cfg.col == centered_sidebar.col + centered_sidebar.width + 2
      and backdrop_cfg.width == vim.o.columns - backdrop_cfg.col
      and backdrop_cfg.height == centered_main.height + 2
      and backdrop_cfg.zindex < centered_main.zindex,
      "body backdrop did not cover the padded body behind the single pane: " .. vim.inspect(backdrop_cfg))
    assert_terminal_grid_matches(other_buf, main, "centered fullscreen agent")

    invoke_map("<leader>sg")
    vim.api.nvim_buf_set_lines(0, 0, -1, false,
      edit_section(edit_section(defaults, "agents.layout", { total_width = 100 }), "agents.pane.agent", { width_ratio = 0 }))
    invoke_map("q")
    local full_main = vim.api.nvim_win_get_config(main)
    local full_sidebar = vim.api.nvim_win_get_config(sidebar)
    assert_true(#backdrop_windows(main) == 0, "disabling single-pane padding left the body backdrop open")
    assert_true(type(full_main.border) == "table", "fullscreen terminal is missing its border")
    assert_true(vim.deep_equal(full_sidebar.border, sidebar_config.border), "fullscreen changed the sidebar border")
    assert_true(full_sidebar.col == 0 and full_sidebar.col + full_sidebar.width + 2 == full_main.col
      and full_main.col + full_main.width + 2 == vim.o.columns, "fullscreen panes did not fill the editor width")
    assert_true(full_sidebar.row == full_main.row and full_sidebar.height == full_main.height,
      "fullscreen sidebar is not level with the terminal under the row of tabs")
    assert_terminal_grid_matches(other_buf, main, "fullscreen agent")

    invoke_map("<leader>sg")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, defaults)
    invoke_map("q")
    assert_true(vim.deep_equal(place(main), main_config), "saving defaults did not restore the terminal size")

    local title = "Workspace switch thread"
    terminal_io.send(first_cursor_buf, "\27]2;" .. title .. "\7")
    local thread_row
    wait_until("sidebar thread title", function()
      local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
      for index, line in ipairs(lines) do
        if line:find(title, 1, true) then thread_row = index end
      end
      return thread_row and group_row(lines, "example-agent")
    end, 3000)

    invoke_map("<leader>e")
    assert_true(vim.api.nvim_get_current_win() == sidebar, "<leader>e did not focus the sidebar")
    vim.api.nvim_win_set_cursor(sidebar, { thread_row, 0 })
    invoke_map("o")
    assert_true(realpath(vim.fn.getcwd()) == realpath(repo), "sidebar selection did not change workspace")
    assert_true(vim.api.nvim_get_current_win() == main, "workspace switch replaced the agent float")
    assert_true(vim.api.nvim_get_current_buf() == first_cursor_buf, "sidebar opened the wrong thread")
    assert_true(vim.api.nvim_win_get_buf(sidebar) == sidebar_buf, "workspace switch replaced the sidebar")
    assert_true(terminal_io.running(other_buf), "workspace switch stopped the previous terminal")
    assert_true(tab_row():find("[2 " .. title, 1, true), "workspace switch lost the row of tabs: " .. tab_row())
    assert_true(row_color(thread_row) == "LuanphanWindowBarTabPaneActive", "the active pane under a tab is as dim as the others")
    assert_true(row_color(group_row(read_sidebar(), "example-agent") + 1) == nil, "a pane of a workspace with one tab changed its color")
    local function has_jump_number(number, label)
      local lines = vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)
      return vim.iter(lines):any(function(line) return line:gsub("^( [ %d-]%d ) ", "%1") == string.format(" %2d %s", number, label) end)
    end
    -- Off, as it comes: no numbers, and the keys stay where they are.
    local function numbers()
      return vim.iter(read_sidebar()):any(function(line) return line:find("^ [ %d-]%d ") ~= nil end)
    end
    local function set_jump_history(value)
      write(settings_path, vim.tbl_map(function(line)
        return (line:gsub("^jump_history = %a+$", "jump_history = " .. value))
      end, vim.fn.readfile(settings_path)))
      bar:redraw()
    end
    assert_true(vim.tbl_contains(vim.fn.readfile(settings_path), "jump_history = false"), "the jump history is not off by default")
    assert_true(not numbers(), "the sidebar shows numbers with the jump history off: " .. table.concat(read_sidebar(), "\n"))
    for _, key in ipairs({ "<C-o>", "<C-i>" }) do
      invoke_map(key)
      assert_true(vim.api.nvim_get_current_win() == main and vim.api.nvim_get_current_buf() == first_cursor_buf,
        key .. " moved with the jump history off")
    end
    set_jump_history("true")
    assert_true(has_jump_number(0, title) and has_jump_number(-1, "codex"),
      "sidebar did not number the current and older sessions")
    vim.api.nvim_set_current_win(sidebar)
    invoke_map("<C-o>")
    assert_true(vim.api.nvim_win_get_buf(main) == other_buf, "sidebar Ctrl+o did not jump to the older agent")
    assert_true(has_jump_number(1, title), "sidebar did not number the newer session after a jump")
    local renamed = "Renamed thread 界界界界 with a long title"
    terminal_io.send(first_cursor_buf, "\27]2;" .. renamed .. "\7")
    wait_until("renamed sidebar thread keeps its jump number and fits", function()
      local line = vim.api.nvim_buf_get_lines(sidebar_buf, thread_row - 1, thread_row, false)[1]
      return vim.startswith(line, "  1 Renamed thread 界") and vim.endswith(line, "…")
        and vim.fn.strdisplaywidth(line) < vim.api.nvim_win_get_width(sidebar)
    end, 3000)
    assert_true(row_color(thread_row) == nil, "a tab with one pane is as dim as a pane under a tab")
    invoke_map("<C-i>")
    assert_true(vim.api.nvim_win_get_buf(main) == first_cursor_buf, "sidebar Ctrl+i did not jump to the newer agent")
    assert_true(vim.api.nvim_get_current_win() == sidebar and vim.api.nvim_get_current_buf() == sidebar_buf,
      "agent jump moved focus or replaced the sidebar buffer")
    assert_true(not pcall(vim.cmd, "buffer " .. first_cursor_buf), "sidebar accepted a different buffer")
    invoke_map("<C-o>")
    assert_true(vim.api.nvim_win_get_buf(main) == other_buf, "agent history did not return to the workspace with one session")
    terminal_io.stop(other_buf)
    wait_until("last session exit selects the newer history entry", function()
      return not vim.api.nvim_buf_is_valid(other_buf) and vim.api.nvim_get_current_buf() == first_cursor_buf
    end, 3000)
    assert_true(vim.api.nvim_get_current_win() == main and vim.api.nvim_win_get_buf(sidebar) == sidebar_buf,
      "last session exit replaced the agent float")
    vim.api.nvim_set_current_win(editor)
    wait_until("agent float hides when editor gains focus", function()
      return not vim.api.nvim_win_is_valid(main) and not vim.api.nvim_win_is_valid(sidebar)
    end, 3000)
    assert_true(terminal_io.running(first_cursor_buf), "hiding the float stopped the agent")

    assert_true(agents.open("cursor", first_cursor_buf, { view_mode = true }), "could not reopen the agent float")
    main = vim.api.nvim_get_current_win()
    invoke_map("<C-h>")
    sidebar = vim.api.nvim_get_current_win()
    vim.api.nvim_win_close(sidebar, false)
    assert_true(not vim.api.nvim_win_is_valid(main), "closing the sidebar left the terminal visible")

    write(settings_path, { "[agents.layout]", "total_width = 3" })
    vim.cmd.cd({ args = { other_path } })
    local narrow = assert(agents.new("codex", { view_mode = true }))
    assert_true(not vim.w.luanphan_window_bar, "narrow agent panel unexpectedly displayed a sidebar")
    terminal_io.stop(narrow)
    wait_until("closing the last tile without a sidebar returns to the previous workspace", function()
      return not vim.api.nvim_buf_is_valid(narrow) and vim.api.nvim_get_current_buf() == first_cursor_buf
        and realpath(vim.fn.getcwd()) == realpath(repo)
    end, 3000)

    close_agent_terminals()
    vim.o.lines = 48
    write(settings_path, {
      -- Unknown keys are ignored: a tab always shows its panes as tiles, side by side first.
      "[agents.layout]", 'style = "tabs"', 'tile_layout = "horizontal"', "total_width = 100",
      "sidebar_width = 20", "pane_width = 80", "[navigation]", "jump_history = true",
    })
    local tile_buffers = { agents.new("codex", { view_mode = true }) }
    local function tile_window(buf)
      local win = vim.fn.bufwinid(buf)
      assert_true(win ~= -1 and vim.w[win].luanphan_view_anchor, "agent session is missing its tile")
      return win
    end
    local function tile_config(index)
      return vim.api.nvim_win_get_config(tile_window(tile_buffers[index]))
    end
    local single_win = tile_window(tile_buffers[1])
    local single = tile_config(1)
    local bottom = vim.o.lines - vim.o.cmdheight
    local single_target = math.floor((bottom - 1) * 2.5)
    assert_true(vim.deep_equal(single.border[1], { "┏", "DiagnosticOk" }), "single fullscreen tile lacks the view mode border")
    assert_true(single.width + 2 == single_target and single.col == 32 + math.floor((128 - single_target) / 2),
      "tall fullscreen single tile did not scale its centered width by height: " .. vim.inspect(single))
    assert_true(#backdrop_windows(single_win) == 1, "tall fullscreen single tile did not open a body backdrop")
    for _, provider in ipairs({ "cursor", "codex", "claude" }) do
      tile_buffers[#tile_buffers + 1] = agents.new(provider, { view_mode = true })
    end
    assert_true(#backdrop_windows(single_win) == 0, "adding more tiles left the single-pane body backdrop open")
    -- The row of tabs is above the tiles.
    local cut = 1 + math.floor((bottom - 1) / 2)
    local bounds = { { 32, 1, 64, bottom - 1 }, { 96, 1, 64, cut - 1 }, { 96, cut, 32, bottom - cut }, { 128, cut, 32, bottom - cut } }
    for index, label in ipairs({ "codex 1", "cursor", "codex 2", "claude" }) do
      local cfg = tile_config(index)
      assert_true(cfg.border and cfg.border ~= "none", "multiple tiles need borders")
      assert_true(vim.deep_equal({ cfg.col, cfg.row, cfg.width + 2, cfg.height + 2 }, bounds[index]), "wrong bounds for tile " .. index)
      local win = tile_window(tile_buffers[index])
      assert_true(tile_name(win) == "[" .. label .. "]", "tile has the wrong title: " .. vim.inspect(tile_name(win)))
      assert_terminal_grid_matches(tile_buffers[index], win, "tile " .. index)
    end

    assert_true(agents.focus("cursor", tile_buffers[2], { view_mode = true }), "could not focus the second tile")
    local inserted = assert(agents.new("codex", { view_mode = true }))
    local inserted_config = vim.api.nvim_win_get_config(tile_window(inserted))
    assert_true(vim.deep_equal({ inserted_config.col, inserted_config.row }, { 96, cut }),
      "the new tile did not take the third slot")
    local lower_cut = math.floor((bottom - cut) / 2)
    assert_true(tile_config(3).col == 128 and tile_config(3).row == cut and tile_config(3).height + 2 == lower_cut
      and tile_config(4).col == 128 and tile_config(4).row == cut + lower_cut,
      "the later tiles did not shift and split")
    for _, key in ipairs({ "<Tab>", "<S-Tab>", "gt", "gT", "<D-S-h>", "<D-S-l>" }) do
      invoke_map(key)
      assert_true(vim.api.nvim_get_current_buf() == inserted, key .. " went to another tile of the only tab")
    end
    terminal_io.stop(inserted)
    wait_until("inserted tile closed", function()
      return not vim.api.nvim_buf_is_valid(inserted) and visible_agent_window_count() == 4
    end, 3000)
    agents.hide()
    assert_true(agents.open("claude", tile_buffers[4], { view_mode = true }), "could not reopen the original four tiles")

    local function assert_focused_tile(index)
      for i = 1, #tile_buffers do
        local highlights = vim.wo[tile_window(tile_buffers[i])].winhighlight
        local corner = tile_config(i).border[1]
        local expected = i == index and { "┏", "DiagnosticOk" } or "┌"
        assert_true(vim.deep_equal(corner, expected), "wrong focus border for tile " .. i)
        local muted = highlights:find("NormalFloat:LuanphanInactiveTile", 1, true) ~= nil
        assert_true(muted == (i ~= index), "wrong background for tile " .. i)
        -- Around the dim inside, the border keeps the background of the selected tab.
        local border = highlights:match("FloatBorder:([^,]+)")
        assert_true((border ~= nil) == muted and select(2, highlights:gsub("FloatBorder", "")) <= 1, "wrong border for tile " .. i .. ": " .. highlights)
        local function background(name) return vim.api.nvim_get_hl(0, { name = name, link = false }).bg end
        assert_true(not border or background(border) == background("Normal"), "the border of tile " .. i .. " is as dim as its inside")
      end
    end
    assert_true(agents.focus("codex", tile_buffers[3], { view_mode = true }), "could not focus the tile to move")
    for _, move in ipairs({
      { "<C-S-h>", { 3, 1, 2, 4 } },
      { "<C-S-h>", { 3, 1, 2, 4 } },
      { "<C-S-l>", { 1, 3, 2, 4 } },
      { "<C-S-j>", { 1, 2, 3, 4 } },
      { "<C-S-k>", { 1, 3, 2, 4 } },
      { "<C-S-j>", { 1, 2, 3, 4 } },
    }) do
      invoke_map(move[1])
      assert_true(vim.api.nvim_get_current_buf() == tile_buffers[3], move[1] .. " changed the focused session")
      for slot, index in ipairs(move[2]) do
        local cfg = tile_config(index)
        assert_true(vim.deep_equal({ cfg.col, cfg.row, cfg.width + 2, cfg.height + 2 }, bounds[slot]),
          move[1] .. " put the wrong tile in slot " .. slot)
      end
      assert_focused_tile(3)
    end
    assert_true(agents.focus("claude", tile_buffers[4], { view_mode = true }), "could not focus the last tile")
    assert_focused_tile(4)
    assert_true(agents.focus("codex", tile_buffers[1], { view_mode = true }), "could not focus the left tile")
    local moved, move_error = pcall(invoke_map, "<C-l>")
    assert_true(moved, tostring(move_error))
    assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[2]), "focus did not move to the visible agent tile")
    local bar = require("luanphan.agents.main").window_bar().bar
    local sidebar_buf = vim.api.nvim_win_get_buf(bar.win)
    local function sidebar_lines() return vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false) end
    local incremental = sidebar_lines()
    bar:redraw()
    assert_true(vim.deep_equal(sidebar_lines(), incremental), "tile focus left stale sidebar history numbers")
    -- The jump history holds workspaces: only a workspace's last active tile carries its number.
    local function jump_numbers()
      local numbers = {}
      for index, line in ipairs(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(bar.win), 0, -1, false)) do
        local row = bar.rows[index]
        local number = row and row.item and vim.trim(line:sub(1, row.prefix_width)) or ""
        if number ~= "" then numbers[row.item.bufnr] = tonumber(number) end
      end
      return numbers
    end
    assert_true(vim.deep_equal(jump_numbers(), { [tile_buffers[2]] = 0 }),
      "the tiles of one workspace each took a place in the jump history")
    vim.cmd.cd({ args = { other_path } })
    local elsewhere = assert(agents.new("codex", { view_mode = true }))
    assert_true(vim.deep_equal(jump_numbers(), { [tile_buffers[2]] = -1, [elsewhere] = 0 }),
      "the previous workspace's jump number is not on its last active tile")
    invoke_map("<C-o>")
    assert_true(vim.api.nvim_get_current_buf() == tile_buffers[2] and realpath(vim.fn.getcwd()) == realpath(repo),
      "Ctrl+o did not return to the last active tile of the previous workspace")
    assert_true(vim.deep_equal(jump_numbers(), { [tile_buffers[2]] = 0, [elsewhere] = 1 }),
      "the jump numbers did not follow the jump")
    invoke_map("<C-o>")
    assert_true(vim.api.nvim_get_current_buf() == tile_buffers[2], "Ctrl+o moved between the tiles of one workspace")
    terminal_io.stop(elsewhere)
    wait_until("the other workspace's session closes", function() return not vim.api.nvim_buf_is_valid(elsewhere) end, 3000)
    invoke_map("<C-h>")
    for _, move in ipairs({ { "l", 2 }, { "j", 3 }, { "l", 4 }, { "k", 2 }, { "h", 1 } }) do
      local key, index = "<C-" .. move[1] .. ">", move[2]
      invoke_map(key)
      assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[index]), key .. " missed its neighboring tile")
      assert_focused_tile(index)
    end
    invoke_map("<C-l>")
    invoke_map("<C-j>")
    invoke_map("<C-h>")
    assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[1]), "Ctrl+h did not return from the lower tile")
    invoke_map("<C-h>")
    assert_true(vim.bo.filetype == "agent-window-bar", "Ctrl+h did not continue into the sidebar")
    for _, key in ipairs({ "<C-j>", "<C-k>", "<C-h>" }) do
      assert_true(vim.fn.maparg(key, "n") == "<Nop>", key .. " is active past the sidebar edge")
    end
    invoke_map("<C-l>")
    for _, key in ipairs({ "<C-j>", "<C-k>" }) do
      invoke_map(key)
      assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[1]), key .. " moved past the left tile edge")
    end
    assert_true(agents.focus("claude", tile_buffers[4], { view_mode = true }), "could not focus the last tile")
    for _, key in ipairs({ "<C-l>", "<C-j>" }) do
      invoke_map(key)
      assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[4]) and visible_agent_window_count() == 4,
        key .. " moved past the last tile edge")
    end
    invoke_map("<leader>e")
    local tile_sidebar = vim.api.nvim_get_current_win()
    assert_focused_tile(nil)
    vim.api.nvim_win_set_cursor(tile_sidebar, { 1, 0 })
    local tile_sidebar_buf = vim.api.nvim_win_get_buf(tile_sidebar)
    local active_ns = vim.api.nvim_create_namespace("LuanphanWindowBarActive")
    for _, pair in ipairs({ { 4, "claude" }, { 3, "codex 2" } }) do
      vim.api.nvim_set_current_win(tile_window(tile_buffers[pair[1]]))
      local row = vim.api.nvim_win_get_cursor(tile_sidebar)[1]
      local line = vim.api.nvim_buf_get_lines(tile_sidebar_buf, row - 1, row, false)[1]
      assert_true(vim.trim(line):gsub("^-?%d+%s+", "") == pair[2], "sidebar cursor did not follow the focused tile")
      local mark = vim.api.nvim_buf_get_extmark_by_id(tile_sidebar_buf, active_ns, 1, {})
      assert_true(mark[1] == row - 1, "sidebar highlight did not follow the focused tile")
    end
    invoke_map("<leader>e")
    invoke_map("<C-S-k>")
    assert_true(tile_config(3).row == 1 and tile_config(2).row == cut, "sidebar reorder did not move the tiles")
    assert_true(vim.api.nvim_get_current_win() == tile_sidebar, "tile reorder took focus from the sidebar")
    invoke_map("<C-l>")
    assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[3]), "sidebar did not return to its focused tile")
    invoke_map("<C-j>")
    assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[2]), "moving between tiles reverted their order")

    terminal_io.stop(tile_buffers[4])
    wait_until("exited tile leaves a three-pane layout", function()
      return not vim.api.nvim_buf_is_valid(tile_buffers[4]) and visible_agent_window_count() == 3
        and tile_config(2).width == 62
    end, 3000)
    assert_true(vim.api.nvim_get_current_win() == tile_window(tile_buffers[2]), "background tile exit changed focus")

    agents.toggle()
    assert_true(visible_agent_window_count() == 0 and not vim.api.nvim_win_is_valid(tile_sidebar),
      "hiding the tiled panel left a pane or sidebar visible")
    assert_true(agents.open("cursor", tile_buffers[2], { view_mode = true }), "failed to reopen the tiled panel")
    assert_true(visible_agent_window_count() == 3, "reopening the panel did not restore all live panes")
    terminal_io.stop(tile_buffers[2])
    wait_until("focused tile exit", function()
      return not vim.api.nvim_buf_is_valid(tile_buffers[2]) and visible_agent_window_count() == 2
    end, 3000)
    assert_true(vim.api.nvim_get_current_buf() == tile_buffers[3], "tile exit did not focus its neighbor")
    invoke_map("<leader>e")
    for _, key in ipairs({ "<C-S-j>", "<C-S-k>" }) do
      invoke_map(key)
      assert_true(tile_config(3).col == bounds[1][1], key .. " did not move the selected tile to the first slot")
      invoke_map(key)
      assert_true(tile_config(3).col == bounds[2][1], key .. " did not move the selected tile back to the second slot")
    end
    invoke_map("<C-l>")
    terminal_io.stop(tile_buffers[3])
    wait_until("remaining tile expands", function()
      return not vim.api.nvim_buf_is_valid(tile_buffers[3]) and visible_agent_window_count() == 1
    end, 3000)
    local remaining = tile_config(1)
    assert_true(remaining.width == single.width and vim.deep_equal(remaining.border, single.border),
      "remaining tile did not fill the panel with its focus border")
    assert_true(not vim.wo[tile_window(tile_buffers[1])].winhighlight:find("LuanphanInactiveTile", 1, true),
      "the remaining tile stayed dimmed")

    -- The editor tile keeps its jumps across a workspace switch: they are the editor's jumps.
    vim.cmd.cd({ args = { other_path } })
    local away = assert(agents.new("codex", { view_mode = true }))
    invoke_map("<C-o>")
    assert_true(vim.api.nvim_get_current_buf() == tile_buffers[1] and realpath(vim.fn.getcwd()) == realpath(repo),
      "could not return to the first workspace")
    local jump_file, jump_text = realpath(repo) .. "/jump-history.txt", {}
    for line = 1, 60 do jump_text[line] = "line " .. line end
    write(jump_file, jump_text)
    vim.api.nvim_win_call(editor, function() vim.cmd.edit(vim.fn.fnameescape(jump_file)) end)
    local editor_tiles = require("luanphan.view_container.editor")
    assert_true(editor_tiles.open_reference(tile_window(tile_buffers[1]), jump_file, 5, 1), "could not open an editor tile")
    vim.cmd("normal! 20G")
    vim.cmd("normal! 40G")
    vim.api.nvim_set_current_win(tile_window(tile_buffers[1]))
    invoke_map("<C-i>")
    assert_true(vim.api.nvim_get_current_buf() == away and realpath(vim.fn.getcwd()) == realpath(other_path),
      "could not switch to the other workspace")
    invoke_map("<C-o>")
    assert_true(vim.api.nvim_get_current_buf() == tile_buffers[1] and realpath(vim.fn.getcwd()) == realpath(repo),
      "could not switch back to the first workspace")
    local file_tile = editor_tiles.window(require("luanphan.view_container").group_anchor(tile_window(tile_buffers[1])))
    assert_true(file_tile and realpath(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(file_tile))) == realpath(jump_file)
      and vim.api.nvim_win_get_cursor(file_tile)[1] == 40, "the workspace switch lost the editor tile or its place")
    vim.api.nvim_set_current_win(file_tile)
    for _, line in ipairs({ 20, 5 }) do
      vim.api.nvim_feedkeys(vim.keycode("<C-o>"), "xt", false)
      assert_true(vim.api.nvim_get_current_win() == file_tile and vim.api.nvim_win_get_cursor(file_tile)[1] == line,
        "the editor tile lost its jumps in a workspace switch: expected line " .. line)
    end
    -- The command-line window, opened from a tile: Neovim cannot close the window it came from, so
    -- a panel that hides for it leaves that tile behind. The wait lets the scheduled work run
    -- while the command-line window is still open.
    vim.api.nvim_feedkeys(vim.keycode("q::lua vim.wait(200)<CR>"), "nx", false)
    local host = tile_window(tile_buffers[1])
    assert_true(host and vim.api.nvim_win_is_valid(host) and vim.api.nvim_win_is_valid(file_tile),
      "the command-line window closed the panel around the editor tile")
    assert_true(vim.fn.getcmdwintype() == "" and vim.api.nvim_get_current_win() == file_tile,
      "the command-line window stayed open behind the panel")
    vim.cmd.quit()
    terminal_io.stop(away)
    wait_until("the other workspace's session closes", function() return not vim.api.nvim_buf_is_valid(away) end, 3000)

    -- On a wide screen where the leftover width is at least 50 columns, splitting a centered single
    -- pane slides it left at its exact width (no terminal resize/redraw) and gives the split pane
    -- the rest; -= still resets to an even 50/50 split.
    close_agent_terminals()
    vim.o.columns = 212
    vim.o.lines = 48
    write(settings_path, {
      "[agents.layout]", "total_width = 100", "sidebar_width = 15", "pane_width = 85",
      "[agents.pane.agent]", "width_ratio = 2.75",
      "[agents.pane.terminal]", "width_ratio = 2.75",
    })
    local wide_first = assert(agents.new("codex", { view_mode = true }))
    local wide_win = tile_window(wide_first)
    local wide_single = vim.api.nvim_win_get_config(wide_win)
    local body_col = 32
    local body_width = vim.o.columns - body_col
    local expected_single = math.floor((vim.o.lines - vim.o.cmdheight - 1) * 2.75)
    assert_true(wide_single.width + 2 == expected_single
      and wide_single.col == body_col + math.floor((body_width - expected_single) / 2),
      "wide single pane did not center at its configured ratio: " .. vim.inspect(wide_single))
    assert_true(#backdrop_windows(wide_win) == 1, "wide single pane is missing its body backdrop")

    local wide_second = assert(agents.new("cursor", { view_mode = true }))
    local first_after_split = vim.api.nvim_win_get_config(tile_window(wide_first))
    local second_after_split = vim.api.nvim_win_get_config(tile_window(wide_second))
    assert_true(first_after_split.col == body_col and first_after_split.width == wide_single.width
      and first_after_split.height == wide_single.height,
      "splitting resized the first pane instead of preserving its width: " .. vim.inspect({ wide_single, first_after_split }))
    assert_true(second_after_split.col == body_col + expected_single
      and second_after_split.width + 2 == body_width - expected_single,
      "split pane did not take the leftover body width: " .. vim.inspect(second_after_split))
    assert_true(#backdrop_windows(require("luanphan.view_container").group_anchor(tile_window(wide_first))) == 0,
      "splitting left the single-pane body backdrop open")

    local wide_third = assert(agents.new("claude", { view_mode = true }))
    local first_with_three = vim.api.nvim_win_get_config(tile_window(wide_first))
    local second_with_three = vim.api.nvim_win_get_config(tile_window(wide_second))
    local third_with_three = vim.api.nvim_win_get_config(tile_window(wide_third))
    assert_true(first_with_three.col == body_col and first_with_three.width == wide_single.width
      and first_with_three.height == wide_single.height,
      "adding a third pane resized the first pane: " .. vim.inspect(first_with_three))
    assert_true(second_with_three.col == body_col + expected_single
      and third_with_three.col == body_col + expected_single
      and second_with_three.width == third_with_three.width,
      "second and third panes did not stack in the leftover column")

    invoke_map("-=")
    local first_even = vim.api.nvim_win_get_config(tile_window(wide_first))
    local second_even = vim.api.nvim_win_get_config(tile_window(wide_second))
    assert_true(first_even.width + 2 == math.floor(body_width / 2)
      and second_even.width + 2 == body_width - math.floor(body_width / 2),
      "-= did not switch a preserved split to an even 50/50 split: " .. vim.inspect({ first_even, second_even }))

    terminal_io.stop(wide_third)
    wait_until("third wide pane closes", function()
      return not vim.api.nvim_buf_is_valid(wide_third) and visible_agent_window_count() == 2
    end, 3000)
    terminal_io.stop(wide_second)
    wait_until("returning to one wide pane", function()
      return not vim.api.nvim_buf_is_valid(wide_second) and visible_agent_window_count() == 1
    end, 3000)
    local wide_back = vim.api.nvim_win_get_config(tile_window(wide_first))
    assert_true(wide_back.width == wide_single.width and wide_back.col == wide_single.col,
      "returning to one pane did not restore the centered single-pane frame")
    local wide_resplit = assert(agents.new("terminal", { view_mode = true }))
    local first_resplit = vim.api.nvim_win_get_config(tile_window(wide_first))
    assert_true(first_resplit.width == wide_single.width and first_resplit.col == body_col,
      "splitting an agent pane with a terminal did not preserve the agent pane's width")

    for _, threshold in ipairs({ 60, 0 }) do
      invoke_map("<leader>sg")
      local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
      assert_true(section_has(lines, "agents.pane.agent", "min_split_width = " .. (threshold == 60 and 50 or 60)),
        "[agents.pane.agent] min_split_width was not shown in global settings")
      vim.api.nvim_buf_set_lines(0, 0, -1, false,
        edit_section(lines, "agents.pane.agent", { min_split_width = threshold }))
      invoke_map("q")
      local even_left = vim.api.nvim_win_get_config(tile_window(wide_first))
      local even_right = vim.api.nvim_win_get_config(tile_window(wide_resplit))
      assert_true(even_left.width + 2 == math.floor(body_width / 2)
        and even_right.width + 2 == body_width - math.floor(body_width / 2),
        "[agents.pane.agent] min_split_width = " .. threshold .. " did not fall back to a 50/50 split")
    end
    terminal_io.stop(wide_resplit)

    -- Regular terminal panes have their own [agents.pane.terminal] config: default splits 50/50.
    close_agent_terminals()
    local term_first = assert(agents.new("terminal", { view_mode = true }))
    local term_single = vim.api.nvim_win_get_config(tile_window(term_first))
    assert_true(term_single.width + 2 == expected_single,
      "single terminal pane did not use [agents.pane.terminal] width_ratio: " .. vim.inspect(term_single))
    local term_second = assert(agents.new("terminal", { view_mode = true }))
    local term_left = vim.api.nvim_win_get_config(tile_window(term_first))
    local term_right = vim.api.nvim_win_get_config(tile_window(term_second))
    assert_true(term_left.width + 2 == math.floor(body_width / 2)
      and term_right.width + 2 == body_width - math.floor(body_width / 2),
      "splitting a regular terminal pane did not default to 50/50: " .. vim.inspect({ term_left, term_right }))

    invoke_map("<leader>sg")
    local term_lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    assert_true(section_has(term_lines, "agents.pane.terminal", "min_split_width = 0"),
      "[agents.pane.terminal] min_split_width default was not shown in global settings")
    vim.api.nvim_buf_set_lines(0, 0, -1, false,
      edit_section(term_lines, "agents.pane.terminal", { min_split_width = 50 }))
    invoke_map("q")
    local term_preserved = vim.api.nvim_win_get_config(tile_window(term_first))
    assert_true(term_preserved.width == term_single.width and term_preserved.col == body_col,
      "[agents.pane.terminal] min_split_width = 50 did not preserve the terminal pane's width: " .. vim.inspect(term_preserved))

    terminal_io.stop(term_second)
    wait_until("second terminal pane closes", function()
      return not vim.api.nvim_buf_is_valid(term_second) and visible_agent_window_count() == 1
    end, 3000)
    invoke_map("<leader>sg")
    local term_ratio_lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    vim.api.nvim_buf_set_lines(0, 0, -1, false,
      edit_section(term_ratio_lines, "agents.pane.terminal", { width_ratio = 0 }))
    invoke_map("q")
    local term_full = vim.api.nvim_win_get_config(tile_window(term_first))
    assert_true(term_full.col == body_col and term_full.width + 2 == body_width,
      "[agents.pane.terminal] width_ratio = 0 did not fill the body width: " .. vim.inspect(term_full))

  end, debug.traceback)

  vim.env.PATH = old_path
  vim.env.NVIM_AGENT_SMOKE_LOG = old_log
  vim.env.NVIM_AGENT_SMOKE_INPUT = old_input
  vim.o.columns = old_columns
  vim.o.lines = old_lines
  vim.g.luanphan_global_settings_path = old_global_settings
  close_agent_terminals()
  vim.g.luanphan_codex_sessions_dir = old_codex_sessions
  vim.g.luanphan_cursor_sessions_dir = old_cursor_sessions
  vim.g.luanphan_claude_sessions_dir = old_claude_sessions
  vim.g.luanphan_grok_sessions_dir = old_grok_sessions
  vim.g.luanphan_terminal_sessions_dir = old_terminal_sessions
  local source_buf = vim.fn.bufnr(source)
  if source_buf >= 0 and vim.api.nvim_buf_is_valid(source_buf) then
    pcall(vim.api.nvim_buf_delete, source_buf, { force = true })
  end
  if vim.fn.isdirectory(old_cwd) == 1 then
    pcall(vim.cmd, "cd " .. vim.fn.fnameescape(old_cwd))
  end
  assert_true(ok, tostring(err))
end

local function test_tiled_agent_workspace_picker(repo, worktree)
  local fixture = temp_root .. "/tiled-workspace-picker"
  write_executable(fixture .. "/bin/mcodex", {
    "#!/bin/sh",
    'if [ "$2" != "-c" ]; then printf "\\033]0;%.29s... | Example background thread\\007" "$2"; fi',
    "exec cat",
  })
  local script = fixture .. "/picker.lua"
  local script_lines = {
    "vim.env.PATH = " .. string.format("%q", fixture .. "/bin:") .. " .. vim.env.PATH",
    "vim.g.luanphan_global_settings_path = " .. string.format("%q", fixture .. "/settings.toml"),
    "vim.g.luanphan_recent_paths_file = " .. string.format("%q", fixture .. "/recent.json"),
    "vim.g.luanphan_codex_sessions_dir = " .. string.format("%q", fixture .. "/codex-sessions"),
    "vim.g.luanphan_cursor_sessions_dir = " .. string.format("%q", fixture .. "/cursor-sessions"),
    "vim.g.luanphan_claude_sessions_dir = " .. string.format("%q", fixture .. "/claude-sessions"),
    "vim.g.luanphan_grok_sessions_dir = " .. string.format("%q", fixture .. "/grok-sessions"),
    "vim.g.luanphan_terminal_sessions_dir = " .. string.format("%q", fixture .. "/terminal-sessions"),
    "local destination = " .. string.format("%q", worktree),
  }
  local restart_setup = vim.list_slice(script_lines)
  vim.list_extend(script_lines, vim.split([[
vim.o.columns = 160
vim.o.lines = 48
require('lazy').load({ plugins = { 'luanphan-worktree' } })
local agents = require('luanphan.agents.main')
local terminal = require('luanphan.view_container.terminal')
local view = require('luanphan.view_container')
local actions = require('telescope.actions')
local action_state = require('telescope.actions.state')
local function new_agent(id)
  return agents.new('codex', { view_mode = true, thread_id = id, args = id and { 'resume', id } })
end
local home, home_peer = new_agent(), new_agent()
agents.hide()
vim.cmd.cd({ args = { destination } })
local id = '00000000-0001-4000-8000-000000000001'
local away, away_peer = new_agent(id), new_agent()
assert(vim.wait(3000, function()
  return (vim.b[away].term_title or ''):find('Example background thread', 1, true)
end), 'background pane did not receive its title')
local anchor = view.group_anchor(vim.api.nvim_get_current_win())
local sidebar = assert(vim.w[anchor].luanphan_window_bar)

local function choose_workspace(buf)
  vim.fn.maparg('<leader>ww', 'n', false, true).callback()
  local prompt = vim.api.nvim_get_current_buf()
  local picker = assert(action_state.get_current_picker(prompt), 'agent window picker did not open')
  assert(picker.layout_strategy == 'center' and vim.api.nvim_win_get_width(0) <= 96,
    'agent window picker did not use the compact centered layout')
  assert(vim.wait(3000, function() return picker.manager and picker.manager:num_results() == 2 end, 20),
    'agent window picker did not show one entry per workspace: ' .. vim.inspect((function()
      local lines = {}
      if picker.manager then for entry in picker.manager:iter() do lines[#lines + 1] = entry.display end end
      return lines
    end)()))
  actions.select_default(prompt)
  assert(vim.wait(3000, function() return vim.api.nvim_get_current_buf() == buf end, 20),
    'agent window picker did not return to the last session of the previous workspace')
  assert(#view.group_windows(anchor) == 5 and vim.w[anchor].luanphan_window_bar == sidebar,
    'agent window picker did not keep the tiles and sidebar together')
end

-- Every pane's name finds its workspace, also in a workspace with a single tab.
do
  vim.fn.maparg('<leader>ww', 'n', false, true).callback()
  local prompt = vim.api.nvim_get_current_buf()
  local picker = assert(action_state.get_current_picker(prompt), 'agent window picker did not open')
  picker:set_prompt('background thread')
  local function found()
    return picker.manager and picker.manager:num_results() == 1 and picker.manager:get_entry(1).ordinal or ''
  end
  assert(vim.wait(3000, function()
    return found():find(vim.fs.basename(destination) .. ' / ', 1, true) == 1 and found():find('Example background thread', 1, true)
  end, 20), 'a chat name did not find its workspace: ' .. found())
  actions.close(prompt)
  assert(vim.wait(1000, function() return vim.api.nvim_get_current_buf() == away_peer end, 20), 'closing the picker lost the focus')
end

choose_workspace(home_peer)
assert(vim.fn.bufwinid(away) == -1 and vim.fn.bufwinid(away_peer) == -1,
  'agent window picker left tiles from the previous workspace')
choose_workspace(away_peer)
assert(vim.fn.bufwinid(home) == -1 and vim.fn.bufwinid(home_peer) == -1,
  'agent window picker left tiles on the return switch')
local window_bar = require('luanphan.agents.main').window_bar()
assert(window_bar.select_session({ kind = 'codex', bufnr = home, path = vim.b[home].luanphan_view_cwd }, { view_mode = true }),
  'sidebar could not select an individual agent session')

local reference = vim.fn.getcwd() .. '/example-reference.txt'
vim.fn.writefile({ 'first', 'second' }, reference)
local reference_buf = vim.fn.bufadd(reference)
local reference_peer = vim.fn.bufwinid(home_peer)
local peer_height = vim.api.nvim_win_get_height(reference_peer)
local height_during_read
vim.api.nvim_create_autocmd('BufReadPost', {
  buffer = reference_buf,
  once = true,
  callback = function() height_during_read = vim.api.nvim_win_get_height(reference_peer) end,
})
assert(require('luanphan.terminal_references').open(reference, 2, 1), 'first reference failed after switching workspaces')
assert(height_during_read == peer_height, 'the first file read ran while the panel was changing layout')
local editor = require('luanphan.view_container.editor').window(anchor)
assert(editor == vim.api.nvim_get_current_win() and vim.api.nvim_get_current_buf() == reference_buf,
  'the first reference did not open in the tiled agent panel')
assert(#view.group_windows(anchor) == 6 and vim.w[anchor].luanphan_window_bar == sidebar,
  'opening the first reference closed part of the panel')
choose_workspace(away_peer)
local editor_row
local sidebar_buf = vim.api.nvim_win_get_buf(sidebar)
for index, line in ipairs(vim.api.nvim_buf_get_lines(sidebar_buf, 0, -1, false)) do
  if vim.trim(line) == 'Editor · example-reference.txt' then editor_row = index end
end
assert(editor_row, 'switching workspaces hid the editor sidebar row')
vim.api.nvim_set_current_win(sidebar)
vim.api.nvim_win_set_cursor(sidebar, { editor_row, 0 })
vim.fn.maparg('<CR>', 'n', false, true).callback()
assert(vim.wait(1000, function()
  return require('luanphan.view_container.editor').window(anchor) == vim.api.nvim_get_current_win()
    and vim.api.nvim_buf_get_name(0) == reference
    and vim.api.nvim_win_get_cursor(0)[1] == 2
end, 20), 'selecting the editor row did not return to its workspace and tile')
vim.cmd.quit()
assert(vim.wait(1000, function() return #view.group_windows(anchor) == 5 end, 20),
  'closing the reference did not restore the panel')
assert(agents.focus('codex', home, { view_mode = true }))

local bar = vim.iter(pairs(vim.luanphan_window_bars)):find(function(candidate) return candidate.win == sidebar end)
assert(bar, 'agent window bar is missing')
local systemlist = vim.fn.systemlist
local git_calls = 0
vim.fn.systemlist = function(args, ...)
  if type(args) == 'table' and args[1] == 'git' then git_calls = git_calls + 1 end
  return systemlist(args, ...)
end
bar:refresh()
assert(git_calls == 0, 'rendering the agent groups spawned Git')
local worktree_api = require('luanphan.plugins.worktree')
local groups, activate, rebuilds = bar.opts.groups, worktree_api.activate_agent, 0
bar.opts.groups = function()
  rebuilds = rebuilds + 1
  return groups()
end
worktree_api.activate_agent = function(...)
  assert(rebuilds == 0, 'numbered selection rebuilt the rendered groups')
  return activate(...)
end
vim.api.nvim_feedkeys(vim.keycode('<D-2>'), 'xt', false)
assert(vim.api.nvim_get_current_buf() == away_peer and #view.group_windows(anchor) == 5,
  'Cmd+2 did not switch to the second workspace in place')
vim.api.nvim_set_current_win(sidebar)
vim.api.nvim_feedkeys(vim.keycode('<D-1>'), 'xt', false)
assert(vim.api.nvim_get_current_buf() == home and vim.w[anchor].luanphan_window_bar == sidebar,
  'Cmd+1 did not restore the first workspace from the sidebar')
vim.fn.systemlist = systemlist
assert(git_calls == 0, 'switching between live checkouts spawned Git')
assert(rebuilds == 0, 'switching between live workspaces rebuilt the sidebar groups')
bar.opts.groups, worktree_api.activate_agent = groups, activate
vim.api.nvim_feedkeys(vim.keycode('<D-9>'), 'xt', false)
assert(vim.api.nvim_get_current_buf() == home, 'out-of-range window shortcut changed focus')

local home_path = vim.fn.getcwd()
require('luanphan.view_container.terminal').stop(away_peer)
assert(vim.wait(3000, function() return not vim.api.nvim_buf_is_valid(away_peer) end, 20),
  'could not reduce the destination to one tile')

-- Reproduce a leftover float for the same buffer in the current window group.
local peer_win = vim.fn.bufwinid(home_peer)
local extra = vim.api.nvim_open_win(home_peer, false, vim.api.nvim_win_get_config(peer_win))
vim.w[extra].luanphan_view_anchor = anchor
assert(window_bar.select_session({ kind = 'codex', bufnr = away, path = destination }, { view_mode = true }),
  'sidebar could not switch to the single-tile workspace')
assert(vim.api.nvim_get_current_win() == anchor and vim.api.nvim_win_get_buf(anchor) == away,
  'single tile did not reuse the panel anchor')
assert(#view.group_windows(anchor) == 4 and vim.w[anchor].luanphan_window_bar == sidebar,
  'single-tile workspace left a tile from the previous workspace on screen')
local single_width = vim.api.nvim_win_get_width(anchor)
assert(window_bar.select_session({ kind = 'codex', bufnr = home, path = home_path }, { view_mode = true }),
  'sidebar could not return to the multi-tile workspace')
assert(#view.group_windows(anchor) == 5 and vim.w[anchor].luanphan_window_bar == sidebar,
  'returning to the multi-tile workspace did not restore its panes in place')
local first = vim.api.nvim_win_get_config(vim.fn.bufwinid(home))
local second = vim.api.nvim_win_get_config(vim.fn.bufwinid(home_peer))
assert(first.col + first.width + 2 == second.col and first.width + second.width + 2 == single_width,
  'returning from the single tile left overlapping panes')

local backend = require('luanphan.agents.tmux')
local save, load_groups = bar.opts.save_order, bar.opts.groups
local saves, reads = 0, 0
bar.opts.save_order = function(order) saves = saves + 1 return save(order) end
bar.opts.groups = function() reads = reads + 1 return load_groups() end
vim.api.nvim_set_current_win(sidebar)
vim.api.nvim_win_set_cursor(sidebar, { 1, 0 })
local initial_order = vim.tbl_map(function(group) return group.id end, bar.rows[1].groups)
local function move(key) vim.api.nvim_feedkeys(vim.keycode(key), 'xt', false) end
move('<C-S-j>')
assert(bar.rows[1].group.id == initial_order[2], 'moving the workspace took focus or waited on tmux')
move('<C-S-k>')
vim.wait(350, function() return false end)
assert(saves == 0, 'moving back to the original order wrote to tmux')
move('<C-S-j>')
move('<C-S-k>')
move('<C-S-j>')
assert(saves == 0 and reads == 0, 'moving workspaces queried groups or saved before the debounce')
assert(vim.wait(1500, function() return saves == 1 end), 'final workspace order was not saved')
assert(vim.deep_equal(backend.load_window_order(), { initial_order[2], initial_order[1] }),
  'tmux did not store the final workspace order')

local windows = view.group_windows(anchor)
vim.api.nvim_create_autocmd('User', {
  pattern = 'SmokeHideAgentPanel',
  once = true,
  callback = function() require('luanphan.view_container').close_window(sidebar) end,
})
vim.api.nvim_exec_autocmds('User', { pattern = 'SmokeHideAgentPanel' })
for _, win in ipairs(windows) do
  assert(not vim.api.nvim_win_is_valid(win), 'closing the panel inside an autocmd left a window behind')
end
for _, buf in ipairs({ home, home_peer, away }) do
  assert(terminal.running(buf), 'hiding the panel stopped an agent job')
end

assert(agents.focus('codex', home, { view_mode = true }))
local reopened_anchor = view.group_anchor(vim.api.nvim_get_current_win())
local interrupted = vim.fn.getcwd() .. '/example-interrupted-reference.txt'
local main_buf = vim.api.nvim_win_get_buf(require('luanphan.editor_window').find(reopened_anchor))
vim.fn.writefile({ 'reference' }, interrupted)
vim.api.nvim_create_autocmd('BufReadPost', {
  buffer = vim.fn.bufadd(interrupted),
  once = true,
  callback = function() require('luanphan.view_container').close_window(reopened_anchor) end,
})
assert(require('luanphan.terminal_references').open(interrupted), 'a panel close during the first file read lost the reference')
local restored_anchor = view.group_anchor(vim.api.nvim_get_current_win())
assert(require('luanphan.view_container.editor').window(restored_anchor) == vim.api.nvim_get_current_win()
  and vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0)) == vim.uv.fs_realpath(interrupted),
  'an interrupted reference did not open in an editor tile')
assert(#view.group_windows(reopened_anchor) == 0 and #view.group_windows(restored_anchor) == 6
  and view.group_anchor(vim.fn.bufwinid(home)) == restored_anchor and terminal.running(home),
  'an interrupted reference did not restore the original agent panel together')
assert(vim.api.nvim_win_get_buf(require('luanphan.editor_window').find(restored_anchor)) == main_buf,
  'an interrupted reference changed the main editor buffer')
]], "\n", { plain = true }))
  write(script, script_lines)
  local output = vim.fn.systemlist(child_nvim_luafile_command(repo, script))
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  vim.list_extend(restart_setup, vim.split([[
vim.o.columns = 160
local agents = require('luanphan.agents.main')
agents.toggle()
local sidebar = assert(vim.w.luanphan_window_bar)
local function sidebar_rows()
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(sidebar), 0, -1, false)
end
assert(sidebar_rows()[1] == ' [1] ' .. vim.fs.basename(destination), 'restarting Neovim lost the reordered workspaces')
local function has_title()
  return table.concat(sidebar_rows(), '\n'):find('Example background thread', 1, true)
end
assert(has_title(), 'restored workspace showed a raw session ID before focus')
local bars = require('luanphan.view_container.window_bar')
assert(bars.focus_window(1) and bars.focus_window(2), 'could not switch between restored workspaces')
assert(has_title(), 'workspace switch brought a raw session ID back into the sidebar')
vim.api.nvim_set_current_win(sidebar)
vim.api.nvim_win_set_cursor(sidebar, { 1, 0 })
vim.api.nvim_feedkeys(vim.keycode('<C-S-j>'), 'xt', false)
]], "\n", { plain = true }))
  write(script, restart_setup)
  output = vim.fn.systemlist(child_nvim_luafile_command(repo, script))
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  local saved = vim.system({ "tmux", "-S", agent_socket(script), "show-options", "-sv", "@luanphan-window-order" },
    { text = true }):wait()
  assert_true(saved.code == 0 and vim.deep_equal(vim.json.decode(vim.trim(saved.stdout)), { realpath(repo), realpath(worktree) }),
    "quitting before the debounce lost the pending workspace order")
end

local function test_floating_terminal_windows()
  local root = temp_root .. "/floating-terminal"
  local script = root .. "/check.lua"
  write(script, vim.split([=[
local api = vim.api
local root = vim.fn.getcwd()
vim.g.luanphan_recent_paths_file = root .. '/recent.json'
vim.g.luanphan_global_settings_path = root .. '/settings.toml'
vim.fn.writefile({ '[terminal.float]', 'backend = "shell"', '[terminal.float.layout]', 'total_width = 80',
  'sidebar_width = 20' }, vim.g.luanphan_global_settings_path)
vim.o.shell = '/bin/sh'
vim.env.ENV = nil
vim.o.columns, vim.o.lines = 160, 48
require('lazy').load({ plugins = { 'luanphan-floating-terminal' } })
local function key(lhs) vim.fn.maparg(lhs, 'n', false, true).callback() end
-- The panes and the sidebar; the row of tabs and the sidebar's header are checked on their own.
local rows = { ['tab-row'] = true, ['window-bar-header'] = true }
local function floats()
  return vim.tbl_filter(function(win)
    return api.nvim_win_get_config(win).relative ~= '' and not rows[vim.bo[api.nvim_win_get_buf(win)].filetype]
  end, api.nvim_list_wins())
end
local function header()
  for _, win in ipairs(api.nvim_list_wins()) do
    local buf = api.nvim_win_get_buf(win)
    if vim.bo[buf].filetype == 'window-bar-header' then
      return api.nvim_buf_get_lines(buf, 0, -1, false)[1], api.nvim_win_get_config(win)
    end
  end
end
local function tab_row()
  for _, win in ipairs(api.nvim_list_wins()) do
    if vim.bo[api.nvim_win_get_buf(win)].filetype == 'tab-row' then
      local row, text, blocks = dofile(vim.env.SMOKE_TAB_ROW)(win)
      return row, api.nvim_win_get_config(win), text, blocks
    end
  end
  return ''
end
local function window_bar()
  for _, win in ipairs(floats()) do
    if vim.w[win].luanphan_view_companion_anchor then
      return table.concat(api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, -1, false), '\n'), win
    end
  end
  error('window bar missing')
end
local function config(buf) return api.nvim_win_get_config(vim.fn.bufwinid(buf)) end

key('<leader>t')
local left = api.nvim_get_current_buf()
assert(vim.b[left].luanphan_floating_terminal and #floats() == 2, 'floating shell did not open')
local labels, bar = window_bar()
assert(labels:find('Terminals', 1, true) and not labels:find('Window 1', 1, true), 'the sidebar lists the tabs')
local row, row_frame, row_text = tab_row()
assert(vim.startswith(row, '[1 Window 1'), 'the initial tab is missing: ' .. row)
local sidebar = api.nvim_win_get_config(bar)
local full = config(left)
assert(sidebar.col == 16 and sidebar.width + 2 == 25 and full.col == 48 and full.width + 2 == 96
  and full.height + 3 == vim.o.lines - vim.o.cmdheight,
  'floating shell did not center the configured widths and gap')
assert(row_frame.row == 0 and row_frame.height == 1 and row_frame.col == full.col and row_frame.width == full.width + 2
  and full.row == 1 and row_text:find('^ +Window 1 +$') and vim.wo.winbar == '', 'the row of tabs is not on top of the pane')
-- The sidebar starts level with the pane; its name is in the row above it, not in its border.
local name, name_frame = header()
assert(name == ' Terminals' and sidebar.title == nil and name_frame.row == 0 and name_frame.height == 1
  and name_frame.col == sidebar.col and name_frame.width == sidebar.width + 2
  and sidebar.row == full.row and sidebar.height == full.height, "the sidebar's header is not on top of it, beside the row of tabs")
local float_cfg = require('luanphan.global_settings').read().terminal.float
assert(float_cfg.backend == 'shell' and float_cfg.layout.total_width == 80 and float_cfg.layout.sidebar_width == 20
  and float_cfg.layout.pane_width == 75, 'adding missing width settings changed existing settings')
assert(vim.deep_equal(full.border[1], { '┏', 'DiagnosticOk' }), 'single shell tile lacks the view mode border')
key('<leader>np')
local upper = api.nvim_get_current_buf()
assert(upper ~= left and #floats() == 3 and not tab_row():find('Window 2', 1, true),
  'new terminal pane did not stay in the current tab')
-- Swapping two tiles side by side moves them, and changes no tile's size or border.
do
  local set_config = vim.api.nvim_win_set_config
  local moved = {}
  vim.api.nvim_win_set_config = function(win, config)
    local before = vim.api.nvim_win_get_config(win)
    set_config(win, config)
    for name, value in pairs(vim.api.nvim_win_get_config(win)) do
      if not vim.deep_equal(value, before[name]) then
        assert(name == 'col', 'swapping two tiles changed a tile\'s ' .. name)
        moved[win] = true
      end
    end
  end
  local resized = 0
  local watch = api.nvim_create_autocmd('WinResized', { callback = function() resized = resized + 1 end })
  local swapped = api.nvim_get_current_win()
  local from = config(api.nvim_get_current_buf()).col
  local ok, err = pcall(key, '<C-S-h>')
  vim.api.nvim_win_set_config = set_config
  assert(ok, err)
  vim.wait(100)
  api.nvim_del_autocmd(watch)
  assert(vim.tbl_count(moved) == 2 and config(api.nvim_get_current_buf()).col < from and api.nvim_get_current_win() == swapped,
    'swapping two tiles did not move both')
  assert(resized == 0, 'swapping two tiles resized a window')
  key('<C-S-l>')
  assert(config(api.nvim_get_current_buf()).col == from, 'swapping back did not return the tile')
end
key('<leader>fn')
local lower = api.nvim_get_current_buf()
assert(#floats() == 4 and config(left).width == config(upper).width and config(left).row == config(upper).row
  and config(upper).col == config(lower).col and config(upper).row < config(lower).row, 'three panes did not use the fixed split')
-- Two tiles side by side are equally wide at any screen width: the spare column goes to the sidebar.
for width = 60, 71 do
  local body, bar = require('luanphan.view_container.geometry').float_geometry(
    { relative = 'editor', row = 0, col = 0, width = width, height = 20, border = 'single' },
    { total_width = 100, bar = 'vertical', pane_width = 85, sidebar_width = 15 })
  assert((body.width + 2) % 2 == 0 and bar.width + 2 + body.width + 2 == width + 2 and body.col == bar.width + 2,
    'the panel body is not an even width beside its sidebar at ' .. width)
end
-- Moving between tiles changes each tile's border and its title's color, in one call at most, and no
-- tile's place or size.
do
  local changes = {}
  local set_config = vim.api.nvim_win_set_config
  vim.api.nvim_win_set_config = function(win, config)
    local before = vim.api.nvim_win_get_config(win)
    set_config(win, config)
    local after = vim.api.nvim_win_get_config(win)
    local changed = false
    for name, value in pairs(after) do
      if not vim.deep_equal(value, before[name]) then
        assert(name == 'border' or name == 'title', 'moving between tiles changed a tile\'s ' .. name)
        changed = true
      end
    end
    if changed then changes[win] = (changes[win] or 0) + 1 end
  end
  local ok, err = pcall(key, '<C-k>')
  vim.api.nvim_win_set_config = set_config
  assert(ok, err)
  assert(api.nvim_get_current_buf() == upper, 'Ctrl+K focused the wrong pane')
  for win, count in pairs(changes) do assert(count == 1, 'a tile\'s border changed ' .. count .. ' times on one move') end
  key('<C-j>')
end
for _, move in ipairs({ { '<C-k>', upper }, { '<C-h>', left }, { '<C-h>', api.nvim_win_get_buf(bar) },
  { '<C-l>', left }, { '<C-l>', upper }, { '<C-j>', lower } }) do
  key(move[1])
  assert(api.nvim_get_current_buf() == move[2], move[1] .. ' focused the wrong pane')
end
local moved_win = api.nvim_get_current_win()
key('<C-S-h>')
assert(api.nvim_get_current_win() == moved_win and config(lower).col == full.col and config(left).row < config(upper).row,
  'moving left did not push the other panes after the focused pane')
key('<C-S-l>')
key('<C-S-j>')
assert(api.nvim_get_current_win() == moved_win and config(left).col == full.col and config(upper).row < config(lower).row,
  'moving right and down did not restore the original order')

-- -> gives the left side of the closest side by side split around the focused tile 70% of
-- its width, -< the right side, whichever side is focused; the splits around it stay.
-- -= makes them even again.
do
  key('<leader>np')
  local corner = api.nvim_get_current_buf()
  assert(#floats() == 5 and config(corner).row == config(lower).row, 'the fourth pane is not beside the third')
  local bufs = { left, upper, lower, corner }
  local function frames()
    return vim.tbl_map(function(buf)
      local c = config(buf)
      return { c.row, c.col, c.width + 2, c.height }
    end, bufs)
  end
  local even = frames()
  local total = even[1][3] + even[2][3]
  -- `outer` and `inner`: the shares of the left side in the first split and in the bottom right one.
  local function check(keys, focus, outer, inner, what)
    for _, buf in ipairs(bufs) do
      if buf == focus then api.nvim_set_current_win(vim.fn.bufwinid(buf)) end
    end
    for _, lhs in ipairs(keys) do key(lhs) end
    local now = frames()
    local first = math.floor(total * outer + 0.5)
    -- An even split leaves the spare column on the right; a set share is rounded.
    local third = math.floor((total - first) * inner + (inner == 0.5 and 0 or 0.5))
    assert(now[1][3] == first and now[2][3] == total - first and now[3][3] == third and now[4][3] == total - first - third
      and now[2][2] == now[1][2] + first and now[4][2] == now[3][2] + third, what .. ': ' .. vim.inspect(now))
    for index = 1, 4 do
      assert(now[index][1] == even[index][1] and now[index][4] == even[index][4], what .. ' changed a row or a height')
    end
    assert(api.nvim_get_current_buf() == focus, what .. ' moved the focus')
  end
  check({ '->' }, left, 0.7, 0.5, 'shift right from the left tile')
  check({ '->' }, left, 0.7, 0.5, 'the same shift again')
  check({ '-<lt>' }, left, 0.3, 0.5, 'shift left from the left tile')
  check({ '->' }, upper, 0.7, 0.5, 'shift right from the top right tile')
  check({ '-=', '->' }, corner, 0.5, 0.7, 'shift right from the nested right tile')
  check({ '-<lt>' }, lower, 0.5, 0.3, 'shift left from the nested left tile')
  check({ '->' }, upper, 0.7, 0.3, 'shift the outer split with the nested one shifted')
  local path = vim.g.luanphan_global_settings_path
  local saved = vim.fn.readfile(path)
  assert(vim.tbl_contains(saved, 'tile_shift = 70'), 'the shift setting was not written with its default')
  vim.fn.writefile(vim.tbl_map(function(line)
    return (line:gsub('^tile_shift = 70$', 'tile_shift = 60'))
  end, saved), path)
  check({ '-=', '->' }, corner, 0.5, 0.6, 'shift by the configured share')
  vim.fn.writefile(saved, path)
  key('-=')
  assert(vim.deep_equal(frames(), even), 'the key for equal tiles did not undo the shifts')
  vim.cmd.quit()
  assert(vim.wait(3000, function() return #floats() == 4 and api.nvim_get_current_buf() == lower end),
    'closing the fourth pane did not return to the third')
end

key('<leader>ntp')
local other_window = api.nvim_get_current_buf()
assert(#floats() == 2 and tab_row():find('[2 Window 2', 1, true), 'new tab did not show its own shell')
key('gT')
assert(#floats() == 4 and api.nvim_get_current_buf() == lower and tab_row():find('[1 Window 1', 1, true),
  'tab switch did not restore its panes and focus')
for _, lhs in ipairs({ '<Tab>', '<S-Tab>', 'gt', 'gT', '<D-S-h>', '<D-S-l>' }) do
  key(lhs)
  assert(#floats() == 2 and api.nvim_get_current_buf() == other_window, lhs .. ' did not go to the other tab')
  key('gt')
  assert(#floats() == 4 and api.nvim_get_current_buf() == lower, 'gt did not come back to the pane it left')
end
-- Cmd+Shift+H/L and Option+digit switch tabs even while typing in a pane; Tab stays with the terminal program.
do
  local function press(keys) api.nvim_feedkeys(vim.keycode(keys), 'xt', false) end
  -- Types in the pane, then presses the key. The last key only ends a typing that did not end by itself.
  local function while_typing(lhs)
    local mode, stuck
    local timers = {
      vim.defer_fn(function() mode = api.nvim_get_mode().mode api.nvim_input(lhs) end, 50),
      vim.defer_fn(function() stuck = true api.nvim_input('<C-\\><C-n>') end, 600),
    }
    api.nvim_feedkeys('i', 'xt!', false)
    for _, timer in ipairs(timers) do if not timer:is_closing() then timer:close() end end
    assert(mode == 't', 'the pane was not in typing mode')
    return stuck
  end
  assert(not while_typing('<S-D-l>') and api.nvim_get_current_buf() == other_window, 'Cmd+Shift+L while typing did not go to the next tab')
  assert(not while_typing('<S-D-h>') and api.nvim_get_current_buf() == lower, 'Cmd+Shift+H while typing did not go back a tab')
  assert(not while_typing('<M-2>') and api.nvim_get_current_buf() == other_window, 'Option+2 while typing did not select the second tab')
  assert(not while_typing('<M-1>') and api.nvim_get_current_buf() == lower, 'Option+1 while typing did not select the first tab')
  assert(vim.fn.maparg('<Tab>', 't') == '', 'Tab is not left to the program while typing')
  key('<leader>e')
  press('<D-S-l>')
  assert(api.nvim_get_current_buf() == other_window, 'Cmd+Shift+L in the sidebar did not go to the next tab')
  press('<D-S-h>')
  assert(api.nvim_get_current_buf() == lower and #floats() == 4, 'Cmd+Shift+H did not restore the panes of the first tab')
end
-- Option and a number goes to that tab, from a pane and from the sidebar. A number without a tab does nothing.
do
  local function press(keys, buf)
    api.nvim_feedkeys(vim.keycode(keys), 'xt', false)
    assert(api.nvim_get_current_buf() == buf, keys .. ' went to the wrong tab')
  end
  for _, move in ipairs({ { '<M-2>', other_window }, { '<M-2>', other_window }, { '<M-8>', other_window }, { '<M-1>', lower } }) do
    press(unpack(move))
  end
  assert(#floats() == 4, 'Option+1 did not restore the panes of the first tab')
  key('<leader>e')
  press('<M-2>', other_window)
  press('g1', lower)
  assert(vim.fn.maparg('g1', 't') == '', 'g1 is not left to the program while typing')
end
key('<leader>n>')
assert(tab_row():find('1 Window 2.*%[2 Window 1') and api.nvim_get_current_buf() == lower, 'the tab did not move right: ' .. tab_row())
key('<leader>n<lt>')
assert(tab_row():find('%[1 Window 1.*2 Window 2'), 'the tab did not move back: ' .. tab_row())
do
  local input = vim.ui.input
  vim.ui.input = function(opts, callback) callback(opts.default .. ' logs') end
  key('<leader>nr')
  assert(tab_row():find('[1 Window 1 logs', 1, true), 'the tab did not get its new name: ' .. tab_row())
  vim.ui.input = function(_, callback) callback('Window 1') end
  key('<leader>nr')
  -- In the sidebar e names the pane under the cursor.
  key('<leader>e')
  local bar_win = api.nvim_get_current_win()
  local function pane_line() return vim.trim(api.nvim_get_current_line()) end
  vim.ui.input = function(_, callback) callback('worker') end
  key('e')
  assert(pane_line() == 'worker' and api.nvim_get_current_win() == bar_win, 'the pane did not get its name: ' .. pane_line())
  vim.ui.input = function(_, callback) callback('') end
  key('e')
  assert(pane_line() ~= 'worker', 'an empty name did not bring the title back')
  vim.ui.input = input
  key('<leader>e')
  assert(api.nvim_get_current_buf() == lower, 'the sidebar did not give the focus back')
end
-- Each tile's border has its pane's name in the middle, in the border's color.
do
  local function title(buf)
    local now = config(buf)
    local text = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, now.title))
    return text, now.title[#now.title][2], now.title_pos
  end
  local function check(buf, ...)
    assert(vim.deep_equal({ title(buf) }, { ... }), 'the title of a tile: ' .. vim.inspect({ title(buf) }))
  end
  check(lower, '[shell]', 'DiagnosticOk', 'center')
  check(upper, '[shell]', 'FloatBorder', 'center')
  local typing
  vim.defer_fn(function() typing = select(2, title(lower)) api.nvim_input('<C-\\><C-n>') end, 60)
  api.nvim_feedkeys('i', 'xt!', false)
  assert(typing == 'LuanphanTileInputBorder', 'the title while typing: ' .. vim.inspect(typing))
  check(lower, '[shell]', 'DiagnosticOk', 'center')
  local input = vim.ui.input
  key('<leader>e')
  vim.ui.input = function(_, callback) callback(('long '):rep(60)) end
  key('e')
  local text = title(lower)
  assert(text:find('^%[long .*…%]$') and vim.fn.strdisplaywidth(text) <= config(lower).width, 'the long name does not fit: ' .. text)
  vim.ui.input = function(_, callback) callback('') end
  key('e')
  vim.ui.input = input
  key('<leader>e')
  check(lower, '[shell]', 'DiagnosticOk', 'center')
  key('gt')
  check(other_window, '[shell]', 'DiagnosticOk', 'center')
  key('gt')
end
-- The tabs split the row evenly, whichever is selected: each colors its whole part, with its name in
-- the middle.
do
  local function check(count)
    local _, frame, text, blocks = tab_row()
    local part = frame.width / count
    for index, block in ipairs(blocks) do
      local start, stop = vim.fn.strdisplaywidth(text:sub(1, block[1])), vim.fn.strdisplaywidth(text:sub(1, block[1] + #block[2]))
      assert(start == math.floor((index - 1) * part) and stop == math.floor(index * part),
        'tab ' .. index .. ' does not fill its part: ' .. text)
      local left, right = #block[2]:match('^ *'), #block[2]:match(' *$')
      assert(left > 0 and right > 0 and math.abs(left - right) <= 1, 'the name is not in the middle of tab ' .. index .. ': ' .. text)
    end
    assert(#blocks == count and vim.fn.strdisplaywidth(text) == frame.width, 'the row does not show ' .. count .. ' tabs: ' .. text)
  end
  check(2)
  key('gt') check(2)
  key('<leader>ntp') check(3)
  -- A long name is cut to its part, and leaves the others where they are.
  local input = vim.ui.input
  vim.ui.input = function(_, callback) callback(('long '):rep(60)) end
  key('<leader>nr')
  vim.ui.input = input
  check(3)
  assert(select(3, tab_row()):find('…', 1, true), 'the long name was not cut')
  vim.cmd.quit()
  assert(vim.wait(3000, function() return tab_row():find('%[2 Window 2') and not tab_row():find('long', 1, true) end), 'the third tab did not close')
  check(2)
  vim.cmd.normal('1gt')
  assert(api.nvim_get_current_buf() == lower, 'the first tab lost its pane')
end
-- A click on the row of tabs selects the tab under the mouse, and leaves the focus in the panes.
do
  local _, frame, text = tab_row()
  local col = frame.col + assert(text:find('Window 2', 1, true))
  vim.cmd.redraw() -- Neovim finds the window under the mouse on the drawn screen.
  vim.defer_fn(function() api.nvim_input_mouse('left', 'press', '', 0, frame.row, col) end, 20)
  vim.defer_fn(function() api.nvim_input_mouse('left', 'release', '', 0, frame.row, col) end, 60)
  vim.defer_fn(function() api.nvim_input('<Esc>') end, 120)
  api.nvim_feedkeys('i', 'xt!', false)
  assert(vim.wait(1000, function() return api.nvim_get_current_buf() == other_window end), 'a click on a tab did not select it')
  key('gt')
  assert(api.nvim_get_current_buf() == lower)
end
key('<leader>e')
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. 'ww'), 'xt', false)
local prompt = api.nvim_get_current_buf()
local picker = assert(require('telescope.actions.state').get_current_picker(prompt), 'terminal window picker did not open')
assert(vim.wait(3000, function() return picker.manager and picker.manager:num_results() == 2 end, 20),
  'window picker did not show one entry per terminal window')
assert(vim.startswith(picker:get_selection().ordinal, 'Window 2'), 'window picker did not prioritize the most recent alternative')
local prompt_frame = api.nvim_win_get_config(0)
assert(picker.layout_strategy == 'center' and prompt_frame.width <= 96
  and math.abs(prompt_frame.col * 2 + prompt_frame.width - vim.o.columns) <= 4
  and api.nvim_win_get_height(picker.results_win) <= 16, 'window picker is not compact and centered')
require('telescope.actions').select_default(prompt)
assert(vim.wait(3000, function() return #floats() == 2 and api.nvim_get_current_buf() == other_window end, 20),
  'window picker did not select the second window')
key('<leader>np')
local new_pane = api.nvim_get_current_buf()
assert(new_pane ~= other_window and #floats() == 3 and tab_row():find('[2 Window 2', 1, true)
  and not tab_row():find('Window 3', 1, true), 'new terminal pane opened a tab')
vim.cmd.quit()
assert(vim.wait(3000, function()
  return not api.nvim_buf_is_valid(new_pane) and api.nvim_get_current_buf() == other_window
end), 'direct quit did not close the shell and return to its neighbor')
key('<leader>t')
assert(#floats() == 0 and header() == nil and tab_row() == '', 'toggle left part of the panel open')
for _, buf in ipairs({ left, upper, lower, other_window }) do
  assert(vim.fn.jobwait({ vim.b[buf].terminal_job_id }, 0)[1] == -1, 'toggle stopped a shell')
end
key('<leader>t')
assert(#floats() == 2 and api.nvim_get_current_buf() == other_window, 'toggle lost the active window')
local other_cwd = root .. '/other'
vim.fn.mkdir(other_cwd, 'p')
vim.cmd.cd(other_cwd)
assert(#floats() == 0, 'workspace switch left part of the panel open')
key('<leader>t')
assert(api.nvim_get_current_buf() == other_window and vim.b[other_window].luanphan_terminal_reference_cwd == root,
  'floating windows lost their original shell across workspaces')

api.nvim_feedkeys(vim.keycode(':q<CR>'), 'xt', false)
assert(vim.wait(3000, function() return not api.nvim_buf_is_valid(other_window) and #floats() == 4 end),
  'last pane exit did not remove its window')
assert(api.nvim_get_current_buf() == lower and not tab_row():find('Window 2', 1, true), 'window exit lost the previous pane')
vim.fn.chansend(vim.b[left].terminal_job_id, 'exit\n')
assert(vim.wait(3000, function() return not api.nvim_buf_is_valid(left) and #floats() == 3 end),
  'pane exit did not reflow its window')
local file = vim.fn.getcwd() .. '/example.txt'
vim.fn.writefile({ 'first', 'second' }, file)
assert(require('luanphan.terminal_references').open(file, 2, 3), 'shell could not open the editor tile')
assert(#floats() == 4 and api.nvim_buf_get_name(0) == file, 'shell opened the file outside its panel')
key('<leader>o')
assert(#floats() == 0 and api.nvim_buf_get_name(0) == file, 'shell editor tile did not open in the main editor')
key('<leader>t')
assert(#floats() > 0 and vim.bo.buftype == 'terminal', 'panel did not come back')
key('<leader>o')
assert(#floats() == 0 and api.nvim_buf_get_name(0) == file, 'leader-o on a shell did not focus the editor')
assert(vim.fn.jobwait({ vim.b[lower].terminal_job_id }, 0)[1] == -1, 'leader-o on a shell stopped it')
-- In the editor, <leader>o goes back to the panel it left, the file in the panel's editor tile.
local main = api.nvim_get_current_win()
api.nvim_win_set_cursor(main, { 2, 1 })
key('<leader>o')
assert(#floats() > 0 and api.nvim_get_current_win() ~= main and vim.bo.buftype == '' and api.nvim_buf_get_name(0) == file,
  'leader-o in the editor did not bring the file to the panel: floats ' .. #floats() .. ', name ' .. api.nvim_buf_get_name(0))
assert(api.nvim_win_get_cursor(0)[1] == 2, 'the editor tile lost the cursor line')
assert(vim.fn.jobwait({ vim.b[lower].terminal_job_id }, 0)[1] == -1, 'leader-o from the editor stopped a shell')
key('<leader>o')
assert(#floats() == 0 and api.nvim_get_current_win() == main and api.nvim_buf_get_name(0) == file,
  'leader-o on the editor tile did not go back to the editor')
key('<leader>t')
local shown = #floats()
key('<leader>nb')
assert(api.nvim_get_current_win() ~= main and vim.bo.buftype == '' and api.nvim_buf_get_name(0) == '',
  'leader-nb on a shell did not open an empty buffer in a tile: floats ' .. shown .. ' -> ' .. #floats()
    .. ', buftype ' .. vim.bo.buftype .. ', name ' .. api.nvim_buf_get_name(0) .. ', main ' .. tostring(api.nvim_get_current_win() == main))
shown = #floats()
assert(api.nvim_buf_get_name(api.nvim_win_get_buf(main)) == file, 'leader-nb on a shell replaced the editor buffer')
local first = api.nvim_get_current_buf()
key('<leader>nb')
assert(#floats() == shown and api.nvim_get_current_buf() ~= first and api.nvim_buf_get_name(0) == '',
  'leader-nb on the tile did not put a new buffer in it')
key('<leader>o')
key('<leader>nb')
assert(#floats() == 0 and api.nvim_get_current_win() == main and api.nvim_buf_get_name(0) == '',
  'leader-nb in the editor did not open an empty buffer there')
key('<leader>t')
local shell_win, shell = api.nvim_get_current_win(), api.nvim_get_current_buf()
assert(vim.bo[shell].buftype == 'terminal', 'panel did not focus a shell')
vim.cmd.edit(vim.fn.fnameescape(file))
assert(vim.wait(3000, function()
  return api.nvim_win_get_buf(shell_win) == shell and api.nvim_get_current_win() ~= shell_win
    and api.nvim_win_get_config(0).relative ~= '' and api.nvim_buf_get_name(0) == file
end), 'a file opened over a shell did not move to the editor tile')
assert(vim.fn.jobwait({ vim.b[shell].terminal_job_id }, 0)[1] == -1, 'a file opened over a shell stopped it')
assert(vim.wo[main].number and not vim.wo[shell_win].number and vim.wo[shell_win].signcolumn == 'no',
  'a file opened over a shell left the shell window with editor options')
local main_buf = api.nvim_win_get_buf(main)
api.nvim_win_set_buf(main, vim.fn.bufnr(file))
assert(vim.wo[main].number and vim.wo[main].signcolumn ~= 'no', 'the file took the shell window\'s options to the editor')
api.nvim_win_set_buf(main, main_buf)
local other = vim.fn.getcwd() .. '/other.txt'
vim.fn.writefile({ 'other' }, other)
local tile_win = api.nvim_get_current_win()
vim.cmd.edit(vim.fn.fnameescape(other))
vim.wait(200)
assert(api.nvim_get_current_win() == tile_win and api.nvim_buf_get_name(0) == other, 'a file opened on the tile did not replace its file')
assert(vim.wo[tile_win].number and vim.wo[tile_win].signcolumn == vim.wo[main].signcolumn,
  'a file new to the tile did not get the editor options')
-- Leaving Neovim from a shell, refused for an unsaved file, keeps the shell.
vim.bo.modified = true
api.nvim_set_current_win(shell_win)
assert(not pcall(vim.cmd, 'qall'), 'Neovim left with an unsaved file')
vim.wait(300)
assert(api.nvim_buf_is_valid(shell) and api.nvim_win_get_buf(shell_win) == shell
  and vim.fn.jobwait({ vim.b[shell].terminal_job_id }, 0)[1] == -1, 'a refused quit-all closed the shell it was asked from')
vim.bo[vim.fn.bufnr(other)].modified = false
-- The same with the unsaved file in no window: Neovim shows it in the shell's window to ask
-- about it. The shell keeps running.
local hidden = vim.fn.bufadd(vim.fn.getcwd() .. '/hidden.txt')
vim.fn.bufload(hidden)
api.nvim_buf_set_lines(hidden, 0, -1, false, { 'unsaved' })
assert(#vim.fn.win_findbuf(hidden) == 0, 'the unsaved file is in a window')
api.nvim_set_current_win(shell_win)
assert(not pcall(vim.cmd, 'qall'), 'Neovim left with an unsaved hidden file')
vim.wait(300)
assert(api.nvim_buf_is_valid(shell) and vim.fn.jobwait({ vim.b[shell].terminal_job_id }, 0)[1] == -1,
  'a quit-all refused for a hidden unsaved file closed the shell it was asked from')
vim.bo[hidden].modified = false
]=], "\n", { plain = true }))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_agent_keybindings_config()
  local root = temp_root .. "/keybindings-config"
  vim.fn.mkdir(root, "p")
  local script = root .. "/run.lua"
  write(script, vim.split(([=[
local api = vim.api
local root = ]=] .. string.format("%q", root) .. [=[

vim.o.columns = 160
vim.o.lines = 40
vim.o.shell = '/bin/sh'
vim.env.ENV = nil
vim.g.luanphan_global_settings_path = root .. '/settings.toml'
vim.g.luanphan_keybindings_path = root .. '/keybindings.toml'
vim.fn.writefile({ '[terminal.float]', 'backend = "shell"' }, vim.g.luanphan_global_settings_path)
require('lazy').load({ plugins = { 'luanphan-floating-terminal' } })

local kb = require('luanphan.keybindings')
local defaults = kb.read().view_container_navigation
assert(defaults.cycle_tab == '<Tab>' and defaults.cycle_tab_prev == '<S-Tab>', 'default cycle_tab missing')
assert(defaults.cycle_pane == nil and defaults.cycle_pane_prev == nil, 'cycle_pane should be commented out by default')
assert(defaults.focus_pane_left == '<C-h>' and defaults.focus_pane_right == '<C-l>', 'default focus_pane keys missing')
local raw = table.concat(vim.fn.readfile(vim.g.luanphan_keybindings_path), '\n')
assert(raw:find('# cycle_pane = "<Tab>"', 1, true), 'default file did not include commented cycle_pane')

local function key(lhs)
  local map = vim.fn.maparg(lhs, 'n', false, true)
  assert(type(map) == 'table' and map.callback, 'missing normal mapping for ' .. lhs)
  map.callback()
end

-- <leader>sk opens the key bindings editor popup.
local sk = vim.fn.maparg('<leader>sk', 'n', false, true)
assert(type(sk) == 'table' and sk.callback, 'missing <leader>sk mapping')
sk.callback()
assert(vim.uv.fs_realpath(api.nvim_buf_get_name(0)) == vim.uv.fs_realpath(vim.g.luanphan_keybindings_path),
  '<leader>sk did not open keybindings.toml')
key('q')

-- Open floating shell panel with 2 panes on tab 1 and 1 pane on tab 2.
key('<leader>t')
local pane_a = api.nvim_get_current_buf()
key('<leader>np')
local pane_b = api.nvim_get_current_buf()
assert(pane_b ~= pane_a)
key('<leader>ntp')
local pane_c = api.nvim_get_current_buf()
assert(pane_c ~= pane_b)

-- Default: <Tab> cycles tabs, <C-h> moves between tiles.
key('<Tab>')
assert(api.nvim_get_current_buf() == pane_b, 'default <Tab> did not return to tab 1')
key('<Tab>')
assert(api.nvim_get_current_buf() == pane_c, 'default <Tab> did not cycle to tab 2')
key('<S-Tab>')
assert(api.nvim_get_current_buf() == pane_b, 'default <S-Tab> did not cycle back to tab 1')
key('<C-h>')
assert(api.nvim_get_current_buf() == pane_a, 'default <C-h> did not focus left tile')
key('<C-l>')
assert(api.nvim_get_current_buf() == pane_b, 'default <C-l> did not focus right tile')

-- Live rebind via saving keybindings.toml: comment out cycle_tab, enable cycle_pane, rebind focus_pane_left/right.
local updated = {
  '[view_container_navigation]',
  '# cycle_tab = "<Tab>"',
  '# cycle_tab_prev = "<S-Tab>"',
  'cycle_pane = "<Tab>"',
  'cycle_pane_prev = "<S-Tab>"',
  'next_tab = "gt"',
  'prev_tab = "gT"',
  'focus_pane_left = "<M-h>"',
  'focus_pane_down = "<C-j>"',
  'focus_pane_up = "<C-k>"',
  'focus_pane_right = "<M-l>"',
  'move_pane_left = "<C-S-h>"',
  'move_pane_down = "<C-S-j>"',
  'move_pane_up = "<C-S-k>"',
  'move_pane_right = "<C-S-l>"',
}
local kb_buf = vim.fn.bufadd(vim.g.luanphan_keybindings_path)
vim.fn.bufload(kb_buf)
api.nvim_buf_set_lines(kb_buf, 0, -1, false, updated)
api.nvim_buf_call(kb_buf, function() vim.cmd('silent write') end)

-- ensure_config must not re-add commented-out cycle_tab.
kb.ensure_config()
local reread = kb.read().view_container_navigation
assert(reread.cycle_tab == nil and reread.cycle_pane == '<Tab>', 'commented cycle_tab was re-added or cycle_pane not read')
-- Commenting out optional cycle_tab must not drop independent next_tab / next_tab_insert editor-tile maps.
local global_gt = vim.fn.maparg('gt', 'n', false, true)
assert(type(global_gt) == 'table' and type(global_gt.callback) == 'function', 'global gt mapping was dropped when cycle_tab was nil')
local global_insert_next = vim.fn.maparg('<D-S-l>', 'n', false, true)
assert(type(global_insert_next) == 'table' and type(global_insert_next.callback) == 'function', 'global <D-S-l> mapping was dropped when cycle_tab was nil')

-- Already-open panes rebind live: <Tab> cycles panes inside tab 1, <M-h>/<M-l> focus tiles & sidebar.
key('<Tab>')
assert(api.nvim_get_current_buf() == pane_a, 'live-rebound <Tab> did not cycle to left pane')
key('<Tab>')
assert(api.nvim_get_current_buf() == pane_b, 'live-rebound <Tab> did not wrap back to right pane')
assert(vim.fn.maparg('<C-h>', 'n', false, true).buffer ~= 1, 'old buffer-local <C-h> was not cleared on rebind')
key('<M-h>')
assert(api.nvim_get_current_buf() == pane_a, 'live-rebound <M-h> did not focus left tile')
key('<M-h>')
assert(vim.bo.filetype == 'window-bar', 'live-rebound <M-h> did not focus sidebar')
key('<M-l>')
assert(api.nvim_get_current_buf() == pane_a, 'live-rebound <M-l> in sidebar did not return to pane')
key('gt')
assert(api.nvim_get_current_buf() == pane_c, 'gt did not still switch tabs after rebinding <Tab>')
]=]), "\n", { plain = true }))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_delayed_paste_never_redirects_to_another_terminal()
  local terminal_session = require("luanphan.view_container.terminal_session")
  local terminal_pane = require("luanphan.view_container.terminal")
  local orig_running, orig_send = terminal_pane.running, terminal_pane.send

  local buf_target = vim.api.nvim_create_buf(false, true)
  local buf_other = vim.api.nvim_create_buf(false, true)
  local sent = {}
  terminal_pane.running = function(buf) return buf == buf_other end
  terminal_pane.send = function(buf, data)
    sent[#sent + 1] = { buf = buf, data = data }
    return true
  end

  local ok, err = xpcall(function()
    local api = terminal_session.create({
      backend = { running = function() return false end },
      notify = function() end,
      defaults = { cmd = "sh" },
      augroup = "TestDelayedPaste",
      panel = "test",
      name = "test",
      hint_open = "<leader>a",
      container = {},
      cwd = function() return temp_root end,
      current = function() return buf_other end,
      on_show = function() end,
      mark_used = function() end,
      on_close = function() end,
      metadata = function() return {} end,
      on_adopt = function() end,
    })

    local done_result
    api.paste("do-not-redirect", buf_target, nil, function(res) done_result = res end)
    assert_true(vim.wait(1500, function() return done_result ~= nil end, 20), "delayed paste never finished")
    assert_true(done_result == false, "delayed paste reported success for dead target")
    assert_true(#sent == 0, "delayed paste redirected payload to another terminal: " .. vim.inspect(sent))
  end, debug.traceback)

  terminal_pane.running, terminal_pane.send = orig_running, orig_send
  pcall(vim.api.nvim_buf_delete, buf_target, { force = true })
  pcall(vim.api.nvim_buf_delete, buf_other, { force = true })
  assert_true(ok, tostring(err))
end

local function test_pane_state_forget_during_pending_write_survives_shutdown()
  local pane_state = require("luanphan.view_container.pane_state")
  local uv = vim.uv
  local dir = temp_root .. "/pane-state-forget-shutdown"
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/session-1.json"
  local orig_open = uv.fs_open
  local held_open
  uv.fs_open = function(p, flags, mode, cb)
    if type(cb) == "function" and p:sub(1, #path) == path then
      held_open = function() orig_open(p, flags, mode, cb) end
      return
    end
    return orig_open(p, flags, mode, cb)
  end

  local ok, err = xpcall(function()
    local snapshot = function()
      return path, { thread_id = "session-1", path = dir, agent_label = "example", last_used = 10 }
    end
    -- Start an async write via defer + timer flush.
    pane_state.defer({}, snapshot)
    assert_true(vim.wait(1000, function() return held_open ~= nil end, 10), "async write did not start")
    -- Dismiss the session while the async write is in flight (before renaming).
    pane_state.forget(path)
    -- Release the held fs_open just before VimLeavePre, and also test VimLeavePre while still held.
    held_open()
    held_open = nil
    vim.api.nvim_exec_autocmds("VimLeavePre", { group = "LuanphanViewPaneState" })
    vim.wait(50)
    assert_true(uv.fs_stat(path) == nil, "dismissed session was resurrected on VimLeavePre")
  end, debug.traceback)

  uv.fs_open = orig_open
  if held_open then pcall(held_open) end
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

local function test_tmux_backend_restore_retries_after_transient_failure()
  local tmux_managed = require("luanphan.view_container.tmux.managed")
  local dir = temp_root .. "/tmux-restore-retry"
  vim.fn.mkdir(dir, "p")
  local counter_file = dir .. "/calls"
  local fake_tmux = dir .. "/fake-tmux"
  local meta = vim.json.encode({ cwd = dir, workspace = dir, agent = "claude", label = "claude" })
  write(fake_tmux, {
    "#!/bin/sh",
    'n=0; [ -f "' .. counter_file .. '" ] && n=$(cat "' .. counter_file .. '")',
    'n=$((n + 1)); printf "%s" "$n" > "' .. counter_file .. '"',
    'if [ "$n" -eq 1 ]; then exit 1; fi',
    "printf '$1\\tws\\t@1\\t%%1\\t120\\t40\\t%s\\t1\\n' " .. vim.fn.shellescape(meta),
  })
  vim.fn.setfperm(fake_tmux, "rwxr-xr-x")

  local orig_tmux = vim.env.LUANPHAN_TMUX_BIN
  local orig_path = vim.env.PATH
  vim.env.PATH = dir .. ":" .. (orig_path or "")
  -- Point tmux client to our fake binary via PATH (`tmux` symlink).
  local tmux_link = dir .. "/tmux"
  vim.uv.fs_symlink(fake_tmux, tmux_link)
  local ok, err = xpcall(function()
    local backend = tmux_managed.create({
      augroup = "TestTmuxRestoreRetry",
      panel = "test",
      metadata = "@luanphan-test",
      server = function() return { socket = dir .. "/sock" } end,
    })
    local adopted = {}
    backend.restore(function(record) adopted[#adopted + 1] = record end)
    assert_true(#adopted == 0, "transient failure should not adopt panes")
    backend.restore(function(record) adopted[#adopted + 1] = record end)
    assert_true(#adopted == 1 and adopted[1].id == "%1",
      "backend.restore did not retry after transient failure: " .. vim.inspect(adopted))
  end, debug.traceback)
  vim.env.PATH = orig_path
  vim.env.LUANPHAN_TMUX_BIN = orig_tmux
  vim.fn.delete(dir, "rf")
  assert_true(ok, tostring(err))
end

local function test_sidebar_performance_with_1000_saved_sessions()
  local pane_state = require("luanphan.view_container.pane_state")
  local window_bar = require("luanphan.view_container.window_bar")
  local dir = temp_root .. "/saved-1000"
  vim.fn.mkdir(dir, "p")
  for i = 1, 1000 do
    local fd = assert(vim.uv.fs_open(("%s/s%04d.json"):format(dir, i), "w", 420))
    vim.uv.fs_write(fd, ('{"thread_id":"s%04d","path":"/tmp/ws-%d","agent_label":"agent","last_used":%d}\n'):format(i, i % 20, i), -1)
    vim.uv.fs_close(fd)
  end
  vim.wait(30, function() return false end)

  -- Prime cache.
  local initial = pane_state.list(dir, function() return true end)
  assert_true(vim.tbl_count(initial) == 1000, "expected 1000 saved sessions")

  -- Warm reads must stay O(1) stat calls and sub-5ms median.
  local orig_stat, stat_calls = vim.uv.fs_stat, 0
  vim.uv.fs_stat = function(...) stat_calls = stat_calls + 1; return orig_stat(...) end
  local samples = {}
  local ok, err = xpcall(function()
    for _ = 1, 20 do
      local t0 = vim.uv.hrtime()
      local listed = pane_state.list(dir, function() return true end)
      samples[#samples + 1] = (vim.uv.hrtime() - t0) / 1e6
      assert_true(listed.s1000 ~= nil, "missing s1000")
    end
  end, debug.traceback)
  vim.uv.fs_stat = orig_stat
  assert_true(ok, tostring(err))
  table.sort(samples)
  local median_ms = samples[math.ceil(#samples / 2)]
  assert_true(stat_calls == 20, "expected 1 stat per warm list (20 total), got " .. tostring(stat_calls))
  assert_true(median_ms < 5, ("warm pane_state.list(1000) too slow: %.2f ms"):format(median_ms))

  -- Hidden window_bar:raise() with 1,000 groups must do zero group rebuilds.
  local buf = vim.api.nvim_create_buf(false, true)
  local groups_calls = 0
  local bar = window_bar.create({
    filetype = "test-bar-1000",
    group_id = function(b) return b == buf and "g0500" or nil end,
    groups = function() groups_calls = groups_calls + 1; return {} end,
    active = function() return buf end,
    activate = function() end,
  })
  bar.order = {}
  for i = 1, 1000 do bar.order[i] = ("g%04d"):format(i) end
  local t0 = vim.uv.hrtime()
  for _ = 1, 50 do bar:raise(buf) end
  local raise_ms = (vim.uv.hrtime() - t0) / 1e6
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  vim.fn.delete(dir, "rf")
  assert_true(groups_calls == 0, "hidden raise rebuilt groups: " .. tostring(groups_calls))
  assert_true(bar.order[1] == "g0500", "raise did not move group to front")
  assert_true(raise_ms < 20, ("50 hidden raises over 1000 groups too slow: %.2f ms"):format(raise_ms))
end

return {
  test_agent_view_container = test_agent_view_container,
  test_tiled_agent_workspace_picker = test_tiled_agent_workspace_picker,
  test_floating_terminal_windows = test_floating_terminal_windows,
  test_agent_keybindings_config = test_agent_keybindings_config,
  test_delayed_paste_never_redirects_to_another_terminal = test_delayed_paste_never_redirects_to_another_terminal,
  test_pane_state_forget_during_pending_write_survives_shutdown = test_pane_state_forget_during_pending_write_survives_shutdown,
  test_tmux_backend_restore_retries_after_transient_failure = test_tmux_backend_restore_retries_after_transient_failure,
  test_sidebar_performance_with_1000_saved_sessions = test_sidebar_performance_with_1000_saved_sessions,
}
