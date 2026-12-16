local M = {}
local appearance_options = {
  "number", "relativenumber", "numberwidth", "signcolumn", "statuscolumn", "foldcolumn",
  "cursorline", "cursorlineopt", "cursorcolumn", "colorcolumn",
  "wrap", "linebreak", "breakindent", "breakindentopt", "showbreak", "list", "listchars",
  "scrolloff", "sidescrolloff", "winhighlight", "winblend", "winbar",
}

function M.appearance(win)
  local options = {}
  local scope = win and { win = win } or { scope = "global" }
  for _, name in ipairs(appearance_options) do
    options[name] = vim.api.nvim_get_option_value(name, scope)
  end
  return options
end

-- What a window showing a file looks like: the configured options, taken once at startup. They
-- cannot be read later: every window keeps its own copy of the "global" values, and a panel
-- tile's or the file tree's copy holds that window's looks.
local defaults

function M.remember_defaults()
  defaults = M.appearance()
end

function M.defaults()
  return defaults or M.appearance()
end

function M.set_default(name, value)
  if defaults then defaults[name] = value end
end

-- Opens a window for files with a split command. A new window copies the options of the window
-- it is split from; split from a panel tile or the file tree, it and every file opened in it
-- would look like that one (no line numbers, the tile's colors).
function M.open(command)
  vim.cmd(command)
  local win = vim.api.nvim_get_current_win()
  for name, value in pairs(M.defaults()) do
    vim.api.nvim_set_option_value(name, value, { win = win })
  end
  return win
end

function M.apply_appearance(win, options)
  local scope = { win = win, scope = "local" }
  for _, name in ipairs(appearance_options) do
    local value = options[name]
    if value ~= nil and vim.api.nvim_get_option_value(name, { win = win }) ~= value then
      vim.api.nvim_set_option_value(name, value, scope)
    end
  end
end

function M.is_editor(win)
  if not win or not vim.api.nvim_win_is_valid(win) then return false end
  if vim.api.nvim_win_get_config(win).relative ~= "" or vim.wo[win].winfixbuf then return false end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.bo[buf].buftype == "" and vim.bo[buf].filetype ~= "NvimTree"
end

function M.find(source)
  local previous = vim.fn.win_getid(vim.fn.winnr("#"))
  if previous ~= source and M.is_editor(previous) then return previous end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win ~= source and M.is_editor(win) then return win end
  end
end

return M
