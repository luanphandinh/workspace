-- Atomic file writes via sibling temp file + rename (avoids partial reads and F_FULLFSYNC stalls).
local M = {}
local uv = vim.uv or vim.loop

local write_seq = 0

---@param path string
---@return string
local function temp_path(path)
  write_seq = write_seq + 1
  return ("%s.%d.%d.tmp"):format(path, vim.fn.getpid(), write_seq)
end

---Write `contents` to `path` atomically using a temporary sibling file and rename.
---Creates parent directories if needed. Returns true on success, false on failure.
---@param path string
---@param contents string
---@param mode? integer file permission bits (default 420 / 0o644)
---@param dir_mode? integer directory permission bits when creating parents
---@return boolean
function M.write_sync(path, contents, mode, dir_mode)
  local dir = vim.fs.dirname(path)
  if dir and dir ~= "" and not uv.fs_stat(dir) then
    local ok = dir_mode and pcall(vim.fn.mkdir, dir, "p", dir_mode) or pcall(vim.fn.mkdir, dir, "p")
    if not ok then return false end
  end
  local tmp = temp_path(path)
  local fd = uv.fs_open(tmp, "w", mode or 420)
  if not fd then return false end
  local ok = uv.fs_write(fd, contents, -1) ~= nil
  uv.fs_close(fd)
  if not ok or not uv.fs_rename(tmp, path) then
    uv.fs_unlink(tmp)
    return false
  end
  return true
end

return M
