-- Finds git repositories and workspaces from the folders alone, without running git.
local paths = require("luanphan.paths")

local M = {}

-- A station holds the source repositories, and its workspaces in this folder.
M.workspaces_folder = "local_workspaces"

-- A worktree has a .git file, a repository a .git folder.
function M.exists(path)
  return vim.uv.fs_stat(path .. "/.git") ~= nil
end

-- The repositories in `parent`; with `nested`, those one folder below too, named "folder/name".
-- `ignored` is a set of names to leave out.
function M.find(parent, nested, ignored)
  local found = {}
  local function add(name)
    if ignored and (ignored[name] or ignored[vim.fs.basename(name)]) then return true end
    local path = parent .. "/" .. name
    if not M.exists(path) then return false end
    found[#found + 1] = { name = name, path = path }
    return true
  end

  for name, kind in vim.fs.dir(parent, { plain = true }) do
    if kind ~= "file" and not add(name)
      and nested and name ~= M.workspaces_folder and name:sub(1, 1) ~= "."
    then
      for child, child_kind in vim.fs.dir(parent .. "/" .. name, { plain = true }) do
        if child_kind ~= "file" then add(name .. "/" .. child) end
      end
    end
  end
  return found
end

-- The station of a path inside a workspace, and the workspace's folder; nil for any other path.
function M.workspace_of(path)
  local station, name = path:match("^(.-)/" .. M.workspaces_folder .. "/([^/]+)")
  if not station then return nil end
  return station, station .. "/" .. M.workspaces_folder .. "/" .. name
end

-- The source repository of a worktree in a workspace, by its folder names.
function M.source_of(path)
  local station, repository = path:match("^(.-)/" .. M.workspaces_folder .. "/[^/]+/([^/]+)")
  local source = station and station .. "/" .. repository
  return source and paths.is_directory(source) and M.exists(source) and source or nil
end

return M
