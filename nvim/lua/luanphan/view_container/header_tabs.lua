-- A one-row tab strip across the top of a panel, above its window bar and body. The owner gives the
-- tabs ({ label, current }) and what selecting one does; the strip only draws and picks them.
-- Keys inside: h/l or <S-Tab>/<Tab> switch to the previous/next tab and stay in the strip; <CR>/o or
-- <C-j> go back down to the panel; <leader>e goes to the panel's sidebar and <leader>E back to where
-- the strip was entered from. A click selects the clicked tab.
local M = {}
local api = vim.api
local tabs = require("luanphan.view_container.tab_render")
local namespace = api.nvim_create_namespace("LuanphanHeaderTabs")

local Header = {}
Header.__index = Header

local function valid(win)
  return win and api.nvim_win_is_valid(win)
end

function Header:render()
  if not valid(self.win) then return end
  local items = self.opts.tabs()
  self.items = items
  local focused = api.nvim_get_current_win() == self.win
  for index, item in ipairs(items) do
    if not focused and item.current then self.selected = index end
  end
  self.selected = math.max(1, math.min(self.selected, #items))
  local line, marks = "", {}
  self.columns = {}
  for index, item in ipairs(items) do
    local text, highlight = tabs.tab_text(item.label, index == self.selected)
    marks[index] = { #line, #line + #text, highlight }
    line = line .. text
    self.columns[index] = vim.fn.strdisplaywidth(line)
  end
  local buf = api.nvim_win_get_buf(self.win)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, { line })
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  for _, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, namespace, 0, mark[1], { end_col = mark[2], hl_group = mark[3] })
  end
end

function Header:select(index)
  local item = self.items and self.items[index]
  if not item then return end
  if item.current then return self:leave() end
  self.opts.select(item)
end

-- Back to the window the strip was entered from, or the panel's main window.
function Header:leave()
  local target = valid(self.return_win) and self.return_win or self.anchor
  if valid(target) then api.nvim_set_current_win(target) end
end

function Header:focus()
  if not valid(self.win) then return false end
  local current = api.nvim_get_current_win()
  if current ~= self.win then self.return_win = current end
  vim.cmd.stopinsert()
  api.nvim_set_current_win(self.win)
  return true
end

-- After a switch the panel lays out a new strip, possibly once a remote host answers; focus it then.
function Header:refocus_later()
  local token = {}
  self.refocus = token
  local function try()
    if self.refocus == token and valid(self.win) then
      self.refocus = nil
      self:focus()
    end
  end
  self.try_refocus = function() vim.schedule(try) end
  vim.schedule(try)
  vim.defer_fn(function() if self.refocus == token then self.refocus = nil end end, 15000)
end

function Header:close()
  local win = self.win
  self.win, self.anchor = nil, nil
  if valid(win) then api.nvim_win_close(win, true) end
end

function Header:layout(anchor, frame)
  if not frame then return self:close() end
  if valid(self.win) and self.anchor == anchor then
    api.nvim_win_set_config(self.win, frame)
    return self:render()
  end
  self:close()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "view-header-tabs"
  self.win, self.anchor = api.nvim_open_win(buf, false, vim.tbl_extend("force", frame, { style = "minimal" })), anchor
  -- A companion belongs to the panel's window group: it moves, hides, and closes with the panel.
  vim.w[self.win].luanphan_view_companion_anchor = anchor
  vim.w[anchor].luanphan_view_header = self.win
  vim.wo[self.win].winhighlight = "NormalFloat:TabLineFill"
  vim.wo[self.win].wrap = false
  vim.wo[self.win].winfixbuf = true

  local opts = { buffer = buf, silent = true, nowait = true }
  for key, step in pairs({ h = -1, l = 1, ["<S-Tab>"] = -1, ["<Tab>"] = 1 }) do
    vim.keymap.set("n", key, function()
      local item
      if #self.items < 2 then return end
      self.selected = (self.selected - 1 + step) % #self.items + 1
      item = self.items[self.selected]
      self:render()
      if item.current then return end
      self:refocus_later()
      self.opts.select(item)
    end, opts)
  end
  for _, key in ipairs({ "<CR>", "o" }) do
    vim.keymap.set("n", key, function() self:select(self.selected) end, opts)
  end
  vim.keymap.set("n", "<C-j>", function() self:leave() end, opts)
  vim.keymap.set("n", "<leader>E", function() self:leave() end, vim.tbl_extend("force", opts, { desc = "Leave the header tabs" }))
  vim.keymap.set("n", "<leader>e", function()
    local sidebar = valid(self.anchor) and vim.w[self.anchor].luanphan_window_bar
    if valid(sidebar) and api.nvim_win_get_config(sidebar).focusable ~= false then
      api.nvim_set_current_win(sidebar)
    else
      self:leave()
    end
  end, vim.tbl_extend("force", opts, { desc = "Focus the panel's window bar" }))
  vim.keymap.set("n", "<LeftRelease>", function()
    local mouse = vim.fn.getmousepos()
    if mouse.winid ~= self.win then return end
    local index = vim.iter(self.columns):enumerate():find(function(_, col) return mouse.wincol <= col end)
    if index then self:select(index) end
  end, opts)
  api.nvim_create_autocmd({ "WinEnter", "WinLeave" }, {
    buffer = buf,
    callback = function() vim.schedule(function() self:render() end) end,
  })
  self:render()
  if self.refocus then self.try_refocus() end
end

function M.create(opts)
  return setmetatable({ opts = opts, selected = 1, items = {} }, Header)
end

return M
