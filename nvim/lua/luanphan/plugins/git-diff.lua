local git = require("luanphan.git")
local paths = require("luanphan.paths")
local recent_paths = require("luanphan.recent_paths")

local pending_workspace_diff = nil
local cycle_repository
local click_repository_bar
local close_current_diffview
local last_workspace_diff_repository = {}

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

local function same_real_path(lhs, rhs)
  lhs = paths.real(lhs)
  return lhs ~= nil and lhs == paths.real(rhs)
end

-- The view, when it still has its tab, else the one of the current tab.
local function current_diffview(view)
  if view and view.tabpage and vim.api.nvim_tabpage_is_valid(view.tabpage) then
    return view
  end
  local ok, lib = pcall(require, "diffview.lib")
  return ok and lib.get_current_view() or nil
end

local function find_diffview_tab()
  local ok, lib = pcall(require, "diffview.lib")
  if ok then
    for _, view in ipairs(lib.views or {}) do
      if view.tabpage and vim.api.nvim_tabpage_is_valid(view.tabpage) then
        local state = view._luanphan_workspace_diff
        local active = state and state.views and state.views[state.active] or nil
        if active and active.tabpage and vim.api.nvim_tabpage_is_valid(active.tabpage) then
          return active.tabpage, active
        end
        return view.tabpage, view
      end
    end
  end

  for _, tabid in ipairs(vim.api.nvim_list_tabpages()) do
    local wins = vim.api.nvim_tabpage_list_wins(tabid)
    for _, winid in ipairs(wins) do
      local bufname = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(winid))
      if bufname:match("^diffview://") then
        return tabid
      end
    end
  end
  return nil
end

-- Closes the open diff with every repository tab it has, and stays in the current tab.
local function close_existing_diffview()
  local diff_tab = find_diffview_tab()
  if not diff_tab then return end
  local tab = vim.api.nvim_get_current_tabpage()
  vim.api.nvim_set_current_tabpage(diff_tab)
  close_current_diffview()
  if vim.api.nvim_tabpage_is_valid(tab) then vim.api.nvim_set_current_tabpage(tab) end
end

local function close_or_focus_existing_diffview(cwd)
  local tab, view = find_diffview_tab()
  if not tab then return false end
  if tab == vim.api.nvim_get_current_tabpage() then
    close_current_diffview()
    return true
  end

  local state = view and view._luanphan_workspace_diff
  local context = view and view.adapter and view.adapter.ctx
  if not cwd or (state and same_real_path(state.parent, cwd))
    or (context and paths.is_within(paths.real(cwd), paths.real(context.toplevel)))
  then
    vim.api.nvim_set_current_tabpage(tab)
    return true
  end
  close_existing_diffview()
  return false
end

local function open_diffview(repo, revision, retries)
  retries = retries or 2
  local command = "DiffviewOpen"
  if revision and revision ~= "" then
    command = command .. " " .. revision
  end
  if repo and repo ~= "" then
    command = command .. " -C" .. vim.fn.fnameescape(repo)
  end

  local ok, lib = pcall(require, "diffview.lib")
  local view_count = ok and #(lib.views or {}) or 0
  local command_ok, command_error = pcall(vim.cmd, command)
  if ok and #(lib.views or {}) == view_count and retries > 0 then
    vim.schedule(function()
      open_diffview(repo, revision, retries - 1)
    end)
  elseif not command_ok then
    vim.notify(command_error, vim.log.levels.ERROR)
  end
end

local function toggle_file_history(command)
  return function()
    if close_or_focus_existing_diffview() then
      return
    end

    vim.cmd(command)
  end
end

local function git_error(label, result)
  local detail = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or ""))
  local message = string.format("%s failed (exit %d)", label, result.code)
  if detail ~= "" then
    message = message .. ": " .. detail
  end
  vim.notify(message, vim.log.levels.ERROR)
end

local operation_in_progress = {}

-- The repository of the diff, for a git operation on it: nil outside a diff or during another one.
local function idle_repository(label)
  local view = current_diffview()
  local repo = view and view.adapter and view.adapter.ctx and view.adapter.ctx.toplevel
  if type(repo) ~= "string" or repo == "" then
    vim.notify(label .. " is only available inside an active Diffview", vim.log.levels.WARN)
    return nil
  end
  if operation_in_progress[repo] then
    vim.notify("Git operation already in progress for " .. vim.fs.basename(repo), vim.log.levels.WARN)
    return nil
  end
  return repo, view
end

-- One operation at a time per repository. `done` runs when it succeeds.
local function run_operation(repo, label, args, done)
  operation_in_progress[repo] = true
  git.start(repo, args, function(result)
    operation_in_progress[repo] = nil
    if result.code ~= 0 then return git_error(label, result) end
    done()
  end)
end

