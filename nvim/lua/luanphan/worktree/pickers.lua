-- The pickers of <leader>w: worktrees, folders, repositories and workspaces.
local current_folder = require("luanphan.worktree.cwd")
local discovery = require("luanphan.worktree.discovery")
local git = require("luanphan.git")
local mkws = require("luanphan.worktree.mkws")
local paths = require("luanphan.paths")
local recent_paths = require("luanphan.recent_paths")
local switch = require("luanphan.worktree.switch")
local views = require("luanphan.view_container")

local M = {}

local function path_of(item) return item.path end

local function warn(message) vim.notify(message, vim.log.levels.WARN) end

local function widest_name(items)
  local width = 0
  for _, item in ipairs(items) do width = math.max(width, #item.name) end
  return width
end

function M.pick_worktree()
  if switch.rescue_deleted_cwd() then return end
  local trees = discovery.list_worktrees()
  if #trees == 0 then return warn("no worktrees found (not a git repo?)") end

  local current = current_folder()
  local root = git.root(current) or current
  -- The same folder inside the other worktree, when it has one.
  local inner = paths.is_within(current, root) and current:sub(#root + 1) or ""
  trees = recent_paths.switch_targets(trees, path_of, root)
  for _, tree in ipairs(trees) do
    local ref = tree.branch or (tree.head and "@" .. tree.head) or "detached"
    tree.display = string.format("%s%-30s %s", tree.path == root and "* " or "  ", ref, tree.path)
    tree.ordinal = ref .. " " .. tree.path
  end
  views.select("Git Worktrees", trees, function(tree)
    if tree.path == root then
      recent_paths.touch(tree.path)
      vim.notify("already in this worktree", vim.log.levels.INFO)
      return
    end
    local folder = tree.path .. inner
    switch.switch_to(paths.is_directory(folder) and folder or tree.path, nil, tree.path)
  end, views.compact_picker_opts())
end

local function pick_repository(title, repositories, on_select)
  local format = "%-" .. widest_name(repositories) .. "s [%s]"
  for _, repository in ipairs(repositories) do
    repository.display, repository.ordinal = format:format(repository.name, repository.branch), repository.name
  end
  views.select(title, repositories, on_select, views.compact_picker_opts())
end

function M.pick_add_repository()
  if switch.rescue_deleted_cwd() then return end
  local repositories, workspace = discovery.list_addable_repositories()
  if not workspace then return warn("repository add requires a local workspace") end
  if #repositories == 0 then
    vim.notify("all source repositories are already in this workspace", vim.log.levels.INFO)
    return
  end
  pick_repository("Add Repository", repositories, function(repository) mkws.add(repository, workspace) end)
end

function M.pick_remove_repository()
  if switch.rescue_deleted_cwd() then return end
  local repositories, workspace = discovery.list_removable_repositories()
  if not workspace then return warn("repository remove requires a local workspace") end
  if #repositories == 0 then
    vim.notify("this workspace has no repositories", vim.log.levels.INFO)
    return
  end
  pick_repository("Remove Repository", repositories, function(repository)
    vim.ui.select({ "Cancel", "Remove" }, {
      prompt = "Remove " .. repository.name .. " and its worktree?",
    }, function(choice)
      if choice == "Remove" then mkws.remove(repository, workspace) end
    end)
  end)
end

function M.pick_workspace_project()
  if switch.rescue_deleted_cwd() then return end
  local workspaces, destination = discovery.list_workspace_destinations()
  if #workspaces == 0 then return warn("no workspace root found") end

  local current = current_folder()
  for _, workspace in ipairs(workspaces) do
    if not workspace.root and paths.is_within(current, workspace.path) then destination = workspace.path end
  end
  workspaces = recent_paths.switch_targets(workspaces, path_of, destination, function(a, b) return a.name < b.name end)
  for _, workspace in ipairs(workspaces) do
    workspace.display = (workspace.path == destination and "* " or "  ") .. workspace.name
      .. (workspace.empty and " [no code repo yet]" or "")
    workspace.ordinal = workspace.name
  end
  views.select("Workspaces", workspaces, function(workspace)
    switch.activate_workspace(workspace, destination)
  end, views.compact_picker_opts())
end

-- Moves the selection, past the headers of the groups.
function M.move_project_selection(picker, delta)
  for _ = 1, picker.manager and picker.manager:num_results() or 0 do
    picker:move_selection(delta)
    local selection = picker:get_selection()
    if not (selection and selection.value and selection.value.header) then return end
  end
end

local function grouped_sorter(base, score)
  return require("telescope.sorters").Sorter:new({
    scoring_function = function(_, prompt, line, entry)
      return score(prompt, entry.value, function(text)
        local value = base:scoring_function(text, line, entry)
        return value and value >= 0 and value or nil
      end)
    end,
    highlighter = function(_, prompt, display) return base:highlighter(prompt, display) end,
  })
end

-- A picker whose entries are in groups under headers. opts: title, finder, sorter, on_enter,
-- default_selection_index, and map for more keys.
local function open_grouped(opts)
  local actions, action_state = require("telescope.actions"), require("telescope.actions.state")
  require("telescope.pickers").new(views.compact_picker_opts(), {
    prompt_title = opts.title,
    default_selection_index = opts.default_selection_index,
    finder = opts.finder,
    sorter = opts.sorter,
    attach_mappings = function(prompt_bufnr, map)
      actions.move_selection_next:replace(function(buf)
        M.move_project_selection(action_state.get_current_picker(buf), 1)
      end)
      actions.move_selection_previous:replace(function(buf)
        M.move_project_selection(action_state.get_current_picker(buf), -1)
      end)
      -- Closes the picker first, so its window is gone when `action` runs.
      local function close_then(action)
        actions.close(prompt_bufnr)
        vim.schedule(action)
      end
      actions.select_default:replace(function()
        local selection = action_state.get_selected_entry()
        local value = selection and selection.value
        if not (value and value.header) then opts.on_enter(value, close_then, prompt_bufnr) end
      end)
      if opts.map then opts.map(map, prompt_bufnr) end
      return true
    end,
    on_complete = {
      function(picker)
        local selection = picker:get_selection()
        if selection and selection.value and selection.value.header then M.move_project_selection(picker, 1) end
      end,
    },
  }):find()
end

local function entry_maker(entry)
  return { value = entry, display = entry.display, ordinal = entry.ordinal }
end

-- The repositories under a header for the workspace and one for the station.
function M.group_project_entries(repos, current_root)
  local candidates = vim.deepcopy(repos)
  local workspace = current_root and discovery.workspace_root(current_root)
  if workspace then
    candidates[#candidates + 1] = { name = ".", path = workspace, scope = "workspace", workspace_root = true }
  end
  candidates = recent_paths.switch_targets(candidates, path_of, current_root, function(a, b)
    if a.scope ~= b.scope then return a.scope == "workspace" end
    if a.workspace_root ~= b.workspace_root then return a.workspace_root == true end
    return a.name < b.name
  end)

  local entries, groups = {}, 0
  local format = "%-" .. widest_name(repos) .. "s [%s]"
  local function add(entry)
    entry.order, entry.group_order = #entries + 1, groups
    entries[#entries + 1] = entry
  end
  for _, scope in ipairs({ "workspace", "root" }) do
    local group = vim.tbl_filter(function(repo) return repo.scope == scope end, candidates)
    if #group > 0 then
      groups = groups + 1
      add({ header = true, scope = scope, display = "[" .. scope .. "]", ordinal = scope })
      for _, repo in ipairs(group) do
        repo.display = (repo.path == current_root and "* " or "  ")
          .. (repo.workspace_root and "." or format:format(repo.name, repo.branch))
        repo.ordinal = repo.name
        add(repo)
      end
    end
  end
  return entries
end

-- Headers always show. Each group stays together, whatever its entries score.
function M.make_project_sorter(base)
  return grouped_sorter(base, function(prompt, value, score)
    local group = (value.group_order - 1) * 10
    if value.header then return group end
    local points = score(prompt)
    if not points then return -1 end
    return group + 1 + (prompt == "" and 0 or points) + value.order / 10000
  end)
end

function M.pick_project()
  if switch.rescue_deleted_cwd() then return end
  if vim.api.nvim_get_mode().mode:sub(1, 1) == "t" then vim.cmd("stopinsert") end

  local repos, current_root = discovery.list_all_project_repos()
  if #repos == 0 then return warn("no workspace or root git repositories found") end
  open_grouped({
    title = "Git Projects",
    default_selection_index = 2,
    finder = require("telescope.finders").new_table({
      results = M.group_project_entries(repos, current_root), entry_maker = entry_maker,
    }),
    sorter = M.make_project_sorter(require("telescope.config").values.generic_sorter({})),
    on_enter = function(repo, close_then)
      if not repo then return warn("project picker: no selection") end
      close_then(function()
        if repo.path == current_root then
          recent_paths.touch(repo.path)
          vim.notify("already in this project", vim.log.levels.INFO)
          return
        end
        switch.switch_to(repo.path, repo.workspace_root and "workspace root" or "project")
      end)
    end,
  })
end

-- Reads the prompt as a path when it starts with /, ~ or a dot. Returns the folder it names (nil
-- when there is none), whether it is a path, that path, and the nearest folder that exists.
function M.folder_path_context(input, base)
  input = vim.trim(input or "")
  if not input:match("^[/~.]") then return nil, false end
  local expanded = vim.fn.expand(input)
  local path = paths.normalize(expanded:sub(1, 1) == "/" and expanded or base .. "/" .. expanded)
  if paths.is_directory(path) then return path, true, path, path end
  return nil, true, path, vim.iter(vim.fs.parents(path)):find(paths.is_directory)
end

-- The typed folder, the recent folders, then the folders in `current` or in the typed path.
function M.folder_picker_entries(current, prompt)
  local resolved, path_input, search_prompt, path_browse = M.folder_path_context(prompt, current)
  local browse_path = path_input and path_browse or current
  local entries, seen = {}, {}
  local function append(entry)
    if entry.path then
      entry.path = paths.normalize(entry.path)
      if seen[entry.path] then return end
      seen[entry.path] = true
    end
    entry.order = #entries + 1
    entry.search_prompt = search_prompt
    entries[#entries + 1] = entry
  end

  if resolved then
    append({
      name = ".", path = resolved, current = true, exact = true, path_prompt = prompt,
      display = prompt, ordinal = resolved, group_order = 0,
    })
  end

  local recents, name_width = {}, 0
  for _, path in ipairs(recent_paths.switch_targets(recent_paths.entries(), function(path) return path end, current)) do
    path = paths.normalize(path)
    if paths.is_directory(path) and not seen[path] then
      local name = vim.fs.basename(path)
      name_width = math.max(name_width, vim.fn.strdisplaywidth(name))
      recents[#recents + 1] = { name = name, path = path }
    end
  end
  if #recents > 0 then
    append({ header = true, display = "[recent folders]", ordinal = "recent folders", group_order = 1 })
  end
  for _, recent in ipairs(recents) do
    local padding = string.rep(" ", name_width - vim.fn.strdisplaywidth(recent.name))
    append({
      name = recent.name, path = recent.path, recent = true, group_order = 1,
      display = "  " .. recent.name .. padding .. "  |  " .. recent.path,
      ordinal = recent.path .. " " .. recent.name,
    })
  end

  append({
    header = true, group_order = 2,
    display = "[folders]  " .. browse_path, ordinal = "folders " .. browse_path,
  })
  for _, entry in ipairs(discovery.list_folder_entries(browse_path)) do
    if not (resolved and entry.current) then
      entry.display = "  " .. (entry.current and ".  " .. entry.path or entry.name)
      entry.ordinal, entry.group_order = entry.path .. " " .. entry.name, 2
      append(entry)
    end
  end
  return entries
end

-- The typed folder comes first; headers show until something is typed.
local function make_folder_sorter(base)
  return grouped_sorter(base, function(prompt, value, score)
    if value.exact and value.path_prompt == prompt then return 0 end
    if value.header then return prompt == "" and value.group_order * 10 or -1 end
    local points = score(value.search_prompt or prompt)
    return points and value.group_order * 10 + points + value.order / 10000 or -1
  end)
end

function M.pick_folder(start_path)
  if switch.rescue_deleted_cwd() then return end
  local current = paths.normalize(start_path or current_folder())
  if not paths.is_directory(current) then
    vim.notify("folder path not found: " .. current, vim.log.levels.ERROR)
    return
  end
  local from_panel = vim.iter(require("luanphan.agents.panel").all()):find(function(panel) return panel.has_focus() end)
  local action_state = require("telescope.actions.state")
  local function finder()
    return require("telescope.finders").new_dynamic({
      fn = function(prompt) return M.folder_picker_entries(current, prompt) end,
      entry_maker = entry_maker,
    })
  end

  open_grouped({
    title = "Workspace Folder",
    finder = finder(),
    sorter = make_folder_sorter(require("telescope.config").values.generic_sorter({})),
    on_enter = function(entry, close_then, prompt_bufnr)
      local typed, is_path = M.folder_path_context(action_state.get_current_line(), current)
      if entry and entry.child then
        -- A folder in the list opens in the picker; its own "." entry is what switches to it.
        current = entry.path
        local picker = action_state.get_current_picker(prompt_bufnr)
        picker:refresh(finder(), { reset_prompt = true })
        picker:set_prompt(current)
        return
      end
      local target = entry and entry.path or typed
      if not target then return warn(is_path and "folder path not found" or "folder picker: no selection") end
      close_then(function() switch.activate_folder(target, from_panel) end)
    end,
    map = function(map, prompt_bufnr)
      map("n", "x", function()
        local selection = action_state.get_selected_entry()
        if selection and selection.value.recent and recent_paths.remove(selection.value.path) then
          action_state.get_current_picker(prompt_bufnr):refresh(finder(), { reset_prompt = false })
        end
      end)
    end,
  })
end

return M
