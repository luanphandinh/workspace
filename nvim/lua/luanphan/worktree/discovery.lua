-- What the pickers list: worktrees, repositories, workspaces and folders, last visited first.
local current_folder = require("luanphan.worktree.cwd")
local git = require("luanphan.git")
local paths = require("luanphan.paths")
local recent_paths = require("luanphan.recent_paths")
local repositories = require("luanphan.repositories")

local M = {}

local function path_of(item) return item.path end
local function by_name(a, b) return a.name < b.name end

local function find_repositories(parent)
  return recent_paths.sort(repositories.find(parent, true), path_of, by_name)
end

local function read_first_line(file_path)
  local file = io.open(file_path, "r")
  if not file then return nil end
  local line = file:read("*l")
  file:close()
  return line and vim.trim(line) or nil
end

local function git_dir_of(path)
  local dot_git = path .. "/.git"
  local stat = vim.uv.fs_stat(dot_git)
  if not stat then return nil end
  if stat.type == "directory" then return dot_git end
  if stat.type == "file" then
    local line = read_first_line(dot_git)
    local target = line and line:match("^gitdir:%s*(.+)$")
    if not target or target == "" then return nil end
    if target:sub(1, 1) == "/" then return target end
    return vim.fs.normalize(path .. "/" .. target)
  end
end

-- Reads HEAD from disk to avoid spawning one `git` process per repository when opening pickers.
local function branch_of(path)
  local git_dir = git_dir_of(path)
  local head = git_dir and read_first_line(git_dir .. "/HEAD")
  if head then
    local branch = head:match("^ref:%s*refs/heads/(.+)$")
    if branch then return branch end
    if head:match("^[0-9a-f]+$") then return "HEAD" end
  end
  return git.first(path, { "rev-parse", "--abbrev-ref", "HEAD" }) or "HEAD"
end

-- The workspace a folder is in, nil outside of one.
function M.workspace_root(path)
  return select(2, repositories.workspace_of(path))
end

-- The folder of the checkout: a worktree has a .git file there. Found on disk: running git would
-- freeze the editor on every switch from a folder that is no checkout.
function M.checkout_folder(path)
  return vim.fs.root(vim.uv.fs_realpath(path) or path, ".git")
end

-- The folder that holds the source repositories and the workspaces folder.
local function station_root()
  local current = current_folder()
  if current == "" then return nil end
  local station = repositories.workspace_of(current)
  if station then return station end
  if paths.is_directory(current .. "/" .. repositories.workspaces_folder) then return current end

  local root = M.checkout_folder(current)
  return root and repositories.workspace_of(root)
    or vim.fs.root(root or current, repositories.workspaces_folder)
    or root and vim.fs.dirname(root)
end

function M.list_worktrees()
  local trees, tree = {}, nil
  for _, line in ipairs(git.lines(current_folder(), { "worktree", "list", "--porcelain" }) or {}) do
    local key, value = line:match("^(%a+) (.+)$")
    if key == "worktree" then
      tree = { path = value }
      trees[#trees + 1] = tree
    elseif key == "HEAD" then
      tree.head = value:sub(1, 7)
    elseif key == "branch" then
      tree.branch = value:gsub("^refs/heads/", "")
    end
  end
  return recent_paths.sort(trees, path_of)
end

-- The repositories of the current workspace, then those of its station. Also returns the folder
-- the current repository or workspace is at.
function M.list_all_project_repos()
  local current = current_folder()
  local root = M.checkout_folder(current)
  local station, workspace = repositories.workspace_of(root or current)
  station = station or station_root()

  local found, seen = {}, {}
  local function add(folder, scope)
    for _, repository in ipairs(find_repositories(folder)) do
      if not seen[repository.path] then
        seen[repository.path] = true
        repository.branch, repository.scope = branch_of(repository.path), scope
        found[#found + 1] = repository
      end
    end
  end
  if workspace then add(workspace, "workspace") end
  add(station or current, "root")
  return found, root or workspace or station or (#found > 0 and current or nil)
end

function M.list_workspace_directories()
  local root = station_root()
  if not root then return {}, nil end

  local container = root .. "/" .. repositories.workspaces_folder
  local workspaces = {}
  for name in vim.fs.dir(container, { plain = true }) do
    local path = container .. "/" .. name
    if paths.is_directory(path) then
      local repos = find_repositories(path)
      workspaces[#workspaces + 1] = { name = name, path = path, repos = repos, empty = #repos == 0 }
    end
  end
  return recent_paths.sort(workspaces, path_of, by_name), root
end

function M.list_workspace_destinations()
  local workspaces, root = M.list_workspace_directories()
  if not root then return {}, nil end
  table.insert(workspaces, 1, { name = "root", path = root, root = true, empty = false })
  return workspaces, root
end

local function current_workspace()
  local current = current_folder()
  return M.workspace_root(M.checkout_folder(current) or current)
end

-- The station's repositories that the current workspace does not have yet.
function M.list_addable_repositories()
  local workspace = current_workspace()
  if not workspace then return {}, nil end

  local present = {}
  for _, repository in ipairs(repositories.find(workspace, true)) do present[repository.name] = true end
  local addable = vim.tbl_filter(function(repository) return not present[repository.name] end,
    find_repositories(station_root()))
  for _, repository in ipairs(addable) do repository.branch = branch_of(repository.path) end
  return addable, workspace
end

function M.list_removable_repositories()
  local workspace = current_workspace()
  if not workspace then return {}, nil end
  local found = find_repositories(workspace)
  for _, repository in ipairs(found) do repository.branch = branch_of(repository.path) end
  return found, workspace
end

-- The folder itself, then the folders in it.
function M.list_folder_entries(path)
  local current = paths.normalize(path)
  if not paths.is_directory(current) then return {} end
  local children = {}
  for name in vim.fs.dir(current, { plain = true }) do
    local child = (current == "/" and "" or current) .. "/" .. name
    if name:sub(1, 1) ~= "." and paths.is_directory(child) then
      children[#children + 1] = { name = name .. "/", path = child, child = true }
    end
  end
  table.sort(children, by_name)
  table.insert(children, 1, { name = ".", path = current, current = true })
  return children
end

return M
