local M = {}
local uv = vim.uv or vim.loop

local function state_path()
  local path = vim.g.luanphan_recent_paths_file or vim.env.NVIM_RECENT_PATHS_FILE
  if path and path ~= "" then
    return path
  end
  return vim.fn.stdpath("state") .. "/workspace-recent-paths.json"
end

local function normalize(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end

  return require("luanphan.paths").real(vim.fn.expand(path))
end

local function is_directory(path)
  local stat = path and uv.fs_stat(path) or nil
  return stat ~= nil and stat.type == "directory"
end

local function read_stored()
  local path = state_path()
  local fd = uv.fs_open(path, "r", 438)
  if not fd then return {} end
  local stat = uv.fs_fstat(fd)
  local content = stat and stat.size > 0 and uv.fs_read(fd, stat.size, 0) or ""
  uv.fs_close(fd)
  if not content or content == "" then return {} end
  local ok, decoded = pcall(vim.json.decode, content)
  if not ok or type(decoded) ~= "table" then return {} end
  return decoded
end

local function read_entries()
  local decoded = read_stored()
  if #decoded == 0 then return {}, decoded end

  local entries = {}
  local seen = {}
  local max_entries = require("luanphan.global_settings").max_recent_folders()
  for _, value in ipairs(decoded) do
    local key = normalize(value)
    if key and is_directory(key) and not seen[key] then
      seen[key] = true
      entries[#entries + 1] = key
      if #entries >= max_entries then
        break
      end
    end
  end
  return entries, decoded
end

local function write_entries(entries)
  local path = state_path()
  local dir = vim.fn.fnamemodify(path, ":h")
  if not uv.fs_stat(dir) then vim.fn.mkdir(dir, "p") end
  local tmp = path .. "." .. vim.fn.getpid()
  -- libuv write + atomic rename avoids vim.fn.writefile's macOS F_FULLFSYNC stall on every switch.
  local fd = uv.fs_open(tmp, "w", 420)
  if not fd then return false end
  local ok = uv.fs_write(fd, vim.json.encode(entries) .. "\n", -1) ~= nil
  uv.fs_close(fd)
  if not ok then
    uv.fs_unlink(tmp)
    return false
  end
  if not uv.fs_rename(tmp, path) then
    uv.fs_unlink(tmp)
    return false
  end
  return true
end

-- Paths are ordered oldest-to-newest so the last valid path ends up first.
function M.touch_many(paths_list)
  local max_entries = require("luanphan.global_settings").max_recent_folders()
  local updated, seen = {}, {}
  for i = #paths_list, 1, -1 do
    local key = normalize(paths_list[i])
    if key and is_directory(key) and not seen[key] then
      seen[key] = true
      updated[#updated + 1] = key
      if #updated >= max_entries then break end
    end
  end
  if #updated == 0 then return false end

  local stored = read_stored()
  for _, value in ipairs(stored) do
    if #updated >= max_entries then break end
    if type(value) == "string" and value ~= "" and not seen[value] then
      seen[value] = true
      updated[#updated + 1] = value
    end
  end
  return vim.deep_equal(updated, stored) or write_entries(updated)
end

function M.touch(path)
  return M.touch_many({ path })
end

function M.remove(path)
  local key = normalize(path)
  if not key then
    return false
  end

  local updated = {}
  local removed = false
  for _, value in ipairs(read_entries()) do
    if value == key then
      removed = true
    else
      updated[#updated + 1] = value
    end
  end
  return removed and write_entries(updated)
end

function M.entries()
  local entries = read_entries()
  return entries
end

function M.sort(items, path_of, fallback)
  local positions = {}
  for index, path in ipairs(read_entries()) do
    positions[path] = index
  end

  local decorated = {}
  for index, item in ipairs(items) do
    local key = normalize(path_of(item))
    decorated[index] = {
      item = item,
      original = index,
      position = key and positions[key] or math.huge,
    }
  end

  table.sort(decorated, function(a, b)
    if a.position ~= b.position then
      return a.position < b.position
    end
    if fallback then
      if fallback(a.item, b.item) then
        return true
      end
      if fallback(b.item, a.item) then
        return false
      end
    end
    return a.original < b.original
  end)

  for index, entry in ipairs(decorated) do
    items[index] = entry.item
  end
  return items
end

function M.switch_targets(items, path_of, current_path, fallback)
  local current = normalize(current_path)
  local targets = {}
  local current_targets = {}
  for _, item in ipairs(items) do
    local target = current and normalize(path_of(item)) == current and current_targets or targets
    target[#target + 1] = item
  end

  M.sort(targets, path_of, fallback)
  M.sort(current_targets, path_of, fallback)
  if #targets == 0 then
    return current_targets
  end

  local ordered = { targets[1] }
  vim.list_extend(ordered, current_targets)
  for index = 2, #targets do
    ordered[#ordered + 1] = targets[index]
  end
  return ordered
end

return M
