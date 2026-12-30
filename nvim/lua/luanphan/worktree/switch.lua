-- Moves this Neovim to another folder: its files, jumps, language servers and file tree.
local buffers = require("luanphan.worktree.buffers")
local current_folder = require("luanphan.worktree.cwd")
local discovery = require("luanphan.worktree.discovery")
local paths = require("luanphan.paths")
local recent_paths = require("luanphan.recent_paths")
local repositories = require("luanphan.repositories")
local views = require("luanphan.view_container")

local M = {}
local uv = vim.uv or vim.loop

-- When switching workspaces inside the floating agents panel (Cmd+1 / Cmd+2), show the target
-- agent terminal immediately and debounce the background editor/LSP/tree sync so rapid flips
-- coalesce and keypress latency stays ~2ms.
local BG_SYNC_DEBOUNCE_MS = 60
local synced_folder = nil
local pending_timer = nil
local pending_target = nil
local flush_augroup = nil
local in_switch_cd = false

local function cancel_pending_sync()
  pending_target = nil
  if pending_timer then
    pending_timer:stop()
    pending_timer:close()
    pending_timer = nil
  end
  if flush_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, flush_augroup)
    flush_augroup = nil
  end
end

local function tab_has_diffview(tab)
  return vim.iter(vim.api.nvim_tabpage_list_wins(tab)):any(function(win)
    return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)):match("^diffview://") ~= nil
  end)
end

