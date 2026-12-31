local M = {}
local Bar = {}
Bar.__index = Bar

local api = vim.api
local windows = require("luanphan.view_container.window")
local editor = require("luanphan.view_container.editor")
local sidebar = require("luanphan.view_container.sidebar")
local page_title = sidebar.page_title
local tabs = require("luanphan.view_container.tab_render")
local pane_order = require("luanphan.view_container.pane_order")
local jump_lists = require("luanphan.view_container.jumplist")
local settings = require("luanphan.global_settings")
local header_marks = api.nvim_create_namespace("LuanphanWindowBarHeader")
local bars = vim.luanphan_window_bars or setmetatable({}, { __mode = "k" })
vim.luanphan_window_bars = bars
local order_save_delay = 300

local function valid(win)
  return win and api.nvim_win_is_valid(win)
end

-- A buffer for one of the bar's windows. Its file type is set without the FileType event:
-- nothing is set up for these types, and the event makes Neovim look for file type plugins,
-- indent rules and syntax in every runtime folder each time a panel is shown.
local function scratch_buffer(filetype)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].undolevels = -1
  local ignored = vim.o.eventignore
  vim.opt.eventignore:append("FileType")
  vim.bo[buf].filetype = filetype
  vim.o.eventignore = ignored
  return buf
end

function Bar:visible()
  return valid(self.win) and not api.nvim_win_get_config(self.win).hide
end

-- The bar or its row of tabs, which stays when the bar is hidden.
function Bar:on_screen()
  return self:visible() or valid(self.page_win)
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

