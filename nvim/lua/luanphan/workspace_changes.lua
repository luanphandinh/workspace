-- What each workspace changed, for the agents sidebar: "+120 −30". Nothing here runs git or a
-- timer: `<leader>gd` / `<leader>gD` count their repositories as they open, and `record` keeps
-- the last count of that workspace until the next diff.
local M = {}

local counts = {} -- real path -> { additions, deletions }
local redraws = {} -- real path -> function: the sidebar's redraw for that heading

local real = {} -- path -> its real path, so a sidebar redraw makes no file system call
local function key(path)
  real[path] = real[path] or vim.uv.fs_realpath(path) or path
  return real[path]
end

-- Keeps the totals of `repositories` (each with additions and deletions) for `path` and redraws
-- its sidebar heading.
function M.record(path, repositories)
  local total = { additions = 0, deletions = 0 }
  for _, repository in ipairs(repositories) do
    total.additions = total.additions + (repository.additions or 0)
    total.deletions = total.deletions + (repository.deletions or 0)
  end
  local id = key(path)
  counts[id] = total
  if redraws[id] then redraws[id]() end
end

function M.get(path)
  return path and counts[key(path)] or nil
end

-- Sidebar text for a workspace heading, or nil before its first diff or when nothing changed.
-- `redraw` is kept and called when a diff records a new count for that workspace.
function M.note(path, redraw)
  if not path or path == "" then return nil end
  if redraw then redraws[key(path)] = redraw end
  local total = counts[key(path)]
  if not total or (total.additions == 0 and total.deletions == 0) then return nil end
  return { { "+" .. total.additions, "Added" }, { " −" .. total.deletions, "Removed" } }
end

return M
