local M = {}
local Bar = {}
Bar.__index = Bar

local api = vim.api
local windows = require("luanphan.view_container.window")
local editor = require("luanphan.view_container.editor")
local sidebar = require("luanphan.view_container.sidebar")
local tabs = require("luanphan.view_container.tab_render")
local pane_order = require("luanphan.view_container.pane_order")
local jump_lists = require("luanphan.view_container.jumplist")
local bars = vim.luanphan_window_bars or setmetatable({}, { __mode = "k" })
vim.luanphan_window_bars = bars
local order_save_delay = 300

local geometry = require("luanphan.view_container.geometry")

local function valid(win)
  return win and api.nvim_win_is_valid(win)
end

M.divide, M.float_geometry = geometry.divide, geometry.float_geometry

function Bar:visible()
  return valid(self.win) and not api.nvim_win_get_config(self.win).hide
end

function Bar:stop_timer()
  if self.timer then vim.fn.timer_stop(self.timer) end
  self.timer = nil
end

function Bar:content_window()
  if self.opts.active_window then return self.opts.active_window() or self.anchor end
  local win = self.focused_window
  return valid(win) and windows.group_anchor(win) == self.anchor and win or self.anchor
end

function Bar:active()
  -- Items that are not shown in a window of their own name the active one themselves.
  if self.opts.active then return self.opts.active() end
  local win = self:content_window()
  return valid(win) and api.nvim_win_get_buf(win)
end

