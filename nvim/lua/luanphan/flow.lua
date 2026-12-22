local M = {}

local uv = vim.uv or vim.loop
local menu = {}

local function normalize(path)
  path = vim.fs.normalize(path)
  if path ~= "/" then
    path = path:gsub("/$", "")
  end
  return path
end

function M.scope_root()
  local cwd = vim.fn.getcwd()
  return normalize(uv.fs_realpath(cwd) or cwd)
end

function M.storage_path(root)
  root = root or M.scope_root()
  root = normalize(uv.fs_realpath(root) or root)
  local directory = vim.g.luanphan_flow_data_dir or (vim.fn.stdpath("data") .. "/flow")
  local name = vim.fn.fnamemodify(root, ":t"):gsub("[^%w._-]", "_")
  return directory .. "/" .. name .. "-" .. vim.fn.sha256(root):sub(1, 12) .. ".txt"
end

local function context()
  local root = M.scope_root()
  return {
    root = root,
    storage = M.storage_path(root),
  }
end

local function ensure_storage(ctx)
  vim.fn.mkdir(vim.fn.fnamemodify(ctx.storage, ":h"), "p")
  if vim.fn.filereadable(ctx.storage) == 0 then
    vim.fn.writefile({}, ctx.storage)
  end
end

function M.parse_entry(line)
  local value = vim.trim(line or "")
  if value == "" or vim.startswith(value, "//") then
    return nil
  end

  local path, line_number, suffix = value:match("^(.-):(%d+)(.*)$")
  if not path or (suffix ~= "" and not suffix:match("^%s+")) then
    return nil
  end

  path = vim.trim(path)
  line_number = tonumber(line_number)
  if path == "" or path:sub(1, 1) == "/" or not line_number or line_number < 1 then
    return nil
  end

  return {
    path = path,
    line = line_number,
  }
end

local function resolve_entry(ctx, text)
  local entry = M.parse_entry(text)
  if not entry then
    return nil
  end

  local path = normalize(ctx.root .. "/" .. entry.path)
  if not vim.startswith(path, ctx.root .. "/") or vim.fn.filereadable(path) ~= 1 then
    return nil
  end

  entry.full_path = path
  return entry
end

local function entries(ctx)
  ensure_storage(ctx)
  local result = {}
  for _, text in ipairs(vim.fn.readfile(ctx.storage)) do
    local entry = resolve_entry(ctx, text)
    if entry then
      result[#result + 1] = entry
    end
  end
  return result
end

local function jump(entry)
  if not entry then
    return
  end

  vim.cmd("edit " .. vim.fn.fnameescape(entry.full_path))
  local last_line = vim.api.nvim_buf_line_count(0)
  vim.api.nvim_win_set_cursor(0, { math.min(entry.line, last_line), 0 })
end

function M.add()
  local file = vim.api.nvim_buf_get_name(0)
  if file == "" then
    vim.notify("Flow requires a file inside the current workspace", vim.log.levels.WARN)
    return
  end

  local ctx = context()
  file = normalize(uv.fs_realpath(file) or file)
  if not vim.startswith(file, ctx.root .. "/") then
    vim.notify("Flow cannot add a file outside the current workspace", vim.log.levels.WARN)
    return
  end

  ensure_storage(ctx)
  local relative = file:sub(#ctx.root + 2)
  vim.fn.writefile({ relative .. ":" .. vim.api.nvim_win_get_cursor(0)[1] }, ctx.storage, "a")
end

function M.select(index)
  jump(entries(context())[index])
end

function M.toggle_menu()
  if menu.win and vim.api.nvim_win_is_valid(menu.win) then
    menu.close()
    return
  end

  local ctx = context()
  ensure_storage(ctx)
  local close = require("luanphan.settings_editor").open(ctx.storage, {
    title = "Flow: " .. vim.fn.fnamemodify(ctx.root, ":t"),
    filetype = "flow",
    width = math.max(48, math.floor(vim.o.columns * 0.62)),
    height = math.max(8, #vim.fn.readfile(ctx.storage)),
  })
  if not close then return end

  menu = { win = vim.api.nvim_get_current_win(), close = close }
  vim.keymap.set("n", "<CR>", function()
    local entry = resolve_entry(ctx, vim.api.nvim_get_current_line())
    if close() then jump(entry) end
  end, { buffer = true, silent = true })
end

return M
