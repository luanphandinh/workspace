-- Repository discovery, base-branch resolution, async diff statistics, and line blame lookup.
local git = require("luanphan.git")
local paths = require("luanphan.paths")
local recent_paths = require("luanphan.recent_paths")

local M = {}

---@param lhs? string
---@param rhs? string
---@return boolean
function M.same_real_path(lhs, rhs)
  lhs = paths.real(lhs)
  return lhs ~= nil and lhs == paths.real(rhs)
end

---@param path? string
---@return string|nil
function M.checkout_root(path)
  if type(path) ~= "string" or path == "" then return nil end
  return vim.fs.root(paths.real(path) or path, ".git")
end

-- The branch a branch diff compares with: the first of these that exists.
local base_branches = { "main", "master", "develop" }
local base_branch_refs = { "for-each-ref", "--format=%(refname:short)" }
for _, name in ipairs(base_branches) do base_branch_refs[#base_branch_refs + 1] = "refs/heads/" .. name end

local function pick_base_branch(existing)
  return vim.iter(base_branches):find(function(name) return vim.tbl_contains(existing or {}, name) end) or "main"
end

---Resolves the repository's base branch asynchronously (`main`, `master`, `develop`, or `"main"`).
---@param repo string
---@param done fun(branch: string)
function M.resolve_base_branch(repo, done)
  git.start(repo, base_branch_refs, function(refs)
    done(pick_base_branch(refs.lines))
  end)
end

local function parse_numstat(lines)
  local additions, deletions = 0, 0
  for _, line in ipairs(lines or {}) do
    local added, deleted = line:match("^(%d+)%s+(%d+)")
    additions = additions + (tonumber(added) or 0)
    deletions = deletions + (tonumber(deleted) or 0)
  end
  return additions, deletions
end

-- Calls `done(results)`, the output lines of each command, once all have finished; they run at once.
local function git_all(repo, commands, done)
  local results, left = {}, vim.tbl_count(commands)
  for name, args in pairs(commands) do
    git.start(repo, args, function(result)
      results[name] = result.lines or {}
      left = left - 1
      if left == 0 then done(results) end
    end)
  end
end

-- Counts the lines of new files as `git diff --no-index` would: a binary file has none. They are
-- read once, in a worker thread: a large file would freeze the editor. `done` runs on the main loop.
local function count_new_lines(file_paths, done)
  if #file_paths == 0 then return done(0) end
  vim.uv.new_work(function(joined)
    local total = 0
    for path in joined:gmatch("[^\n]+") do
      local lines, last = 0, "\n"
      local file = io.open(path, "rb")
      local chunk = file and file:read(1048576)
      while chunk do
        if chunk:find("\0", 1, true) then
          lines, last = 0, "\n"
          break
        end
        lines, last = lines + select(2, chunk:gsub("\n", "")), chunk:sub(-1)
        chunk = file:read(1048576)
      end
      if file then file:close() end
      total = total + lines + (last == "\n" and 0 or 1)
    end
    return total
  end, vim.schedule_wrap(done)):queue(table.concat(file_paths, "\n"))
end

---@param repo string
---@param done fun(stats: { has_diff: boolean, additions: integer, deletions: integer })
function M.worktree_stats(repo, done)
  git_all(repo, {
    status = { "status", "--porcelain", "--untracked-files=normal" },
    numstat = { "diff", "--numstat", "HEAD", "--" },
    untracked = { "-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard" },
  }, function(results)
    local additions, deletions = parse_numstat(results.numstat)
    local new_files = vim.tbl_map(function(path) return repo .. "/" .. path end, results.untracked)
    count_new_lines(new_files, function(new_lines)
      done({ has_diff = #results.status > 0, additions = additions + new_lines, deletions = deletions })
    end)
  end)
end

---@param repo string
---@param done fun(stats: { has_diff: boolean, additions: integer, deletions: integer })
function M.branch_stats(repo, done)
  M.resolve_base_branch(repo, function(branch)
    git.start(repo, { "diff", "--numstat", branch .. "...HEAD", "--" }, function(result)
      local additions, deletions = parse_numstat(result.lines)
      done({ has_diff = #(result.lines or {}) > 0, additions = additions, deletions = deletions })
    end)
  end)
end

-- The repositories in `parent` and one folder below, most recent first.
---@param parent string
---@return table[]
function M.find_child_repositories(parent)
  local ignored = {}
  for _, name in ipairs(require("luanphan.global_settings").diff_repo_ignores()) do
    ignored[name] = true
  end
  local found = require("luanphan.repositories").find(parent, true, ignored)
  for _, repository in ipairs(found) do repository.additions, repository.deletions = 0, 0 end
  return recent_paths.sort(found, function(repository) return repository.path end, function(left, right)
    return left.name:lower() < right.name:lower()
  end)
end

-- Reads the repositories' changes in the background, in order and a few at a time: with every
-- git process started at once, even the first tabs wait for all of them. `changed()` runs after each.
local STATS_CONCURRENCY = 8

---@param repositories table[]
---@param change_stats fun(repo: string, done: fun(stats: table))
---@param changed fun()
function M.load_repository_stats(repositories, change_stats, changed)
  local next_index, running = 1, 0
  local function start_next()
    while running < STATS_CONCURRENCY and next_index <= #repositories do
      local repository = repositories[next_index]
      next_index, running = next_index + 1, running + 1
      local function finish(stats)
        repository.loading = false
        repository.has_diff = stats and stats.has_diff or false
        repository.additions = stats and stats.additions or 0
        repository.deletions = stats and stats.deletions or 0
        running = running - 1
        changed()
        start_next()
      end
      git.start(repository.path, { "rev-parse", "--show-toplevel" }, function(result)
        -- A folder whose .git belongs to a repository above it is not a repository of its own.
        if not M.same_real_path((result.lines or {})[1], repository.path) then
          repository.missing = true
          return finish(nil)
        end
        change_stats(repository.path, finish)
      end)
    end
  end
  start_next()
end

-- The agents sidebar shows a workspace's "+N −M" from its last diff: kept once every repository
-- is counted. A diff is the only thing that counts them.
function M.record_changes(parent, repositories)
  for _, repository in ipairs(repositories) do
    if repository.loading ~= false then return end
  end
  require("luanphan.workspace_changes").record(parent, repositories)
end

function M.count_changes(parent, repositories, change_stats)
  M.load_repository_stats(repositories, change_stats, function() M.record_changes(parent, repositories) end)
end

---Returns the git commit hash and repository root for the line under the cursor, or nil.
---@return string|nil commit
---@return string|nil root
function M.current_line_commit()
  local file = vim.api.nvim_buf_get_name(0)
  if file == "" or vim.fn.filereadable(file) ~= 1 then
    vim.notify("No file under cursor for git blame", vim.log.levels.WARN)
    return nil
  end

  local dir = vim.fn.fnamemodify(file, ":h")
  local root = M.checkout_root(dir)
  if not root then
    vim.notify("Not inside a git repository", vim.log.levels.WARN)
    return nil
  end

  local rel = git.first(root, { "ls-files", "--full-name", "--", file })
  if not rel then
    vim.notify("File is not tracked by git", vim.log.levels.WARN)
    return nil
  end

  local line = vim.api.nvim_win_get_cursor(0)[1]
  local blame = git.first(root, { "blame", "--porcelain", "-L", line .. "," .. line, "--", rel })
  if not blame then
    vim.notify("Could not read git blame for current line", vim.log.levels.WARN)
    return nil
  end

  local commit = blame:match("^(%x+)")
  if not commit or commit:match("^0+$") then
    vim.notify("Current line is uncommitted", vim.log.levels.WARN)
    return nil
  end
  return commit, root
end

return M