function M.workspace_groups(records, item_for)
  local groups, by_path = {}, {}
  for _, record in ipairs(records) do
    local path = record.workspace
    local group = by_path[path]
    if not group then
      group = { id = path, title = vim.fn.fnamemodify(path, ":t"), items = {} }
      groups[#groups + 1], by_path[path] = group, group
    end
    local item = item_for(record)
    item.last_used = record.last_used
    group.items[#group.items + 1] = item
  end
  table.sort(groups, function(a, b) return a.id < b.id end)
  for _, group in ipairs(groups) do
    table.sort(group.items, function(a, b)
      if a.bufnr or b.bufnr then return (a.bufnr or math.huge) < (b.bufnr or math.huge) end
      if a.last_used ~= b.last_used then return a.last_used > b.last_used end
      return a.sort_id < b.sort_id
    end)
    group.active = group.items[1]
    for _, item in ipairs(group.items) do
      if item.bufnr and item.last_used > group.active.last_used then group.active = item end
    end
  end
  return groups
end

function Bar:groups()
  local groups = self.opts.groups()
  if self.opts.order_panes then
    for _, group in ipairs(groups) do pane_order.sort(group.items) end
  end
  if self.opts.load_order and not self.order_loaded then
    self.order_loaded = true
    self.order = self.opts.load_order()
    self.saved_order = self.order
  end
  if not self.order then return groups end
  local order = {}
  for index, id in ipairs(self.order) do order[id] = index end
  for index, group in ipairs(groups) do group.position = order[group.id] or #self.order + index end
  table.sort(groups, function(a, b) return a.position < b.position end)
  return groups
end

function Bar:flush_order()
  if self.order_timer then vim.fn.timer_stop(self.order_timer) end
  self.order_timer = nil
  if self.opts.save_order and self.order and not vim.deep_equal(self.order, self.saved_order)
    and self.opts.save_order(self.order) then
    self.saved_order = self.order
  end
end

function Bar:reset_order()
  self:flush_order()
  self.order, self.saved_order, self.order_loaded = nil, nil, nil
end

local function reorder_visible(previous, groups)
  local ids, visible = {}, {}
  for index, group in ipairs(groups) do ids[index], visible[group.id] = group.id, true end
  local order, next_id = {}, 1
  for _, id in ipairs(previous or {}) do
    if visible[id] then
      order[#order + 1] = ids[next_id]
      next_id = next_id + 1
    else
      order[#order + 1] = id
    end
  end
  return vim.list_extend(order, ids, next_id)
end

function Bar:update_order(groups)
  self.order = reorder_visible(self.order, groups)
  if not self.opts.save_order then return end
  if self.order_timer then vim.fn.timer_stop(self.order_timer) end
  self.order_timer = vim.fn.timer_start(order_save_delay, function() self:flush_order() end)
end

function Bar:focus_content()
  if self.editor_focused and editor.focus(self.anchor) then return end
  local win = self:content_window()
  if valid(win) then api.nvim_set_current_win(win) end
end

function Bar:select(row, view_mode)
  local item = row and (row.item or row.group.active or row.group.items[1])
  if item and item.separate_window then
    return editor.select_sidebar(self.anchor, item.key, function()
      local host = vim.iter(row.group.items):find(function(pane) return pane.id == item.host end)
        or row.group.active or row.group.items[1]
      if host then return self.opts.activate(host, true) end
    end)
  end
  editor.select_sidebar(self.anchor)
  if item then return self.opts.activate(item, view_mode) end
end

-- The session a workspace comes back to: its last active one.
local function live_item(group)
  if group.active and group.active.bufnr then return group.active end
  return vim.iter(group.items):find(function(item) return item.bufnr end)
end

-- The history holds workspaces, not sessions: moving between a workspace's tiles adds nothing.
function Bar:record(buf)
  local groups = self.cached_groups or self:groups()
  self.cached_groups = groups
  for _, group in ipairs(groups) do
    if vim.iter(group.items):any(function(item) return item.bufnr == buf end) then
      return self.history.record(group.id)
    end
  end
end

-- A workspace's place in the history, shown on its last active session.
function Bar:history_offsets(groups, active)
  local live = {}
  for _, group in ipairs(groups) do
    local focused = active and vim.iter(group.items):find(function(item) return item.bufnr == active end)
    if focused then group.active = focused end
    live[group.id] = live_item(group)
  end
  local offsets = {}
  for id, offset in pairs(self.history.offsets(live)) do offsets[live[id].bufnr] = offset end
  return offsets
end

function Bar:jump(direction, count, keep_focus)
  local live = {}
  for _, group in ipairs(self.cached_groups or self:groups()) do live[group.id] = live_item(group) end
  local win = keep_focus and self.win
  return self.history.jump(direction, count, function(id) return live[id] ~= nil end, function(id)
    local focused = self:select({ item = live[id] }, true)
    if focused and valid(win) then api.nvim_set_current_win(win) end
    return focused
  end)
end

function Bar:map_jumps(buf, keep_focus)
  for key, direction in pairs({ ["<C-o>"] = -1, ["<C-i>"] = 1 }) do
    vim.keymap.set("n", key, function() self:jump(direction, vim.v.count1, keep_focus) end,
      { buffer = buf, silent = true, nowait = true, desc = "Jump in window bar history" })
  end
end

function Bar:sidebar_active(active)
  local editor_win = editor.window(self.anchor)
  local current = api.nvim_get_current_win()
  if editor_win and (current == editor_win or (current == self.win and self.editor_focused)) then
    return api.nvim_win_get_buf(editor_win)
  end
  return active
end

local function live_items(groups)
  local live = {}
  for _, group in ipairs(groups) do
    for _, item in ipairs(group.items) do
      if item.bufnr then live[item.bufnr] = item end
    end
  end
  return live
end

function Bar:refresh(keep_cursor, groups)
  if not valid(self.win) or not valid(self.anchor) then return end
  local active = self:active()
  groups = groups or self:groups()
  self.cached_groups = groups
  if self.style == "horizontal" then
    self.rows = {}
    for index, group in ipairs(groups) do
      local item = vim.iter(group.items):find(function(candidate) return candidate.bufnr and candidate.bufnr == active end)
      self.rows[index] = { group = group, groups = groups, index = index, active = item }
      if item then
        group.active = item
        if not keep_cursor then self.selected = index end
      end
    end
    self.selected = math.max(1, math.min(self.selected, #self.rows))
    tabs.render_windows(self)
    self:animate()
    return
  end
  local offsets = self:history_offsets(groups, active)
  active = self:sidebar_active(active)
  self.live_items = live_items(groups)
  local selected = sidebar.render(self, groups, active, offsets)
  if selected and (not keep_cursor or api.nvim_get_current_win() ~= self.win) then
    api.nvim_win_set_cursor(self.win, { selected, 0 })
  end
  self:animate()
end

function Bar:redraw(keep_cursor)
  self:refresh(keep_cursor, self.cached_groups)
end

function Bar:invalidate()
  self.cached_groups = nil
end

function Bar:follow(buf, refresh_history)
  if not self:visible() then return end
  if refresh_history and not self.cached_groups then
    return self:redraw(api.nvim_get_current_win() == self.win)
  end
  local first = self.rows[1]
  if not first then return end
  if self.style == "vertical" then
    local row = self.rows[(self.rows_by_buffer or {})[buf]]
    if not row then return end
    local keep_cursor = api.nvim_get_current_win() == self.win
    if refresh_history then
      local active = self:active()
      if not sidebar.update_history(self, self:history_offsets(self.cached_groups, active)) then
        return self:redraw(keep_cursor)
      end
      buf = self:sidebar_active(active)
      row = self.rows[self.rows_by_buffer[buf]]
      if not row then return self:redraw(keep_cursor) end
      local item = self.live_items[buf]
      if item then row.group.active = item end
    end
    sidebar.follow(self, buf, keep_cursor)
  elseif not self.editor_focused then
    for index, row in ipairs(self.rows) do
      local item = vim.iter(row.group.items):find(function(candidate) return candidate.bufnr == buf end)
      if item then
        if refresh_history then row.group.active = item end
        if row.active == item then return end
        if self.rows[self.selected] then self.rows[self.selected].active = nil end
        self.selected, row.active = index, item
        tabs.render_windows(self)
        return
      end
    end
  end
end

local function render_statuses(bar)
  if bar.style == "horizontal" then tabs.render_windows(bar) else sidebar.statuses(bar) end
end

-- The timer only runs while a status glyph is animated (the status callback's third value).
function Bar:animate()
  if not self.opts.status or not self:visible() or self.timer or not self.animating then return end
  self.timer = vim.fn.timer_start(130, function()
    if not self:visible() then self:stop_timer() return end
    self.frame = self.frame + 1
    render_statuses(self)
    if not self.animating then self:stop_timer() end
  end, { ["repeat"] = -1 })
end

function Bar:status_changed()
  if not self.opts.status or not self:visible() then return end
  render_statuses(self)
  self:animate()
end

-- Moves the workspace that holds `buf` to the top of the bar. Focus stays where it is.
function Bar:raise(buf)
  local groups = self:groups()
  for index, group in ipairs(groups) do
    if vim.iter(group.items):any(function(item) return item.bufnr == buf end) then
      if index > 1 then
        if self.opts.save_order and not self.saved_order then
          self.saved_order = vim.tbl_map(function(candidate) return candidate.id end, groups)
        end
        table.insert(groups, 1, table.remove(groups, index))
        self:update_order(groups)
      end
      break
    end
  end
  if self:visible() then self:refresh(true, groups) else self:invalidate() end
end

function Bar:update_title(buf, label)
  for _, group in ipairs(self.cached_groups or {}) do
    local item = vim.iter(group.items):find(function(candidate) return candidate.bufnr == buf end)
    if item then item.label = label break end
  end
  if self.style == "vertical" and valid(self.win) then sidebar.update_title(self, buf, label) end
end

function Bar:focused_row()
  if self.style == "horizontal" then return self.rows[self.selected] end
  return self.rows[api.nvim_win_get_cursor(self.win)[1]]
end

function Bar:rename_window()
  local row = self:focused_row()
  if not row or row.item then return end
  local group, win = row.group, self.win
  vim.ui.input({ prompt = "Window name: ", default = group.title }, function(value)
    local name = vim.trim(value or "")
    if name == "" or name == group.title or name:find("%c") then return end
    if self.win == win and self:visible() then self.opts.rename_window(group, name) end
  end)
end

function Bar:refresh_at(group, item, groups)
  self:refresh(true, groups)
  for index, row in ipairs(self.rows) do
    if row.group.id == group and (row.item and row.item.id) == item then
      if self.style == "vertical" then
        api.nvim_win_set_cursor(self.win, { index, 0 })
      else
        self.selected = index
        tabs.render_windows(self)
      end
      return
    end
  end
end

function Bar:fold(value)
  local row = self:focused_row()
  if not row or self.folded[row.group.id] == value then return end
  self.folded[row.group.id] = value
  self:refresh_at(row.group.id, nil, self.cached_groups)
end

function Bar:move(delta)
  local row = self:focused_row()
  if not row or not row.index then return end
  local items, index = row.item and row.group.items or row.groups, row.index
  local target = index + delta
  if row.item then target = (target - 1) % #items + 1 end
  if target == index or not items[target] then return end
  if not row.item and self.opts.save_order and not self.saved_order then
    self.saved_order = vim.tbl_map(function(group) return group.id end, items)
  end
  table.insert(items, target, table.remove(items, index))
  if row.item then
    self.opts.reorder(row.group, items)
  else
    self:update_order(items)
  end
  self:refresh_at(row.group.id, row.item and row.item.id, not row.item and items or nil)
end

function Bar:cycle(step)
  local items, active = {}, self:active()
  local index = 1
  for _, group in ipairs(self.cached_groups or self:groups()) do
    local item = group.active and group.active.bufnr and group.active
      or vim.iter(group.items):find(function(candidate) return candidate.bufnr end)
    if item then
      items[#items + 1] = item
      if vim.iter(group.items):any(function(candidate) return candidate.bufnr == active end) then
        index = #items
      end
    end
  end
  if #items < 2 then return end
  return self:select({ item = items[(index - 1 + step) % #items + 1] }, true)
end

function Bar:pick_window()
  local groups, active = self.cached_groups or self:groups(), self:active()
  local recency = self:history_offsets(groups)
  local choices, current = {}, nil
  for index, group in ipairs(groups) do
    local rank, focused = -math.huge, false
    for _, item in ipairs(group.items) do
      if item.bufnr then
        rank = math.max(rank, recency[item.bufnr] or -math.huge)
        if item.bufnr == active then focused = true end
      end
    end
    if #group.items > 0 then
      local choice = { id = group.id, display = (focused and "* " or "  ") .. group.title,
        ordinal = group.title, rank = rank, index = index }
      if focused then current = choice else choices[#choices + 1] = choice end
    end
  end
  table.sort(choices, function(a, b)
    if a.rank ~= b.rank then return a.rank > b.rank end
    return a.index < b.index
  end)
  if current then table.insert(choices, math.min(2, #choices + 1), current) end
  if #choices == 0 then
    vim.notify("No windows available", vim.log.levels.INFO)
    return
  end

  local anchor = self.anchor
  local view = require("luanphan.view_container")
  view.select("Switch Window", choices, function(choice)
    if not choice or self.anchor ~= anchor or not valid(anchor) then return end
    local group = vim.iter(self:groups()):find(function(candidate) return candidate.id == choice.id end)
    if group then self:select({ group = group }, true) end
  end, view.compact_picker_opts())
end

local function current_bar()
  local current = windows.group_anchor(api.nvim_get_current_win())
  local available = {}
  for bar in pairs(bars) do
    if bar.anchor == current then return bar end
    if valid(bar.anchor) and api.nvim_win_get_tabpage(bar.anchor) == api.nvim_get_current_tabpage() then
      available[#available + 1] = bar
    end
  end
  if #available == 1 then return available[1] end
end

function M.pick_window()
  local bar = current_bar()
  if bar then return bar:pick_window() end
  vim.notify("Focus an agent or terminal view to switch windows", vim.log.levels.INFO)
end

function M.focus_window(index)
  local bar = current_bar()
  local first_row = bar and bar.rows[1]
  local group = first_row and first_row.groups[index]
  if not group then return end
  vim.cmd.stopinsert()
  return bar:select({ group = group }, true)
end

function Bar:click()
  local mouse = vim.fn.getmousepos()
  if not valid(self.win) or mouse.winid ~= self.win then return "<LeftMouse>" end
  local index = mouse.line
  if self.style == "horizontal" then
    index = vim.iter(self.columns):enumerate():find(function(_, col) return mouse.wincol <= col end)
  end
  local row, win = self.rows[index], self.win
  vim.schedule(function()
    if row and self.win == win and self:visible() then self:select(row) end
  end)
  return ""
end

function Bar:set_hidden(hidden)
  if not valid(self.win) then return end
  if hidden and api.nvim_get_current_win() == self.win then self:focus_content() end
  api.nvim_win_set_config(self.win, { hide = hidden, focusable = not hidden, mouse = not hidden })
  if hidden then self:stop_timer() else self:refresh() end
end

function Bar:focus()
  if not valid(self.win) or windows.group_anchor(api.nvim_get_current_win()) ~= self.anchor then return end
  vim.cmd.stopinsert()
  self:set_hidden(false)
  api.nvim_set_current_win(self.win)
end

function Bar:focus_towards(direction, vertical_only)
  local towards_sidebar = self.style == "vertical" and direction == "h"
  local towards_top_bar = not vertical_only and self.style == "horizontal" and direction == "k"
  if not (towards_sidebar or towards_top_bar) then return false end
  self:focus()
  return true
end

function Bar:attach(buf)
  local opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "<leader>e", function()
    if api.nvim_get_current_win() == self.win then self:focus_content() else self:focus() end
  end, vim.tbl_extend("force", opts, { desc = "Switch focus between window bar and content" }))
  vim.keymap.set("n", "<leader>b", function() self:set_hidden(self:visible()) end,
    vim.tbl_extend("force", opts, { desc = "Toggle window bar" }))
  vim.keymap.set({ "n", "t" }, "<LeftMouse>", function() return self:click() end,
    vim.tbl_extend("force", opts, { expr = true }))
end

function Bar:attach_terminal(buf)
  self:attach(buf)
  self:map_jumps(buf, false)
  vim.keymap.set("t", "<C-h>", "<C-h>", { buffer = buf, silent = true, nowait = true })
end

function Bar:reset()
  if valid(self.anchor) then vim.w[self.anchor].luanphan_window_bar = nil end
  self.win, self.anchor, self.rows = nil, nil, {}
  self.cached_groups = nil
  self.rows_by_buffer, self.active_row, self.live_items = nil, nil, nil
  self.editor_focused, self.focused_window = nil, nil
  self:stop_timer()
end

function Bar:close()
  local win = self.win
  self:reset()
  if valid(win) then api.nvim_win_close(win, true) end
end

function Bar:layout(anchor, layout)
  local frame, style = layout.bar, layout.bar_style
  if not frame then
    self:close()
    self.style = style
    return
  end
  if valid(self.win) and self.anchor == anchor and self.style == style then
    api.nvim_win_set_config(self.win, frame)
    return
  end
  self:close()
  self.anchor, self.style = anchor, style
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = self.opts.filetype or "window-bar"
  self.win = require("luanphan.view_container.terminal").new_window(buf, false,
    vim.tbl_extend("force", frame, { style = "minimal" }))
  vim.w[self.win].luanphan_view_companion_anchor = anchor
  vim.w[anchor].luanphan_window_bar = self.win
  vim.wo[self.win].wrap = false
  vim.wo[self.win].winfixbuf = true
  if style == "vertical" then
    local win = self.win
    local highlights = "CursorLine:Visual"
    vim.wo[self.win].cursorline = true
    vim.wo[self.win].cursorlineopt = "line"
    vim.wo[self.win].winhighlight = highlights
    local title = type(self.opts.title) == "function" and self.opts.title() or self.opts.title
    vim.wo[self.win].winbar = "%#TabLineFill# " .. title:gsub("%%", "%%%%")
    api.nvim_create_autocmd({ "WinEnter", "WinLeave" }, {
      buffer = buf,
      callback = function(ev)
        if valid(win) then
          vim.wo[win].winhighlight = ev.event == "WinEnter" and highlights .. ",FloatBorder:DiagnosticOk" or highlights
        end
      end,
    })
  else
    vim.wo[self.win].winhighlight = "NormalFloat:TabLineFill"
  end
  self:attach(buf)
  self:map_jumps(buf, true)
  if self.opts.container then self.opts.container:bind_panel_buffer(buf, true) end

  local opts = { buffer = buf, silent = true, nowait = true }
  if self.opts.rename_window then
    vim.keymap.set("n", "e", function() self:rename_window() end,
      vim.tbl_extend("force", opts, { desc = "Rename window" }))
  end
  if self.opts.dismiss then
    vim.keymap.set("n", "d", function()
      local row = self:focused_row()
      if row then self.opts.dismiss(row.item or row.group.active) end
    end, opts)
  end
  for _, key in ipairs({ "<CR>", "o" }) do
    vim.keymap.set("n", key, function() self:select(self:focused_row()) end, opts)
  end
  -- Inside a tile <Tab> cycles tiles; in the bar it goes back to the content.
  vim.keymap.set("n", "<Tab>", function() self:focus_content() end,
    vim.tbl_extend("force", opts, { desc = "Focus the panel content" }))
  for direction, delta in pairs({ h = -1, l = 1 }) do
    vim.keymap.set("n", direction, function()
      if self.style == "vertical" then
        self:fold(delta < 0 and true or nil)
      elseif #self.rows > 0 then
        self.selected = (self.selected - 1 + delta) % #self.rows + 1
        self:refresh(true)
      end
    end, opts)
  end
  vim.keymap.set("n", "<C-S-j>", function() self:move(1) end,
    vim.tbl_extend("force", opts, { desc = "Move sidebar item down" }))
  vim.keymap.set("n", "<C-S-k>", function() self:move(-1) end,
    vim.tbl_extend("force", opts, { desc = "Move sidebar item up" }))
  local cycle_session = self.opts.cycle_session
  if cycle_session then
    vim.keymap.set("n", "<C-S-h>", function() cycle_session(-1) end,
      vim.tbl_extend("force", opts, { desc = "Previous tmux session" }))
    vim.keymap.set("n", "<C-S-l>", function() cycle_session(1) end,
      vim.tbl_extend("force", opts, { desc = "Next tmux session" }))
  end
  for _, key in ipairs({ "<C-h>", "<C-j>", "<C-k>", "<C-l>" }) do
    local to_content = key == (style == "horizontal" and "<C-j>" or "<C-l>")
    vim.keymap.set("n", key, to_content and function() self:focus_content() end or "<Nop>", opts)
  end
end

function M.create(opts)
  local bar = setmetatable({
    opts = opts, rows = {}, folded = {}, frame = 1, selected = 1,
    history = jump_lists.create(),
  }, Bar)
  bars[bar] = true
  return bar
end

api.nvim_create_autocmd({ "WinEnter", "BufEnter", "BufFilePost" }, {
  group = api.nvim_create_augroup("LuanphanWindowBarFocus", { clear = true }),
  callback = function(event)
    local win = api.nvim_get_current_win()
    local anchor = windows.group_anchor(win)
    if not valid(anchor) then return end
    local sidebar_win = vim.w[anchor].luanphan_window_bar
    if not valid(sidebar_win) or sidebar_win == win then return end
    local editor_focused = win == editor.window(anchor)
    if event.event ~= "WinEnter" and not editor_focused then return end
    for bar in pairs(bars) do
      if bar.win == sidebar_win then
        bar.editor_focused = editor_focused
        local buf = api.nvim_win_get_buf(win)
        if event.event == "WinEnter" and vim.bo[buf].buftype == "terminal" then bar.focused_window = win end
        if bar.style == "vertical"
          and (event.event == "BufFilePost" or (editor_focused and not (bar.rows_by_buffer or {})[buf])) then
          bar:redraw()
        else
          bar:follow(buf)
        end
        return
      end
    end
  end,
})

api.nvim_create_autocmd("VimLeavePre", {
  group = api.nvim_create_augroup("LuanphanWindowBarOrder", { clear = true }),
  callback = function()
    for bar in pairs(bars) do Bar.flush_order(bar) end
  end,
})

return M
