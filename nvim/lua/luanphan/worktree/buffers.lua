-- The open files of each folder: remembered when Neovim leaves the folder, opened again with
-- their cursors and jumps when it comes back. Kept in vim.g, so for this Neovim only.
local current_folder = require("luanphan.worktree.cwd")
local is_within = require("luanphan.paths").is_within

local M = {}

-- { [folder] = { files = { paths… }, positions = { [path] = { line, col } }, active = path or nil,
--   jumps = { { path, line, col }, … } } }
M.store_key = "luanphan_workspace_buffers"
-- Cursors for restored files that are not read yet: { [path] = { line, col } }.
local PENDING_KEY = "luanphan_workspace_pending_positions"

local function file_in(path, folder)
  return is_within(path, folder) and vim.fn.filereadable(path) == 1
end

local function set_cursor(win, position)
  local last = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win))
  local line = math.min(math.max(1, position.line or 1), last)
  pcall(vim.api.nvim_win_set_cursor, win, { line, position.col or 0 })
end

function M.setup()
  vim.api.nvim_create_autocmd("BufReadPost", {
    group = vim.api.nvim_create_augroup("LuanphanWorktreeRestorePos", { clear = true }),
    callback = function(args)
      local pending = vim.g[PENDING_KEY] or {}
      local name = vim.api.nvim_buf_get_name(args.buf)
      if not pending[name] then return end
      -- A `:badd`ed file can be read without a window.
      local win = vim.fn.win_findbuf(args.buf)[1]
      if win then set_cursor(win, pending[name]) end
      pending[name] = nil
      vim.g[PENDING_KEY] = pending
    end,
  })

  -- Files visited only to rebuild the jumps get their read/filetype events when first entered.
  vim.api.nvim_create_autocmd("BufEnter", {
    group = vim.api.nvim_create_augroup("LuanphanWorktreeReplayFileType", { clear = true }),
    callback = function(args)
      if not vim.b[args.buf].luanphan_jumplist_replayed then return end
      vim.b[args.buf].luanphan_jumplist_replayed = nil
      pcall(vim.api.nvim_buf_call, args.buf, function()
        local win = vim.api.nvim_get_current_win()
        local pos = vim.api.nvim_win_get_buf(win) == args.buf and vim.api.nvim_win_get_cursor(win) or nil
        local name = vim.api.nvim_buf_get_name(args.buf)
        local pending = vim.g[PENDING_KEY]
        if pending and pending[name] then
          pending[name] = nil
          vim.g[PENDING_KEY] = pending
        end
        vim.api.nvim_exec_autocmds("BufReadPost", { buffer = args.buf, modeline = false })
        if vim.bo[args.buf].filetype == "" then
          vim.cmd("filetype detect")
        else
          vim.api.nvim_exec_autocmds("FileType", { buffer = args.buf, modeline = false })
        end
        if pos and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == args.buf then
          set_cursor(win, { line = pos[1], col = pos[2] })
        end
      end)
    end,
  })
end

local function is_editor(win)
  return require("luanphan.editor_window").is_editor(win)
end

-- A window for files: the current one, else one of this tab, else any.
local function editor_window()
  local wins = { vim.api.nvim_get_current_win() }
  vim.list_extend(wins, vim.api.nvim_tabpage_list_wins(0))
  vim.list_extend(wins, vim.api.nvim_list_wins())
  return vim.iter(wins):find(is_editor)
end

local function visible_file(folder)
  local wins = vim.list_extend({ vim.api.nvim_get_current_win() }, vim.api.nvim_list_wins())
  for _, win in ipairs(wins) do
    local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
    if is_editor(win) and file_in(name, folder) then return name end
  end
end

-- The cursor of a window showing the buffer, else where it was left; nil when it was never shown.
local function buffer_position(buf)
  local win = vim.fn.win_findbuf(buf)[1]
  local ok, position = true, nil
  if win then
    position = vim.api.nvim_win_get_cursor(win)
  else
    ok, position = pcall(vim.api.nvim_buf_get_mark, buf, '"')
  end
  return ok and position[1] > 0 and { line = position[1], col = position[2] } or nil
end

