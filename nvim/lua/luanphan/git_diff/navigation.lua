-- Editor window preservation for jumping out of Diffview, and directory fold preservation across refreshes.
local M = {}

local editor_window_options = {
  "colorcolumn",
  "cursorbind",
  "cursorcolumn",
  "cursorline",
  "cursorlineopt",
  "diff",
  "foldcolumn",
  "list",
  "number",
  "numberwidth",
  "relativenumber",
  "scrollbind",
  "signcolumn",
  "spell",
  "statuscolumn",
  "winbar",
  "winfixheight",
  "winfixwidth",
  "winhighlight",
  "wrap",
}

local function snapshot_window_options(win)
  local values = {}
  for _, name in ipairs(editor_window_options) do
    local ok, value = pcall(vim.api.nvim_get_option_value, name, { win = win })
    if ok then values[name] = value end
  end
  return values
end

local function restore_window_options(win, values)
  if not win or not vim.api.nvim_win_is_valid(win) then return end
  for name, value in pairs(values or {}) do
    if not vim.api.nvim_win_is_valid(win) then return end
    local buf = vim.api.nvim_win_get_buf(win)
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then return end
    local ok, current = pcall(vim.api.nvim_get_option_value, name, { win = win })
    if ok and current ~= value then
      pcall(vim.api.nvim_set_option_value, name, value, { win = win })
    end
  end
end

local function is_editor_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then return false end
  local buf = vim.api.nvim_win_get_buf(win)
  local name = vim.api.nvim_buf_get_name(buf)
  return vim.bo[buf].buftype == ""
    and vim.bo[buf].filetype ~= "NvimTree"
    and not name:match("^diffview://")
    and not name:match("^workspace%-diff://")
end

local function find_editor_window(tab)
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then return nil end
  local current = vim.api.nvim_tabpage_get_win(tab)
  if is_editor_window(current) then return current end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_editor_window(win) then return win end
  end
  return nil
end

local function create_editor_window(tab)
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then return nil end
  local previous_tab = vim.api.nvim_get_current_tabpage()
  if previous_tab ~= tab then vim.api.nvim_set_current_tabpage(tab) end

  local win = require("luanphan.editor_window").open("botright vnew")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buflisted = false

  if previous_tab ~= tab and vim.api.nvim_tabpage_is_valid(previous_tab) then
    vim.api.nvim_set_current_tabpage(previous_tab)
  end
  return win
end

---Ensures `tab` has a non-diff editor window and returns its handle.
---@param tab integer|nil
---@return integer|nil
function M.ensure_editor_window(tab)
  return find_editor_window(tab) or create_editor_window(tab)
end

---Jumps from Diffview to the original file in a clean editor window without losing window options.
function M.goto_file_edit()
  local lib = require("diffview.lib")
  local target_tab = lib.get_prev_non_view_tabpage()
  local target_win = M.ensure_editor_window(target_tab)
  local window_options = target_win and snapshot_window_options(target_win)

  if target_tab and target_win then
    vim.api.nvim_tabpage_set_win(target_tab, target_win)
  end

  require("diffview.actions").goto_file_edit()
  if target_win and vim.api.nvim_win_is_valid(target_win) then
    local target_buf = vim.api.nvim_win_get_buf(target_win)
    if vim.api.nvim_buf_is_valid(target_buf) and vim.bo[target_buf].filetype == "" then
      vim.api.nvim_win_call(target_win, function()
        vim.cmd("filetype detect")
      end)
    end
  end
  restore_window_options(target_win, window_options)
end

local function each_diffview_directory(view, callback)
  local components = view.panel and view.panel.components
  if not components then return end

  for _, section in ipairs({ "conflicting", "working", "staged" }) do
    local files = components[section] and components[section].files
    if files and files.comp then
      files.comp:deep_some(function(comp)
        if comp.name == "directory" and comp.context and comp.context.path then
          callback(section .. "\0" .. comp.context.path, comp.context)
        end
        return false
      end)
    end
  end
end

---Preserves collapsed directory state across Diffview `update_files` and tab switches.
---@param view table
function M.preserve_folds(view)
  if not view.files or not vim.is_callable(view.update_files) then return end

  local function snapshot()
    local state = {}
    each_diffview_directory(view, function(key, directory)
      state[key] = directory.collapsed
    end)
    view._luanphan_fold_state = state
  end

  local function restore()
    local state = view._luanphan_fold_state or {}
    local changed = false
    each_diffview_directory(view, function(key, directory)
      if state[key] ~= nil and directory.collapsed ~= state[key] then
        directory.collapsed = state[key]
        changed = true
      end
    end)
    view._luanphan_fold_pending = false
    if changed then
      view.panel:render()
      view.panel:redraw()
    end
  end

  local update_files = view.update_files
  view.update_files = function(self, ...)
    if not self._luanphan_fold_pending then snapshot() end
    self._luanphan_fold_pending = true
    return update_files(self, ...)
  end

  view.emitter:on("tab_leave", function()
    snapshot()
    view._luanphan_fold_pending = true
  end)
  view.emitter:on("files_updated", restore)
end

return M
