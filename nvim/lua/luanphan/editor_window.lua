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

-- A window that shows a file can lose its looks in ways that are hard to follow: Neovim gives a
-- file the options of the window it was last shown in (a panel tile, a preview), a split copies
-- the window it is made from, a saved set of options is put back late. So the looks are not left
-- to each of those: when a file is shown in a window or the cursor enters it, a file window that
-- has lost its looks gets every default back.
-- The sign of it is the line numbers: every other kind of window (panel tiles, previews, bars,
-- the file tree) has them off or not relative. A window with its numbers as configured is left
-- alone, with whatever else was set on it (a wrap, a sign column of its own).
local telltale = { "number", "relativenumber" }
-- The last repairs, newest first: what the window had, and what was running. To find the cause:
-- `:lua =require("luanphan.editor_window").repairs`
M.repairs = {}

local function guarded(win)
  return M.is_editor(win) and not vim.wo[win].diff
    and not vim.t[vim.api.nvim_win_get_tabpage(win)].luanphan_own_window_looks
end

local function repair(win, event)
  if not defaults or not guarded(win) then return end
  local lost = false
  for _, name in ipairs(telltale) do
    if vim.api.nvim_get_option_value(name, { win = win }) ~= defaults[name] then lost = true break end
  end
  if not lost then return end
  local had = {}
  for name, value in pairs(defaults) do
    local current = vim.api.nvim_get_option_value(name, { win = win })
    if current ~= value then
      had[name] = current
      vim.api.nvim_set_option_value(name, value, { win = win })
    end
  end
  table.insert(M.repairs, 1, {
    at = os.date("%H:%M:%S"), event = event, file = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)),
    had = had, trace = debug.traceback("", 2),
  })
  M.repairs[21] = nil
end

-- The left edge of an editor window (line numbers, signs, the cursor line) for a window that keeps
-- its other options, such as a diff's. Set for the files shown in it later too.
local gutter = { "number", "relativenumber", "numberwidth", "signcolumn", "statuscolumn", "cursorline", "cursorlineopt" }
function M.apply_gutter(win)
  local options = M.defaults()
  for _, name in ipairs(gutter) do
    vim.api.nvim_set_option_value(name, options[name], { win = win })
  end
end

-- A tab whose windows have looks of their own for files (a diff view) is left alone.
function M.keep_own_looks(tabpage)
  vim.t[tabpage].luanphan_own_window_looks = true
end

function M.guard()
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
    group = vim.api.nvim_create_augroup("LuanphanEditorWindowLooks", { clear = true }),
    callback = function(args)
      local win = vim.api.nvim_get_current_win()
      repair(win, args.event)
      -- Again once the code that showed the file is done: it may set options after the event.
      vim.schedule(function() repair(win, args.event .. ", later") end)
    end,
  })
end

function M.find(source)
  local previous = vim.fn.win_getid(vim.fn.winnr("#"))
  if previous ~= source and M.is_editor(previous) then return previous end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win ~= source and M.is_editor(win) then return win end
  end
end

return M
