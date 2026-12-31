-- Filesystem cache-validation stamps built from stat metadata (mtime, size, inode).
local M = {}
local uv = vim.uv or vim.loop

---Build a cache stamp string from a libuv stat table.
---@param stat uv.fs_stat.result|nil
---@return string|nil
function M.from_stat(stat)
  if not stat then return nil end
  return ("%d.%d:%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size, stat.ino)
end

---Stat `path` and return its cache stamp, or nil if missing.
---@param path string
---@return string|nil
function M.of(path)
  if not path or path == "" then return nil end
  return M.from_stat(uv.fs_stat(path))
end

return M
