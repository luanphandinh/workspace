local M = {}
local api = vim.api
local editor = require("luanphan.view_container.editor")
local ns = api.nvim_create_namespace("LuanphanWindowBar")
local status_ns = api.nvim_create_namespace("LuanphanWindowBarStatus")
local active_ns = api.nvim_create_namespace("LuanphanWindowBarActive")
local finished_ns = api.nvim_create_namespace("LuanphanWindowBarFinished")
local window_title = "LuanphanWindowBarTitle"
local finished_row = "LuanphanWindowBarFinished"
local tab_heading = "LuanphanWindowBarTab"
local tab_pane, active_tab_pane = "LuanphanWindowBarTabPane", "LuanphanWindowBarTabPaneActive"
-- The sidebar's border: the color of a float's border on the panes' background.
M.border = "LuanphanWindowBarBorder"

-- A highlight's own colors, at the end of its links. Not nvim_get_hl's `link = false`: that one
-- goes through what the window the cursor is in shows the highlight as.
local function colors(name)
  local highlight = api.nvim_get_hl(0, { name = name })
  for _ = 1, 8 do
    if not highlight.link then break end
    highlight = api.nvim_get_hl(0, { name = highlight.link })
  end
  return highlight
end

local function set_title_highlight()
  local directory = api.nvim_get_hl(0, { name = "Directory", link = false })
  directory.bold = true
  api.nvim_set_hl(0, window_title, directory)
  -- A pane that finished out of focus: green background.
  local ok = api.nvim_get_hl(0, { name = "DiagnosticOk", link = false })
  local normal = api.nvim_get_hl(0, { name = "Normal", link = false })
  api.nvim_set_hl(0, finished_row, { bg = ok.fg, fg = normal.bg, bold = true })
  -- Under a workspace's tabs: the tab names and the active pane stand out, the other panes are dim.
  api.nvim_set_hl(0, tab_heading, { fg = normal.fg })
  api.nvim_set_hl(0, tab_pane, { fg = api.nvim_get_hl(0, { name = "Comment", link = false }).fg })
  api.nvim_set_hl(0, active_tab_pane, { fg = normal.fg, bold = true })
  api.nvim_set_hl(0, M.border, { fg = colors("FloatBorder").fg, bg = colors("Normal").bg })
end

set_title_highlight()
api.nvim_create_autocmd("ColorScheme", {
  group = api.nvim_create_augroup("LuanphanWindowBarTitle", { clear = true }),
  callback = set_title_highlight,
})

local function fit(text, width)
  if width < 1 then return "" end
  if vim.fn.strdisplaywidth(text) <= width then return text end
  local characters = width - 1
  local prefix = vim.fn.strcharpart(text, 0, characters, true)
  while vim.fn.strdisplaywidth(prefix) >= width do
    characters = characters - 1
    prefix = vim.fn.strcharpart(text, 0, characters, true)
  end
  return prefix .. "…"
end

M.fit = fit

function M.page_title(page)
  return page.title and page.title ~= "" and page.title or page.items[1].label
end

local function tab_text(row, width)
  return fit(row.saved and "Saved" or M.page_title(row.tab), width - row.prefix_width)
end

-- A pane's text. The only pane of a tab stands for the tab too: "tab - pane", or the pane's name for a
-- tab without a name of its own.
local function item_text(row, label)
  local name = row.only_of and not row.only_of.auto_named and row.only_of.title
  return fit(name and name ~= "" and name ~= label and name .. " - " .. label or label, row.label_width)
end