-- Splits a workspace's items over its pages, the tabs that show one at a time (see Container:page).
-- `pages` lists them in order: { id, title, item }, where `item` is the page's active pane (the last
-- used one when it is not given). The workspace's items follow the order of its pages; items of no
-- live page, such as saved sessions, come last.
local function split_pages(group, pages)
  local by_id, rest = {}, {}
  for _, page in ipairs(pages) do page.items, by_id[page.id] = {}, page end
  for _, item in ipairs(group.items) do
    local page = by_id[item.page]
    table.insert(page and page.items or rest, item)
  end
  group.items, group.pages = {}, vim.tbl_filter(function(page) return #page.items > 0 end, pages)
  for _, page in ipairs(group.pages) do
    for _, item in ipairs(page.items) do
      if not page.item or (item.last_used or 0) > (page.item.last_used or 0) then page.item = item end
    end
    vim.list_extend(group.items, page.items)
  end
  vim.list_extend(group.items, rest)
end

function Bar:groups()
  local groups = self.opts.groups()
  if self.opts.order_panes then
    for _, group in ipairs(groups) do pane_order.sort(group.items) end
  end
  if self.opts.pages then
    for _, group in ipairs(groups) do split_pages(group, self.opts.pages(group)) end
  end
  self:load_order()
  if not self.order then return groups end
  local order = {}
  for index, id in ipairs(self.order) do order[id] = index end
  for index, group in ipairs(groups) do group.position = order[group.id] or #self.order + index end
  table.sort(groups, function(a, b) return a.position < b.position end)
  return groups
end

function Bar:load_order()
  if self.opts.load_order and not self.order_loaded then
    self.order_loaded = true
    self.order = self.opts.load_order()
    self.saved_order = self.order
  end
end

function Bar:schedule_order_save()
  if not self.opts.save_order then return end
  if self.order_timer then vim.fn.timer_stop(self.order_timer) end
  self.order_timer = vim.fn.timer_start(order_save_delay, function() self:flush_order() end)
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
  self:schedule_order_save()
end

function Bar:focus_content()
  if self.editor_focused and editor.focus(self.anchor) then return end
  local win = self:content_window()
  if valid(win) then api.nvim_set_current_win(win) end
end

function Bar:select(row, view_mode)
  if row and row.saved then return end
  local item = row and (row.item or row.tab and row.tab.item or row.group.active or row.group.items[1])
  if item and item.separate_window then
    return editor.select_sidebar(self.anchor, item.key, function()
      local host = vim.iter(row.group.items):find(function(pane) return pane.id == item.host end)
        or row.group.active or row.group.items[1]
      if host then return self.opts.activate(host, true) end
    end)
  end
  editor.select_sidebar(self.anchor)
  if item then return self.opts.activate(item, view_mode) end
  -- A workspace whose panes are not listed, such as another tmux session.
  if row and self.opts.activate_group then return self.opts.activate_group(row.group) end
end

-- The session a workspace comes back to: its last active one.
local function live_item(group)
  if group.active and group.active.bufnr then return group.active end
  return vim.iter(group.items):find(function(item) return item.bufnr end)
end

local function item_of(items, buf)
  return buf and vim.iter(items):find(function(item) return item.bufnr == buf end)
end

-- Calls visit(key, item, group, page) for every place the panel can show: each page of each
-- workspace, or the whole workspace where it has none. `item` is the pane a place comes back to.
local function each_place(groups, visit)
  for _, group in ipairs(groups) do
    for _, page in ipairs(group.pages or {}) do visit(group.id .. "\0" .. page.id, page.item, group, page) end
    if #(group.pages or {}) == 0 then visit(group.id, live_item(group), group) end
  end
end

-- The history holds pages, not sessions: moving between a page's tiles adds nothing.
function Bar:record(buf)
  local groups = self.cached_groups or self:groups()
  self.cached_groups = groups
  local found
  each_place(groups, function(key, _, group, page)
    if not found and item_of((page or group).items, buf) then found = key end
  end)
  if found then self.history.record(found) end
end

-- A page's place in the history, shown on its last active session.
function Bar:history_offsets(groups, active)
  local live = {}
  each_place(groups, function(key, item, group, page)
    local focused = item_of((page or group).items, active)
    if focused then
      item, group.active = focused, focused
      if page then page.item = focused end
    end
    if item and item.bufnr then live[key] = item end
  end)
  local offsets = {}
  for id, offset in pairs(self.history.offsets(live)) do offsets[live[id].bufnr] = offset end
  return offsets
end

local function jump_history()
  return settings.current().navigation.jump_history
end

-- The numbers beside the panes. The history is kept without them too: the window picker sorts by
-- it, and it tells where to go when a workspace's last pane closes.
function Bar:jump_numbers(groups, active)
  local offsets = self:history_offsets(groups, active)
  return self.numbered and offsets or {}
end

function Bar:jump(direction, count, keep_focus)
  local groups = self:groups()
  self.cached_groups = groups
  local live = {}
  each_place(groups, function(key, item)
    if item and item.bufnr then live[key] = item end
  end)
  local win = keep_focus and self.win
  return self.history.jump(direction, count, function(id) return live[id] ~= nil end, function(id)
    local focused = self:select({ item = live[id] }, true)
    if focused and valid(win) then api.nvim_set_current_win(win) end
    return focused
  end)
end

function Bar:map_jumps(buf, keep_focus)
  for key, direction in pairs({ ["<C-o>"] = -1, ["<C-i>"] = 1 }) do
    -- Mapped with the setting off too: Neovim's own jump would show another buffer in the tile.
    vim.keymap.set("n", key, function()
      if jump_history() then self:jump(direction, vim.v.count1, keep_focus) end
    end,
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

-- The tab a row of the sidebar stands for: a tab's heading, or the only pane of a tab.
local function tab_of(row)
  return row and (row.tab or row.only_of)
end

function Bar:refresh(keep_cursor, groups)
  if not valid(self.win) or not valid(self.anchor) then return end
  local active = self:active()
  groups = groups or self:groups()
  self.cached_groups = groups
  self:name_tiles()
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
    self:render_statuses()
    self:animate()
    return
  end
  self.numbered = jump_history()
  local offsets = self:jump_numbers(groups, active)
  active = self:sidebar_active(active)
  self.live_items = live_items(groups)
  local held = self:focused_tab()
  local selected = sidebar.render(self, groups, active, offsets)
  -- The cursor stays on a tab when the tabs are renamed or moved.
  for index, row in ipairs(held and (held.tab or keep_cursor) and self.rows or {}) do
    if tab_of(row) and tab_of(row).id == tab_of(held).id and row.group.id == held.group.id then
      selected, keep_cursor = index, false
      break
    end
  end
  if selected and (not keep_cursor or api.nvim_get_current_win() ~= self.win) then
    api.nvim_win_set_cursor(self.win, { selected, 0 })
  end
  self:render_pages()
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
      if not sidebar.update_history(self, self:jump_numbers(self.cached_groups, active)) then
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

-- The workspace on screen and the number of its page.
function Bar:current_page()
  local active = self:active()
  for _, group in ipairs(self.cached_groups or self:groups()) do
    for index, page in ipairs(group.pages or {}) do
      if item_of(page.items, active) then return group, index end
    end
  end
end

-- The row of tabs above the panes: each page's name, the icon of its first pane, and a status, a
-- running pane's before any other.
function Bar:render_pages()
  if not valid(self.page_win) then return end
  local group, current = self:current_page()
  -- The active pane is closing: the row is drawn again with the next one.
  if not group then return end
  local rows, part = {}, math.floor(api.nvim_win_get_width(self.page_win) / #group.pages)
  for index, page in ipairs(group.pages) do
    local first = page.items[1]
    local item = { page = page, icon = first.icon, lead_icon = first.lead_icon, icon_hl = first.icon_hl }
    -- A tab's part of the row also holds the icon, the status and a space on each side.
    local icon = vim.fn.strdisplaywidth(" " .. (first.lead_icon or "") .. (first.icon or ""))
    rows[index] = {
      group = { title = sidebar.fit(page_title(page), part - icon - 4), active = item },
      active = index == current and item or nil, page = page,
    }
  end
  local row = self.page_row
  row.rows, row.frame = rows, self.frame
  tabs.render_windows(row)
  self.animating = self.animating or row.animating
end

-- Each tile's border has its pane's name, as in the sidebar. The editor tile goes by its file's.
function Bar:name_tiles()
  local container = self.opts.container
  if not container or not container.opts.paged then return end
  local names = {}
  for buf, item in pairs(live_items(self.cached_groups or {})) do names[buf] = item.label end
  local editor_win = editor.window(self.anchor)
  if editor_win then
    local buf = api.nvim_win_get_buf(editor_win)
    local path = api.nvim_buf_get_name(buf)
    names[buf] = path == "" and "Editor" or vim.fs.basename(path)
  end
  container:name_tiles(names)
end

function Bar:render_statuses(tick)
  self.animating = false
  if self.style == "horizontal" then tabs.render_windows(self) else sidebar.statuses(self) end
  if not tick or (self.page_row and self.page_row.animating) then
    self:render_pages()
  end
end

-- The timer only runs while a status glyph is animated (the status callback's third value).
function Bar:animate()
  if not self.opts.status or not self:on_screen() or self.timer or not self.animating then return end
  self.timer = vim.fn.timer_start(130, function()
    if not self:on_screen() then self:stop_timer() return end
    self.frame = self.frame + 1
    self:render_statuses(true)
    if not self.animating then self:stop_timer() end
  end, { ["repeat"] = -1 })
end

function Bar:status_changed()
  if not self.opts.status or not self:on_screen() then return end
  self:render_statuses()
  self:animate()
end

function Bar:go_to_page(number)
  local group, current = self:current_page()
  local page = group and group.pages[number]
  if not page or number == current then return end
  vim.cmd.stopinsert()
  return self:select({ item = page.item }, true)
end

function Bar:cycle_page(step)
  local group, current = self:current_page()
  if group then return self:go_to_page((current - 1 + step) % #group.pages + 1) end
end

-- The row of a tab under the sidebar's cursor.
function Bar:focused_tab()
  if self.style ~= "vertical" or not valid(self.win) or api.nvim_get_current_win() ~= self.win then return end
  local row = self:focused_row()
  return tab_of(row) and row
end

-- The tab the tab keys change: the one under the sidebar's cursor, or the one on screen.
function Bar:target_page()
  local row = self:focused_tab()
  if row then return row.group, row.tab_index or row.index end
  return self:current_page()
end

function Bar:rename_page(page)
  if not page then
    local group, current = self:current_page()
    if not group then return end
    page = group.pages[current]
  end
  vim.ui.input({ prompt = "Tab name: ", default = page_title(page) }, function(value)
    local name = vim.trim(value or "")
    if name ~= "" and name ~= page_title(page) and not name:find("%c") then self.opts.rename_page(page, name) end
  end)
end

function Bar:move_page(delta)
  local group, current = self:target_page()
  if not group or #group.pages < 2 then return end
  local pages = vim.list_slice(group.pages)
  table.insert(pages, (current - 1 + delta) % #pages + 1, table.remove(pages, current))
  self.opts.reorder_pages(pages)
end

-- Moves the workspace that holds `buf` to the top of the bar. Focus stays where it is.
function Bar:raise(buf, force_rebuild)
  -- Hidden sidebar: update persisted workspace order directly without scanning saved sessions.
  if not self:visible() and self.opts.group_id then
    local id = self.opts.group_id(buf)
    if id then
      self:load_order()
      if not self.order or self.order[1] ~= id then
        local order = { id }
        for _, existing in ipairs(self.order or {}) do
          if existing ~= id then order[#order + 1] = existing end
        end
        self.order = order
        self:schedule_order_save()
      end
      self:invalidate()
      if self:on_screen() then self:status_changed() end
      return
    end
  end
  -- Visible sidebar with warm cached groups: reorder in place and skip saved-session discovery.
  local groups = not force_rebuild and self.cached_groups
  local found
  if groups then
    for index, group in ipairs(groups) do
      if item_of(group.items, buf) then
        found = index
        break
      end
    end
  end
  if not found then
    groups = self:groups()
    for index, group in ipairs(groups) do
      if item_of(group.items, buf) then
        found = index
        break
      end
    end
  end
  local moved = false
  if found and found > 1 then
    if self.opts.save_order and not self.saved_order then
      self.saved_order = vim.tbl_map(function(candidate) return candidate.id end, groups)
    end
    table.insert(groups, 1, table.remove(groups, found))
    self:update_order(groups)
    moved = true
  end
  if self:visible() then
    if moved or force_rebuild or groups ~= self.cached_groups then
      self:refresh(true, groups)
    else
      self:status_changed()
    end
  else
    self:invalidate()
  end
end

function Bar:update_title(buf, label)
  for _, group in ipairs(self.cached_groups or {}) do
    local item = vim.iter(group.items):find(function(candidate) return candidate.bufnr == buf end)
    if item then item.label = label break end
  end
  if self.style == "vertical" and valid(self.win) then sidebar.update_title(self, buf, label) end
  self:name_tiles()
  self:render_pages()
end

function Bar:focused_row()
  if self.style == "horizontal" then return self.rows[self.selected] end
  return self.rows[api.nvim_win_get_cursor(self.win)[1]]
end

function Bar:rename_window(group)
  if not self.opts.rename_window then
    return vim.notify("A workspace goes by its folder's name", vim.log.levels.INFO)
  end
  local win = self.win
  vim.ui.input({ prompt = "Name: ", default = group.title }, function(value)
    local name = vim.trim(value or "")
    if name == "" or name == group.title or name:find("%c") then return end
    if self.win == win and self:visible() then self.opts.rename_window(group, name) end
  end)
end

-- An empty name gives the pane its program's title back.
function Bar:rename_pane(item)
  vim.ui.input({ prompt = "Pane name (empty: its own title): ", default = item.label }, function(value)
    if not value then return end
    local name = vim.trim(value)
    if name ~= item.label and not name:find("%c") then self.opts.rename_pane(item, name) end
  end)
end

-- Renames what is under the bar's cursor: a workspace, a tab or a pane. The only pane of a tab is the tab.
function Bar:rename()
  local row = self:focused_row()
  if not row or row.saved or (row.item and row.item.separate_window) then return end
  if tab_of(row) then return self:rename_page(tab_of(row)) end
  if row.item then return self:rename_pane(row.item) end
  return self:rename_window(row.group)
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
  if tab_of(row) and #row.group.pages > 1 then return self:move_page(delta) end
  local items, index = row.item and row.group.items or row.groups, row.index
  local target = index + delta
  if row.page then
    -- A pane moves within its tab.
    local first = vim.iter(items):enumerate():find(function(_, item) return item == row.page.items[1] end)
    target = first + (target - first) % #row.page.items
  elseif row.item then
    target = (target - 1) % #items + 1
  end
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

-- What the window picker shows and searches for a tab: "workspace / tab · its panes", or
-- "workspace / its panes" for a tab without a name. A single workspace is not named.
local function place_title(group, page, alone)
  local name = page and page.title ~= "" and page.title or nil
  local panes = {}
  for _, item in ipairs((page or group).items) do
    if (page or item.bufnr) and item.label ~= name then panes[#panes + 1] = item.label end
  end
  panes = table.concat(panes, ", ")
  local title = name and panes ~= "" and name .. " · " .. panes or name or panes
  if page and alone then return title end
  return title == "" and group.title or group.title .. " / " .. title
end

function Bar:pick_window()
  local groups, active = self.cached_groups or self:groups(), self:active()
  local recency = self:history_offsets(groups)
  local choices, current = {}, nil
  -- One entry per workspace, or per tab of a workspace that has several.
  each_place(groups, function(key, _, group, page)
    local rank, focused = -math.huge, false
    local items = (page or group).items
    for _, item in ipairs(items) do
      if item.bufnr then
        rank = math.max(rank, recency[item.bufnr] or -math.huge)
        if item.bufnr == active then focused = true end
      end
    end
    if #items > 0 then
      local title = place_title(group, page, #groups == 1)
      local choice = { id = key, display = (focused and "* " or "  ") .. title,
        ordinal = title, rank = rank, index = #choices }
      if focused then current = choice else choices[#choices + 1] = choice end
    end
  end)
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
    local row
    each_place(self:groups(), function(key, item, group, page)
      if key == choice.id then row = { group = group, item = page and item } end
    end)
    if row then self:select(row, true) end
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
  if valid(self.page_win) and mouse.winid == self.page_win then
    local number = vim.iter(self.page_row.columns or {}):enumerate():find(function(_, col) return mouse.wincol <= col end)
    vim.schedule(function()
      vim.cmd.stopinsert()
      if number then self:go_to_page(number) end
    end)
    return ""
  end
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
  if valid(self.header_win) then
    local back = not hidden and api.nvim_win_get_config(self.header_win).hide
    api.nvim_win_set_config(self.header_win, { hide = hidden })
    if back then self:render_header(true) end
  end
  if hidden then self:status_changed() else self:refresh() end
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
  if not self.opts.pages then return end
  for index = 1, 9 do
    local function go_to_tab() self:go_to_page(index) end
    local mapping = vim.tbl_extend("force", opts, { desc = "Go to tab " .. index })
    vim.keymap.set({ "n", "t" }, "<M-" .. index .. ">", go_to_tab, mapping)
    vim.keymap.set("n", "g" .. index, go_to_tab, mapping)
  end
  -- Also while typing in a pane.
  require("luanphan.keybindings").bind_buffer(buf, "bar_tabs", function(map)
    local nav = require("luanphan.keybindings").read().view_container_navigation
    map({ "n", "t" }, nav.prev_tab_insert, function() self:cycle_page(-1) end,
      vim.tbl_extend("force", opts, { desc = "Previous tab" }))
    map({ "n", "t" }, nav.next_tab_insert, function() self:cycle_page(1) end,
      vim.tbl_extend("force", opts, { desc = "Next tab" }))
  end)
end

function Bar:attach_terminal(buf)
  self:attach(buf)
  self:map_jumps(buf, false)
  vim.keymap.set("t", "<C-h>", "<C-h>", { buffer = buf, silent = true, nowait = true })
end

function Bar:reset()
  if valid(self.anchor) then vim.w[self.anchor].luanphan_window_bar = nil end
  self.win, self.page_win, self.page_row, self.anchor, self.rows = nil, nil, nil, nil, {}
  self.header_win = nil
  self.cached_groups = nil
  self.rows_by_buffer, self.active_row, self.live_items = nil, nil, nil
  self.editor_focused, self.focused_window = nil, nil
  self:stop_timer()
end

function Bar:close()
  local open = { self.win, self.page_win, self.header_win }
  self:reset()
  for _, win in pairs(open) do
    if valid(win) then api.nvim_win_close(win, true) end
  end
end

local function same_frame(win, frame)
  local now = api.nvim_win_get_config(win)
  return now.relative == frame.relative
    and now.row == frame.row
    and now.col == frame.col
    and now.width == frame.width
    and now.height == frame.height
    and now.zindex == frame.zindex
    and (frame.title == nil or vim.deep_equal(now.title, frame.title == "" and nil or frame.title))
end

-- Opens a row of the panel, or puts it at its place: the row of tabs, or the sidebar's header. Only
-- the mouse and the panel's keys use it: it never takes the focus.
function Bar:layout_row(name, anchor, frame, filetype)
  local win = self[name]
  if not frame then
    if valid(win) then api.nvim_win_close(win, true) end
    self[name] = nil
    return
  end
  frame = vim.tbl_extend("force", frame, { focusable = false, mouse = true })
  if valid(win) then
    if not same_frame(win, frame) then api.nvim_win_set_config(win, frame) end
    return
  end
  local buf = scratch_buffer(filetype)
  win = require("luanphan.view_container.terminal").new_window(buf, false,
    vim.tbl_extend("force", frame, { style = "minimal" }))
  vim.w[win].luanphan_view_companion_anchor = anchor
  vim.wo[win].wrap = false
  vim.wo[win].winfixbuf = true
  vim.wo[win].winhighlight = "NormalFloat:Normal"
  api.nvim_create_autocmd("WinEnter", {
    buffer = buf,
    callback = function() vim.schedule(function() if api.nvim_get_current_win() == win then self:focus_content() end end) end,
  })
  self[name] = win
  return win
end

-- Whether the row above the sidebar is on screen.
function Bar:header_shown()
  return valid(self.header_win) and not api.nvim_win_get_config(self.header_win).hide
end

-- The row above a sidebar that starts under the row of tabs: what the panel puts there
-- (opts.header(width, appeared): `{ text, highlight }` chunks for a row of that many cells), else
-- the sidebar's title. `appeared`: the row has just come on screen.
function Bar:render_header(appeared)
  if not valid(self.header_win) then return end
  local title = type(self.opts.title) == "function" and self.opts.title() or self.opts.title
  local chunks = self.opts.header and self.opts.header(api.nvim_win_get_width(self.header_win) - 1, appeared)
    or { { title or "" } }
  local text, marks = " ", {}
  for _, chunk in ipairs(chunks) do
    if chunk[2] then marks[#marks + 1] = { #text, #text + #chunk[1], chunk[2] } end
    text = text .. chunk[1]
  end
  local buf = api.nvim_win_get_buf(self.header_win)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, { text })
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, header_marks, 0, -1)
  for _, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, header_marks, 0, mark[1], { end_col = mark[2], hl_group = mark[3] })
  end
end

function Bar:layout_header(anchor, frame)
  local before = self.header_win
  local old_width = valid(before) and api.nvim_win_get_width(before) or nil
  self:layout_row("header_win", anchor, frame, "window-bar-header")
  local appeared = self.header_win ~= before
  if valid(self.header_win) and (appeared or api.nvim_win_get_width(self.header_win) ~= old_width) then
    self:render_header(appeared)
  end
end

function Bar:layout_pages(anchor, frame)
  local win = self:layout_row("page_win", anchor, frame, "tab-row")
  -- Nil for a row that is gone or was already open.
  if not win then return end
  self.page_row = {
    win = win, rows = {}, split = true,
    opts = {
      status = self.opts.status and function(item, animation)
        local shown
        for _, pane in ipairs(item.page.items) do
          local glyph, highlight, animated = self.opts.status(pane, animation)
          if glyph and (animated or not shown) then shown = { glyph, highlight, animated } end
          if animated then break end
        end
        if shown then return shown[1], shown[2], shown[3] end
      end,
    },
  }
end

function Bar:layout(anchor, layout)
  local frame, style = layout.bar, layout.bar_style
  if not frame then
    self:close()
    self.style = style
    return
  end
  if style == "vertical" then
    -- A sidebar with a header row says there what it is; one without it has its title in its border.
    -- An empty title takes the border's title away when the header comes back, as a window gets taller.
    local title = type(self.opts.title) == "function" and self.opts.title() or self.opts.title
    frame = vim.tbl_extend("force", frame,
      { title = title and not layout.header and { { "─" .. title, sidebar.border } } or "" })
  end
  if valid(self.win) and self.anchor == anchor and self.style == style then
    if not same_frame(self.win, frame) then api.nvim_win_set_config(self.win, frame) end
    self:layout_header(anchor, layout.header)
    return self:layout_pages(anchor, layout.tabs)
  end
  self:close()
  self.anchor, self.style = anchor, style
  self:layout_header(anchor, layout.header)
  self:layout_pages(anchor, layout.tabs)
  local buf = scratch_buffer(self.opts.filetype or "window-bar")
  self.win = require("luanphan.view_container.terminal").new_window(buf, false,
    vim.tbl_extend("force", frame, { style = "minimal" }))
  vim.w[self.win].luanphan_view_companion_anchor = anchor
  vim.w[anchor].luanphan_window_bar = self.win
  vim.wo[self.win].wrap = false
  vim.wo[self.win].winfixbuf = true
  if style == "vertical" then
    local win = self.win
    -- The sidebar has the background of the panes, also under its border: only a tab or a pane
    -- that is not the active one is dim. Its border is green while the cursor is in it.
    local highlights = "NormalFloat:Normal,CursorLine:Visual,FloatBorder:"
    vim.wo[self.win].cursorline = true
    vim.wo[self.win].cursorlineopt = "line"
    vim.wo[self.win].winhighlight = highlights .. sidebar.border
    api.nvim_create_autocmd({ "WinEnter", "WinLeave" }, {
      buffer = buf,
      callback = function(ev)
        if valid(win) then
          vim.wo[win].winhighlight = highlights .. (ev.event == "WinEnter" and "DiagnosticOk" or sidebar.border)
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
  vim.keymap.set("n", "e", function() self:rename() end, vim.tbl_extend("force", opts, { desc = "Rename" }))
  if self.opts.dismiss then
    vim.keymap.set("n", "d", function()
      local row = self:focused_row()
      if row and not row.tab and not row.saved then self.opts.dismiss(row.item or row.group.active) end
    end, opts)
  end
  for _, key in ipairs({ "<CR>", "o" }) do
    vim.keymap.set("n", key, function() self:select(self:focused_row()) end, opts)
  end
  -- Inside a tile <Tab> goes to the next tab; in the bar it goes back to the content.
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
  local cycle_session = self.opts.cycle_session
  require("luanphan.keybindings").bind_buffer(buf, "sidebar_nav", function(map)
    local nav = require("luanphan.keybindings").read().view_container_navigation
    map("n", nav.move_pane_down, function() self:move(1) end,
      vim.tbl_extend("force", opts, { desc = "Move sidebar item down" }))
    map("n", nav.move_pane_up, function() self:move(-1) end,
      vim.tbl_extend("force", opts, { desc = "Move sidebar item up" }))
    if cycle_session then
      map("n", nav.move_pane_left, function() cycle_session(-1) end,
        vim.tbl_extend("force", opts, { desc = "Previous tmux session" }))
      map("n", nav.move_pane_right, function() cycle_session(1) end,
        vim.tbl_extend("force", opts, { desc = "Next tmux session" }))
    end
    local to_content_dir = style == "horizontal" and "down" or "right"
    for _, name in ipairs({ "left", "down", "up", "right" }) do
      map("n", nav["focus_pane_" .. name], name == to_content_dir and function() self:focus_content() end or "<Nop>", opts)
    end
  end)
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
