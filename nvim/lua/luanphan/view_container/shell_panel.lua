local M = {}
local api = vim.api
local views = require("luanphan.view_container")
local terminal_pane = require("luanphan.view_container.terminal")
local pane_status = require("luanphan.view_container.pane_status")
local settings = require("luanphan.global_settings")

function M.create(opts)
  local panel = { docked = opts.docked }
  local scopes = {}
  local dock, current
  local bar, inner, create_bar
  local quitting
  local rendering = false
  local events = api.nvim_create_augroup(opts.augroup, { clear = true })

  local function is_open()
    return inner:anchor() ~= nil
  end

  local function scope_key()
    if not opts.docked then return "" end
    local cwd = vim.fn.getcwd()
    return require("luanphan.paths").real(cwd) or cwd
  end

  local function scope()
    if is_open() and views.group_anchor(api.nvim_get_current_win()) == inner:anchor() then return current.scope end
    local key = scope_key()
    if not scopes[key] then
      local owner = { windows = {}, next_id = 0, cwd = opts.docked and key or nil }
      owner.bar = create_bar(owner)
      scopes[key] = owner
    end
    return scopes[key]
  end

  local function active_window()
    local win = current and vim.fn.bufwinid(current.bufnr)
    return win and win ~= -1 and win or inner:anchor()
  end

  local function move_from_dock(direction)
    if not dock or not api.nvim_win_is_valid(dock) then return end
    local target = api.nvim_win_call(dock, function() return vim.fn.win_getid(vim.fn.winnr(direction)) end)
    if target ~= dock and api.nvim_win_is_valid(target) then
      vim.cmd.stopinsert()
      api.nvim_set_current_win(target)
    end
  end

  local function navigate(win, direction)
    if views.focus_neighbor(win, direction, api.nvim_set_current_win) then return end
    if inner:navigate_tabs(direction, #current.panes) then return end
    if not bar:focus_towards(direction, true) and opts.docked then move_from_dock(direction) end
  end

  function panel.hide(closing)
    if not inner:is_open() then return false end
    quitting, dock = nil, nil
    current.scope.open = false
    return inner:hide(closing)
  end

  local function geometry()
    -- The floating panel shows one window at a time as a tab, its panes as tiles. The terminal split
    -- lists its windows in its bar.
    return views.layout(settings.section(opts.settings), opts.docked and { docked = true, win = dock, border = "none" }
      or { tabs = true })
  end

  local function create_dock()
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    dock = api.nvim_open_win(buf, false, { split = "right", win = -1 })
    vim.wo[dock].winfixbuf = true
    vim.wo[dock].winfixwidth = true
    vim.wo[dock].winbar = ""
    api.nvim_win_set_width(dock, math.min(100, math.floor(vim.o.columns * 0.6)))
  end

  local function prepare_pane(pane)
    local tab, win = pane.tab, pane.win
    vim.wo[win].winhighlight = "NormalFloat:Normal,EndOfBuffer:,WinBar:Normal,WinBarNC:Normal,TabLineFill:Normal"
    if tab.term then tab.term.window = win end
  end

  local function render_body(group, enter)
    if opts.docked and (not dock or not api.nvim_win_is_valid(dock)) then create_dock() end
    local layout = geometry()
    local desired = group.bufnr
    local original_win = api.nvim_get_current_win()
    local anchor = inner:anchor()
    local had_focus = anchor and views.group_anchor(original_win) == anchor
    if not anchor then
      anchor = inner:open_float(layout, desired, false)
      if dock then vim.w[dock].luanphan_view_companion_anchor = anchor end
    end
    current = group
    local active = vim.iter(group.panes):find(function(pane) return pane.bufnr == desired end)
    inner:reflow(anchor, group, layout, active, { focus = enter, restore_focus = had_focus, record = enter })
  end

  local function render(group, enter)
    if rendering then return end
    if is_open() and current.scope ~= group.scope then panel.hide() end
    rendering = true
    bar = group.scope.bar
    local ok, err = xpcall(render_body, debug.traceback, group, enter)
    rendering = false
    if not ok then
      panel.hide()
      error(err, 0)
    end
    group.scope.open = true
  end

  local function activate(pane)
    pane.group.scope.active = pane.group
    pane.group.bufnr = pane.bufnr
    if pane.group == current and inner:focus_tile(current, pane, true) then return true end
    render(pane.group, true)
    return api.nvim_get_current_buf() == pane.bufnr
  end

  local function remove_pane(group, pane, defer)
    local index = vim.iter(group.panes):enumerate():find(function(_, item) return item == pane end)
    if not index then return end
    local requested = quitting == pane
    if requested then quitting = nil end
    local replace_focus = requested or api.nvim_get_current_buf() == pane.bufnr
    local replacement = requested and inner:replacement(group, pane.bufnr)
    table.remove(group.panes, index)
    local next_pane = replacement or group.panes[math.min(index, #group.panes)]
    if group.bufnr == pane.bufnr and next_pane then group.bufnr = next_pane.bufnr end
    local owner = group.scope
    if not next_pane then
      local position = vim.iter(owner.windows):enumerate():find(function(_, item) return item == group end)
      table.remove(owner.windows, position)
      if #owner.windows == 0 then owner.next_id = 0 end
      if owner.active == group then owner.active = owner.windows[math.min(position, #owner.windows)] end
    end
    owner.bar:invalidate()
    local function reflow()
      if current == group and (is_open() or requested) then
        if owner.active then
          return render(owner.active, replace_focus)
        elseif not panel.hide() then
          owner.open = false
        end
      end
      owner.bar:redraw(true)
    end
    if defer then vim.schedule(reflow) else reflow() end
  end

  local function new_pane(group, command)
    if not views.has_room(geometry(), #group.panes + 1) then
      vim.notify("No room for another terminal tile", vim.log.levels.WARN)
      return
    end
    local result = opts.spawn(group.cwd, command)
    if not result then return end
    local buf = result.bufnr
    terminal_pane.track_view(buf, events)
    local pane = { bufnr = buf, id = "shell:" .. buf, label = result.label or "shell", group = group, term = result.term }
    group.panes[#group.panes + 1] = pane
    group.bufnr = buf
    group.scope.bar:invalidate()
    api.nvim_create_autocmd("BufWipeout", {
      buffer = buf, once = true,
      callback = function() remove_pane(group, pane, true) end,
    })
    if opts.close_on_exit then
      terminal_pane.bind_quit(buf, events, function()
        if quitting == pane then return function() end end
        if not terminal_pane.running(buf) then return end
        quitting = pane
        return function()
          if not terminal_pane.stop(buf) and quitting == pane then quitting = nil end
        end
      end)
      api.nvim_create_autocmd("TermClose", {
        buffer = buf, once = true,
        callback = function()
          vim.schedule(function()
            remove_pane(group, pane)
            if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, { force = true }) end
          end)
        end,
      })
    end

    local bar = group.scope.bar
    inner:bind_terminal(buf, group, bar)
    local keys = { buffer = buf, silent = true, nowait = true }
    if opts.docked then
      for _, binding in ipairs({ { "<Tab>", 1 }, { "<S-Tab>", -1 } }) do
        vim.keymap.set("n", binding[1], function()
          if #group.scope.windows > 1 then bar:cycle(binding[2]) else inner:cycle(group, binding[2]) end
        end, keys)
      end
      vim.keymap.set("t", "<C-h>", function() move_from_dock("h") end, keys)
    end
    return result
  end

  local function open_pane(group, command)
    if not is_open() then views.show_panel(panel) end
    local result = new_pane(group, command)
    if not result then return end
    group.scope.active = group
    render(group, true)
    return result
  end

  function panel.new_window(command)
    local owner = scope()
    owner.next_id = owner.next_id + 1
    local number = owner.next_id
    local group = { id = "window:" .. number, title = "Window " .. number,
      cwd = owner.cwd or vim.fn.getcwd(), panes = {}, scope = owner }
    owner.windows[#owner.windows + 1] = group
    local result = open_pane(group, command)
    if not result then table.remove(owner.windows) end
    return result
  end

  function panel.new_tab(command)
    local group = scope().active
    if not group then return panel.new_window(command) end
    return open_pane(group, command)
  end

  panel.visible = is_open

  function panel.open()
    local group = scope().active
    if not group then return panel.new_window() end
    views.show_panel(panel)
    render(group, true)
  end

  inner = views.create({
    context = function() return current end,
    relayout = function() render(current, false) end,
    navigate = navigate,
    prepare_pane = prepare_pane,
    paged = not opts.docked,
    new_keys = function(sidebar)
      local keys = opts.docked and {
        { "<leader>nw", panel.new_window, "New terminal window" },
        { "<leader>nt", panel.new_tab, "New terminal tab" },
      } or {
        { "<leader>np", panel.new_tab, "New terminal pane" },
        { "<leader>ntp", panel.new_window, "New tab with a terminal" },
      }
      if not sidebar then keys[#keys + 1] = { "<leader>fn", panel.new_tab, "New terminal tab" } end
      return keys
    end,
    bar = function() return bar end,
    editor = not opts.docked and {
      key = function(group) return group end,
      active = function(group) return group.bufnr end,
    } or nil,
    tabs = function(group)
      local items = {}
      for index, pane in ipairs(group.panes) do
        items[index] = vim.tbl_extend("force", pane, {
          label = opts.docked and #group.panes > 1 and (pane.label .. " " .. index) or pane.label,
        })
      end
      return items
    end,
    reorder = function(panes, group)
      local originals = {}
      for _, pane in ipairs(group.panes) do originals[pane.id] = pane end
      group.panes = vim.tbl_map(function(pane) return originals[pane.id] end, panes)
      group.scope.bar:invalidate()
      -- The panes of a tab that is not on screen only change their order.
      if opts.docked or group == current then render(group, false) end
    end,
    activate = activate,
    cycle_desc = "Next terminal pane",
  })

  function create_bar(owner)
    -- Each window with its panes as items of the bar.
    local function windows()
      return vim.tbl_map(function(group)
        local items = inner:pane_tabs(group)
        local active
        for _, pane in ipairs(items) do
          pane.label, pane.page = views.tab_label(pane.bufnr, pane.label), group.id
          if pane.bufnr == group.bufnr then active = pane end
        end
        return { id = group.id, title = group.title, items = items, active = active, source = group }
      end, owner.windows)
    end
    local function show_order(order)
      local places = {}
      for place, page in ipairs(order) do places[page.id] = place end
      table.sort(owner.windows, function(a, b) return places[a.id] < places[b.id] end)
      owner.bar:refresh(true)
    end

    return inner:create_bar({
      title = opts.docked and "Windows" or "Terminals",
      status = function(item, frame) return pane_status.glyph(item.bufnr, frame) end,
      groups = opts.docked and windows or function()
        local group = { id = "terminals", title = "Terminals", items = {}, pages = {} }
        for _, window in ipairs(windows()) do
          vim.list_extend(group.items, window.items)
          group.pages[#group.pages + 1] = { id = window.id, title = window.title, item = window.active, source = window.source,
            auto_named = not window.source.named }
          if window.source == owner.active then group.active = window.active end
        end
        return { group }
      end,
      pages = not opts.docked and function(group) return group.pages end or nil,
      rename_page = function(page, name)
        page.source.title, page.source.named = name, true
        owner.bar:refresh(true)
      end,
      reorder_pages = show_order,
      active_window = active_window,
      activate = activate,
      rename_pane = function(item, name)
        vim.b[item.bufnr].luanphan_view_name = name
        owner.bar:refresh(true)
        vim.cmd("redrawstatus!")
      end,
      rename_window = opts.docked and function(group, name)
        group.source.title = name
        owner.bar:refresh(true)
      end or nil,
      reorder = function(group, items)
        if group.source then return inner.opts.reorder(items, group.source) end
        -- The list holds the panes of every tab: each tab keeps its own, in the new order.
        for _, window in ipairs(owner.windows) do
          inner.opts.reorder(vim.tbl_filter(function(item) return item.page == window.id end, items), window)
        end
      end,
    })
  end

  inner:watch(events, {
    docked = opts.docked,
    hide_on_terminal = true,
    suspended = function() return rendering or quitting end,
    closing = function() return quitting end,
    companion = function(win) return win == dock end,
    enter = function(win)
      if rendering or quitting then return end
      local buf = api.nvim_win_get_buf(win)
      if vim.bo[buf].buftype == "terminal" and buf ~= current.bufnr then
        current.bufnr = buf
        local pane = vim.iter(current.panes):find(function(item) return item.bufnr == buf end)
        if pane then inner:focus_tile(current, pane, false) end
      elseif win == dock then
        vim.schedule(function() if is_open() and api.nvim_get_current_win() == dock then bar:focus_content() end end)
      end
    end,
    hide = panel.hide,
  })
  -- Dragging the dock fires WinResized for every step; lay out once the drag settles.
  local resize_token = 0
  api.nvim_create_autocmd("WinResized", {
    group = events,
    callback = function()
      if not is_open() or rendering then return end
      if not dock or not vim.tbl_contains(vim.v.event.windows, dock) then return end
      resize_token = resize_token + 1
      local token = resize_token
      vim.defer_fn(function()
        if token == resize_token and is_open() and not rendering then inner:relayout() end
      end, 30)
    end,
  })
  pane_status.watch_commands(events, function(buf)
    for _, owner in pairs(scopes) do
      for _, group in ipairs(owner.windows) do
        for _, pane in ipairs(group.panes) do
          if pane.bufnr == buf then return true end
        end
      end
    end
  end, function() if bar then bar:status_changed() end end)
  api.nvim_create_autocmd("TermRequest", {
    group = events,
    callback = function(ev)
      if not bar or not bar:visible() or bar.style ~= "vertical" then return end
      if terminal_pane.request_title(ev.data and ev.data.sequence) then
        local visible_bar = bar
        vim.schedule(function()
          if visible_bar:visible() and api.nvim_buf_is_valid(ev.buf) then
            visible_bar:update_title(ev.buf, views.tab_label(ev.buf))
          end
        end)
      end
    end,
  })
  local function hide_on_change()
    local owner = current and current.scope
    if panel.hide() and opts.docked then owner.open = true end
  end
  api.nvim_create_autocmd("DirChangedPre", { group = events, callback = hide_on_change })
  api.nvim_create_autocmd("User", {
    group = events, pattern = "LuanphanWorktreeSwitchPre", callback = hide_on_change,
  })
  if opts.docked then
    api.nvim_create_autocmd("DirChanged", {
      group = events,
      callback = function()
        local owner = scopes[scope_key()]
        if not owner or not owner.open then return end
        vim.schedule(function()
          if not is_open() and owner.open and owner.active and scope_key() == owner.cwd then
            render(owner.active, false)
          end
        end)
      end,
    })
  end
  return panel
end

return M
