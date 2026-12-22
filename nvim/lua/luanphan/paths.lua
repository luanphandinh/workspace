-- Folder and path checks shared by the pickers, the diff and the file tree.
local M = {}

function M.is_directory(path)
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == "directory"
end

-- Whether `path` is `folder` or is inside it, by name: links are not followed.
function M.is_within(path, folder)
  return path == folder or vim.startswith(path, (folder:gsub("/$", "")) .. "/")
end

local function without_end_slash(path)
  return path == "/" and path or (path:gsub("/+$", ""))
end

-- The absolute path, links kept as they are.
function M.normalize(path)
  return without_end_slash(vim.fs.normalize(vim.fn.fnamemodify(path, ":p")))
end

-- The absolute path with its links resolved, nil for an empty one.
function M.real(path)
  if not path or path == "" then return nil end
  local absolute = vim.fn.fnamemodify(path, ":p")
  return without_end_slash(vim.uv.fs_realpath(absolute) or vim.fs.normalize(absolute))
end

return M