local function commit_diffview()
  local repo, view = idle_repository("Commit")
  if not repo then return end

  vim.ui.input({ prompt = "Commit message: " }, function(message)
    message = message and vim.trim(message) or ""
    if message == "" then
      return
    end

    vim.notify("Committing " .. vim.fs.basename(repo) .. "...")
    run_operation(repo, "Commit", { "commit", "-m", message }, function()
      if vim.is_callable(view.update_files) then
        pcall(view.update_files, view)
      end
      vim.notify("Committed: " .. message)
    end)
  end)
end

local function push_diffview()
  local repo = idle_repository("Push")
  if not repo then return end
  vim.notify("Pushing " .. vim.fs.basename(repo) .. " to origin HEAD...")
  run_operation(repo, "Push", { "push", "origin", "HEAD" }, function() vim.notify("Push successful") end)
end

local function snapshot_window_options(win)
  local values = {}
  for _, name in ipairs(editor_window_options) do
    local ok, value = pcall(vim.api.nvim_get_option_value, name, { win = win })
    if ok then
      values[name] = value
    end
  end
  return values
end

local function restore_window_options(win, values)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  for name, value in pairs(values or {}) do
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
      return
    end
    local ok, current = pcall(vim.api.nvim_get_option_value, name, { win = win })
    if ok and current ~= value then
      pcall(vim.api.nvim_set_option_value, name, value, { win = win })
    end
  end
end

local function is_editor_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local name = vim.api.nvim_buf_get_name(buf)
  return vim.bo[buf].buftype == ""
    and vim.bo[buf].filetype ~= "NvimTree"
    and not name:match("^diffview://")
    and not name:match("^workspace%-diff://")
end

local function find_editor_window(tab)
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
    return nil
  end
  local current = vim.api.nvim_tabpage_get_win(tab)
  if is_editor_window(current) then
    return current
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_editor_window(win) then
      return win
    end
  end
  return nil
end

local function create_editor_window(tab)
  if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
    return nil
  end
  local previous_tab = vim.api.nvim_get_current_tabpage()
  if previous_tab ~= tab then
    vim.api.nvim_set_current_tabpage(tab)
  end

  local win = require("luanphan.editor_window").open("botright vnew")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buflisted = false

  if previous_tab ~= tab and vim.api.nvim_tabpage_is_valid(previous_tab) then
    vim.api.nvim_set_current_tabpage(previous_tab)
  end
  return win
end

local function ensure_editor_window(tab)
  return find_editor_window(tab) or create_editor_window(tab)
end

local function goto_file_edit()
  local lib = require("diffview.lib")
  local target_tab = lib.get_prev_non_view_tabpage()
  local target_win = ensure_editor_window(target_tab)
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

-- Every key a buffer gets inside a diff; the same list takes them off again.
local diffview_keys = {
  { "<leader>e", "<cmd>DiffviewFocusFiles<cr>", desc = "Focus Diffview files" },
  { "<leader>o", goto_file_edit, desc = "Jump to original file" },
  { "<leader>gc", commit_diffview, desc = "Commit staged changes" },
  { "<leader>gp", push_diffview, desc = "Push origin HEAD" },
  { "[r", function() cycle_repository(-1) end, desc = "Previous diff repository" },
  { "]r", function() cycle_repository(1) end, desc = "Next diff repository" },
  { "<LeftMouse>", function() return click_repository_bar() end, expr = true, desc = "Select diff repository" },
  -- Diffview maps these on the buffers of its files (see its setup); a workspace diff also needs
  -- them on the rest, such as the empty buffers of a repository without changes.
  { "<Tab>", function() cycle_repository(1, true) end, workspace = true, desc = "Next diff repository" },
  { "<S-Tab>", function() cycle_repository(-1, true) end, workspace = true, desc = "Previous diff repository" },
}

-- A diff shows the real file buffer: its keys must not follow the file to a window outside the diff.
local function clear_diffview_keymaps(buf)
  if not vim.b[buf].luanphan_diffview_keys then return end
  for _, key in ipairs(diffview_keys) do pcall(vim.keymap.del, "n", key[1], { buffer = buf }) end
  vim.b[buf].luanphan_diffview_keys = nil
end

local function set_diffview_keymaps(buf)
  vim.b[buf].luanphan_diffview_keys = true
  for _, key in ipairs(diffview_keys) do
    if not key.workspace or vim.t.luanphan_workspace_diff then
      vim.keymap.set("n", key[1], key[2], { buffer = buf, expr = key.expr, desc = key.desc })
    end
  end
end

local function set_diffview_window_keymaps(win)
  local buf = vim.api.nvim_win_get_buf(win)
  if vim.bo[buf].buftype == "terminal" then return end
  -- A panel over the diff is not part of it.
  if vim.w[win].luanphan_view_anchor or vim.w[win].luanphan_view_companion_anchor then
    return clear_diffview_keymaps(buf)
  end
  set_diffview_keymaps(buf)
end

