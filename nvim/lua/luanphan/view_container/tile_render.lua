local M = {}
local geometry_mod = require("luanphan.view_container.geometry")
local window = require("luanphan.view_container.window")
local fit = require("luanphan.view_container.sidebar").fit
local inactive_tile_color = "LuanphanInactiveTile"
local inactive_border_color = "LuanphanInactiveTileBorder"
local input_border_color = "LuanphanTileInputBorder"
local thin_border = { "┌", "─", "┐", "│", "┘", "─", "└", "│" }
local heavy_border = { "┏", "━", "┓", "┃", "┛", "━", "┗", "┃" }
local ascii_border = { "+", "=", "+", "|", "+", "=", "+", "|" }

-- Survives a config reload so old tile autocmds are swept with it.
local tile_group = vim.api.nvim_create_augroup("LuanphanViewTiles", { clear = true })

local function input_mode()
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  return mode == "t" or mode == "i" or mode == "R"
end

local function focused_border(input)
  local chars = vim.o.ambiwidth == "double" and ascii_border or heavy_border
  local highlight = input and input_border_color or "DiagnosticOk"
  return vim.tbl_map(function(char) return { char, highlight } end, chars)
end

local function blend_color(color, target, amount)
  local result = 0
  for shift = 16, 0, -8 do
    local from = bit.band(bit.rshift(color, shift), 255)
    local to = bit.band(bit.rshift(target, shift), 255)
    result = result * 256 + math.floor(from + (to - from) * amount + 0.5)
  end
  return result
end

local function update_tile_colors()
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  local background = normal.bg
  if background then
    if normal.fg then normal.fg = blend_color(normal.fg, background, 0.32) end
    normal.bg = blend_color(background, 0, 0.45)
  end
  vim.api.nvim_set_hl(0, inactive_tile_color, normal)
  -- Only the inside of a tile is dim: its border has the background of the selected tab around it.
  vim.api.nvim_set_hl(0, inactive_border_color, { fg = normal.fg, bg = background, ctermfg = normal.ctermfg, ctermbg = normal.ctermbg })
  vim.api.nvim_set_hl(0, input_border_color, { fg = 0xfe8019, ctermfg = 208 })
end

update_tile_colors()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("LuanphanTileColors", { clear = true }),
  callback = update_tile_colors,
})

-- Containers that have shown tiles: the ones a drag can be for.
local tiled = setmetatable({}, { __mode = "k" })

-- Each new tile takes the second half of the last one. The splits alternate, starting with left and
-- right. Each tile takes a share of the room the tiles before it left, the tiles after it get the rest:
-- half, or what a drag of the line between them set (`shares`, by tile). Also returns those
-- lines: where each one's room starts along and across the split, its size, and the tile's part.
local function tile_geometry(geometry, count, shares, single_ratio, min_split_width)
  local base, padded = geometry, false
  if count == 1 then base, padded = geometry_mod.single_pane(geometry, single_ratio) end
  local preserve_width = count >= 2
    and geometry_mod.single_pane_split_width(geometry, single_ratio, min_split_width) or nil
  local inset = base.border == "none" and 0 or 2
  local last = { row = base.row, col = base.col, width = base.width + inset, height = base.height + inset }
  local tiles, dividers = { last }, {}
  for index = 2, count do
    local next_tile = vim.tbl_extend("force", {}, last)
    local vertical = index % 2 == 0
    local axis, offset = vertical and "width" or "height", vertical and "col" or "row"
    local share = shares and shares[index - 1]
    if share then
      last[axis] = math.floor(next_tile[axis] * share + 0.5)
    elseif index == 2 and preserve_width then
      last[axis] = preserve_width
    else
      last[axis] = math.floor(next_tile[axis] / 2)
    end
    dividers[index - 1] = {
      axis = axis, from = next_tile[offset], size = next_tile[axis], first = last[axis],
      cross_from = vertical and last.row or last.col, cross_size = vertical and last.height or last.width,
    }
    next_tile[axis] = next_tile[axis] - last[axis]
    next_tile[offset] = next_tile[offset] + last[axis]
    tiles[index], last = next_tile, next_tile
  end
  for _, tile in ipairs(tiles) do
    tile.width = tile.width - 2
    tile.height = tile.height - 2
    if tile.width < 1 or tile.height < 2 then return end
    tile.relative = geometry.relative
    tile.border = "single"
    tile.zindex = geometry.zindex
  end
  return tiles, dividers, padded