-- A diff belongs to the repository that is left. Agent windows over it move to another tab.
local function close_diffview_tabs(agent_windows)
  local original = vim.api.nvim_get_current_tabpage()
  local diffs, others = {}, {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    table.insert(tab_has_diffview(tab) and diffs or others, tab)
  end

  local fallback = others[1]
  for _, tab in ipairs(diffs) do
    if vim.api.nvim_tabpage_is_valid(tab) then
      if agent_windows and vim.api.nvim_win_get_tabpage(agent_windows[1]) == tab then
        if not fallback then
          vim.cmd.tabnew()
          fallback = vim.api.nvim_get_current_tabpage()
        end
        local destination = vim.api.nvim_tabpage_get_win(fallback)
        for _, win in ipairs(agent_windows) do
          local config = vim.api.nvim_win_get_config(win)
          vim.api.nvim_win_set_config(win, { relative = "win", win = destination, row = 0, col = 0 })
          vim.api.nvim_win_set_config(win, { relative = "editor", row = config.row, col = config.col })
        end
      end
      local number = vim.api.nvim_tabpage_get_number(tab)
      pcall(vim.api.nvim_set_current_tabpage, tab)
      pcall(vim.cmd, "DiffviewClose")
      if vim.api.nvim_tabpage_is_valid(tab) then pcall(vim.cmd, "tabclose! " .. number) end
    end
  end

  if vim.api.nvim_tabpage_is_valid(original) then pcall(vim.api.nvim_set_current_tabpage, original) end
end

local function close_terminal_splits()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.b[vim.api.nvim_win_get_buf(win)].luanphan_toggleterm then
      pcall(vim.api.nvim_win_close, win, false)
    end
  end
end

-- Stops every client and clears its diagnostics: those on a buffer that stays open would remain
-- under the ones of the new client.
local function stop_language_servers()
  for _, client in ipairs(vim.lsp.get_clients()) do
    local ok, namespace = pcall(vim.lsp.diagnostic.get_namespace, client.id)
    if ok and namespace then pcall(vim.diagnostic.reset, namespace) end
    client:stop()
  end
  pcall(vim.diagnostic.reset)
end

-- The opened file, else the file tree.
local function focus_after_switch(opened)
  local tree
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if opened and vim.api.nvim_buf_get_name(buf) == opened then
      return pcall(vim.api.nvim_set_current_win, win)
    end
    if vim.bo[buf].filetype == "NvimTree" then tree = tree or win end
  end
  if tree then pcall(vim.api.nvim_set_current_win, tree) end
end

local function sync_editor_to(from_folder, folder)
  if from_folder and from_folder ~= "" and from_folder ~= folder then
    buffers.snapshot(from_folder)
  end
  stop_language_servers()

  buffers.drop_others(folder)
  local restored, opened, loaded = buffers.restore(folder)
  buffers.restore_jumps(folder, opened)
  buffers.refire_filetype(loaded)

  -- Keep a visible tree in place and switch its root directly (avoids closing/reopening splits
  -- and resizing floats). When closed, skip scanning entirely until the user opens the tree.
  local has_tree, tree_api = pcall(require, "nvim-tree.api")
  if has_tree then
    local ok, visible = pcall(tree_api.tree.is_visible)
    if ok and visible then pcall(tree_api.tree.change_root, folder) end
  end
  synced_folder = folder
  return restored, opened
end

local function flush_pending_sync()
  local target = pending_target
  cancel_pending_sync()
  if not target or target == synced_folder then return end
  if current_folder() ~= target then return end
  sync_editor_to(synced_folder, target)
end

local function schedule_background_sync(folder)
  if folder == synced_folder then
    cancel_pending_sync()
    return
  end
  pending_target = folder
  if not flush_augroup then
    flush_augroup = vim.api.nvim_create_augroup("LuanphanWorktreePendingSync", { clear = true })
    vim.api.nvim_create_autocmd("WinEnter", {
      group = flush_augroup,
      callback = function()
        local win = vim.api.nvim_get_current_win()
        if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative == "" then
          flush_pending_sync()
        end
      end,
    })
    -- Cancel stale pending sync if something runs `:cd` directly outside switch_to.
    vim.api.nvim_create_autocmd("DirChanged", {
      group = flush_augroup,
      callback = function()
        if not in_switch_cd and pending_target and current_folder() ~= pending_target then
          cancel_pending_sync()
        end
      end,
    })
  end
  if not pending_timer then pending_timer = uv.new_timer() end
  pending_timer:stop()
  pending_timer:start(BG_SYNC_DEBOUNCE_MS, 0, vim.schedule_wrap(flush_pending_sync))
end

-- `kind` names the folder in the message. `visit_path` is what the recent folders keep, `path` by
-- default. With `agent_windows` those stay open and keep the focus.
function M.switch_to(path, kind, visit_path, agent_windows)
  if not paths.is_directory(path) then
    vim.notify("worktree path not found: " .. path, vim.log.levels.ERROR)
    return false
  end

  local previous = current_folder()
  if not pending_target or pending_target ~= previous then synced_folder = previous end
  local recent_batch = {}
  if previous ~= "" then
    recent_batch[#recent_batch + 1] = discovery.checkout_folder(previous)
      or discovery.workspace_root(previous)
      or previous
  end

  if not agent_windows then
    for _, panel in ipairs(require("luanphan.agents.panel").all()) do panel.hide() end
  end

  close_diffview_tabs(agent_windows)
  pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "LuanphanWorktreeSwitchPre" })
  close_terminal_splits()

  in_switch_cd = true
  local cd_ok, cd_err = pcall(views.with_preserved_windows, function() vim.cmd.cd({ args = { path } }) end)
  in_switch_cd = false
  if not cd_ok then error(cd_err) end
  recent_batch[#recent_batch + 1] = visit_path or path
  recent_paths.touch_many(recent_batch)

  local folder = current_folder()
  if agent_windows then
    schedule_background_sync(folder)
    return true
  end

  local from_folder = synced_folder
  cancel_pending_sync()
  local restored, opened = sync_editor_to(from_folder, folder)

  focus_after_switch(opened)
  local message = "Switched to " .. (kind or "worktree") .. ": " .. vim.fs.basename(path)
  if restored > 0 then
    message = message .. string.format(" (restored %d buffer%s)", restored, restored == 1 and "" or "s")
  end
  vim.notify(message, vim.log.levels.INFO)
  return true
end

-- The folder of an open workspace file, for when even the last folder is not known.
local function workspace_folder_of_buffers()
  for _, buf in ipairs(vim.list_extend({ vim.api.nvim_get_current_buf() }, vim.api.nvim_list_bufs())) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name:find("/" .. repositories.workspaces_folder .. "/", 1, true) then return vim.fs.dirname(name) end
  end
  return ""
end

-- When the current folder was deleted: goes to the source repository of a deleted worktree and
-- returns true, or changes to the nearest folder that is left.
function M.rescue_deleted_cwd()
  local folder = current_folder()
  if folder == "" then folder = workspace_folder_of_buffers() end
  if folder == "" or paths.is_directory(folder) then return false end

  local source = repositories.source_of(folder)
  if source then
    vim.notify("Current worktree was removed; switching to master worktree: " .. source, vim.log.levels.WARN)
    M.switch_to(source)
    return true
  end

  local parent = vim.iter(vim.fs.parents(folder)):find(paths.is_directory)
  if parent then
    vim.notify("Current cwd was removed; cd to nearest existing parent: " .. parent, vim.log.levels.WARN)
    pcall(vim.cmd, "cd " .. vim.fn.fnameescape(parent))
  end
  return false
end

-- Whether `path` is the current folder already; it counts as visited then.
local function already_in(path, noun)
  if path ~= current_folder() then return false end
  recent_paths.touch(path)
  vim.notify("already in this " .. noun, vim.log.levels.INFO)
  return true
end

-- `from_panel`: the agents panel that had focus when the picker opened. Its running agent in
-- the new folder takes the focus, as picking it in the window bar does.
function M.activate_folder(path, from_panel)
  path = paths.normalize(path)
  if already_in(path, "folder") then return end
  local agent = from_panel and from_panel.recent_agent(path)
  if agent and from_panel.window_bar().select_session(agent) then return end
  M.switch_to(path, "folder")
end

function M.activate_workspace(workspace, current_destination)
  if current_destination then recent_paths.touch(current_destination) end
  if already_in(workspace.path, "workspace") then return end
  M.switch_to(workspace.path, workspace.root and "root workspace" or "workspace root")
end

-- `panel` is the agents panel showing the instance (default: the first agents panel).
function M.activate_agent(instance, agent_windows, opts, panel)
  panel = panel or require("luanphan.agents.main")
  if instance.bufnr and not require("luanphan.view_container.terminal").running(instance.bufnr) then
    return false
  end
  if instance.path == current_folder() then
    recent_paths.touch(instance.path)
  elseif not M.switch_to(instance.path, "agent project", nil, agent_windows) then
    return false
  end
  if instance.thread_id and not instance.bufnr then return panel.resume(instance, opts) end

  local focused
  if agent_windows then
    focused = panel.open(instance.kind, instance.bufnr, opts)
  else
    panel.hide(instance.bufnr)
    focused = panel.focus(instance.kind, instance.bufnr, opts)
  end
  if not focused then vim.notify("could not focus " .. instance.kind .. " agent", vim.log.levels.ERROR) end
  return focused
end

return M