-- What a workspace lists: its panes under a heading for each of its tabs, and its saved sessions
-- under one of their own. A workspace with a single tab has no such headings, and neither has a tab
-- with a single pane.
local function sections(group, editors)
  local pages, list, listed = group.pages or {}, {}, 0
  if #pages < 2 then
    list[1] = { items = vim.list_slice(group.items) }
  else
    for index, page in ipairs(pages) do
      list[index] = { items = vim.list_slice(page.items), heading = { tab = page, index = index } }
      listed = listed + #page.items
    end
    local rest = vim.list_slice(group.items, listed + 1)
    if #rest > 0 then list[#list + 1] = { items = rest, heading = { saved = true } } end
  end
  for _, item in ipairs(editors or {}) do
    -- The editor's tile is in the tab of the pane it was opened from.
    local section = vim.iter(list):find(function(candidate)
      return vim.iter(candidate.items):any(function(pane) return pane.id == item.host end)
    end) or list[1]
    table.insert(section.items, math.min(item.position or #section.items + 1, #section.items + 1), item)
    section.editor = true
  end
  for index, page in ipairs(pages) do
    if #page.items == 1 and not list[index].editor then
      list[index].heading, list[index].only_of, list[index].tab_index = nil, page, index
    end
  end
  return list
end

local bufferless = 2 ^ 30

function M.statuses(bar)
  if not bar:visible() then return end
  local buf = api.nvim_win_get_buf(bar.win)
  bar.animating = false
  for index, row in ipairs(bar.rows) do
    local finished = row.item and bar.opts.finished and bar.opts.finished(row.item) or false
    if row.item and finished ~= (row.finished or false) then
      local id = row.item.bufnr or bufferless + index
      if finished then
        api.nvim_buf_set_extmark(buf, finished_ns, index - 1, 0, { id = id, line_hl_group = finished_row, priority = 4097 })
      else
        pcall(api.nvim_buf_del_extmark, buf, finished_ns, id)
      end
      row.finished = finished
    end
    if row.status_col then
      local glyph, highlight, animated = bar.opts.status(row.item, bar.frame)
      if animated then bar.animating = true end
      if glyph ~= row.glyph or highlight ~= row.highlight then
        -- The mark of a pane that has no buffer yet is numbered by its row, past any buffer.
        local id = row.item.bufnr or bufferless + index
        if glyph then
          api.nvim_buf_set_extmark(buf, status_ns, index - 1, 0, {
            id = id, virt_text = { { glyph, highlight } },
            virt_text_win_col = row.status_col, hl_mode = "combine",
          })
        else
          api.nvim_buf_del_extmark(buf, status_ns, id)
        end
        row.glyph, row.highlight = glyph, highlight
      end
    end
  end
end

local function mark_active(bar, row)
  local buf = api.nvim_win_get_buf(bar.win)
  if row then
    local in_tab = bar.rows[row].nested or bar.rows[row].only_of and #bar.rows[row].group.pages > 1
    local group = in_tab and active_tab_pane or "Title"
    api.nvim_buf_set_extmark(buf, active_ns, row - 1, 0, { id = 1, line_hl_group = group })
  else
    api.nvim_buf_del_extmark(buf, active_ns, 1)
  end
  bar.active_row = row
end

function M.follow(bar, bufnr, keep_cursor)
  local row = bar.rows_by_buffer and bar.rows_by_buffer[bufnr]
  if not row then return end
  if row ~= bar.active_row then mark_active(bar, row) end
  if not keep_cursor and api.nvim_win_get_cursor(bar.win)[1] ~= row then api.nvim_win_set_cursor(bar.win, { row, 0 }) end
end

local function history_width(offsets)
  local width = 2
  for _, offset in pairs(offsets) do width = math.max(width, #tostring(offset)) end
  return width
end

-- Focus changes only the digits between the two spaces in each row's prefix.
-- Keeping both spaces also keeps the label and highlight extmark boundaries intact.
function M.update_history(bar, offsets)
  local digits = history_width(offsets)
  if digits ~= bar.history_width then return false end
  local buf
  for id in pairs(bar.live_items) do
    local index = bar.rows_by_buffer[id]
    local row = index and bar.rows[index]
    if row and row.item and row.item.bufnr == id and row.offset ~= offsets[id] then
      if not buf then
        buf = api.nvim_win_get_buf(bar.win)
        vim.bo[buf].modifiable = true
      end
      row.offset = offsets[id]
      api.nvim_buf_set_text(buf, index - 1, 1, index - 1, 1 + digits,
        { string.format("%" .. digits .. "s", row.offset or "") })
    end
  end
  if buf then vim.bo[buf].modifiable = false end
  return true
end

function M.render(bar, groups, active, offsets)
  local lines, rows, rows_by_buffer = {}, {}, {}
  local editors = editor.sidebar_items(bar.anchor, groups)
  local width = api.nvim_win_get_width(bar.win) - 1
  local digits = history_width(offsets)
  bar.history_width = digits
  -- Each level is one step further in than the one above: the colors tell them apart. The jump
  -- numbers take a column of their own.
  local indent = bar.numbered and (" "):rep(digits + 2) or "  "
  local number = " %" .. digits .. "s "
  for index, group in ipairs(groups) do
    local folded = bar.folded[group.id]
    local prefix = (folded and "▸ " or " ") .. ("[%d] "):format(index)
    lines[#lines + 1] = fit(prefix .. group.title, width)
    rows[#rows + 1] = { group = group, groups = groups, index = index }
    local items, item_index = {}, 0
    for _, section in ipairs(sections(group, editors[group.id])) do
      if section.heading then items[#items + 1] = { heading = section.heading } end
      for _, item in ipairs(section.items) do
        local only = section.only_of and item == section.only_of.items[1]
        items[#items + 1] = { item = item, page = (section.heading or {}).tab, nested = section.heading ~= nil,
          only_of = only and section.only_of or nil, tab_index = only and section.tab_index or nil }
      end
    end
    for _, entry in ipairs(items) do
      local item = entry.item
      if not item then
        if not folded then
          local row = vim.tbl_extend("error", { group = group, prefix_width = #indent }, entry.heading)
          rows[#rows + 1], lines[#lines + 1] = row, indent .. tab_text(row, width)
        end
        goto continue
      end
      if not item.separate_window then item_index = item_index + 1 end
      if item.bufnr and item.bufnr == active and not item.separate_window then group.active = item end
      if not folded then
        local offset = (bar.numbered and string.format(number, offsets[item.bufnr] or "") or indent)
          .. (entry.nested and " " or "")
        -- From the right edge: the status, the item's icon, then the icon of what runs it
        -- (`lead_icon`), which ends where it starts. Each has its own column, so they line up
        -- down the rows.
        local icon, lead = item.icon or "", item.lead_icon or ""
        local status_col = bar.opts.status and width - 1 or nil
        local icon_col = (status_col and status_col - 1 or width) - vim.fn.strdisplaywidth(icon)
        local lead_col = icon_col - vim.fn.strdisplaywidth(lead)
        local left = icon == "" and (status_col or width) or lead ~= "" and lead_col or icon_col
        local label_width = bar.opts.status and left - #offset - 1 or left - #offset
        local row = {
          group = group, page = entry.page, nested = entry.nested, only_of = entry.only_of, tab_index = entry.tab_index,
          item = item, index = not item.separate_window and item_index or nil,
          offset = offsets[item.bufnr], prefix_width = #offset, icon_col = icon_col, label_width = label_width,
          lead_col = icon ~= "" and lead ~= "" and lead_col or nil,
        }
        if bar.opts.status and label_width >= 0 and not item.separate_window then
          row.status_col = status_col
        end
        rows[#rows + 1] = row
        lines[#lines + 1] = offset .. item_text(row, item.label)
      end
      if item.bufnr then rows_by_buffer[item.bufnr] = #rows end
      ::continue::
    end
  end
  local buf = api.nvim_win_get_buf(bar.win)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  api.nvim_buf_clear_namespace(buf, status_ns, 0, -1)
  api.nvim_buf_clear_namespace(buf, finished_ns, 0, -1)
  for index, row in ipairs(rows) do
    if row.tab or row.saved then
      api.nvim_buf_set_extmark(buf, ns, index - 1, 0, { line_hl_group = row.tab and tab_heading or "Comment" })
    elseif not row.item then
      local heading = { line_hl_group = window_title }
      if row.index > 1 then
        heading.virt_lines = { { { " " } } }
        heading.virt_lines_above = true
      end
      api.nvim_buf_set_extmark(buf, ns, index - 1, 0, heading)
      -- A note at the heading's right edge, such as what the workspace changed.
      local note = bar.opts.group_note and bar.opts.group_note(row.group, function()
        if bar:visible() then bar:redraw(true) end
      end)
      if note then
        api.nvim_buf_set_extmark(buf, ns, index - 1, 0, { virt_text = note, virt_text_pos = "right_align" })
      end
    else
      if row.nested then
        -- Below the active pane's own highlight, which has the default priority of 4096.
        api.nvim_buf_set_extmark(buf, ns, index - 1, 0, { line_hl_group = tab_pane, priority = 4095 })
      end
      api.nvim_buf_set_extmark(buf, ns, index - 1, 0, { end_col = row.prefix_width, hl_group = "Comment" })
      if row.item.icon and row.icon_col >= row.prefix_width then
        api.nvim_buf_set_extmark(buf, ns, index - 1, 0, {
          virt_text = { { row.item.icon, row.item.icon_hl or "Comment" } }, virt_text_win_col = row.icon_col,
          hl_mode = "combine",
        })
      end
      if row.lead_col and row.lead_col >= row.prefix_width then
        api.nvim_buf_set_extmark(buf, ns, index - 1, 0, {
          virt_text = { { row.item.lead_icon, "Comment" } }, virt_text_win_col = row.lead_col, hl_mode = "combine",
        })
      end
    end
  end
  local selection = rows_by_buffer[active]
  bar.rows, bar.rows_by_buffer = rows, rows_by_buffer
  mark_active(bar, selection)
  M.statuses(bar)
  return selection
end

function M.update_title(bar, bufnr, label)
  local buf = api.nvim_win_get_buf(bar.win)
  for index, row in ipairs(bar.rows) do
    -- A tab without a name of its own goes by its first pane's.
    if row.tab and row.tab.items[1].bufnr == bufnr then
      -- Only the text after the indent: replacing the whole line moves its color to the row below.
      local line = api.nvim_buf_get_lines(buf, index - 1, index, false)[1]
      vim.bo[buf].modifiable = true
      api.nvim_buf_set_text(buf, index - 1, row.prefix_width, index - 1, #line,
        { tab_text(row, api.nvim_win_get_width(bar.win) - 1) })
      vim.bo[buf].modifiable = false
    end
    if row.item and row.item.bufnr == bufnr then
      local line = api.nvim_buf_get_lines(buf, index - 1, index, false)[1]
      vim.bo[buf].modifiable = true
      api.nvim_buf_set_text(buf, index - 1, row.prefix_width, index - 1, #line, { item_text(row, label) })
      vim.bo[buf].modifiable = false
      return
    end
  end
end

return M