local function set_diffview_tab_keymaps(view)
  local tab = view and view.tabpage or vim.api.nvim_get_current_tabpage()
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    set_diffview_window_keymaps(win)
  end
end

local function current_tab_has_diffview()
  return vim.t.diffview_active == true
end

local function each_diffview_directory(view, callback)
  local components = view.panel and view.panel.components
  if not components then
    return
  end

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

local function preserve_diffview_folds(view)
  if not view.files or not vim.is_callable(view.update_files) then
    return
  end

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
    if not self._luanphan_fold_pending then
      snapshot()
    end
    self._luanphan_fold_pending = true
    return update_files(self, ...)
  end

  view.emitter:on("tab_leave", function()
    snapshot()
    view._luanphan_fold_pending = true
  end)
  view.emitter:on("files_updated", restore)
end

-- The branch a branch diff compares with: the first of these that exists.
local base_branches = { "main", "master", "develop" }
local base_branch_refs = { "for-each-ref", "--format=%(refname:short)" }
for _, name in ipairs(base_branches) do base_branch_refs[#base_branch_refs + 1] = "refs/heads/" .. name end

local function base_branch(existing)
  return vim.iter(base_branches):find(function(name) return vim.tbl_contains(existing or {}, name) end) or "main"
end

local function parse_numstat(lines)
  local additions = 0
  local deletions = 0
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
local function count_new_lines(paths, done)
  if #paths == 0 then return done(0) end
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
  end, vim.schedule_wrap(done)):queue(table.concat(paths, "\n"))
end

local function repository_worktree_stats(repo, done)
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

