local M = {}
local titles = {}
local window_tabs = vim.api.nvim_create_namespace("LuanphanWindowTabs")

-- What a pane calls itself: its program's title.
function M.own_label(bufnr, fallback)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return ""
  end
  local label = vim.b[bufnr].term_title
  if titles[bufnr] then label = titles[bufnr](bufnr, label) end
  if type(label) ~= "string" or label == "" or label == vim.api.nvim_buf_get_name(bufnr) then
    label = fallback or vim.b[bufnr].luanphan_view_label or ""
  end
  return (label:gsub("[%c]", " "))
end

-- The name the user gave a pane, or what it calls itself.
function M.tab_label(bufnr, fallback)
  local name = vim.api.nvim_buf_is_valid(bufnr) and vim.b[bufnr].luanphan_view_name
  return name and name ~= "" and name or M.own_label(bufnr, fallback)
end

function M.bind_title(buf, callback)
  if titles[buf] then return end
  titles[buf] = callback
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function() titles[buf] = nil end,
  })
end

-- A buffer shown in a window for the first time comes without a winbar. Give the window its bar row
-- before a new terminal starts there, so the terminal starts at its final height.
function M.reserve(self, win)
  if self.opts.paged then return end
  if vim.api.nvim_get_option_value("winbar", { win = win }) == "" then
    vim.api.nvim_set_option_value("winbar", "%#TabLineFill# ", { win = win, scope = "local" })
  end
end

local function tab_text(label, selected)
  if selected then return " [" .. label .. "] ", "TabLineSel" end
  return " " .. label .. " ", "TabLine"
end

local function set_label(tab, title)
  if title then M.bind_title(tab.bufnr, title) end
  vim.b[tab.bufnr].luanphan_view_label = tab.label
end

function M.format(tabs, active, title)
  local parts = {}
  for _, tab in ipairs(tabs) do
    local selected = active and tab.id == active.id and tab.bufnr == active.bufnr
    local label = tab.title and tab.title:gsub("%%", "%%%%")
    if not label then
      set_label(tab, title)
      label = string.format("%%{v:lua.require'luanphan.view_container'.tab_label(%d)}", tab.bufnr)
    end
    local text, highlight = tab_text(label, selected)
    parts[#parts + 1] = "%#" .. highlight .. "#"
    parts[#parts + 1] = text
  end
  parts[#parts + 1] = "%#TabLineFill#"
  return table.concat(parts)
end

function M.render(self, win, context, single_tab)
  if not win or not vim.api.nvim_win_is_valid(win) then return end
  context = context or self:context()
  local tabs = single_tab and { single_tab } or self:tabs(context)
  -- A tile's name is in its border.
  if self.opts.paged then
    for _, tab in ipairs(tabs) do
      if not tab.title then set_label(tab, self.opts.title) end
    end
    return
  end
  vim.wo[win].winbar = M.format(tabs, single_tab or self:active(context, tabs), self.opts.title)
end

function M.render_windows(bar)
  local labels, highlights, columns, icons, details = {}, {}, {}, {}, {}
  local focused = vim.api.nvim_get_current_win() == bar.win
  local col = 0
  bar.animating = false
  for index, row in ipairs(bar.rows) do
    local label = row.group.title
    -- A group's own details follow its title, each `{ text, highlight }`.
    local parts = {}
    for _, part in ipairs(row.group.details or {}) do
      parts[#parts + 1] = { #label, #label + #part[1], part[2] }
      label = label .. part[1]
    end
    local item = row.active or row.group.active
    -- As in the sidebar: the icon of what runs the item, the item's icon, then its status.
    local icon_at
    if item and item.icon and item.icon ~= "" then
      local lead_icon = item.lead_icon or ""
      icon_at = #label + 1 + #lead_icon
      label = label .. " " .. lead_icon .. item.icon
    end
    if item and bar.opts.status then
      local glyph, _, animated = bar.opts.status(item, bar.frame)
      if animated then bar.animating = true end
      if glyph then label = label .. " " .. glyph end
    end
    local active = (focused and index == bar.selected) or (not focused and row.active)
    labels[index], highlights[index] = tab_text(label, active)
    -- What leads the label: " [" or " ".
    local lead = active and 2 or 1
    -- The row of tabs is split evenly, with each label in the middle of its part. They look like the
    -- tiles: the selected one has the panel's background, the others are dim.
    if bar.split then
      local part = math.floor(index * vim.api.nvim_win_get_width(bar.win) / #bar.rows) - col
      local room = math.max(0, part - vim.fn.strdisplaywidth(label))
      lead = math.floor(room / 2)
      labels[index] = (" "):rep(lead) .. label .. (" "):rep(room - lead)
      highlights[index] = active and "Title" or "LuanphanInactiveTile"
    end
    for _, part in ipairs(parts) do part[1], part[2] = part[1] + lead, part[2] + lead end
    details[index] = parts
    if icon_at and item.icon_hl then icons[index] = { icon_at + lead, icon_at + lead + #item.icon, item.icon_hl } end
    col = col + vim.fn.strdisplaywidth(labels[index])
    columns[index] = col
  end
  bar.columns = columns
  local buf = vim.api.nvim_win_get_buf(bar.win)
  local value, colors = table.concat(labels), table.concat(highlights, ",")
  if vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == value and bar.colors == colors then return end
  bar.colors = colors
  local ignored = vim.o.eventignore
  vim.o.eventignore = ignored == "" and "OptionSet" or ignored .. ",OptionSet"
  vim.bo[buf].modifiable = true
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, 0, 1, false, { value })
  vim.bo[buf].modifiable = false
  vim.o.eventignore = ignored
  if not ok then error(err) end
  vim.api.nvim_buf_clear_namespace(buf, window_tabs, 0, -1)
  local offset = 0
  for index, text in ipairs(labels) do
    vim.api.nvim_buf_set_extmark(buf, window_tabs, 0, offset, { end_col = offset + #text, hl_group = highlights[index] })
    -- Above the tab highlight (default extmark priority 4096), so focus and selection keep the
    -- icon's and the details' own color.
    local marks = vim.list_extend({ icons[index] }, details[index])
    for _, mark in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(buf, window_tabs, 0, offset + mark[1],
        { end_col = offset + mark[2], hl_group = mark[3], priority = 4097 })
    end
    offset = offset + #text
  end
end

return M