end

function M.can_tile(geometry, count)
  return tile_geometry(geometry, count) ~= nil
end

-- A tile's name is the title of its border, in the middle and in the border's color.
local function tile_title(self, win, border)
  local name = (self.tile_names or {})[vim.api.nvim_win_get_buf(win)]
  if not name then return end
  local color = type(border[2]) == "table" and border[2][2] or "FloatBorder"
  return { { "[" .. fit(name, vim.api.nvim_win_get_width(win) - 4) .. "]", color } }
end

local function set_tile_highlights(self, win, border, inactive)
  if not win or not vim.api.nvim_win_is_valid(win) then return end
  if border then
    local now, title = vim.api.nvim_win_get_config(win), tile_title(self, win, border)
    local changes = {}
    if not vim.deep_equal(now.border, border) then changes.border = border == thin_border and "single" or border end
    if title and not vim.deep_equal(now.title, title) then changes.title, changes.title_pos = title, "center" end
    if next(changes) then vim.api.nvim_win_set_config(win, changes) end
  end
  local current = vim.wo[win].winhighlight
  local highlights = current:gsub(",FloatBorder:" .. inactive_border_color, ""):gsub(":" .. inactive_tile_color .. "%f[,%z]", ":Normal")
  if inactive then
    highlights = highlights:gsub(":Normal%f[,%z]", ":" .. inactive_tile_color) .. ",FloatBorder:" .. inactive_border_color
  end
  if highlights ~= current then vim.wo[win].winhighlight = highlights end
end

local function close_backdrop(self)
  local win = self.tile_backdrop
  self.tile_backdrop = nil
  if win and vim.api.nvim_win_is_valid(win) then pcall(vim.api.nvim_win_close, win, true) end
end

-- Covers the padded strips beside a centered single tile with the panel's background so the editor
-- behind the float does not bleed through on either side.
local function sync_backdrop(self, anchor, geometry, padded)
  if not padded then return close_backdrop(self) end
  local inset = geometry.border == "none" and 0 or 2
  local frame = {
    relative = geometry.relative, row = geometry.row, col = geometry.col,
    width = geometry.width + inset, height = geometry.height + inset,
    border = "none", zindex = math.max(1, (geometry.zindex or 40) - 1), focusable = false,
  }
  local win = self.tile_backdrop
  if win and vim.api.nvim_win_is_valid(win) then
    local now = vim.api.nvim_win_get_config(win)
    if now.relative ~= frame.relative or now.row ~= frame.row or now.col ~= frame.col
      or now.width ~= frame.width or now.height ~= frame.height or now.zindex ~= frame.zindex then
      vim.api.nvim_win_set_config(win, frame)
    end
    vim.w[win].luanphan_view_companion_anchor = anchor
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden, vim.bo[buf].buftype, vim.bo[buf].swapfile, vim.bo[buf].modifiable = "wipe", "nofile", false, false
  win = require("luanphan.view_container.terminal").new_window(buf, false, vim.tbl_extend("force", frame, { style = "minimal" }))
  vim.w[win].luanphan_view_companion_anchor = anchor
  vim.w[win].luanphan_view_backdrop = true
  vim.wo[win].winfixbuf = true
  vim.wo[win].winhighlight = "NormalFloat:Normal"
  vim.api.nvim_create_autocmd("WinEnter", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        local target = vim.api.nvim_win_is_valid(win) and vim.w[win].luanphan_view_companion_anchor
        if vim.api.nvim_get_current_win() == win and target and vim.api.nvim_win_is_valid(target) then
          vim.api.nvim_set_current_win(target)
        end
      end)
    end,
  })
  self.tile_backdrop = win
end