local function repository_branch_stats(repo, done)
  git.start(repo, base_branch_refs, function(refs)
    git.start(repo, { "diff", "--numstat", base_branch(refs.lines) .. "...HEAD", "--" }, function(result)
      local additions, deletions = parse_numstat(result.lines)
      done({ has_diff = #(result.lines or {}) > 0, additions = additions, deletions = deletions })
    end)
  end)
end

-- The repositories in `parent` and one folder below, most recent first.
local function find_child_git_repositories(parent)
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
local stats_at_once = 8
local function load_repository_stats(repositories, change_stats, changed)
  local next_index, running = 1, 0
  local function start_next()
    while running < stats_at_once and next_index <= #repositories do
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
        if not same_real_path((result.lines or {})[1], repository.path) then
          repository.missing = true
          return finish(nil)
        end
        change_stats(repository.path, finish)
      end)
    end
  end
  start_next()
end

local function workspace_diff_state(view)
  view = current_diffview(view)
  return view and view._luanphan_workspace_diff or nil, view
end

local function focus_diff_content(view)
  local function focus()
    view = current_diffview(view)
    if not view or not view.tabpage or not vim.api.nvim_tabpage_is_valid(view.tabpage) then
      return false
    end
    local layout = view.cur_layout
    if not layout or type(layout.get_main_win) ~= "function" then
      return false
    end
    local ok, main = pcall(function()
      return layout:get_main_win()
    end)
    if not ok or not main or not main.id or not vim.api.nvim_win_is_valid(main.id) then
      return false
    end
    vim.api.nvim_set_current_tabpage(view.tabpage)
    vim.api.nvim_set_current_win(main.id)
    return true
  end

  if not focus() then
    vim.defer_fn(focus, 50)
  end
end

-- The repositories of a workspace diff are the tabs of a view container. Its window bar lists
-- them over a one-row window at the top of each repository's Diffview tab; <Tab> goes through them.
local workspace_diff
local repository_tabs, repository_bar
local switch_workspace_diff

local function repository_tab(state, index)
  local repository = state.repositories[index]
  return { id = repository.path, bufnr = repository.bufnr, index = index, label = repository.name }
end

-- The window of a diff that last had the cursor: where the bar gives the focus back to.
local function diff_content_window()
  local view = current_diffview()
  if not view then return end
  local ok, win = pcall(vim.api.nvim_tabpage_get_var, view.tabpage, "luanphan_diff_window")
  if ok and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_tabpage(win) == view.tabpage then return win end
  local found, main = pcall(function() return view.cur_layout:get_main_win() end)
  return found and main and main.id or nil
end

local function repository_container()
  if repository_tabs then return repository_tabs end
  repository_tabs = require("luanphan.view_container").create({
    context = function() return workspace_diff end,
    -- In the bar's order, which the bar's own move keys change.
    tabs = function()
      return vim.tbl_map(function(group) return group.items[1] end, repository_bar:groups())
    end,
    activate = function(tab)
      local view = current_diffview()
      local in_panel = view and view.panel and view.panel.winid == vim.api.nvim_get_current_win()
      switch_workspace_diff(tab.index, in_panel and "panel" or "diff")
      return true
    end,
    bar = function() return repository_bar end,
    bind_actions = function(buf)
      vim.keymap.set("n", "q", function() close_current_diffview() end,
        { buffer = buf, silent = true, desc = "Close Diffview" })
      vim.keymap.set("n", "<leader>gc", commit_diffview, { buffer = buf, desc = "Commit staged changes" })
      vim.keymap.set("n", "<leader>gp", push_diffview, { buffer = buf, desc = "Push origin HEAD" })
    end,
    cycle_desc = "Next diff repository",
  })
  repository_bar = repository_tabs:create_bar({
    filetype = "DiffviewRepoBar",
    groups = function()
      local state, groups, ranks = workspace_diff, {}, {}
      for index, repository in ipairs(state and state.repositories or {}) do
        if not repository.missing then
          local item = repository_tab(state, index)
          groups[#groups + 1] = {
            id = repository.path, title = repository.name, items = { item }, active = item,
            details = repository.has_diff and {
              { " +" .. tostring(repository.additions), "DiffviewFilePanelInsertions" },
              { " -" .. tostring(repository.deletions), "DiffviewFilePanelDeletions" },
            } or nil,
          }
          ranks[item] = repository.has_diff and 1 or repository.loading and 2 or 3
        end
      end
      -- Changed repositories first and clean ones last, each in the order they were found.
      table.sort(groups, function(a, b)
        local left, right = a.items[1], b.items[1]
        if ranks[left] ~= ranks[right] then return ranks[left] < ranks[right] end
        return left.index < right.index
      end)
      return groups
    end,
    -- A repository whose changes are still being read shows the spinner of a working pane.
    status = function(item, frame)
      local repository = workspace_diff and workspace_diff.repositories[item.index]
      if repository and repository.loading then return require("luanphan.view_container.pane_status").icon("working", frame) end
    end,
    active = function()
      local repository = workspace_diff and workspace_diff.repositories[workspace_diff.active]
      return repository and repository.bufnr
    end,
    active_window = diff_content_window,
    activate = function(item)
      switch_workspace_diff(item.index, "diff")
      return true
    end,
  })
  return repository_tabs
end

-- Lays the bar over the view's top row. A float belongs to one tab, so the bar moves to the
-- tab that is entered.
local function show_repository_bar(view)
  local row = view and view._luanphan_repository_row
  if not row or not vim.api.nvim_win_is_valid(row) or view.tabpage ~= vim.api.nvim_get_current_tabpage() then
    return false
  end
  repository_container()
  repository_bar:layout(row, {
    bar_style = "horizontal",
    bar = {
      relative = "win", win = row, row = 0, col = 0, width = vim.api.nvim_win_get_width(row), height = 1,
      border = "none", zindex = 30,
    },
  })
  return true
end

-- Diffview's layouts can leave the row inside a column; it spans the top of the tab.
local function position_repository_row(view)
  local row = view and view._luanphan_repository_row
  if not row or not vim.api.nvim_win_is_valid(row) or view.tabpage ~= vim.api.nvim_get_current_tabpage() then
    return
  end
  local position = vim.fn.win_screenpos(row)
  if position[2] ~= 1 or vim.api.nvim_win_get_width(row) ~= vim.o.columns then
    local previous_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(row)
    vim.cmd("wincmd K")
    vim.api.nvim_win_set_height(row, 1)
    if vim.api.nvim_win_is_valid(previous_win) then
      vim.api.nvim_set_current_win(previous_win)
    end
  end
  show_repository_bar(view)
end

-- The view's repository becomes the active tab.
local function enter_repository(view)
  local state, index = view._luanphan_workspace_diff, view._luanphan_workspace_diff_index
  if not state or state.closing or state.views[index] ~= view then return end
  state.active = index
  last_workspace_diff_repository[paths.real(state.parent)] = paths.real(state.repositories[index].path)
  local tab = repository_tab(state, index)
  repository_container():select_tab(state, tab)
  position_repository_row(view)
  repository_bar:refresh()
  repository_bar:record(tab.bufnr)
end

local function focus_repository_bar(view)
  if not show_repository_bar(view) then return end
  repository_bar:set_hidden(false)
  vim.api.nvim_set_current_win(repository_bar.win)
end

-- One buffer per repository: the bar tells its items apart by buffer, and the buffer fills the
-- row that the bar is laid over.
local function create_repository_buffers(state)
  for _, repository in ipairs(state.repositories) do
    local buf = vim.api.nvim_create_buf(false, true)
    vim.b[buf].luanphan_workspace_diff_bar = true
    repository.bufnr = buf
    -- The row is only room for the bar: a cursor that moves up into it goes on to the bar.
    vim.api.nvim_create_autocmd("WinEnter", {
      buffer = buf,
      callback = function()
        local win = vim.api.nvim_get_current_win()
        vim.schedule(function()
          local view = current_diffview()
          if vim.api.nvim_get_current_win() == win and view and view._luanphan_repository_row == win then
            focus_repository_bar(view)
          end
        end)
      end,
    })
  end
end

local function forget_workspace_diff(state)
  for _, repository in ipairs(state.repositories) do
    if repository.bufnr and vim.api.nvim_buf_is_valid(repository.bufnr) then
      pcall(vim.api.nvim_buf_delete, repository.bufnr, { force = true })
    end
    repository.bufnr = nil
  end
  if workspace_diff ~= state then return end
  workspace_diff = nil
  if repository_bar then repository_bar:close() end
  if repository_tabs then repository_tabs:clear_selection() end
end

local function create_repository_row(view, state, index)
  local win = vim.api.nvim_open_win(state.repositories[index].bufnr, false, { split = "above", win = -1, height = 1 })
  for name, value in pairs({
    number = false, relativenumber = false, cursorline = false, cursorcolumn = false, foldcolumn = "0",
    signcolumn = "no", statuscolumn = "", winbar = "", winfixheight = true, winfixbuf = true, wrap = false,
    statusline = " ",
    winhighlight = "Normal:TabLineFill,EndOfBuffer:TabLineFill",
  }) do
    vim.api.nvim_set_option_value(name, value, { win = win, scope = "local" })
  end
  vim.api.nvim_win_set_height(win, 1)
  view._luanphan_repository_row = win
end

local function focus_repository(view, focus)
  if focus == "panel" and view.panel then
    vim.api.nvim_set_current_tabpage(view.tabpage)
    if pcall(view.panel.focus, view.panel) then return end
  end
  if focus then focus_diff_content(view) end
end

local function attach_workspace_diff(view)
  local pending = pending_workspace_diff
  if not pending or not pending.state or #pending.state.repositories < 2 then
    return
  end

  local state = pending.state
  local index = pending.index
  local repository = state.repositories[index]
  local root = view.adapter and view.adapter.ctx and view.adapter.ctx.toplevel
  if not repository or not same_real_path(root, repository.path) then
    return
  end
  if not view.tabpage or not vim.api.nvim_tabpage_is_valid(view.tabpage) then
    return
  end

  pending_workspace_diff = nil
  if workspace_diff ~= state then
    if workspace_diff then forget_workspace_diff(workspace_diff) end
    create_repository_buffers(state)
    workspace_diff = state
  end
  state.views[index] = view
  view._luanphan_workspace_diff = state
  view._luanphan_workspace_diff_index = index
  if vim.api.nvim_get_current_tabpage() ~= view.tabpage then
    vim.api.nvim_set_current_tabpage(view.tabpage)
  end
  vim.t[view.tabpage].luanphan_workspace_diff = true
  create_repository_row(view, state, index)
  enter_repository(view)
  view.emitter:on("tab_enter", function() enter_repository(view) end)
  focus_repository(view, pending.focus)
end

-- The agents sidebar shows a workspace's "+N −M" from its last diff: kept once every repository
-- is counted. A diff is the only thing that counts them.
local function record_changes(parent, repositories)
  for _, repository in ipairs(repositories) do
    if repository.loading ~= false then return end
  end
  require("luanphan.workspace_changes").record(parent, repositories)
end

local function count_changes(parent, repositories, change_stats)
  load_repository_stats(repositories, change_stats, function() record_changes(parent, repositories) end)
end

-- Opens at once on the repository last seen in `parent`, or the most recent one; the tabs fill in
-- their changes as `change_stats` reads them.
local function open_workspace_diff(parent, repositories, action, change_stats)
  if #repositories == 0 then
    vim.notify("no git repositories found", vim.log.levels.WARN)
    return
  end
  if #repositories == 1 then
    action(repositories[1].path)
    count_changes(parent, repositories, change_stats)
    return
  end

  local index = 1
  local previous = last_workspace_diff_repository[paths.real(parent)]
  for candidate, repository in ipairs(repositories) do
    if same_real_path(repository.path, previous) then
      index = candidate
      break
    end
  end
  local state = {
    parent = parent,
    repositories = repositories,
    active = index,
    open = action,
    views = {},
  }
  for _, repository in ipairs(repositories) do repository.loading = true end
  load_repository_stats(repositories, change_stats, function()
    if workspace_diff == state and repository_bar then repository_bar:refresh(true) end
    record_changes(parent, repositories)
  end)
  pending_workspace_diff = { state = state, index = index }
  action(repositories[index].path)
end

-- Shows a repository's diff: its tab when it has one, otherwise a new Diffview. `focus` is where
-- the cursor goes there: "diff" or "panel".
switch_workspace_diff = function(index, focus)
  local state, view = workspace_diff_state()
  if not state or not state.repositories[index] then
    return
  end

  local target_view = state.views[index]
  if target_view and target_view.tabpage and vim.api.nvim_tabpage_is_valid(target_view.tabpage) then
    vim.api.nvim_set_current_tabpage(target_view.tabpage)
    focus_repository(target_view, focus)
    return
  end

  pending_workspace_diff = { state = state, index = index, focus = focus }
  focus_diff_content(view)
  vim.schedule(function()
    local ok, err = pcall(state.open, state.repositories[index].path)
    if not ok then
      pending_workspace_diff = nil
      vim.notify("Could not switch diff repository: " .. tostring(err), vim.log.levels.ERROR)
    end
  end)
end

-- <Tab> in a diff: the next repository of a workspace diff. A diff of one repository has no
-- other tab, and `next_file` keeps Diffview's own meaning of the key there.
cycle_repository = function(step, next_file)
  local state = workspace_diff_state()
  if state then return repository_container():cycle(state, step) end
  if not next_file then return end
  local actions = require("diffview.actions")
  if step > 0 then actions.select_next_entry() else actions.select_prev_entry() end
end

-- A click on the bar while the cursor is in the diff: the mapping of the diff's buffer gets it.
click_repository_bar = function()
  if repository_bar and repository_bar:visible() then return repository_bar:click() end
  return "<LeftMouse>"
end

-- Closes the diff of the current tab: every repository tab of a workspace diff.
close_current_diffview = function()
  local state = workspace_diff_state()
  if not state then
    vim.cmd("DiffviewClose")
    return
  end

  local ok, lib = pcall(require, "diffview.lib")
  if not ok then
    return
  end

  local target_tab = lib.get_prev_non_view_tabpage()
  local views = {}
  for _, retained in pairs(state.views) do
    views[#views + 1] = retained
  end
  table.sort(views, function(left, right)
    local left_number = left.tabpage and vim.api.nvim_tabpage_is_valid(left.tabpage)
      and vim.api.nvim_tabpage_get_number(left.tabpage) or -1
    local right_number = right.tabpage and vim.api.nvim_tabpage_is_valid(right.tabpage)
      and vim.api.nvim_tabpage_get_number(right.tabpage) or -1
    return left_number > right_number
  end)

  state.closing = true
  for _, retained in ipairs(views) do
    if retained.tabpage and vim.api.nvim_tabpage_is_valid(retained.tabpage) then
      retained:close()
    end
    lib.dispose_view(retained)
  end
  state.views = {}
  forget_workspace_diff(state)
  if target_tab and vim.api.nvim_tabpage_is_valid(target_tab) then
    vim.api.nvim_set_current_tabpage(target_tab)
  end
end

local function close_diffview_context()
  local view = current_diffview()
  local commit_log_panel = view and view.commit_log_panel or nil
  if commit_log_panel and commit_log_panel:is_focused() then
    commit_log_panel:close()
    return
  end

  close_current_diffview()
end

local function checkout_root(path)
  if type(path) ~= "string" or path == "" then return nil end
  return vim.fs.root(vim.uv.fs_realpath(path) or path, ".git")
end

local function with_diff_repository(action, has_diff)
  return function()
    local cwd = vim.fn.getcwd()
    if not current_tab_has_diffview() then
      ensure_editor_window(vim.api.nvim_get_current_tabpage())
    end
    if close_or_focus_existing_diffview(cwd) then
      return
    end

    local root = checkout_root(cwd)
    if root then
      action(root)
      count_changes(cwd, { { path = root } }, has_diff)
      return
    end
    open_workspace_diff(cwd, find_child_git_repositories(cwd), action, has_diff)
  end
end

local function current_line_commit()
  local file = vim.api.nvim_buf_get_name(0)
  if file == "" or vim.fn.filereadable(file) ~= 1 then
    vim.notify("No file under cursor for git blame", vim.log.levels.WARN)
    return nil
  end

  local dir = vim.fn.fnamemodify(file, ":h")
  local root = checkout_root(dir)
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

local function open_current_line_commit()
  local cur_buf = vim.api.nvim_buf_get_name(0)
  if cur_buf:match("^diffview://") then
    close_current_diffview()
    return
  end

  local commit, root = current_line_commit()
  if not commit then return end

  close_existing_diffview()
  open_diffview(root, commit .. "^!")
end

local function open_branch_diff(repo)
  git.start(repo, base_branch_refs, function(refs)
    open_diffview(repo, base_branch(refs.lines) .. "...HEAD")
  end)
end

local function with_diffview(fn)
  return function()
    require("lazy").load({ plugins = { "diffview.nvim" } })
    fn()
  end
end

local function setup_diffview_keymaps()
  -- Closes the diff when its tab is current, otherwise focuses or opens it.
  local toggle_diff = with_diffview(with_diff_repository(function(repo)
    open_diffview(repo)
  end, repository_worktree_stats))
  require("luanphan.view_container").register_overlay("diff", {
    visible = current_tab_has_diffview,
    show = function() if not current_tab_has_diffview() then toggle_diff() end end,
    close = toggle_diff,
    alive = function() return find_diffview_tab() ~= nil end,
  })
  vim.keymap.set("n", "<leader>gd", function()
    require("luanphan.view_container").toggle_overlay("diff")
  end, { desc = "Diff current changes" })
  vim.keymap.set("n", "<leader>gD", with_diffview(with_diff_repository(
    open_branch_diff,
    repository_branch_stats
  )), { desc = "Diff branch vs base" })
  vim.keymap.set("n", "<leader>gb", with_diffview(open_current_line_commit), { desc = "Blame commit at line" })
  vim.keymap.set("n", "<leader>gH", with_diffview(toggle_file_history("DiffviewFileHistory %")), { desc = "File history (current)" })
  vim.keymap.set("n", "<leader>gA", with_diffview(toggle_file_history("DiffviewFileHistory")), { desc = "File history (all)" })
  vim.keymap.set("n", "<leader>gC", with_diffview(toggle_file_history("DiffviewFileHistory")), { desc = "Repo commits (all)" })
end

-- The commit list of the history view: each line starts with the commit's title, then its refs,
-- author and date. The plugin's own lines start with file and line counts and the commit id,
-- which leave the title off the narrow panel; it has no setting for that.
local function render_history_panel(panel)
  if not panel.render_data then return end
  local config = require("diffview.config").get_config()
  local hl = require("diffview.hl")
  local utils = require("diffview.utils")
  panel.render_data:clear()

  local comp = panel.components.header.comp
  comp:add_text(vim.fn.fnamemodify(panel.adapter.ctx.toplevel, ":~"), "DiffviewFilePanelRootPath")
  comp:ln()
  local path_args = table.concat(panel.log_options.single_file.path_args, " ")
  local first = panel.entries[1] and panel.entries[1].files[1]
  if panel.single_file and first then
    comp:add_text(hl.get_file_icon(first.basename, first.extension))
    if #first.parent_path > 0 then comp:add_text(first.parent_path .. "/", "DiffviewFilePanelPath") end
    comp:add_text(first.basename, "DiffviewFilePanelFileName")
    comp:ln()
  elseif not panel.single_file and path_args ~= "" then
    comp:add_text("Showing history for: ", "DiffviewFilePanelPath")
    comp:add_text(path_args, "DiffviewFilePanelFileName")
    comp:ln()
  end
  local range = panel:get_log_options().rev_range
  if range and range ~= "" then
    comp:add_text("Revision range: ", "DiffviewFilePanelPath")
    comp:add_text(range, "DiffviewFilePanelFileName")
    comp:ln()
  end
  if panel.option_mapping then
    comp:add_text("Options: ", "DiffviewFilePanelPath")
    comp:add_text(panel.option_mapping, "DiffviewFilePanelCounter")
    comp:ln()
  end
  if config.show_help_hints and panel.help_mapping then
    comp:add_text("Help: ", "DiffviewFilePanelPath")
    comp:add_text(panel.help_mapping, "DiffviewFilePanelCounter")
    comp:ln()
  end

  comp = panel.components.log.title.comp
  comp:add_line()
  comp:add_text("File History ", "DiffviewFilePanelTitle")
  comp:add_text("(" .. #panel.entries .. ")", "DiffviewFilePanelCounter")
  if panel.updating then comp:add_text(" (Updating...)", "DiffviewDim1") end
  comp:ln()

  local rows = panel.components.log.entries
  for index, entry in ipairs(panel.entries) do
    if index > #rows or (panel.updating and index > 128) then break end
    local row = rows[index]
    comp = row.commit.comp
    if not entry.single_file then
      comp:add_text((entry.folded and config.signs.fold_closed or config.signs.fold_open) .. " ", "CursorLineNr")
    end
    local subject = utils.str_trunc(entry.commit.subject, 72)
    comp:add_text(subject == "" and "[empty message]" or subject,
      panel.cur_item[1] == entry and "DiffviewFilePanelSelected" or "DiffviewFilePanelFileName")
    if entry.commit.reflog_selector then
      comp:add_text(" " .. entry.commit.reflog_selector, "DiffviewReflogSelector")
    end
    if entry.commit.ref_names then comp:add_text((" (%s)"):format(entry.commit.ref_names), "DiffviewReference") end
    local old = os.difftime(os.time(), entry.commit.time) > 60 * 60 * 24 * 30 * 3
    comp:add_text(" " .. entry.commit.author .. ", " .. (old and entry.commit.iso_date or entry.commit.rel_date),
      "DiffviewFilePanelPath")
    comp:ln()

    if not entry.single_file and not entry.folded then
      comp = row.files.comp
      for file_index, file in ipairs(entry.files) do
        comp:add_text(file_index == #entry.files and "└   " or "│   ", "DiffviewNonText")
        if file:is_null_entry() then
          comp:add_text("No diff", file.active and "DiffviewFilePanelSelected" or "DiffviewFilePanelFileName")
        else
          if file.status then
            comp:add_text(file.status .. " ", hl.get_git_hl(file.status))
          else
            comp:add_text("- ", "DiffviewNonText")
          end
          comp:add_text(hl.get_file_icon(file.basename, file.extension))
          if #file.parent_path > 0 then comp:add_text(file.parent_path .. "/", "DiffviewFilePanelPath") end
          comp:add_text(file.basename, file.active and "DiffviewFilePanelSelected" or "DiffviewFilePanelFileName")
        end
        comp:ln()
      end
    end
  end
end

return {
  -- Global git diff viewer
  {
    "sindrets/diffview.nvim",
    cmd = {
      "DiffviewClose",
      "DiffviewFileHistory",
      "DiffviewFocusFiles",
      "DiffviewLog",
      "DiffviewOpen",
      "DiffviewRefresh",
      "DiffviewToggleFiles",
    },
    init = setup_diffview_keymaps,
    config = function()
      local repository_keys = {
        { "n", "<tab>", function() cycle_repository(1, true) end, { desc = "Next diff repository, or next file" } },
        { "n", "<s-tab>", function() cycle_repository(-1, true) end,
          { desc = "Previous diff repository, or previous file" } },
      }
      require("diffview.scene.views.file_history.render").file_history_panel = render_history_panel
      require("diffview").setup({
        view = {
          default = {
            winbar_info = true,
          },
        },
        file_history_panel = {
          win_config = {
            position = "left",
            width = 35,
          },
        },
        keymaps = { view = repository_keys, file_panel = repository_keys },
        hooks = {
          diff_buf_read = function(bufnr)
            vim.opt_local.wrap = false
            vim.opt_local.list = false
            set_diffview_keymaps(bufnr)
          end,
          diff_buf_win_enter = function()
            local view = current_diffview()
            if view and view._luanphan_workspace_diff then
              vim.defer_fn(function()
                position_repository_row(view)
              end, 10)
            end
          end,
          view_opened = function(view)
            -- Set simple tab name
            vim.api.nvim_tabpage_set_var(0, "diffview_active", true)
            local editor_window = require("luanphan.editor_window")
            editor_window.keep_own_looks(0)
            -- Diffview's tab starts as a copy of the window it is opened from. From a panel tile,
            -- the diff's windows and every file shown in them would have no line numbers.
            for _, window in ipairs(view.cur_layout and view.cur_layout.windows or {}) do
              if window.id and vim.api.nvim_win_is_valid(window.id) then editor_window.apply_gutter(window.id) end
            end
            vim.cmd("filetype detect")

            set_diffview_tab_keymaps(view)
            preserve_diffview_folds(view)
            attach_workspace_diff(view)
            vim.schedule(function()
              set_diffview_tab_keymaps(view)
            end)
          end,
          view_closed = function(view)
            local state = view._luanphan_workspace_diff
            local index = view._luanphan_workspace_diff_index
            if state and index and state.views[index] == view then
              state.views[index] = nil
              if next(state.views) == nil then forget_workspace_diff(state) end
            end
          end,
        },
      })


      local diffview_events = vim.api.nvim_create_augroup("LuanphanDiffviewEvents", { clear = true })

      -- The bar is as wide as the row under it.
      vim.api.nvim_create_autocmd("WinResized", {
        group = diffview_events,
        callback = function()
          local view = workspace_diff and current_diffview()
          if view and view._luanphan_workspace_diff then show_repository_bar(view) end
        end,
      })

      -- Close a focused Diffview modal before closing its parent view.
      vim.api.nvim_create_autocmd("BufEnter", {
        group = diffview_events,
        callback = function()
          local bufname = vim.api.nvim_buf_get_name(0)
          if bufname:match("diffview://") then
            vim.keymap.set("n", "q", close_diffview_context, { buffer = true, silent = true })
          end
        end,
      })
      -- WinEnter too: moving between two windows on the same file fires no BufEnter.
      vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
        group = diffview_events,
        callback = function()
          if current_tab_has_diffview() then
            local win = vim.api.nvim_get_current_win()
            set_diffview_window_keymaps(win)
            if vim.api.nvim_win_get_config(win).relative == "" and not vim.b.luanphan_workspace_diff_bar then
              vim.t.luanphan_diff_window = win
            end
          else
            clear_diffview_keymaps(vim.api.nvim_get_current_buf())
          end
        end,
      })

    end,
  },

  -- Git conflict navigation and resolution
  {
    "akinsho/git-conflict.nvim",
    version = "*",
    event = { "BufReadPre", "BufNewFile" },
    config = function()
      local restore_decoration_provider = require("luanphan.git_conflict_guard").install()
      local ok, err = pcall(function()
        require("git-conflict").setup({
          -- Buffer-local only when conflict markers are present. Prefix <leader>gc + o/t/b/0 (none).
          -- Next/prev conflict keep plugin defaults [x / ]x (no leader) to avoid clashing with g* maps.
          default_mappings = {
            ours = "<leader>gco",
            theirs = "<leader>gct",
            both = "<leader>gcb",
            none = "<leader>gc0",
          },
        })
      end)
      restore_decoration_provider()
      if not ok then
        error(err)
      end
    end,
  },
}
