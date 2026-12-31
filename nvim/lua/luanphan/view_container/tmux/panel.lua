local M = {}
local api = vim.api
local tmux_client = require("luanphan.view_container.tmux.client")
local pty = require("luanphan.view_container.tmux.pane")
local connection = require("luanphan.view_container.tmux.connection")
local pane_order = require("luanphan.view_container.pane_order")
local terminal_pane = require("luanphan.view_container.terminal")
local pane_status = require("luanphan.view_container.pane_status")
local model = require("luanphan.view_container.tmux.windows")
local views = require("luanphan.view_container")
local editor = require("luanphan.view_container.editor")
local settings = require("luanphan.global_settings")

function M.create(opts)
  local panel = {}
  local tmux = tmux_client.new(opts.server)
  -- The sidebar lists the server's sessions, each { id, title, client, windows, current, window_order }.
  -- Each has a connection of its own (`client`): tmux sends a connection the output of one session. Its
  -- windows are its tabs, in the order the user gave them (`window_order`); `current` is the one it shows.
  -- `session` is the session on screen, and `client` its connection.
  local sessions, panes = {}, {}
  local client, session, previous_session
  local current, bar, tiles
  local rendering, refresh_queued, refresh_pending, refresh_again
  local session_epoch = 0
  -- Hidden keeps the connection, panes and buffers; showing again only lays them out.
  local shown = false
  local creating, focus_on_render, selection, closing_pane
  local focus_sidebar

  local refresh, render, open, show_session
  local events = api.nvim_create_augroup("LuanphanTmuxTerminal", { clear = true })

  local function valid(win)
    return win and api.nvim_win_is_valid(win)
  end

  local function geometry()
    return views.layout(settings.section(opts.settings), { tabs = true })
  end

  local function run(args, after, failed)
    if not client then return end
    local connection, epoch = client, session_epoch
    connection:request(args, function(ok, lines)
      if client ~= connection or session_epoch ~= epoch then return end
      if ok then
        if after then after(lines) end
      else
        if failed then failed() end
        vim.notify("tmux " .. args[1] .. ": " .. table.concat(lines, " "), vim.log.levels.ERROR)
      end
    end)
  end

  local function batch(commands, callback)
    if #commands == 0 then
      if callback then callback(true) end
      return
    end
    local connection, epoch = client, session_epoch
    connection:request_batch(commands, function(replies)
      if client ~= connection or session_epoch ~= epoch then return end
      local ok = true
      for index, reply in ipairs(replies) do
        if not reply.ok then
          ok = false
          vim.notify("tmux " .. commands[index][1] .. ": " .. table.concat(reply.lines, " "), vim.log.levels.ERROR)
        end
      end
      if callback then callback(ok) end
    end)
  end

  local function active_window()
    local buf = current and current.active and current.active.bufnr
    local win = buf and vim.fn.bufwinid(buf)
    return win and win ~= -1 and win or tiles:anchor()
  end

  local function should_focus(force)
    local win = api.nvim_get_current_win()
    local anchor = tiles:anchor()
    return force or not anchor or win == anchor
      or (views.group_anchor(win) == anchor and win ~= editor.window(anchor) and win ~= bar.win)
  end

  local function focus_visible(pane, force)
    if pane.group ~= current or not tiles:visible_window(current, pane.bufnr) then return false end
    current.active.data.active = false
    current.active, pane.data.active = pane, true
    return tiles:focus_tile(current, pane, should_focus(force))
  end

  local function select_commands(pane)
    local commands = {}
    if pane.group.active ~= pane then
      commands[#commands + 1] = model.write(pane.group.active, { active = false })
      commands[#commands + 1] = model.write(pane, { active = true })
    end
    commands[#commands + 1] = { "select-window", "-t", pane.session.id .. ":" .. pane.window }
    return commands
  end

  local function activate(pane, view_mode)
    if not client or not pane then return false end
    if pane.session ~= session then return show_session(pane.session, pane) end
    local focus = not view_mode or editor.window(tiles:anchor()) == api.nvim_get_current_win()
    local visible = pane.group == current and tiles:visible_window(current, pane.bufnr)
    if visible and not selection and current.active == pane then return focus_visible(pane, focus) end
    local target = { id = pane.id, focus = focus, visible = visible, window = pane.window }
    selection = target
    batch(select_commands(pane), function(ok)
      if selection ~= target then return end
      if ok and target.visible and focus_visible(pane, target.focus) then
        selection = nil
        return
      end
      if ok then target.done = true else selection = nil end
      refresh()
    end)
    return true
  end

  local function focus_new_pane()
    focus_on_render = true
    refresh()
  end

  local function new_window()
    if session then run({ "new-window", "-t", session.id .. ":", "-c", vim.fn.getcwd() }, focus_new_pane) end
  end

  local function new_pane()
    if not current or not current.active or creating then return end
    local group, active = current, current.active
    return tiles:open_tile(group, function(place)
      local function done()
        creating = false
        focus_new_pane()
      end
      creating = true
      local command = { "new-window", "-P", "-F", "#{pane_id}", "-t", session.id .. ":", "-c", "#{pane_current_path}" }
      if group.named then vim.list_extend(command, { "-n", group.title }) end
      run(command, function(lines)
        local pane = { id = lines[1], data = vim.tbl_extend("force", active.data, { name = "" }) }
        local commands = {}
        pane_order.assign(place(pane), function(item, index)
          commands[#commands + 1] = model.write(item, { pane_order = index, active = item == pane })
        end)
        batch(commands, done)
      end, done)
    end)
  end

  -- A session named after the current folder, unless the user types another name.
  local function new_session()
    local taken = {}
    for _, item in ipairs(tmux:sessions()) do taken[item.title] = true end
    -- tmux writes "_" for these two.
    local folder = vim.fs.basename(vim.fn.getcwd()):gsub("[.:]", "_")
    local default, number = folder, 1
    while taken[default] do
      number = number + 1
      default = folder .. "-" .. number
    end
    vim.ui.input({ prompt = "New session: ", default = default }, function(value)
      local name = vim.trim(value or "")
      if name == "" or name:find("%c") then return end
      local body = geometry().body
      local created, reason = tmux:new_session(name, body.width, body.height)
      if not created then return vim.notify(reason, vim.log.levels.ERROR) end
      created.windows = {}
      if client then show_session(created) else open(created) end
    end)
  end

  local function cycle_session(step)
    if not session or #sessions < 2 then return end
    local groups = bar:groups()
    local index = vim.iter(groups):enumerate():find(function(_, group) return group.session == session end)
    if index then show_session(groups[(index - 1 + step) % #groups + 1].session, nil, true) end
  end

  local function can_paint(pane)
    return pane.client ~= nil and pane.client == pane.session.client and panes[pane.id] == pane
      and pty.is_visible(pane) and not pane.resizing
  end

  local function repaint(pane)
    if not pane.ready or pane.rebuild or pane.resync then pty.paint(pane, can_paint) end
  end

  local function new_keys()
    return {
      { "<leader>np", function() new_pane() end, "New terminal pane" },
      { "<leader>fn", function() new_pane() end, "New terminal pane" },
      { "<leader>ntp", new_window, "New tab with a terminal" },
      { "<leader>nw", new_session, "New tmux session" },
    }
  end

  local function navigate(win, direction)
    views.navigate(win, direction, function(neighbor)
      local id = vim.b[api.nvim_win_get_buf(neighbor)].luanphan_tmux_pane
      if id then activate(panes[id]) end
    end, bar, function(step)
      return current and tiles:navigate_tabs(step, #current.items, true)
    end)
  end

  local function prepare_quit(pane)
    if not client or not pane or panes[pane.id] ~= pane then return end
    if closing_pane == pane then return function() end end
    closing_pane = pane
    return function()
      if closing_pane ~= pane then return end
      local next_pane = tiles:replacement(pane.group, pane.bufnr)
      local commands = { { "kill-pane", "-t", pane.id } }
      if next_pane then
        commands[#commands + 1] = model.write(next_pane, { active = true })
        commands[#commands + 1] = { "select-window", "-t", next_pane.session.id .. ":" .. next_pane.window }
      end
      if selection and selection.id == pane.id then selection = nil end
      batch(commands, function(ok)
        if closing_pane == pane then closing_pane = nil end
        if ok then focus_on_render = true end
        refresh()
      end)
    end
  end

  local process = {
    stop = function(buf)
      local close = prepare_quit(pty.for_buffer(buf))
      if not close then return false end
      close()
      return true
    end,
  }

  -- A pane's status is on the pane, not on its buffer: a pane has no buffer until its window is
  -- shown. It is also kept in tmux (a pane option), for the next Neovim.
  local status_option = "@luanphan-status"
  local function set_status(pane, status, kept)
    if not status or pane.status == status then return end
    pane.status = status
    bar:status_changed()
    if client and not kept then
      client:request({ "set-option", "-p", "-t", pane.id, status_option, status }, function() end)
    end
  end

  -- What a pane's shell said about its commands, in a terminal request.
  local function command_mark(pane, sequence)
    local status = pane_status.from_shell(sequence)
    if status then vim.schedule(function() set_status(pane, status) end) end
  end

  -- For panes that said nothing yet to this Neovim: the marks of a command that started before
  -- it connected are gone. How the last command ended is what tmux kept. Whether one runs right
  -- now is not taken from there, it may have ended since with no Neovim to see how: one runs
  -- while the pane's shell is not in its terminal's foreground (ps marks the foreground "+").
  local function restore_statuses(target)
    local connection = target.client
    local format = "#{pane_id}\t#{pane_pid}\t#{" .. status_option .. "}"
    connection:request({ "list-panes", "-s", "-t", target.id, "-F", format }, function(ok, lines)
      if not ok or target.client ~= connection then return end
      local shells, pids, kept = {}, {}, {}
      for _, line in ipairs(lines) do
        local id, pid, status = line:match("^(%%%d+)\t(%d+)\t(%a*)$")
        if id then shells[pid], pids[#pids + 1], kept[id] = id, pid, status end
      end
      if #pids == 0 then return end
      vim.system({ "ps", "-o", "pid=,stat=", "-p", table.concat(pids, ",") }, { text = true }, vim.schedule_wrap(function(result)
        if target.client ~= connection then return end
        for pid, stat in (result.stdout or ""):gmatch("(%d+)%s+(%S+)") do
          local id = shells[pid]
          local pane, status = panes[id], "working"
          if stat:find("+", 1, true) then status = (kept[id] == "done" or kept[id] == "error") and kept[id] or nil end
          if pane and pane.status == nil then set_status(pane, status, true) end
        end
      end))
    end)
  end

  local function prepare_buffer(pane)
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.b[buf].luanphan_persist_term = true
    vim.b[buf].luanphan_floating_terminal = true
    vim.b[buf].luanphan_tmux_pane = pane.id
    pane.bufnr, pane.repaint, pane.process = buf, repaint, process
    terminal_pane.set_reference_cwd(buf, pane.cwd)
    tiles:bind_terminal(buf)
    terminal_pane.bind_quit(buf, events, function() return prepare_quit(pane) end)
  end

  local function pane_position(item)
    return item.data.pane_order
  end

  local function reorder_panes(items)
    local commands = {}
    pane_order.assign(items, function(item, index)
      commands[#commands + 1] = model.write(item, { pane_order = index })
    end, pane_position)
    if #commands == 0 then render() else batch(commands, refresh) end
  end

  local function prepare_pane(item)
    local pane, win = item.tab, item.win
    if pane.view_win ~= win then
      terminal_pane.configure_window(win, "NormalFloat:Normal,WinBar:Normal,WinBarNC:Comment,TabLineFill:Normal")
    end
    if not pane.term then
      pane.client = pane.session.client
      pane.restore_primary = true
      pty.open(pane)
      terminal_pane.configure_buffer(pane.bufnr)
    end
  end

  local topology_events = {
    ["layout-change"] = true, ["window-add"] = true, ["window-close"] = true, ["window-renamed"] = true,
    ["window-pane-changed"] = true, ["session-window-changed"] = true,
    ["sessions-changed"] = true, ["session-renamed"] = true,
  }

  -- A pane that has a terminal gets its output from another connection: it is painted again from tmux.
  local function move_pane(pane, target)
    pane.client, pane.ready, pane.rebuild, pane.capturing, pane.resizing = target.client, false, true, nil, nil
  end

  -- A session that is not on screen stays connected too: its panes keep their output and their status.
  local function connect(target)
    local own
    own = connection.attach(tmux, target, {
      flags = "ignore-size,pause-after=5",
      ready = function()
        if target == session then
          previous_session = target.id
          own:request(tmux_client.save_last_session(target.id), function() end)
        end
        refresh()
      end,
      pane = function(id)
        local pane = panes[id]
        return pane and pane.session == target and pane or nil
      end,
      can_paint = can_paint,
      event = function(event, payload)
        if event == "session-window-changed" then
          local window = payload:match("^%$%d+ (@%d+)")
          local active_window = target.current and target.current.active and target.current.active.window
          if (target == session and selection and selection.visible and window == selection.window)
            or (active_window and window == active_window) then return end
        end
        if topology_events[event] then refresh() end
      end,
      exit = function(code, message)
        if target ~= session then
          -- It ended, or another terminal took it over. It is connected again when it is opened.
          target.client, target.closed = nil, true
          return refresh()
        end
        panel.teardown()
        if code ~= 0 then vim.notify(message or "tmux client disconnected", vim.log.levels.WARN) end
      end,
    })
    target.client, target.closed = own, own == nil
    for _, pane in pairs(panes) do
      if pane.session == target and pane.term then move_pane(pane, target) end
    end
  end

  local function disconnect()
    for _, item in ipairs(vim.list_extend({ session }, sessions)) do
      if item.client then item.client:detach() end
      item.client = nil
    end
  end

  tiles = views.create({
    context = function() return current end,
    tabs = function(group) return group.items end,
    insert_after_active = true,
    paged = true,
    relayout = function() render() end,
    navigate = navigate,
    bar = function() return bar end,
    prepare_pane = prepare_pane,
    new_keys = new_keys,
    editor = {
      key = function(group) return "tmux:" .. group.session.id .. ":" .. group.id end,
      active = function(group) return group.active.bufnr end,
    },
    reorder = reorder_panes,
    activate = activate,
  })

  local function sort_windows(target)
    local windows, window_order = target.windows, target.window_order
    table.sort(windows, function(a, b)
      if a.index ~= b.index then return a.index < b.index end
      return tonumber(a.id:sub(2)) < tonumber(b.id:sub(2))
    end)
    local places = {}
    for place, id in ipairs(window_order or {}) do places[id] = place end
    for place, group in ipairs(windows) do group.place = places[group.id] or #(window_order or {}) + place end
    table.sort(windows, function(a, b) return a.place < b.place end)
  end

  bar = tiles:create_bar({
    title = "Tmux Sessions",
    status = function(item, frame) return pane_status.icon(item.status, frame) end,
    cycle_session = cycle_session,
    groups = function()
      return vim.tbl_map(function(item)
        local group = { id = item.id, title = item.title, items = {}, session = item }
        for _, window in ipairs(item.windows) do vim.list_extend(group.items, window.items) end
        group.active = item.current and item.current.active
        return group
      end, sessions)
    end,
    pages = function(group)
      return vim.tbl_map(function(window)
        return { id = window.id, title = window.named and window.title or "", item = window.active }
      end, group.session.windows)
    end,
    activate_group = function(group)
      if group.session ~= session then show_session(group.session) end
    end,
    rename_window = function(group, name)
      run({ "rename-session", "-t", group.id, "--", (name:gsub("#", "##")) }, refresh)
    end,
    rename_pane = function(pane, name) run(model.write(pane, { name = name }), refresh) end,
    rename_page = function(page, name)
      local commands = {}
      for _, pane in ipairs(page.items) do
        commands[#commands + 1] = model.write(pane, { title = name })
        commands[#commands + 1] = model.rename(pane.window, name)
      end
      batch(commands, refresh)
    end,
    reorder_pages = function(pages)
      local target = pages[1].items[1].session
      target.window_order = vim.tbl_map(function(page) return page.id end, pages)
      tmux:save_window_order(target.id, target.window_order)
      sort_windows(target)
      bar:refresh(true)
    end,
    active_window = active_window,
    activate = activate,
    reorder = function(_, items) reorder_panes(items) end,
  })

  local function render_panel()
    if not shown or not current or not current.active then return end
    local layout = geometry()
    local focus = should_focus(focus_on_render)
    local selected = current.active
    for _, pane in ipairs(current.items) do
      if not pane.bufnr or not api.nvim_buf_is_valid(pane.bufnr) then
        pane.term, pane.frame, pane.painted = nil, nil, nil
        prepare_buffer(pane)
      end
    end
    local anchor = tiles:anchor() or tiles:open_float(layout, selected.bufnr, false)
    tiles:clear_selection()
    if tiles:reflow(anchor, current, layout, selected, { focus = focus, record = not selection }) then
      if focus then focus_on_render = false end
      if focus_sidebar and bar:visible() then
        focus_sidebar = nil
        bar:focus()
        bar:redraw()
      end
    end
    views.panel_painted(panel)
  end

  render = function()
    if rendering then return end
    rendering = true
    local ok, err = pcall(render_panel)
    rendering = false
    if not ok then
      panel.teardown()
      vim.notify("Could not render tmux panes: " .. tostring(err), vim.log.levels.ERROR)
    end
  end

  -- Takes over what tmux listed for one session. `listed` collects the panes of all of them.
  local function apply_records(target, records, listed)
    local by_window, next_windows, selected = {}, {}, nil
    local selected_pane
    for _, record in ipairs(records) do
      local data = record.data
      local group = by_window[data.group]
      if not group then
        group = { id = data.group, title = data.title, index = data.window_order, items = {}, named = true, session = target }
        by_window[group.id] = group
        next_windows[#next_windows + 1] = group
      end
      if record.auto_named then group.named = false end
      local pane = panes[record.id]
      if not pane then
        -- Output that arrives while no repaint has it (the pane is not shown, or a repaint is on
        -- its way) is dropped. Its requests (a shell's command marks, a title) are in no
        -- repaint, so they are passed on: to the pane's terminal, or here while it has none.
        pane = { id = record.id, replay_osc = true }
        pane.request = function(sequence) command_mark(pane, sequence) end
      end
      local old_cwd = pane.cwd
      for key, value in pairs(record) do pane[key] = value end
      pane.group, pane.page, pane.session = group, group.id, target
      if pane.term and pane.client ~= target.client then move_pane(pane, target) end
      if pane.bufnr and pane.cwd ~= old_cwd then
        terminal_pane.set_reference_cwd(pane.bufnr, pane.cwd)
      end
      group.items[#group.items + 1], listed[pane.id] = pane, pane
      if data.active then group.active = pane end
      if record.selected then selected, selected_pane = group, pane end
    end
    if selected then selected.active = selected_pane end
    for _, group in ipairs(next_windows) do
      pane_order.sort(group.items, pane_position)
      group.active = group.active or group.items[1]
    end
    target.windows = next_windows
    target.window_order = target.window_order or tmux:load_window_order(target.id) or {}
    sort_windows(target)
    target.current = selected or next_windows[1]
  end

  local function apply_snapshot(by_session, completed_selection)
    local old, listed = panes, {}
    for _, item in ipairs(sessions) do apply_records(item, by_session[item.id] or {}, listed) end
    panes, current = listed, session.current
    bar:invalidate()
    if current then
      if selection then
        if current.active.id == selection.id then
          focus_on_render = selection.focus or focus_on_render
          if selection.done then selection = nil end
        elseif selection == completed_selection then
          selection = nil
        end
      end
      render()
    elseif tiles:anchor() then
      panel.teardown()
    end
    for _, item in ipairs(client and sessions or {}) do
      if not item.client and not item.closed then connect(item) end
      if item.client and not item.restored then
        item.restored = true
        restore_statuses(item)
      end
    end
    for id, pane in pairs(old) do
      if not listed[id] then
        pane.client = nil
        if pane.bufnr and api.nvim_buf_is_valid(pane.bufnr) then api.nvim_buf_delete(pane.bufnr, { force = true }) end
      end
    end
  end

  refresh = function()
    if not client or refresh_queued or creating or closing_pane then return end
    if refresh_pending then refresh_again = true return end
    local connection, epoch = client, session_epoch
    refresh_queued = true
    vim.schedule(function()
      if client ~= connection or session_epoch ~= epoch then return end
      if creating or closing_pane then refresh_queued = false return end
      refresh_queued, refresh_pending = false, true
      local completed_selection = selection and selection.done and selection
      client:request_batch({
        { "list-panes", "-a", "-F", model.format },
        { "list-sessions", "-F", "#{session_id}\t#{session_name}" },
      }, function(replies)
        if client ~= connection or session_epoch ~= epoch then return end
        refresh_pending = false
        local ok, lines = replies[1].ok, replies[1].lines
        local known = { [session.id] = session }
        for _, item in ipairs(sessions) do known[item.id] = item end
        sessions = {}
        for _, line in ipairs(replies[2].ok and replies[2].lines or {}) do
          local id, name = line:match("^(%$%d+)\t(.*)$")
          if id then
            local item = known[id] or { id = id, windows = {} }
            item.title, sessions[#sessions + 1] = name, item
          end
        end
        table.sort(sessions, function(a, b) return tonumber(a.id:sub(2)) < tonumber(b.id:sub(2)) end)
        if ok and not creating and not closing_pane then
          -- A window that is in several sessions is listed for each: it goes to the one on screen.
          local by_session, home = {}, {}
          local records = model.read(lines)
          for _, record in ipairs(records) do
            if not home[record.id] or record.session_id == session.id then home[record.id] = record.session_id end
          end
          for _, record in ipairs(records) do
            if home[record.id] == record.session_id then
              by_session[record.session_id] = by_session[record.session_id] or {}
              table.insert(by_session[record.session_id], record)
            end
          end
          -- Only the session on screen is changed in tmux: one that was not opened here may be in use
          -- in another terminal, with its splits.
          local commands = {}
          for _, item in ipairs(sessions) do
            local changes = model.migrate(by_session[item.id] or {})
            item.unprepared = #changes > 0
            if item == session then commands = changes end
          end
          if #commands > 0 then
            refresh_pending = true
            batch(commands, function(migrated)
              if client ~= connection or session_epoch ~= epoch then return end
              refresh_pending, refresh_again = false, false
              if migrated then refresh() else panel.teardown() end
            end)
            return
          end
          apply_snapshot(by_session, completed_selection)
        end
        if refresh_again then
          refresh_again = false
          refresh()
        end
      end)
    end)
  end

  function panel.hide(closing)
    if not shown and not tiles:is_open() then return false end
    shown, focus_on_render, selection, focus_sidebar = false, nil, nil, nil
    tiles:hide(closing)
    return true
  end

  -- Ends the connections and drops the panes: the session went away or the connection failed.
  function panel.teardown(closing)
    if not client and not tiles:is_open() then return false end
    shown = false
    session_epoch = session_epoch + 1
    bar:reset_order()
    local old = panes
    disconnect()
    client, session, current = nil, nil, nil
    sessions, panes = {}, {}
    refresh_queued, refresh_pending, refresh_again = nil, nil, nil
    creating, focus_on_render, selection, closing_pane = nil, nil, nil, nil
    focus_sidebar = nil
    tiles:hide(closing)
    vim.schedule(function()
      for _, pane in pairs(old) do
        if pane.bufnr and api.nvim_buf_is_valid(pane.bufnr) then api.nvim_buf_delete(pane.bufnr, { force = true }) end
      end
    end)
    return true
  end

  open = function(target)
    views.show_panel(panel, true)
    session_epoch = session_epoch + 1
    shown, session = true, target
    connect(target)
    client = target.client
  end

  -- Puts another session on screen, at `pane` or where it was. All of them are connected and have their
  -- panes, so what is known is shown right away.
  show_session = function(target, pane, keep_sidebar)
    if target == session then return end
    if not target.client then connect(target) end
    if not target.client then return end
    if not shown then
      views.show_panel(panel, true)
      shown = true
    end
    -- Requests of the session before are not waited for: their replies are ignored.
    session_epoch = session_epoch + 1
    refresh_queued, refresh_pending, refresh_again = nil, nil, nil
    creating, selection, closing_pane = nil, nil, nil
    session, client, previous_session = target, target.client, target.id
    focus_on_render, focus_sidebar = not keep_sidebar, keep_sidebar
    client:request(tmux_client.save_last_session(target.id), function() end)
    if target.unprepared or not target.current then
      if pane then
        client:request({ "select-pane", "-t", pane.id }, function() end)
        client:request({ "select-window", "-t", target.id .. ":" .. pane.window }, function() end)
      end
      refresh()
      return true
    end
    pane = pane or target.current.active
    local commands = select_commands(pane)
    pane.group.active.data.active = false
    pane.group.active, pane.data.active = pane, true
    target.current, current = pane.group, pane.group
    bar:invalidate()
    render()
    batch(commands, function(ok) if not ok then refresh() end end)
    return true
  end

  function panel.visible()
    return tiles:is_open()
  end

  function panel.open()
    if client and client.job then
      -- Still connected: show what is already mirrored now, then catch up with tmux.
      views.show_panel(panel, true)
      shown, focus_on_render = true, true
      render()
      return refresh()
    end
    local body = geometry().body
    local target = tmux:ensure_session(previous_session, body.width, body.height)
    if target then open(target) end
  end

  tiles:watch(events, {
    hide = panel.hide,
    hide_on_terminal = true,
    suspended = function() return rendering or closing_pane end,
    closing = function() return closing_pane end,
    enter = function(win)
      if rendering or closing_pane then return end
      local pane = panes[vim.b.luanphan_tmux_pane]
      if pane and vim.fn.bufwinid(pane.bufnr) == win and current and current.active ~= pane then activate(pane, true) end
    end,
    companion = function(win)
      return not (valid(win) and vim.w[win].luanphan_view_independent_tile)
        and tiles:is_tile(win)
    end,
  })
  api.nvim_create_autocmd("TermRequest", {
    group = events,
    callback = function(ev)
      local pane = panes[vim.b[ev.buf].luanphan_tmux_pane]
      if pane and pane.bufnr == ev.buf then command_mark(pane, ev.data and ev.data.sequence or "") end
    end,
  })
  api.nvim_create_autocmd("DirChangedPre", { group = events, callback = function() panel.hide() end })
  api.nvim_create_autocmd("User", {
    group = events, pattern = "LuanphanWorktreeSwitchPre", callback = function() panel.hide() end,
  })
  api.nvim_create_autocmd("VimLeavePre", { group = events, callback = disconnect })

  return panel
end

return M