local function reset_tiles(self, closing)
  local anchor = self.tile_anchor
  if anchor ~= closing then set_tile_highlights(self, anchor, nil, false) end
  close_backdrop(self)
  self.tile_anchor, self.tile_windows, self.tile_highlight_key, self.tile_dividers = nil, nil, nil, nil
  if self.tile_autocmd then
    pcall(vim.api.nvim_del_autocmd, self.tile_autocmd)
    self.tile_autocmd = nil
  end
  if anchor and vim.api.nvim_win_is_valid(anchor) then vim.w[anchor].luanphan_view_anchor = nil end
end

local function close_unused_tiles(anchor, retained)
  if not anchor then return end
  for _, win in ipairs(window.group_windows(anchor)) do
    if win ~= anchor and vim.api.nvim_win_is_valid(win) and vim.w[win].luanphan_view_anchor == anchor then
      if not retained or not vim.tbl_contains(retained, win) then vim.api.nvim_win_close(win, true) end
    end
  end
end

local function clear_tiles(self)
  local anchor = self.tile_anchor
  reset_tiles(self)
  close_unused_tiles(anchor)
end

-- Events pass `cached`: borders only change when the focused tile or the input mode changes,
-- and mode changes fire on every operator in any window.
function M.refresh_tile_highlights(self, cached)
  local anchor = self.tile_anchor
  if not anchor then return end
  if not vim.api.nvim_win_is_valid(anchor) then
    clear_tiles(self)
    return
  end
  local current = vim.api.nvim_get_current_win()
  local windows = self.tile_windows or {}
  local in_tiles = current == anchor or vim.tbl_contains(windows, current)
  local input = in_tiles and input_mode()
  local key = (in_tiles and current or 0) .. (input and ":input" or "")
  if cached and key == self.tile_highlight_key then return end
  self.tile_highlight_key = key
  local border = focused_border(input)
  local focused = current == anchor
  set_tile_highlights(self, anchor, focused and border or thin_border, not focused and next(windows) ~= nil)
  for _, win in pairs(windows) do
    set_tile_highlights(self, win, win == current and border or thin_border, win ~= current)
  end
end

-- The names of the panes on screen, by buffer.
function M.name_tiles(self, names)
  if vim.deep_equal(self.tile_names, names) then return end
  self.tile_names = names
  M.refresh_tile_highlights(self)
end

local function untile(self, anchor, context)
  if self.tile_anchor ~= anchor then return end
  local active = self:active(context)
  if active and not active.separate_window then
    local focus = self.tile_windows[active.id] == vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(anchor, active.bufnr)
    if focus then vim.api.nvim_set_current_win(anchor) end
  end
  clear_tiles(self)
end