local function backward_jumps(folder)
  local win = editor_window()
  if not win then return nil end
  -- Asked inside the window: getjumplist(win) finds only windows of the current tab.
  local list, index = unpack(vim.api.nvim_win_call(win, function() return vim.fn.getjumplist() end))
  local jumps = {}
  for i = 1, math.min(index, #list) do
    local jump = list[i]
    local name = vim.api.nvim_buf_is_valid(jump.bufnr) and vim.api.nvim_buf_get_name(jump.bufnr) or ""
    if file_in(name, folder) then
      jumps[#jumps + 1] = { path = name, line = jump.lnum, col = jump.col }
    end
  end
  return jumps
end

function M.snapshot(folder)
  local files, positions, seen = {}, {}, {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    -- Listed, not loaded: files restored earlier stay unread until they are visited.
    if vim.bo[buf].buflisted and vim.bo[buf].buftype == "" and not seen[name] and file_in(name, folder) then
      seen[name] = true
      files[#files + 1] = name
      positions[name] = buffer_position(buf)
    end
  end

  local store = vim.g[M.store_key] or {}
  local previous = store[folder] or {}
  for path, position in pairs(previous.positions or {}) do
    if seen[path] then positions[path] = positions[path] or position end
  end
  store[folder] = {
    files = files,
    positions = positions,
    -- From the tree or a picker there is no visible file: keep the one of last time.
    active = visible_file(folder) or (seen[previous.active or ""] and previous.active or nil),
    jumps = backward_jumps(folder),
  }
  vim.g[M.store_key] = store
end

-- Lists the folder's files again and opens the active one. Returns how many files came back,
-- the path of the opened one, and a set of buffers freshly loaded by `:edit` (so their FileType
-- already ran once).
function M.restore(folder)
  local entry = (vim.g[M.store_key] or {})[folder] or {}
  local positions = entry.positions or {}
  local pending = vim.g[PENDING_KEY] or {}
  local restored, first = 0, nil
  for _, path in ipairs(entry.files or {}) do
    if file_in(path, folder) then
      first = first or path
      pending[path] = positions[path]
      if pcall(vim.cmd, "badd " .. vim.fn.fnameescape(path)) then restored = restored + 1 end
    end
  end
  vim.g[PENDING_KEY] = pending

  local target = entry.active and file_in(entry.active, folder) and entry.active or first
  local win = target and editor_window()
  if not win then return restored, nil, nil end
  local current_name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
  if file_in(current_name, folder) then
    return restored, current_name, nil
  end
  local existing = vim.fn.bufnr(target)
  local was_loaded = existing ~= -1 and vim.api.nvim_buf_is_loaded(existing)
  local ok = pcall(vim.api.nvim_win_call, win, function()
    vim.cmd("edit " .. vim.fn.fnameescape(target))
    -- A buffer that is still loaded is not read again, so its cursor is set here.
    if positions[target] then set_cursor(0, positions[target]) end
  end)
  if not ok then return restored, nil, nil end
  if positions[target] then
    pending = vim.g[PENDING_KEY]
    pending[target] = nil
    vim.g[PENDING_KEY] = pending
  end
  local opened_buf = vim.api.nvim_win_get_buf(win)
  return restored, target, (not was_loaded) and { [opened_buf] = true } or nil
end

-- Neovim cannot set a jumplist, so every saved place is visited again. All events are ignored
-- while replaying so hidden jump targets do not run read hooks, filetype setup, or LSP startup.
function M.restore_jumps(folder, active)
  -- Without going into the windows: entering the file tree's window makes it read its whole
  -- root again, the one being left.
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    pcall(vim.api.nvim_win_call, win, function() vim.cmd("clearjumps") end)
  end

  local entry = (vim.g[M.store_key] or {})[folder] or {}
  local jumps, win = entry.jumps or {}, editor_window()
  if #jumps == 0 or not active or not win then return end

  local previous_eventignore = vim.o.eventignore
  vim.o.eventignore = "all"
  pcall(vim.api.nvim_win_call, win, function()
    local visited, loaded_before = {}, {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      loaded_before[buf] = vim.api.nvim_buf_is_loaded(buf)
    end

    local scratch = vim.api.nvim_create_buf(false, true)
    vim.bo[scratch].bufhidden = "hide"
    vim.bo[scratch].swapfile = false

    for _, jump in ipairs(jumps) do
      if vim.fn.filereadable(jump.path) == 1
        and pcall(vim.cmd, "keepjumps hide edit " .. vim.fn.fnameescape(jump.path))
      then
        visited[vim.api.nvim_get_current_buf()] = true
        set_cursor(0, jump)
        -- Leaving the file is what adds the jump; reuse one scratch buffer across all jumps.
        pcall(vim.cmd, "hide buffer " .. scratch)
      end
    end

    pcall(vim.cmd, "keepjumps hide edit " .. vim.fn.fnameescape(active))
    local position = (entry.positions or {})[active]
    if position then set_cursor(0, position) end
    local active_buf = vim.api.nvim_get_current_buf()
    if scratch ~= active_buf and vim.api.nvim_buf_is_valid(scratch) then
      pcall(vim.api.nvim_buf_delete, scratch, { force = true })
    end
    for buf in pairs(visited) do
      if buf ~= active_buf and not loaded_before[buf] then vim.b[buf].luanphan_jumplist_replayed = true end
    end
  end)
  vim.o.eventignore = previous_eventignore
end

-- Takes the files of other folders out of the windows and deletes them. A file with unsaved
-- changes is only hidden, until its folder is selected again.
function M.drop_others(folder)
  local replacement
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
    if is_editor(win) and name ~= "" and not is_within(name, folder) then
      if not replacement then
        replacement = vim.api.nvim_create_buf(false, false)
        vim.bo[replacement].bufhidden = "wipe"
        vim.bo[replacement].swapfile = false
      end
      pcall(vim.api.nvim_win_set_buf, win, replacement)
    end
  end

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    -- Listed or loaded: files restored earlier may be listed only.
    if (vim.bo[buf].buflisted or vim.api.nvim_buf_is_loaded(buf)) and not vim.b[buf].luanphan_persist_term then
      local name, buftype = vim.api.nvim_buf_get_name(buf), vim.bo[buf].buftype
      if buftype == "terminal" and not vim.startswith(name, "term://" .. folder) then
        local job = vim.b[buf].terminal_job_id
        local running = type(job) == "number" and job > 0 and vim.fn.jobwait({ job }, 0)[1] == -1
        if not running then
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
      elseif buftype == "" and name ~= "" and not vim.bo[buf].modified and not is_within(name, folder) then
        pcall(vim.api.nvim_buf_delete, buf, { force = false })
      end
    end
  end
end

-- Fires FileType again for the loaded files of the folder, so new language servers attach.
-- Buffers in `skip` were just loaded by `:edit` and already ran FileType once.
function M.refire_filetype(skip)
  local folder = current_folder()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if (not skip or not skip[buf]) and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == ""
      and is_within(vim.api.nvim_buf_get_name(buf), folder) and not vim.b[buf].luanphan_jumplist_replayed
    then
      pcall(vim.api.nvim_buf_call, buf, function()
        vim.api.nvim_exec_autocmds("FileType", { buffer = buf })
      end)
    end
  end
end

return M