local function tile(self, anchor, context, geometry, tabs, single_pane)
  if #tabs == 0 then return end
  local single_ratio, min_split_width = self:single_pane_config(single_pane, tabs[1])
  -- Dragged sizes are kept for each tab, in memory only; returning to one pane resets them so
  -- the next split can preserve the single pane's width without an old override shrinking it.
  local key = self:layout_key(context)
  if #tabs == 1 and self.tile_shares then self.tile_shares[key] = nil end
  local layout, dividers, padded = tile_geometry(geometry, #tabs, self.tile_shares and self.tile_shares[key],
    single_ratio, min_split_width)
  -- Sizes that no longer fit (the screen got smaller) give way to the default, then even split.
  if not layout then layout, dividers, padded = tile_geometry(geometry, #tabs, nil, single_ratio, min_split_width) end
  if not layout then layout, dividers, padded = tile_geometry(geometry, #tabs) end
  if not layout then return end
  if self.tile_anchor ~= anchor then
    clear_tiles(self)
    self.tile_anchor = anchor
    self.tile_autocmd = vim.api.nvim_create_autocmd({ "WinEnter", "WinClosed", "ModeChanged" }, {
      group = tile_group,
      callback = function(args)
        if args.event ~= "WinClosed" then return self:refresh_tile_highlights(true) end
        local win = tonumber(args.match)
        if win ~= anchor and vim.api.nvim_win_is_valid(win) and vim.w[win].luanphan_view_independent_tile then return end
        if win == anchor or vim.tbl_contains(self.tile_windows or {}, win) then
          reset_tiles(self, win)
          window.close_group(anchor, win)
        end
      end,
    })
  end
  local windows, panes = {}, {}
  local previous = self.tile_windows or {}
  local old_anchor_buf = vim.api.nvim_win_get_buf(anchor)
  local anchor_buf = old_anchor_buf
  if not vim.iter(tabs):any(function(tab) return tab.bufnr == anchor_buf and not tab.separate_window end) then
    local active = self:active(context)
    if active.separate_window then active = vim.iter(tabs):find(function(tab) return not tab.separate_window end) end
    if not active then return end
    anchor_buf = active.bufnr
  end
  -- Detach an outgoing terminal before resizing its anchor.
  local scratch
  for index, tab in ipairs(tabs) do
    local is_anchor = tab.bufnr == anchor_buf
    local win = is_anchor and anchor or previous[tab.id]
    local opened = not win or not vim.api.nvim_win_is_valid(win)
    local frame = layout[index]
    if opened then
      local function open() return require("luanphan.view_container.terminal").open_window(tab.bufnr, false, frame) end
      win = tab.separate_window and require("luanphan.view_container.editor").open_window(anchor, open) or open()
    else
      if is_anchor and anchor_buf ~= old_anchor_buf and vim.bo[old_anchor_buf].buftype == "terminal"
        and (vim.api.nvim_win_get_width(win) ~= frame.width or vim.api.nvim_win_get_height(win) ~= frame.height) then
        scratch = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_win_set_buf(win, scratch)
      end
      -- A tile already in place is left alone: setting its frame again would also put back the
      -- plain border, and the focused tile's border would blink on every move between tiles.
      local now = vim.api.nvim_win_get_config(win)
      if now.relative ~= frame.relative or now.row ~= frame.row or now.col ~= frame.col or now.width ~= frame.width
        or now.height ~= frame.height or now.zindex ~= frame.zindex then
        -- A tile that moves keeps its border: the focused one would blink plain otherwise.
        vim.api.nvim_win_set_config(win, vim.tbl_extend("force", frame, { border = now.border }))
      end
    end
    vim.w[win].luanphan_view_anchor = anchor
    vim.w[win].luanphan_view_independent_tile = tab.separate_window or nil
    if not is_anchor then windows[tab.id] = win end
    if vim.api.nvim_win_get_buf(win) ~= tab.bufnr then
      vim.api.nvim_win_set_buf(win, tab.bufnr)
    end
    self:render(win, context, tab)
    panes[#panes + 1] = { win = win, tab = tab, opened = opened }
  end
  if anchor_buf ~= old_anchor_buf and vim.tbl_contains(previous, vim.api.nvim_get_current_win())
    and vim.api.nvim_get_current_buf() == anchor_buf then
    vim.api.nvim_set_current_win(anchor)
  end
  if scratch then vim.api.nvim_buf_delete(scratch, { force = true }) end
  self.tile_windows = windows
  self.tile_order = vim.tbl_map(function(pane) return pane.win end, panes)
  self.tile_dividers, self.tile_share_key, self.tile_frame = dividers, key, { geometry, #tabs, single_ratio, min_split_width }
  tiled[self] = true
  sync_backdrop(self, anchor, geometry, padded)
  close_unused_tiles(anchor, windows)
  return panes
end

-- The tiles on screen go back to the even split.
function M.reset_tile_sizes(self)
  if not self.tile_anchor then return end
  local geometry, count, single_ratio, min_split_width = unpack(self.tile_frame or {})
  local preserved = geometry and count and count >= 2
    and geometry_mod.single_pane_split_width(geometry, single_ratio, min_split_width)
  local current = self.tile_shares and self.tile_shares[self.tile_share_key]
  if preserved then
    if current and vim.deep_equal(current, { [1] = 0.5 }) then return end
    self.tile_shares = self.tile_shares or {}
    self.tile_shares[self.tile_share_key] = { [1] = 0.5 }
    return self:relayout()
  end
  if not current then return end
  self.tile_shares[self.tile_share_key] = nil
  self:relayout()
end

-- The left side of the closest left and right split that holds the focused tile takes `share` of
-- its width. The splits around that one keep their sizes.
function M.shift_tiles(self, share)
  if not self.tile_anchor then return end
  local focused = vim.iter(self.tile_order):enumerate():find(function(_, win) return win == vim.api.nvim_get_current_win() end)
  if not focused then return end
  -- Line N has tile N on one side and all the later tiles on the other.
  local line = math.min(focused, #self.tile_dividers)
  while line > 0 and self.tile_dividers[line].axis ~= "width" do line = line - 1 end
  if line == 0 then return end
  self.tile_shares = self.tile_shares or {}
  local shares = vim.tbl_extend("force", {}, self.tile_shares[self.tile_share_key] or {})
  shares[line] = share
  local geometry, count, single_ratio, min_split_width = unpack(self.tile_frame)
  if not tile_geometry(geometry, count, shares, single_ratio, min_split_width) then return end
  self.tile_shares[self.tile_share_key] = shares
  self:relayout()
end

-- Dragging the line between two tiles with the mouse moves it. The line is the two border
-- columns (or rows) where a tile meets the ones after it.
local drag

local function divider_at(row, col)
  local found, front
  for self in pairs(tiled) do
    local anchor = self.tile_anchor
    local config = anchor and vim.api.nvim_win_is_valid(anchor) and vim.api.nvim_win_get_config(anchor)
    -- Of two panels on screen, the one in front gets the drag.
    if config and not config.hide and (not front or config.zindex > front) then
      for index, divider in ipairs(self.tile_dividers or {}) do
        local along, across = col, row
        if divider.axis == "height" then along, across = row, col end
        local grab = along - divider.from - divider.first
        if (grab == -1 or grab == 0) and across >= divider.cross_from
          and across < divider.cross_from + divider.cross_size then
          found, front = { self = self, index = index, divider = divider, grab = grab }, config.zindex
          break
        end
      end
    end
  end
  return found
end

local function drag_to(row, col)
  local self, divider = drag.self, drag.divider
  local least = divider.axis == "width" and 8 or 4
  if divider.size < 2 * least then return end
  local along = divider.axis == "width" and col or row
  local first = math.max(least, math.min(divider.size - least, along - drag.grab - divider.from))
  if first == (drag.first or divider.first) then return end
  local geometry, count, single_ratio, min_split_width = unpack(self.tile_frame)
  self.tile_shares = self.tile_shares or {}
  local shares = vim.tbl_extend("force", {}, self.tile_shares[self.tile_share_key] or {})
  shares[drag.index] = first / divider.size
  if not tile_geometry(geometry, count, shares, single_ratio, min_split_width) then return end
  drag.first, self.tile_shares[self.tile_share_key] = first, shares
  if drag.pending then return end
  drag.pending = true
  local moving = drag
  vim.schedule(function()
    moving.pending = nil
    if self.tile_anchor then self:relayout() end
  end)
end

local mouse_keys = {
  [vim.keycode("<LeftMouse>")] = "press", [vim.keycode("<LeftDrag>")] = "drag", [vim.keycode("<LeftRelease>")] = "release",
}
-- Seen before the key reaches its window: an empty string takes the key away from it.
vim.on_key(function(key)
  local event = mouse_keys[key]
  if not event or (event ~= "press" and not drag) then return end
  local ok, taken = pcall(function()
    local mouse = vim.fn.getmousepos()
    local row, col = mouse.screenrow - 1, mouse.screencol - 1
    if event == "press" then
      drag = divider_at(row, col)
      return drag ~= nil
    end
    if event == "drag" then drag_to(row, col) else drag = nil end
    return true
  end)
  if not ok then drag = nil end
  if ok and taken then return "" end
end, vim.api.nvim_create_namespace("LuanphanTileResize"))

function M.display(self, anchor, context, geometry, style, visible_tabs, single_pane)
  self.display_style = style
  local panes = (style == "tile" or visible_tabs)
    and tile(self, anchor, context, geometry, visible_tabs or self:tabs(context), single_pane)
  if panes then return panes end
  untile(self, anchor, context)
  local single_ratio = self:single_pane_config(single_pane, self:active(context))
  local frame, padded = geometry_mod.single_pane(geometry, single_ratio)
  sync_backdrop(self, anchor, geometry, padded)
  vim.api.nvim_win_set_config(anchor, frame)
end

return M
