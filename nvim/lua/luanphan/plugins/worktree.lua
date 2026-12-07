local LAST_CWD_KEY = "luanphan_workspace_last_cwd"

local api = nil

local function remember_cwd()
  local ok, cwd = pcall(vim.fn.getcwd)
  if ok and cwd and cwd ~= "" then
    vim.g[LAST_CWD_KEY] = cwd:gsub("/$", "")
  end
end

local function init()
  remember_cwd()
  vim.api.nvim_create_autocmd({ "VimEnter", "DirChanged" }, {
    group = vim.api.nvim_create_augroup("LuanphanWorktreeLastCwd", { clear = true }),
    callback = remember_cwd,
  })
end

local function setup()
  -- Pure telescope + git CLI; no external plugin.
  -- Requires are deferred into the function so module load doesn't touch
  -- telescope (which is loaded by the plugin manager).

  -- Per-cwd buffer state. In-memory only (vim.g key) so it survives the
  -- switch but not an nvim restart. Map shape:
  --   { [cwd] = {
  --       files     = { abs_paths… },
  --       positions = { [abs_path] = { line, col }, … },  -- per-file cursor
  --       active    = abs_path|nil,
  --       jumps     = { { path, line, col }, … },
  --     } }
  local BUFSTORE_KEY = "luanphan_workspace_buffers"
  local WS_CONTAINER = "local_workspaces"
  local agents = require("luanphan.agents.main")
  local terminal = require("luanphan.view_container.terminal")
  local recent_paths = require("luanphan.recent_paths")
  local views = require("luanphan.view_container")
  local compact_picker_opts = views.compact_picker_opts

  -- Transient map of "apply this cursor when the file is first BufReadPost'd
  -- in the current nvim session". Populated by `restore_buffers`, consumed
  -- by the autocmd below on first read. Keyed by absolute path.
  local PENDING_POS_KEY = "luanphan_workspace_pending_positions"

  vim.api.nvim_create_autocmd("BufReadPost", {
    group = vim.api.nvim_create_augroup("LuanphanWorktreeRestorePos", { clear = true }),
    callback = function(args)
      local pending = vim.g[PENDING_POS_KEY] or {}
      local name = vim.api.nvim_buf_get_name(args.buf)
      if name == "" then return end
      local pos = pending[name]
      if not pos then return end
      -- Find a window showing this buffer (BufReadPost runs in the buffer's
      -- context but not always in a window, e.g. for badd-loaded buffers).
      local win = nil
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(w) == args.buf then
          win = w; break
        end
      end
      if win then
        local lc = vim.api.nvim_buf_line_count(args.buf)
        local line = math.min(math.max(1, pos.line or 1), lc)
        pcall(vim.api.nvim_win_set_cursor, win, { line, pos.col or 0 })
      end
      pending[name] = nil
      vim.g[PENDING_POS_KEY] = pending
    end,
  })

  vim.api.nvim_create_autocmd("BufEnter", {
    group = vim.api.nvim_create_augroup("LuanphanWorktreeReplayFileType", { clear = true }),
    callback = function(args)
      if not vim.b[args.buf].luanphan_jumplist_replayed then return end
      vim.b[args.buf].luanphan_jumplist_replayed = nil
      pcall(vim.api.nvim_buf_call, args.buf, function()
        vim.api.nvim_exec_autocmds("FileType", { buffer = args.buf, modeline = false })
      end)
    end,
  })

  local function path_is_in_dir(path, dir)
    if path == dir then return true end
    if dir:sub(-1) == "/" then
      return vim.startswith(path, dir)
    end
    return vim.startswith(path, dir .. "/")
  end

  -- Currently-focused file (or any visible file window) at snapshot time, so
  -- we can re-open it in an editor window when the user comes back.
  local function find_active_file(cwd)
    local cur = vim.api.nvim_get_current_buf()
    if vim.bo[cur].buftype == "" then
      local name = vim.api.nvim_buf_get_name(cur)
      if name ~= "" and vim.fn.filereadable(name) == 1 and path_is_in_dir(name, cwd) then
        return name
      end
    end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].buftype == "" and vim.bo[buf].filetype ~= "NvimTree" then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and vim.fn.filereadable(name) == 1 and path_is_in_dir(name, cwd) then
          return name
        end
      end
    end
    return nil
  end

  -- Best-effort cursor position for a buffer:
  --   1. If a window currently shows it → live cursor
  --   2. Else if the `"` mark exists (buf was visited earlier this session)
  --      → that mark
  --   3. Else nil (no info; restore will land at line 1)
  local function buffer_cursor(buf)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(win) == buf then
        local cur = vim.api.nvim_win_get_cursor(win)
        return { line = cur[1], col = cur[2] }
      end
    end
    local ok, mark = pcall(vim.api.nvim_buf_get_mark, buf, '"')
    if ok and mark and mark[1] and mark[1] > 0 then
      return { line = mark[1], col = mark[2] or 0 }
    end
    return nil
  end

  local function snapshot_buffers(cwd)
    -- Use `buflisted` (not `nvim_buf_is_loaded`) so that files re-added by a
    -- previous restore — which `:badd`s into the listed-but-unloaded state —
    -- still survive the round-trip.
    local files = {}
    local positions = {}
    local seen = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.bo[buf].buflisted and vim.bo[buf].buftype == "" then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= ""
          and vim.fn.filereadable(name) == 1
          and path_is_in_dir(name, cwd)
          and not seen[name]
        then
          seen[name] = true
          files[#files + 1] = name
          local pos = buffer_cursor(buf)
          if pos then positions[name] = pos end
        end
      end
    end

    local store = vim.g[BUFSTORE_KEY] or {}
    local prev = store[cwd]
    local prev_active = type(prev) == "table" and prev.active or nil
    local prev_positions = type(prev) == "table" and prev.positions or nil

    -- Prefer the currently-focused file. If the user happened to be on a
    -- [No Name] / tree / picker buffer when switching worktrees, fall back
    -- to whatever was active last time (if it's still in the files list).
    local active = find_active_file(cwd)
    if not active and prev_active and seen[prev_active] then
      active = prev_active
    end

    -- Carry over positions for files we couldn't read live cursors for
    -- (typically because they were already unloaded and didn't have a `"`
    -- mark either) — keeps the cursor memory across switches even when the
    -- buffer never got opened in this session.
    if prev_positions then
      for path, pos in pairs(prev_positions) do
        if seen[path] and positions[path] == nil then
          positions[path] = pos
        end
      end
    end

    store[cwd] = { files = files, positions = positions, active = active }
    vim.g[BUFSTORE_KEY] = store
  end

  -- Find an editor window (real file buftype, not NvimTree, not a terminal)
  -- so we have a place to `:edit` the restored active file without hijacking
  -- the tree pane. Returns nil if there is no editor window left.
  local function find_editor_window()
    local function is_editor(win)
      local buf = vim.api.nvim_win_get_buf(win)
      local bt = vim.bo[buf].buftype
      local ft = vim.bo[buf].filetype
      return bt == "" and ft ~= "NvimTree"
    end

    local current = vim.api.nvim_get_current_win()
    if is_editor(current) then
      return current
    end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if is_editor(win) then
        return win
      end
    end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if is_editor(win) then
        return win
      end
    end
    return nil
  end

  local function jump_path(jump)
    if jump.bufnr and jump.bufnr > 0 and vim.api.nvim_buf_is_valid(jump.bufnr) then
      local name = vim.api.nvim_buf_get_name(jump.bufnr)
      if name ~= "" then
        return name
      end
    end
    if type(jump.filename) == "string" and jump.filename ~= "" then
      return vim.fn.fnamemodify(jump.filename, ":p")
    end
    return nil
  end

  local function snapshot_jumplist(cwd)
    local win = find_editor_window()
    if not win then return end

    local ok, result = pcall(vim.api.nvim_win_call, win, function()
      return vim.fn.getjumplist()
    end)
    if not ok or type(result) ~= "table" then return end

    local list = result[1] or {}
    local index = math.min(result[2] or #list, #list)
    local jumps = {}
    for i = 1, index do
      local jump = list[i]
      local path = jump_path(jump)
      if path and vim.fn.filereadable(path) == 1 then
        local normalized = vim.fn.fnamemodify(path, ":p"):gsub("/$", "")
        local root = vim.fn.fnamemodify(cwd, ":p"):gsub("/$", "")
        if normalized == root or vim.startswith(normalized, root .. "/") then
          jumps[#jumps + 1] = {
            path = normalized,
            line = jump.lnum or 1,
            col = jump.col or 0,
          }
        end
      end
    end

    local store = vim.g[BUFSTORE_KEY] or {}
    store[cwd] = type(store[cwd]) == "table" and store[cwd] or {}
    store[cwd].jumps = jumps
    vim.g[BUFSTORE_KEY] = store
  end

  -- Visible agent float for the current cwd. Toggleterm splits also set
  -- `luanphan_persist_term`, so only floating windows qualify here.
  local function find_agent_float()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local cfg = vim.api.nvim_win_get_config(win)
      if cfg.relative and cfg.relative ~= "" then
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.b[buf].luanphan_persist_term and not vim.b[buf].luanphan_toggleterm
          and not vim.b[buf].luanphan_floating_terminal then
          return win
        end
      end
    end
    return nil
  end

  local function find_tree_window()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == "NvimTree" then
        return win
      end
    end
    return nil
  end

  local function tab_has_diffview(tabid)
    for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(tabid)) do
      local bufname = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(winid))
      if bufname:match("^diffview://") then
        return true
      end
    end
    return false
  end

  local function close_diffview_tabs(agent_windows)
    local original = vim.api.nvim_get_current_tabpage()
    local tabs = {}
    local fallback
    for _, tabid in ipairs(vim.api.nvim_list_tabpages()) do
      if tab_has_diffview(tabid) then
        tabs[#tabs + 1] = tabid
      else
        fallback = fallback or tabid
      end
    end

    for _, tabid in ipairs(tabs) do
      if vim.api.nvim_tabpage_is_valid(tabid) then
        if agent_windows and vim.api.nvim_win_get_tabpage(agent_windows[1]) == tabid then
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
        local tabnr = vim.api.nvim_tabpage_get_number(tabid)
        pcall(vim.api.nvim_set_current_tabpage, tabid)
        pcall(vim.cmd, "DiffviewClose")
        if vim.api.nvim_tabpage_is_valid(tabid) then
          pcall(vim.cmd, "tabclose! " .. tabnr)
        end
      end
    end

    if vim.api.nvim_tabpage_is_valid(original) then
      pcall(vim.api.nvim_set_current_tabpage, original)
    end
  end

  local function safe_getcwd()
    local ok, cwd = pcall(vim.fn.getcwd)
    if ok and cwd and cwd ~= "" then
      cwd = cwd:gsub("/$", "")
      vim.g[LAST_CWD_KEY] = cwd
      return cwd
    end
    local last = vim.g[LAST_CWD_KEY]
    if type(last) == "string" and last ~= "" then
      return last:gsub("/$", "")
    end
    return ""
  end

  local function dir_exists(path)
    if path == "" then
      return false
    end
    local stat = (vim.uv or vim.loop).fs_stat(path)
    return stat and stat.type == "directory" or false
  end

  local function git_repo_exists(path)
    if not dir_exists(path) then
      return false
    end
    return vim.fn.isdirectory(path .. "/.git") == 1 or vim.fn.filereadable(path .. "/.git") == 1
  end

  local function git_root(path)
    local lines = vim.fn.systemlist({ "git", "-C", path, "rev-parse", "--show-toplevel" })
    if vim.v.shell_error ~= 0 or not lines or not lines[1] or lines[1] == "" then
      return nil
    end
    return lines[1]:gsub("/$", "")
  end

  local function infer_master_worktree_from_workspace_path(path)
    local pattern = "^(.-)/" .. WS_CONTAINER .. "/([^/]+)/([^/]+)(/.*)$"
    local root, _, repo = path:match(pattern)
    if not root then
      root, _, repo = path:match("^(.-)/" .. WS_CONTAINER .. "/([^/]+)/([^/]+)$")
    end
    if not root or not repo then
      return nil
    end

    local source = root .. "/" .. repo
    if not git_repo_exists(source) then
      return nil
    end

    return source
  end

  local function workspace_path_from_buffers()
    local bufs = { vim.api.nvim_get_current_buf() }
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      bufs[#bufs + 1] = buf
    end
    for _, buf in ipairs(bufs) do
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and name:find("/" .. WS_CONTAINER .. "/", 1, true) then
        return vim.fn.fnamemodify(name, ":h"):gsub("/$", "")
      end
    end
    return ""
  end

  local function nearest_existing_parent(path)
    local p = path:gsub("/+$", "")
    while p ~= "" and p ~= "/" do
      p = vim.fn.fnamemodify(p, ":h")
      if dir_exists(p) then
        return p
      end
    end
    return dir_exists("/") and "/" or nil
  end

  local switch_to

  local function rescue_deleted_cwd()
    local cwd = safe_getcwd()
    if cwd == "" then
      cwd = workspace_path_from_buffers()
    end
    if cwd == "" or dir_exists(cwd) then
      return false
    end

    local master = infer_master_worktree_from_workspace_path(cwd)
    if master then
      vim.notify("Current worktree was removed; switching to master worktree: " .. master, vim.log.levels.WARN)
      switch_to(master)
      return true
    end

    local parent = nearest_existing_parent(cwd)
    if parent then
      vim.notify("Current cwd was removed; cd to nearest existing parent: " .. parent, vim.log.levels.WARN)
      pcall(vim.cmd, "cd " .. vim.fn.fnameescape(parent))
    end
    return false
  end

  local function clear_all_jumplists()
    local original_tab = vim.api.nvim_get_current_tabpage()
    local original_win = vim.api.nvim_get_current_win()

    for _, tabid in ipairs(vim.api.nvim_list_tabpages()) do
      if vim.api.nvim_tabpage_is_valid(tabid) then
        pcall(vim.api.nvim_set_current_tabpage, tabid)
        for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(tabid)) do
          if vim.api.nvim_win_is_valid(winid) then
            pcall(vim.api.nvim_set_current_win, winid)
            pcall(vim.cmd, "clearjumps")
          end
        end
      end
    end

    if vim.api.nvim_tabpage_is_valid(original_tab) then
      pcall(vim.api.nvim_set_current_tabpage, original_tab)
    end
    if vim.api.nvim_win_is_valid(original_win) then
      pcall(vim.api.nvim_set_current_win, original_win)
    end
  end

  local function restore_jumplist(cwd, active_path)
    clear_all_jumplists()

    local store = vim.g[BUFSTORE_KEY] or {}
    local entry = store[cwd]
    local jumps = type(entry) == "table" and entry.jumps or nil
    if not jumps or #jumps == 0 or not active_path then return end

    local win = find_editor_window()
    if not win then return end
    local active_pos = type(entry.positions) == "table" and entry.positions[active_path] or nil

    -- Native jump reconstruction must visit each file without initializing it.
    local previous_eventignore = vim.o.eventignore
    local ignored_events = vim.split(previous_eventignore, ",", { trimempty = true })
    local ignored = {}
    for _, event in ipairs(ignored_events) do
      ignored[event] = true
    end
    for _, event in ipairs({ "BufEnter", "BufWinEnter", "FileType" }) do
      if not ignored[event] then
        ignored_events[#ignored_events + 1] = event
      end
    end
    vim.o.eventignore = table.concat(ignored_events, ",")

    pcall(vim.api.nvim_win_call, win, function()
      local scratch_buffers = {}
      local replay_buffers = {}
      local loaded_before = {}
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) then
          loaded_before[buf] = true
        end
      end

      for _, jump in ipairs(jumps) do
        if vim.fn.filereadable(jump.path) == 1
          and pcall(vim.cmd, "keepjumps hide edit " .. vim.fn.fnameescape(jump.path))
        then
          replay_buffers[vim.api.nvim_get_current_buf()] = true
          local line = math.min(math.max(1, jump.line or 1), vim.api.nvim_buf_line_count(0))
          pcall(vim.api.nvim_win_set_cursor, 0, { line, jump.col or 0 })
          if pcall(vim.cmd, "hide enew") then
            scratch_buffers[#scratch_buffers + 1] = vim.api.nvim_get_current_buf()
          end
        end
      end

      pcall(vim.cmd, "keepjumps hide edit " .. vim.fn.fnameescape(active_path))
      if active_pos then
        local line = math.min(math.max(1, active_pos.line or 1), vim.api.nvim_buf_line_count(0))
        pcall(vim.api.nvim_win_set_cursor, 0, { line, active_pos.col or 0 })
      end
      local active_buf = vim.api.nvim_get_current_buf()
      for _, buf in ipairs(scratch_buffers) do
        if vim.api.nvim_buf_is_valid(buf) and buf ~= active_buf then
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
      end
      for buf in pairs(replay_buffers) do
        if buf ~= active_buf and not loaded_before[buf] and vim.api.nvim_buf_is_valid(buf) then
          vim.b[buf].luanphan_jumplist_replayed = true
        end
      end
    end)
    vim.o.eventignore = previous_eventignore
  end

  local function close_toggleterm_windows()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) then
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.b[buf].luanphan_toggleterm or vim.b[buf].toggle_number then
          pcall(vim.api.nvim_win_close, win, false)
        end
      end
    end
  end

  -- Keep unsaved foreign buffers loaded, but never leave one visible after
  -- changing repositories. Unmodified buffers are deleted by the cleanup
  -- pass below; modified buffers remain hidden until their repository is
  -- selected again.
  local function detach_foreign_file_windows(cwd)
    local replacement = nil
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) then
        local buf = vim.api.nvim_win_get_buf(win)
        local name = vim.api.nvim_buf_get_name(buf)
        if vim.bo[buf].buftype == ""
          and vim.bo[buf].filetype ~= "NvimTree"
          and name ~= ""
          and not path_is_in_dir(name, cwd)
        then
          if not replacement then
            replacement = vim.api.nvim_create_buf(false, false)
            vim.bo[replacement].bufhidden = "wipe"
            vim.bo[replacement].swapfile = false
          end
          pcall(vim.api.nvim_win_set_buf, win, replacement)
        end
      end
    end
  end

  -- Focus priority after a switch:
  --   1. visible agent float
  --   2. window showing the file we just re-opened
  --   3. nvim-tree
  -- If none match, focus stays wherever the last step left it.
  local function focus_after_switch(reopened_path)
    local agent = find_agent_float()
    if agent then
      pcall(vim.api.nvim_set_current_win, agent)
      vim.defer_fn(function()
        if vim.api.nvim_get_current_win() == agent and vim.bo.buftype == "terminal" then
          vim.cmd("startinsert")
        end
      end, 10)
      return
    end
    if reopened_path then
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.api.nvim_buf_get_name(buf) == reopened_path then
          pcall(vim.api.nvim_set_current_win, win)
          return
        end
      end
    end
    local tree = find_tree_window()
    if tree then
      pcall(vim.api.nvim_set_current_win, tree)
    end
  end

  local function restore_buffers(cwd)
    local store = vim.g[BUFSTORE_KEY] or {}
    local entry = store[cwd]
    if type(entry) ~= "table" or type(entry.files) ~= "table" or #entry.files == 0 then return 0, nil end
    local files, active, positions = entry.files, entry.active, entry.positions

    local restored = 0
    for _, path in ipairs(files) do
      if vim.fn.filereadable(path) == 1 and path_is_in_dir(path, cwd) then
        if pcall(vim.cmd, "badd " .. vim.fn.fnameescape(path)) then
          restored = restored + 1
        end
      end
    end

    -- Stage the per-file cursors into the pending map; the BufReadPost
    -- autocmd above applies them when each file is first read into memory
    -- (which happens lazily when the user actually navigates to it).
    if positions then
      local pending = vim.g[PENDING_POS_KEY] or {}
      for path, pos in pairs(positions) do
        if vim.fn.filereadable(path) == 1 and path_is_in_dir(path, cwd) then
          pending[path] = pos
        end
      end
      vim.g[PENDING_POS_KEY] = pending
    end

    -- Pick what to re-open: prefer the saved `active`, but fall back to the
    -- first file in the saved list if `active` is missing or unreadable.
    local target_file = nil
    if active and vim.fn.filereadable(active) == 1 and path_is_in_dir(active, cwd) then
      target_file = active
    else
      for _, path in ipairs(files) do
        if vim.fn.filereadable(path) == 1 and path_is_in_dir(path, cwd) then
          target_file = path
          break
        end
      end
    end

    local opened_active = false
    if target_file then
      local target_win = find_editor_window()
      if target_win then
        pcall(vim.api.nvim_set_current_win, target_win)
        if pcall(vim.cmd, "edit " .. vim.fn.fnameescape(target_file)) then
          opened_active = true
          -- Apply the saved cursor for the active file directly. The
          -- BufReadPost autocmd may have already done this if it fired
          -- during :edit, but applying again here is idempotent and
          -- handles the case where :edit reuses an already-loaded buffer
          -- (no BufReadPost). Clamp to current line count so a stale
          -- saved line past EOF doesn't error.
          local pos = positions and positions[target_file]
          if pos then
            local lc = vim.api.nvim_buf_line_count(0)
            local line = math.min(math.max(1, pos.line or 1), lc)
            pcall(vim.api.nvim_win_set_cursor, 0, { line, pos.col or 0 })
            -- Drain from the pending map so it doesn't fire later.
            local pending = vim.g[PENDING_POS_KEY] or {}
            pending[target_file] = nil
            vim.g[PENDING_POS_KEY] = pending
          end
        end
      end
    end

    return restored, opened_active and target_file or nil
  end

  -- Re-trigger FileType on loaded buffers in the new cwd so enabled LSP
  -- configs attach fresh clients.
  local function refire_filetype_all()
    local cwd = safe_getcwd()
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" then
        local name = vim.api.nvim_buf_get_name(buf)
        if name ~= "" and path_is_in_dir(name, cwd) and not vim.b[buf].luanphan_jumplist_replayed then
          pcall(vim.api.nvim_buf_call, buf, function()
            vim.api.nvim_exec_autocmds("FileType", { buffer = buf })
          end)
        end
      end
    end
  end

  local function list_worktrees()
    local handle = io.popen("git worktree list --porcelain 2>/dev/null")
    if not handle then return {} end
    local out = handle:read("*a") or ""
    handle:close()

    local trees = {}
    local cur = {}
    for _, line in ipairs(vim.split(out, "\n")) do
      if line == "" then
        if cur.path then
          table.insert(trees, cur)
          cur = {}
        end
      elseif line:match("^worktree ") then
        cur.path = line:sub(10)
      elseif line:match("^HEAD ") then
        cur.head = line:sub(6, 12)
      elseif line:match("^branch ") then
        cur.branch = line:sub(8):gsub("^refs/heads/", "")
      elseif line == "detached" then
        cur.detached = true
      end
    end
    if cur.path then table.insert(trees, cur) end
    return recent_paths.sort(trees, function(tree)
      return tree.path
    end)
  end

  -- The machine a workspace picker lists and acts on: this one, or the host shown in the
  -- host-bound panels (see host_site). Every listing below takes one and defaults to this machine.
  local here = {
    cwd = function() return safe_getcwd() end,
    dir_exists = function(path) return dir_exists(path) end,
    git_repo_exists = function(path) return git_repo_exists(path) end,
    git_root = function(path) return git_root(path) end,
    -- Entries of a folder as { name, path, repo, dir }, or nil when it cannot be read.
    entries = function(path)
      local uv = vim.uv or vim.loop
      local handle = uv.fs_scandir(path)
      if not handle then return nil end
      local entries = {}
      while true do
        local name = uv.fs_scandir_next(handle)
        if not name then break end
        local child = path .. "/" .. name
        local repo = git_repo_exists(child)
        entries[#entries + 1] = { name = name, path = child, repo = repo, dir = repo or dir_exists(child) }
      end
      return entries
    end,
    sort = function(items, path_of, fallback) return recent_paths.sort(items, path_of, fallback) end,
    switch_targets = function(items, path_of, current, fallback)
      return recent_paths.switch_targets(items, path_of, current, fallback)
    end,
    touch = function(path) recent_paths.touch(path) end,
  }

  local function list_repos_in_dir(parent, include_nested, site)
    site = site or here
    local repos = {}
    for _, entry in ipairs(site.entries(parent, include_nested and 2 or 1) or {}) do
      if entry.repo then
        repos[#repos + 1] = { name = entry.name, path = entry.path }
      elseif include_nested and entry.name ~= WS_CONTAINER and entry.name:sub(1, 1) ~= "." and entry.dir then
        for _, nested in ipairs(site.entries(entry.path, 1) or {}) do
          if nested.repo then
            repos[#repos + 1] = {
              name = entry.name .. "/" .. nested.name,
              path = nested.path,
            }
          end
        end
      end
    end
    return site.sort(repos, function(repo)
      return repo.path
    end, function(a, b)
      return a.name < b.name
    end)
  end

  local function normalize_directory(path)
    local normalized = vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
    if normalized ~= "/" then
      normalized = normalized:gsub("/+$", "")
    end
    return normalized
  end

  -- Folder lookups go through a host's files (see host_container.files), so the folder picker
  -- browses this machine or a connected host with the same code.
  local local_files = require("luanphan.host_container").files(nil)

  local function list_folder_entries(path, fs)
    fs = fs or local_files
    local current = fs.normalize(path)
    local names = fs.children(current)
    if not names then
      return {}
    end

    local entries = {
      { name = ".", path = current, current = true },
    }
    local children = {}
    for _, name in ipairs(names) do
      children[#children + 1] = { name = name .. "/", path = current .. (current == "/" and "" or "/") .. name, child = true }
    end
    table.sort(children, function(a, b)
      return a.name < b.name
    end)
    vim.list_extend(entries, children)
    return entries
  end

  local function folder_path_context(input, base, fs)
    fs = fs or local_files
    input = vim.trim(input or "")
    local explicit = input:sub(1, 1) == "/" or input:sub(1, 1) == "~" or input:sub(1, 1) == "."
    if not explicit then
      return nil, false, nil, nil
    end

    local expanded = fs.expand(input)
    local path = expanded:sub(1, 1) == "/" and expanded or (base .. "/" .. expanded)
    path = fs.normalize(path)
    local resolved = fs.is_dir(path) and path or nil
    local browse_path = path
    while not fs.is_dir(browse_path) do
      local parent = vim.fn.fnamemodify(browse_path, ":h")
      if parent == browse_path then
        browse_path = base
        break
      end
      browse_path = parent
    end
    return resolved, true, path, fs.normalize(browse_path)
  end

  local function resolve_folder_input(input, base, fs)
    local resolved, explicit = folder_path_context(input, base, fs)
    return resolved, explicit
  end

  -- target: { fs, recents(current) } of the machine being browsed; this machine without one.
  local function folder_picker_entries(current, prompt, target)
    local fs = target and target.fs or local_files
    local resolved, path_input, search_prompt, path_browse = folder_path_context(prompt, current, fs)
    local browse_path = path_input and path_browse or current
    local browser = list_folder_entries(browse_path, fs)
    local entries = {}
    local seen = {}

    local function append(entry)
      if entry.path then
        local path = fs.normalize(entry.path)
        if seen[path] then
          return
        end
        seen[path] = true
        entry.path = path
      end
      entry.order = #entries + 1
      entries[#entries + 1] = entry
    end

    if resolved then
      append({
        name = ".",
        path = resolved,
        current = true,
        exact = true,
        path_prompt = prompt,
        display = prompt,
        ordinal = resolved,
        group_order = 0,
        search_prompt = search_prompt,
      })
    end

    local recents = {}
    local recent_name_width = 0
    local recent_entries = target and target.recents(current) or recent_paths.switch_targets(recent_paths.entries(), function(path)
      return path
    end, current)
    for _, path in ipairs(recent_entries) do
      path = fs.normalize(path)
      -- A remote recent folder is not checked: that would be one round trip each.
      if (fs.host or fs.is_dir(path)) and not seen[path] then
        local name = vim.fn.fnamemodify(path, ":t")
        recent_name_width = math.max(recent_name_width, vim.fn.strdisplaywidth(name))
        recents[#recents + 1] = { name = name, path = path }
      end
    end
    if #recents > 0 then
      append({ header = true, display = "[recent folders]", ordinal = "recent folders", group_order = 1 })
      for _, recent in ipairs(recents) do
        local padding = string.rep(" ", recent_name_width - vim.fn.strdisplaywidth(recent.name))
        append({
          name = recent.name,
          path = recent.path,
          recent = true,
          display = "  " .. recent.name .. padding .. "  |  " .. recent.path,
          ordinal = recent.path .. " " .. recent.name,
          group_order = 1,
          search_prompt = path_input and search_prompt or nil,
        })
      end
    end

    append({
      header = true,
      display = "[folders]  " .. browse_path,
      ordinal = "folders " .. browse_path,
      group_order = 2,
    })
    for _, entry in ipairs(browser) do
      if not (resolved and entry.current) then
        append(vim.tbl_extend("force", entry, {
          display = "  " .. (entry.current and (".  " .. entry.path) or entry.name),
          ordinal = entry.path .. " " .. entry.name,
          group_order = 2,
          path_input = path_input,
          search_prompt = path_input and search_prompt or nil,
        }))
      end
    end
    return entries
  end

  local function make_folder_sorter(base_sorter, sorters)
    return sorters.Sorter:new({
      scoring_function = function(_, prompt, line, entry)
        local value = entry.value
        if value.exact and value.path_prompt == prompt then
          return 0
        end
        if value.header then
          return prompt == "" and value.group_order * 10 or -1
        end

        local score = base_sorter:scoring_function(value.search_prompt or prompt, line, entry)
        if not score or score < 0 then
          return -1
        end
        return value.group_order * 10 + score + value.order / 10000
      end,
      highlighter = function(_, prompt, display)
        return base_sorter:highlighter(prompt, display)
      end,
    })
  end

  local function list_sibling_repos(site)
    site = site or here
    local root = site.git_root(site.cwd())
    if not root then
      return {}, nil
    end

    local parent = vim.fn.fnamemodify(root, ":h")
    local repos = list_repos_in_dir(parent, false, site)
    return repos, root
  end

  local function project_branch(path)
    local lines = vim.fn.systemlist({ "git", "-C", path, "rev-parse", "--abbrev-ref", "HEAD" })
    if vim.v.shell_error ~= 0 or not lines or not lines[1] or lines[1] == "" then
      return "HEAD"
    end
    return lines[1]
  end

  here.branch = project_branch

  local workstation_root

  local function list_all_project_repos(site)
    site = site or here
    local siblings, current_root = list_sibling_repos(site)
    local marker = "/" .. WS_CONTAINER .. "/"
    local cwd = site.cwd()
    local marker_path = current_root or cwd
    local marker_start = marker_path:find(marker, 1, true)
    local repos = {}
    local seen = {}

    local function append(candidates, scope)
      for _, repo in ipairs(candidates) do
        if not seen[repo.path] then
          seen[repo.path] = true
          repos[#repos + 1] = {
            name = repo.name,
            path = repo.path,
            branch = site.branch(repo.path),
            scope = scope,
          }
        end
      end
    end

    if marker_start then
      local workstation = marker_path:sub(1, marker_start - 1)
      local workspace_name = marker_path:sub(marker_start + #marker):match("^([^/]+)")
      if not workspace_name then
        return {}, nil
      end
      local workspace = workstation .. marker .. workspace_name
      append(list_repos_in_dir(workspace, true, site), "workspace")
      append(list_repos_in_dir(workstation, true, site), "root")
      return repos, current_root or workspace
    end

    local workstation = workstation_root(site)
    if workstation then
      append(list_repos_in_dir(workstation, true, site), "root")
      return repos, current_root or workstation
    end

    if current_root then
      append(siblings, "root")
      return repos, current_root
    end

    append(list_repos_in_dir(cwd, true, site), "root")
    return repos, #repos > 0 and cwd or nil
  end

  workstation_root = function(site)
    site = site or here
    local cwd = site.cwd()
    if cwd == "" then
      return nil
    end

    local marker = "/" .. WS_CONTAINER .. "/"
    local marker_start = cwd:find(marker, 1, true)
    if marker_start then
      return cwd:sub(1, marker_start - 1)
    end

    if site.dir_exists(cwd .. "/" .. WS_CONTAINER) then
      return cwd
    end

    local git_top = site.git_root(cwd)
    local root = git_top or cwd
    marker_start = root:find(marker, 1, true)
    if marker_start then
      return root:sub(1, marker_start - 1)
    end

    local candidate = root
    while candidate and candidate ~= "" do
      if site.dir_exists(candidate .. "/" .. WS_CONTAINER) then
        return candidate
      end
      local parent = vim.fn.fnamemodify(candidate, ":h")
      if parent == candidate then break end
      candidate = parent
    end
    return git_top and vim.fn.fnamemodify(root, ":h") or nil
  end

  local function list_workspace_directories(site)
    site = site or here
    local root = workstation_root(site)
    if not root then
      return {}, nil
    end

    local container = root .. "/" .. WS_CONTAINER
    local entries = site.entries(container, 3)
    if not entries then
      return {}, root
    end

    local workspaces = {}
    for _, entry in ipairs(entries) do
      if entry.dir then
        local repos = list_repos_in_dir(entry.path, true, site)
        workspaces[#workspaces + 1] = {
          name = entry.name,
          path = entry.path,
          repos = repos,
          empty = #repos == 0,
        }
      end
    end
    site.sort(workspaces, function(workspace)
      return workspace.path
    end, function(a, b)
      return a.name < b.name
    end)
    return workspaces, root
  end

  local function list_workspace_destinations(site)
    local workspaces, root = list_workspace_directories(site)
    if not root then
      return {}, nil
    end

    local destinations = {
      {
        name = "root",
        path = root,
        root = true,
        empty = false,
      },
    }
    vim.list_extend(destinations, workspaces)
    return destinations, root
  end

  local function workspace_root_for_path(path)
    if not path or path == "" then
      return nil
    end
    local marker = "/" .. WS_CONTAINER .. "/"
    local marker_start = path:find(marker, 1, true)
    if not marker_start then
      return nil
    end
    local workspace_name = path:sub(marker_start + #marker):match("^([^/]+)")
    if not workspace_name then
      return nil
    end
    return path:sub(1, marker_start - 1) .. marker .. workspace_name
  end

  local function list_addable_repositories(site)
    site = site or here
    local current = site.cwd()
    local workspace = workspace_root_for_path(site.git_root(current) or current)
    local root = workstation_root(site)
    if not workspace or not root then
      return {}, nil
    end

    local present = {}
    for _, repo in ipairs(list_repos_in_dir(workspace, true, site)) do
      present[repo.name] = true
    end

    local candidates = {}
    for _, repo in ipairs(list_repos_in_dir(root, true, site)) do
      if not present[repo.name] then
        candidates[#candidates + 1] = {
          name = repo.name,
          path = repo.path,
          branch = site.branch(repo.path),
        }
      end
    end
    return candidates, workspace
  end

  local function list_removable_repositories(site)
    site = site or here
    local current = site.cwd()
    local workspace = workspace_root_for_path(site.git_root(current) or current)
    if not workspace then
      return {}, nil
    end

    local repositories = list_repos_in_dir(workspace, true, site)
    for _, repo in ipairs(repositories) do
      repo.branch = site.branch(repo.path)
    end
    return repositories, workspace
  end

  local function group_project_entries(repos, current_root, site)
    site = site or here
    local name_width = 0
    for _, repo in ipairs(repos) do
      name_width = math.max(name_width, #repo.name)
    end

    local candidates = vim.deepcopy(repos)
    local workspace_root = workspace_root_for_path(current_root)
    if workspace_root then
      candidates[#candidates + 1] = {
        name = ".",
        path = workspace_root,
        scope = "workspace",
        workspace_root = true,
      }
    end
    candidates = site.switch_targets(candidates, function(repo)
      return repo.path
    end, current_root, function(a, b)
      if a.scope ~= b.scope then
        return a.scope == "workspace"
      end
      if a.workspace_root ~= b.workspace_root then
        return a.workspace_root == true
      end
      return a.name < b.name
    end)

    local grouped = {}
    for _, repo in ipairs(candidates) do
      if not grouped[repo.scope] then
        grouped[repo.scope] = {}
      end
      grouped[repo.scope][#grouped[repo.scope] + 1] = repo
    end

    local scope_order = {}
    for _, scope in ipairs({ "workspace", "root" }) do
      if grouped[scope] then
        scope_order[#scope_order + 1] = scope
      end
    end

    local entries = {}
    for group_order, scope in ipairs(scope_order) do
      entries[#entries + 1] = {
        header = true,
        scope = scope,
        display = "[" .. scope .. "]",
        ordinal = scope,
        order = #entries + 1,
        group_order = group_order,
      }
      for _, repo in ipairs(grouped[scope]) do
        local marker = repo.path == current_root and "* " or "  "
        local display = marker .. "."
        if not repo.workspace_root then
          display = string.format("%s%-" .. name_width .. "s [%s]", marker, repo.name, repo.branch)
        end
        entries[#entries + 1] = vim.tbl_extend("force", repo, {
          display = display,
          ordinal = repo.name,
          order = #entries + 1,
          group_order = group_order,
        })
      end
    end
    return entries
  end

  local function make_project_sorter(base_sorter, sorters)
    return sorters.Sorter:new({
      scoring_function = function(_, prompt, line, entry)
        local value = entry.value
        local group_offset = ((value.group_order or 1) - 1) * 10
        if value.header then
          return group_offset
        end

        local score = base_sorter:scoring_function(prompt, line, entry)
        if not score or score < 0 then
          return -1
        end
        if prompt == "" then
          return group_offset + 1 + value.order / 10000
        end
        return group_offset + 1 + score + value.order / 10000
      end,
      highlighter = function(_, prompt, display)
        return base_sorter:highlighter(prompt, display)
      end,
    })
  end

  local function move_project_selection(picker, delta)
    local count = picker.manager and picker.manager:num_results() or 0
    for _ = 1, count do
      picker:move_selection(delta)
      local selection = picker:get_selection()
      if not selection or not selection.value or not selection.value.header then
        return
      end
    end
  end

  local function checkout_folder(cwd)
    return vim.fs.root(vim.uv.fs_realpath(cwd) or cwd, ".git")
  end

  local function agent_workspace(cwd)
    return workspace_root_for_path(cwd) or checkout_folder(cwd) or cwd
  end

  local function list_agent_sessions(include_saved)
    return agents.instances(include_saved)
  end

  switch_to = function(path, kind, visit_path, agent_windows)
    if vim.fn.isdirectory(path) == 0 then
      vim.notify("worktree path not found: " .. path, vim.log.levels.ERROR)
      return false
    end

    -- 1. Snapshot the OLD cwd's open file list before we touch anything else.
    --    Lets us restore the same buffer list when the user returns later.
    local old_cwd = safe_getcwd()
    if old_cwd ~= "" then
      snapshot_buffers(old_cwd)
      snapshot_jumplist(old_cwd)
      -- Folder history only needs the checkout directory. Worktrees use a .git file here.
      local folder = agent_windows and checkout_folder(old_cwd)
      recent_paths.touch(folder or git_root(old_cwd) or workspace_root_for_path(old_cwd) or old_cwd)
    end

    if not agent_windows then
      for _, panel in ipairs(require("luanphan.agents.panel").all()) do panel.hide() end
    end

    -- 2a. Close nvim-tree first if it's open. The tree pane has its own
    --     buffer-list / cwd-tracking quirks (auto-attach, change_root timing,
    --     window-pick fallback) that have repeatedly interfered with the
    --     cleanup+restore steps below. Easier to take it out of the loop
    --     entirely and pop it back open at the end with the new cwd.
    local ok_tree, tree_api = pcall(require, "nvim-tree.api")
    local tree_was_open = false
    if ok_tree then
      local ok_vis, vis = pcall(tree_api.tree.is_visible)
      tree_was_open = ok_vis and vis or false
      if tree_was_open then
        pcall(tree_api.tree.close)
      end
    end

    -- 2b. Close any open diffview tab — it's bound to the OLD cwd's git
    --     repo and trying to survive the cd produces ghost diffview://
    --     buffers that won't refresh against the new worktree.
    close_diffview_tabs(agent_windows)

    -- 2c. Toggle off the right-side toggleterm terminal before changing cwd.
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "LuanphanWorktreeSwitchPre" })
    close_toggleterm_windows()

    -- 3. cd. Fires DirChangedPre/DirChanged for the persistent-terminal modules.
    views.with_preserved_windows(function()
      vim.cmd.cd({ args = { path } })
    end)
    recent_paths.touch(visit_path or path)

    -- 4. Stop every LSP client AND wipe the diagnostics each one published.
    --    `client:stop()` alone leaves stale diagnostics painted on any buffer
    --    that survives the cd (same path prefix) — then the new-worktree LSP
    --    layers fresh diagnostics on top, so lines that are clean in the new
    --    code still show warnings/errors from the old client's extmarks.
    for _, client in pairs(vim.lsp.get_clients()) do
      local ok_ns, ns = pcall(vim.lsp.diagnostic.get_namespace, client.id)
      if ok_ns and ns then
        pcall(vim.diagnostic.reset, ns)
      end
      client:stop()
    end
    -- Belt-and-suspenders: non-LSP diagnostic sources (linters, etc.) scoped
    -- to the old workspace should also go.
    pcall(vim.diagnostic.reset)

    -- 5. Detach visible foreign files, then drop buffers that don't belong
    --    in the new cwd (terminals + foreign
    --    files). Persistent-terminal-marked buffers are kept. Iterates by
    --    `buflisted OR loaded` so that listed-but-unloaded buffers from a
    --    previous restore (the ones we `:badd`'d under the old cwd) also get
    --    cleaned up — otherwise they'd pile up across repeated switches.
    local cwd = safe_getcwd()
    detach_foreign_file_windows(cwd)
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      local persist = vim.b[buf].luanphan_persist_term
      local relevant = vim.bo[buf].buflisted or vim.api.nvim_buf_is_loaded(buf)
      if relevant and not persist then
        local name = vim.api.nvim_buf_get_name(buf)
        local buftype = vim.bo[buf].buftype
        if buftype == "terminal" and not vim.startswith(name, "term://" .. cwd) then
          -- Non-agent terminals are always "modified" (live process); force-close.
          pcall(vim.api.nvim_buf_delete, buf, { force = true })
        elseif buftype == "" and name ~= "" and not vim.bo[buf].modified and not path_is_in_dir(name, cwd) then
          pcall(vim.api.nvim_buf_delete, buf, { force = false })
        end
      end
    end

    -- 6. Restore the buffer list saved for the NEW cwd (if we've been here
    --    before this session). `:badd` only adds to the buffer list (loaded
    --    on demand), so it's cheap; LSP attaches when the user actually
    --    enters one of them. The previously-active file (if any) gets
    --    `:edit`ed into a non-tree editor window so the user lands directly
    --    on what they were last looking at.
    local restored, reopened = restore_buffers(cwd)

    -- 7. Restore this repository's backward jump history. Neovim has no
    --    jumplist setter, so each saved location is replayed as a native jump.
    restore_jumplist(cwd, reopened)

    -- 8. Re-attach LSP for every currently-loaded buffer in the new cwd by
    --    re-firing FileType. Picks up the buffer that's still on screen
    --    (whichever one survived the cleanup) so diagnostics/code-actions
    --    work immediately, without waiting for the user to BufEnter.
    refire_filetype_all()

    -- 9. Re-open nvim-tree if it was open before. Pass the new cwd as the
    --    open path AND follow up with `change_root` — the tree caches its
    --    last root across close/open cycles, so without the explicit path
    --    it would re-open rooted at the previous worktree (the "stuck at
    --    one repo" bug). `change_root` covers the case where a nvim-tree
    --    version ignores the `path` arg.
    if ok_tree then
      if tree_was_open then
        pcall(tree_api.tree.open, { path = cwd, focus = false })
      end
      pcall(tree_api.tree.change_root, cwd)
    end

    if agent_windows then
      return true
    end

    -- 10. Focus priority: reopened active file > nvim-tree.
    focus_after_switch(reopened)

    local msg = "Switched to " .. (kind or "worktree") .. ": " .. vim.fn.fnamemodify(path, ":t")
    if restored > 0 then
      msg = msg .. string.format(" (restored %d buffer%s)", restored, restored == 1 and "" or "s")
    end
    vim.notify(msg, vim.log.levels.INFO)
    return true
  end

  here.switch = function(path, kind) return switch_to(path, kind) end
  here.run = function(argv, cwd, callback) return vim.system(argv, { cwd = cwd, text = true }, callback) end
  here.forget = function() end

  -- The site of a connected host. Folders are read over the shared SSH connection. Opening a
  -- picker asks the host once (`prime`): the checkout the shown folder is in, where its
  -- workstation is, and the folder trees that picker lists, with which folders are git checkouts
  -- and on which branch. A site is kept per host, so a picker opened again shows what is known at
  -- once and asks again in the background.
  local scan_functions = [[
branch() {
  g="$1/.git"
  if [ -f "$g" ]; then
    read -r _ p < "$g" || p=
    case "$p" in /*) g=$p ;; *) g="$1/$p" ;; esac
  fi
  ref=
  [ -f "$g/HEAD" ] && read -r ref < "$g/HEAD"
  case "$ref" in "ref: refs/heads/"*) printf '%s' "${ref#ref: refs/heads/}" ;; *) printf HEAD ;; esac
}
scan() {
  for d in "$1"/*/; do
    d=${d%/}
    [ -d "$d" ] || continue
    if [ -e "$d/.git" ]; then
      printf 'r\t%s\t' "$d"; branch "$d"; printf '\n'
    else
      printf 'd\t%s\n' "$d"
      [ "$2" -gt 1 ] && scan "$d" "$(($2 - 1))"
    fi
  done
  return 0
}
emit() {
  if [ -d "$1" ]; then printf 's\t%s\t%s\n' "$1" "$2"; scan "$1" "$2"; else printf 'x\t%s\n' "$1"; fi
}
]]
  local scan_script = scan_functions .. 'emit "${1%/}" "$2"\n'
  -- $1: the shown folder. $2: the trees to list: s (workstation), w (its workspace), c (all workspaces).
  local prime_script = scan_functions .. ([[
cwd=${1%/}
marker=/@WS@/
top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)
# git answers with the real path; keep the shown folder's spelling when it goes through a link.
if [ -n "$top" ]; then
  real=$(cd "$cwd" 2>/dev/null && pwd -P)
  case "$real" in "$top"*) rest=${real#"$top"}; case "$cwd" in *"$rest") top=${cwd%"$rest"} ;; esac ;; esac
fi
printf 't\t%s\t%s\n' "$cwd" "$top"
root=${top:-$cwd}
station=
has() {
  if [ -d "$1/@WS@" ]; then printf 'c\t%s\t1\n' "$1"; return 0; fi
  printf 'c\t%s\t0\n' "$1"; return 1
}
case "$cwd" in *"$marker"*) station=${cwd%%"$marker"*} ;; esac
[ -z "$station" ] && has "$cwd" && station=$cwd
if [ -z "$station" ]; then
  case "$root" in *"$marker"*) station=${root%%"$marker"*} ;; esac
  c=$root
  while [ -z "$station" ]; do
    has "$c" && station=$c
    p=${c%/*}; [ -z "$p" ] && p=/
    [ "$p" = "$c" ] && break
    c=$p
  done
  [ -z "$station" ] && [ -n "$top" ] && station=${top%/*}
fi
[ -n "$station" ] || exit 0
case "$2" in *s*) emit "$station" 2 ;; esac
case "$2" in *c*) emit "$station/@WS@" 3 ;; esac
case "$2" in *w*)
  case "$root" in *"$marker"*) rest=${root#*"$marker"}; emit "$station$marker${rest%%/*}" 2 ;; esac ;;
esac
]]):gsub("@WS@", WS_CONTAINER)

  local host_sites = {}

  local function host_site(host)
    if host_sites[host] then return host_sites[host] end
    local location = require("luanphan.host_container")
    local function unreachable(reason)
      vim.notify("Could not read folders on " .. host .. (reason and reason ~= "" and (": " .. reason) or ""), vim.log.levels.ERROR)
    end
    local fs = location.files(host, unreachable)
    -- listed: a folder's folders. has: whether a folder exists. primed: when a prime last answered.
    local listed, branches, roots, has, primed = {}, {}, {}, {}, {}
    local site = { host = host }
    host_sites[host] = site

    local function failed(result, reason)
      if result and result.code ~= 255 then return false end
      host_sites[host] = nil
      unreachable(reason or vim.trim(result and result.stderr or ""))
      return true
    end

    local function ask(argv)
      local result, reason = location.run(host, argv, 20000)
      if failed(result, reason) then return nil end
      return result
    end

    -- Takes in what a scan or a prime printed.
    local function read(output)
      local top, depth
      for line in output:gmatch("[^\n]+") do
        local kind, path, extra = line:match("^(%a)\t([^\t]+)\t?(.*)$")
        if kind == "t" then
          roots[path] = extra ~= "" and extra or false
        elseif kind == "c" then
          has[path .. "/" .. WS_CONTAINER] = extra == "1"
        elseif kind == "x" then
          listed[path] = false
        elseif kind == "s" then
          top, depth = path, tonumber(extra)
          for folder in pairs(listed) do
            if vim.startswith(folder, top .. "/") then listed[folder] = nil end
          end
          listed[top] = {}
        elseif (kind == "r" or kind == "d") and top then
          local parent = vim.fs.dirname(path)
          listed[parent] = listed[parent] or {}
          table.insert(listed[parent], { name = vim.fs.basename(path), path = path, repo = kind == "r", dir = true })
          if kind == "r" then
            branches[path] = extra ~= "" and extra or "HEAD"
          else
            -- A folder above the scan's last level had its own folders listed, even if none.
            local _, level = path:sub(#top + 1):gsub("/", "")
            if level < depth then listed[path] = listed[path] or {} end
          end
        end
      end
    end

    local function entry_of(path)
      local siblings = listed[vim.fs.dirname(path)]
      if not siblings then return nil, false end
      return vim.iter(siblings):find(function(entry) return entry.path == path end), true
    end

    function site.cwd() return location.host() == host and location.path() or fs.home() end

    -- Asks the host for what a picker listing `trees` from the shown folder needs. The first
    -- time it waits; later it answers from what is known and asks again in the background.
    function site.prime(trees)
      local cwd = site.cwd()
      local key = cwd .. "\n" .. trees
      local argv = { "sh", "-c", prime_script, "sh", cwd, trees }
      if not primed[key] then
        -- From a folder not seen yet, with trees already known: only where it is is waited for.
        -- A tree it turns out to need and is not known is read when the listing asks for it.
        local warm = next(listed) ~= nil
        local result = ask(warm and { "sh", "-c", prime_script, "sh", cwd, "" } or argv)
        if result and result.code == 0 then
          read(result.stdout)
          primed[key] = warm and 0 or vim.uv.now()
        end
      end
      if type(primed[key]) == "number" and vim.uv.now() - primed[key] > 2000 then
        local asked = primed
        primed[key] = true
        local sent = location.request(host, argv, function(result)
          -- A forget in between dropped what this answer belongs to.
          if primed ~= asked or host_sites[host] ~= site then return end
          primed[key] = vim.uv.now()
          if result.code == 0 then read(result.stdout or "") end
        end)
        if not sent then primed[key] = vim.uv.now() end
      end
      return site
    end

    -- Asks, without waiting, for everything the pickers list from the shown folder, so that the
    -- first picker opened there has it already.
    function site.prefetch()
      local cwd, asked = site.cwd(), primed
      location.request(host, { "sh", "-c", prime_script, "sh", cwd, "swc" }, function(result)
        if primed ~= asked or host_sites[host] ~= site or result.code ~= 0 then return end
        read(result.stdout or "")
        for _, trees in ipairs({ "sw", "w", "c" }) do primed[cwd .. "\n" .. trees] = vim.uv.now() end
      end)
    end

    function site.entries(path, depth)
      if listed[path] == nil then
        local result = ask({ "sh", "-c", scan_script, "sh", path, tostring(depth or 1) })
        if result and result.code == 0 then read(result.stdout) end
        if listed[path] == nil then listed[path] = false end
      end
      return listed[path] or nil
    end
    function site.dir_exists(path)
      if has[path] ~= nil then return has[path] end
      if listed[path] then return true end
      local entry, known = entry_of(path)
      if known and vim.fs.basename(path):sub(1, 1) ~= "." then return entry ~= nil end
      local result = ask({ "test", "-d", path })
      has[path] = result ~= nil and result.code == 0
      return has[path]
    end
    function site.git_repo_exists(path)
      local entry, known = entry_of(path)
      if known and vim.fs.basename(path):sub(1, 1) ~= "." then return entry ~= nil and entry.repo end
      local result = ask({ "test", "-e", path .. "/.git" })
      return result ~= nil and result.code == 0
    end
    function site.git_root(path)
      if roots[path] == nil then
        local result = ask({ "git", "-C", path, "rev-parse", "--show-toplevel" })
        local root = result and result.code == 0 and vim.trim(result.stdout):match("^/[^\n]*")
        roots[path] = root and (root:gsub("/$", "")) or false
      end
      return roots[path] or nil
    end
    function site.branch(path)
      if not branches[path] then
        local result = ask({ "git", "-C", path, "rev-parse", "--abbrev-ref", "HEAD" })
        local branch = result and result.code == 0 and vim.trim(result.stdout) or ""
        branches[path] = branch ~= "" and branch or "HEAD"
      end
      return branches[path]
    end
    function site.sort(items, path_of, fallback)
      return recent_paths.sort(items, path_of, fallback, location.recent_paths(host))
    end
    function site.switch_targets(items, path_of, current, fallback)
      return recent_paths.switch_targets(items, path_of, current, fallback, location.recent_paths(host))
    end
    -- Showing a folder of the host records it as recent there.
    function site.touch() end
    function site.switch(path) return location.switch(location.key(host, path)) end
    function site.run(argv, cwd, callback)
      local command = { "sh", "-c", 'cd -- "$1" && shift && exec "$@"', "sh", cwd }
      return vim.system(location.command(host, vim.list_extend(command, argv)), { text = true }, callback)
    end
    -- After a change on the host: everything is asked again.
    function site.forget() listed, branches, roots, has, primed = {}, {}, {}, {}, {} end
    return site
  end

  vim.api.nvim_create_autocmd("User", {
    group = vim.api.nvim_create_augroup("LuanphanWorkspaceHostSites", { clear = true }),
    pattern = "LuanphanHostDisconnected",
    callback = function(event) host_sites[event.data.host] = nil end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = "LuanphanWorkspaceHostSites",
    pattern = "LuanphanHostChanged",
    callback = function(event)
      if event.data.host then host_site(event.data.host).prefetch() end
    end,
  })

  -- The site a workspace picker opens on: the host shown in the host-bound panels, else this
  -- machine. `trees` names what the picker lists there (see prime_script).
  local function current_site(trees)
    local host = require("luanphan.host_container").host()
    return host and host_site(host).prime(trees) or here
  end

  local function telescope_modules()
    local ok_p, pickers = pcall(require, "telescope.pickers")
    local ok_f, finders = pcall(require, "telescope.finders")
    local ok_c, conf = pcall(require, "telescope.config")
    local ok_a, actions = pcall(require, "telescope.actions")
    local ok_s, action_state = pcall(require, "telescope.actions.state")
    if not (ok_p and ok_f and ok_c and ok_a and ok_s) then
      vim.notify("telescope not available", vim.log.levels.ERROR)
      return nil
    end
    return pickers, finders, conf.values, actions, action_state
  end

  local function pick_worktree()
    if rescue_deleted_cwd() then
      return
    end

    local pickers, finders, conf, actions, action_state = telescope_modules()
    if not pickers then return end

    local trees = list_worktrees()
    if #trees == 0 then
      vim.notify("no worktrees found (not a git repo?)", vim.log.levels.WARN)
      return
    end
    local cur = safe_getcwd()
    if cur == "" then
      vim.notify("could not read current cwd", vim.log.levels.ERROR)
      return
    end

    local cur_root = git_root(cur) or cur
    trees = recent_paths.switch_targets(trees, function(tree)
      return tree.path
    end, cur_root)
    local rel = ""
    if cur ~= cur_root and vim.startswith(cur, cur_root .. "/") then
      rel = cur:sub(#cur_root + 2)
    end

    pickers.new(compact_picker_opts(), {
      prompt_title = "Git Worktrees",
      finder = finders.new_table({
        results = trees,
        entry_maker = function(tree)
          local ref = tree.branch or (tree.head and ("@" .. tree.head)) or "detached"
          local marker = tree.path == cur_root and "* " or "  "
          local display = string.format("%s%-30s %s", marker, ref, tree.path)
          return {
            value = tree,
            display = display,
            ordinal = ref .. " " .. tree.path,
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr, _map)
        actions.select_default:replace(function()
          local sel = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if not sel or not sel.value or not sel.value.path then
            vim.notify("worktree picker: no selection", vim.log.levels.WARN)
            return
          end
          local target = sel.value.path
          if target == cur_root then
            recent_paths.touch(target)
            vim.notify("already in this worktree", vim.log.levels.INFO)
            return
          end
          -- Mirror the sub-path into the new worktree if it exists. Falls back
          -- to the worktree root if the equivalent folder is missing in the
          -- target (e.g. the nested module hasn't been added there yet).
          local final_target = target
          if rel ~= "" then
            local nested = target .. "/" .. rel
            if vim.fn.isdirectory(nested) == 1 then
              final_target = nested
            end
          end
          -- Defer the switch so telescope has fully closed its float/window.
          vim.schedule(function()
            switch_to(final_target, nil, target)
          end)
        end)
        return true
      end,
    }):find()
  end

  local function activate_folder(path)
    path = normalize_directory(path)
    if path == safe_getcwd() then
      recent_paths.touch(path)
      vim.notify("already in this folder", vim.log.levels.INFO)
      return
    end
    switch_to(path, "folder")
  end

  -- The folder picker of a connected host: it browses the host's folders and shows the picked one
  -- in the host-bound panels (or hands it to on_pick).
  local function host_folder_target(host, on_pick)
    local location = require("luanphan.host_container")
    local fs = location.files(host, function(reason)
      vim.notify("Could not read folders on " .. host .. (reason ~= "" and (": " .. reason) or ""), vim.log.levels.ERROR)
    end)
    return {
      fs = fs,
      title = "Folder on " .. host,
      recents = function(current)
        return vim.tbl_filter(function(path) return path ~= current end, location.recent_paths(host))
      end,
      forget = function(path) return location.forget_path(host, path) end,
      activate = on_pick or function(path) location.switch(location.key(host, path)) end,
    }
  end

  local pick_folder

  -- start_path defaults to the folder shown on the host, then the last one used, then its home.
  local function pick_host_folder(host, start_path, on_pick)
    local location = require("luanphan.host_container")
    local target = host_folder_target(host, on_pick)
    local start = start_path or (location.host() == host and location.path()) or location.saved_path(host)
    if not start or not target.fs.is_dir(start) then start = target.fs.home() end
    return pick_folder(start, target)
  end

  -- target: { fs, title, recents(current), forget(path), activate(path) } for another machine's
  -- folders; without one, this machine's. With a host shown and no arguments, that host's.
  pick_folder = function(start_path, target)
    if not target and not start_path then
      local host = require("luanphan.host_container").host()
      if host then return pick_host_folder(host) end
    end
    if not target and rescue_deleted_cwd() then
      return
    end

    local pickers, finders, conf, actions, action_state = telescope_modules()
    if not pickers then return end
    local fs = target and target.fs or local_files
    local activate = target and target.activate or activate_folder
    local current = fs.normalize(start_path or safe_getcwd())
    if not fs.is_dir(current) then
      vim.notify("folder path not found: " .. current, vim.log.levels.ERROR)
      return
    end

    local function folder_results(prompt)
      return folder_picker_entries(current, prompt, target)
    end

    local function finder()
      return finders.new_dynamic({
        fn = folder_results,
        entry_maker = function(entry)
          return {
            value = entry,
            display = entry.display,
            ordinal = entry.ordinal,
          }
        end,
      })
    end

    local base_sorter = conf.generic_sorter({})
    local sorter = make_folder_sorter(base_sorter, require("telescope.sorters"))

    pickers.new(compact_picker_opts(), {
      prompt_title = target and target.title or "Workspace Folder",
      finder = finder(),
      sorter = sorter,
      attach_mappings = function(prompt_bufnr, map)
        actions.move_selection_next:replace(function(bufnr)
          move_project_selection(action_state.get_current_picker(bufnr), 1)
        end)
        actions.move_selection_previous:replace(function(bufnr)
          move_project_selection(action_state.get_current_picker(bufnr), -1)
        end)
        actions.select_default:replace(function()
          local input_path, path_input = resolve_folder_input(action_state.get_current_line(), current, fs)
          local selection = action_state.get_selected_entry()
          if not selection or not selection.value or not selection.value.path then
            if input_path then
              actions.close(prompt_bufnr)
              vim.schedule(function()
                activate(input_path)
              end)
              return
            end
            vim.notify(path_input and "folder path not found" or "folder picker: no selection", vim.log.levels.WARN)
            return
          end
          if selection.value.header then
            return
          end
          if selection.value.current or selection.value.recent then
            actions.close(prompt_bufnr)
            vim.schedule(function()
              activate(selection.value.path)
            end)
            return
          end
          current = selection.value.path
          local picker = action_state.get_current_picker(prompt_bufnr)
          picker:refresh(finder(), { reset_prompt = true })
          picker:set_prompt(current)
        end)
        map("n", "x", function()
          local selection = action_state.get_selected_entry()
          if not selection or not selection.value or not selection.value.recent then
            return
          end
          local removed
          if target then removed = target.forget(selection.value.path) else removed = recent_paths.remove(selection.value.path) end
          if removed then
            action_state.get_current_picker(prompt_bufnr):refresh(finder(), { reset_prompt = false })
          end
        end)
        return true
      end,
      on_complete = {
        function(picker)
          local selection = picker:get_selection()
          if selection and selection.value and selection.value.header then
            move_project_selection(picker, 1)
          end
        end,
      },
    }):find()
  end

  local function pick_project()
    local site = current_site("sw")
    if not site.host and rescue_deleted_cwd() then
      return
    end

    if vim.api.nvim_get_mode().mode:sub(1, 1) == "t" then
      vim.cmd("stopinsert")
    end

    local repos, current_root = list_all_project_repos(site)
    if #repos == 0 then
      vim.notify("no workspace or root git repositories found", vim.log.levels.WARN)
      return
    end

    local pickers, finders, conf, actions, action_state = telescope_modules()
    if not pickers then return end
    local entries = group_project_entries(repos, current_root, site)
    local sorter = make_project_sorter(conf.generic_sorter({}), require("telescope.sorters"))
    pickers.new(compact_picker_opts(), {
      prompt_title = "Git Projects",
      default_selection_index = #entries > 1 and 2 or 1,
      finder = finders.new_table({
        results = entries,
        entry_maker = function(entry)
          return {
            value = entry,
            display = entry.display,
            ordinal = entry.ordinal,
          }
        end,
      }),
      sorter = sorter,
      attach_mappings = function(prompt_bufnr, _map)
        actions.move_selection_next:replace(function(bufnr)
          move_project_selection(action_state.get_current_picker(bufnr), 1)
        end)
        actions.move_selection_previous:replace(function(bufnr)
          move_project_selection(action_state.get_current_picker(bufnr), -1)
        end)
        actions.select_default:replace(function()
          local selection = action_state.get_selected_entry()
          if not selection or not selection.value then
            vim.notify("project picker: no selection", vim.log.levels.WARN)
            return
          end
          if selection.value.header then
            return
          end
          actions.close(prompt_bufnr)
          if selection.value.path == current_root then
            site.touch(selection.value.path)
            vim.notify("already in this project", vim.log.levels.INFO)
            return
          end
          vim.schedule(function()
            site.switch(selection.value.path, selection.value.workspace_root and "workspace root" or "project")
          end)
        end)
        return true
      end,
      on_complete = {
        function(picker)
          local selection = picker:get_selection()
          if selection and selection.value and selection.value.header then
            move_project_selection(picker, 1)
          end
        end,
      },
    }):find()
  end

  local function add_repository(repo, workspace, on_complete, site)
    site = site or here
    if not site.host and vim.fn.executable("mkws") ~= 1 then
      local result = { code = 127, stderr = "mkws is not available on PATH" }
      vim.notify(result.stderr, vim.log.levels.ERROR)
      if on_complete then on_complete(result) end
      return
    end

    vim.notify("Adding " .. repo.name .. " to workspace...")
    site.run({ "mkws", "--add", repo.path }, workspace, function(result)
      vim.schedule(function()
        local target = workspace .. "/" .. repo.name
        site.forget()
        if result.code == 0 and not site.git_repo_exists(target) then
          result.code = 1
          result.stderr = vim.trim((result.stderr or "") .. "\nmkws completed without creating " .. target)
        end
        if result.code ~= 0 then
          local output = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or ""))
          output = output:gsub("\27%[[%d;]*m", "")
          local message = "mkws --add failed for " .. repo.name
          if output ~= "" then
            message = message .. ":\n" .. output
          end
          vim.notify(message, vim.log.levels.ERROR)
        else
          local ok_tree, tree = pcall(require, "nvim-tree.api")
          if ok_tree then
            pcall(tree.tree.reload)
          end
          vim.notify("Added " .. repo.name .. " to workspace")
        end
        if on_complete then on_complete(result) end
      end)
    end)
  end

  local function remove_repository(repo, workspace, on_complete, site)
    site = site or here
    local function complete(result)
      if on_complete then on_complete(result) end
    end

    -- On a host nothing of the repository is open in this Neovim: only the panels may show it.
    if site.host then
      vim.notify("Removing " .. repo.name .. " from workspace...")
      site.run({ "mkws", "remove", repo.name }, workspace, function(result)
        vim.schedule(function()
          site.forget()
          if result.code == 0 and site.dir_exists(repo.path) then
            result.code = 1
            result.stderr = vim.trim((result.stderr or "") .. "\nmkws completed without removing " .. repo.path)
          end
          if result.code ~= 0 then
            local output = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or "")):gsub("\27%[[%d;]*m", "")
            vim.notify("mkws remove failed for " .. repo.name .. (output ~= "" and (":\n" .. output) or ""), vim.log.levels.ERROR)
          else
            if path_is_in_dir(site.cwd(), repo.path) then site.switch(workspace) end
            vim.notify("Removed " .. repo.name .. " from workspace")
          end
          complete(result)
        end)
      end)
      return
    end

    if vim.fn.executable("mkws") ~= 1 then
      local result = { code = 127, stderr = "mkws is not available on PATH" }
      vim.notify(result.stderr, vim.log.levels.ERROR)
      complete(result)
      return
    end

    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      local name = vim.api.nvim_buf_get_name(buf)
      if name ~= "" and path_is_in_dir(name, repo.path) and vim.bo[buf].modified then
        local message = "Save or discard modified buffers before removing " .. repo.name
        vim.notify(message, vim.log.levels.ERROR)
        complete({ code = 1, stderr = message })
        return
      end
    end

    local previous_cwd = safe_getcwd()
    local left_removed_repo = path_is_in_dir(previous_cwd, repo.path)
    if left_removed_repo then
      vim.cmd("cd " .. vim.fn.fnameescape(workspace))
    end

    vim.notify("Removing " .. repo.name .. " from workspace...")
    vim.system({ "mkws", "remove", repo.name }, { cwd = workspace, text = true }, function(result)
      vim.schedule(function()
        if result.code == 0 and dir_exists(repo.path) then
          result.code = 1
          result.stderr = vim.trim((result.stderr or "") .. "\nmkws completed without removing " .. repo.path)
        end
        if result.code ~= 0 then
          if left_removed_repo and dir_exists(previous_cwd) then
            pcall(vim.cmd, "cd " .. vim.fn.fnameescape(previous_cwd))
          end
          local output = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or ""))
          output = output:gsub("\27%[[%d;]*m", "")
          local message = "mkws remove failed for " .. repo.name
          if output ~= "" then
            message = message .. ":\n" .. output
          end
          vim.notify(message, vim.log.levels.ERROR)
        else
          for _, client in pairs(vim.lsp.get_clients()) do
            local root = client.config and client.config.root_dir
            if type(root) == "string" and path_is_in_dir(root, repo.path) then
              client:stop()
            end
          end
          for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            local name = vim.api.nvim_buf_get_name(buf)
            if name ~= "" and path_is_in_dir(name, repo.path) then
              pcall(vim.api.nvim_buf_delete, buf, { force = false })
            end
          end
          local ok_tree, tree = pcall(require, "nvim-tree.api")
          if ok_tree then
            if left_removed_repo then
              pcall(tree.tree.change_root, workspace)
            end
            pcall(tree.tree.reload)
          end
          vim.notify("Removed " .. repo.name .. " from workspace")
        end
        complete(result)
      end)
    end)
  end

  local function pick_add_repository()
    local site = current_site("sw")
    if not site.host and rescue_deleted_cwd() then
      return
    end

    local repositories, workspace = list_addable_repositories(site)
    if not workspace then
      vim.notify("repository add requires a local workspace", vim.log.levels.WARN)
      return
    end
    if #repositories == 0 then
      vim.notify("all source repositories are already in this workspace", vim.log.levels.INFO)
      return
    end

    local pickers, finders, conf, actions, action_state = telescope_modules()
    if not pickers then return end
    local name_width = 0
    for _, repo in ipairs(repositories) do
      name_width = math.max(name_width, #repo.name)
    end
    pickers.new(compact_picker_opts(), {
      prompt_title = "Add Repository",
      finder = finders.new_table({
        results = repositories,
        entry_maker = function(repo)
          return {
            value = repo,
            display = string.format("%-" .. name_width .. "s [%s]", repo.name, repo.branch),
            ordinal = repo.name,
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr, _map)
        actions.select_default:replace(function()
          local selection = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if not selection or not selection.value then
            vim.notify("repository add picker: no selection", vim.log.levels.WARN)
            return
          end
          add_repository(selection.value, workspace, nil, site)
        end)
        return true
      end,
    }):find()
  end

  local function pick_remove_repository()
    local site = current_site("w")
    if not site.host and rescue_deleted_cwd() then
      return
    end

    local repositories, workspace = list_removable_repositories(site)
    if not workspace then
      vim.notify("repository remove requires a local workspace", vim.log.levels.WARN)
      return
    end
    if #repositories == 0 then
      vim.notify("this workspace has no repositories", vim.log.levels.INFO)
      return
    end

    local pickers, finders, conf, actions, action_state = telescope_modules()
    if not pickers then return end
    local name_width = 0
    for _, repo in ipairs(repositories) do
      name_width = math.max(name_width, #repo.name)
    end
    pickers.new(compact_picker_opts(), {
      prompt_title = "Remove Repository",
      finder = finders.new_table({
        results = repositories,
        entry_maker = function(repo)
          return {
            value = repo,
            display = string.format("%-" .. name_width .. "s [%s]", repo.name, repo.branch),
            ordinal = repo.name,
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr, _map)
        actions.select_default:replace(function()
          local selection = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if not selection or not selection.value then
            vim.notify("repository remove picker: no selection", vim.log.levels.WARN)
            return
          end
          local repo = selection.value
          vim.ui.select({ "Cancel", "Remove" }, {
            prompt = "Remove " .. repo.name .. " and its worktree?",
          }, function(choice)
            if choice == "Remove" then
              remove_repository(repo, workspace, nil, site)
            end
          end)
        end)
        return true
      end,
    }):find()
  end

  local function activate_workspace(workspace, current_destination, site)
    site = site or here
    if current_destination then
      site.touch(current_destination)
    end
    if workspace.path == site.cwd() then
      site.touch(workspace.path)
      vim.notify("already in this workspace", vim.log.levels.INFO)
      return
    end
    site.switch(workspace.path, workspace.root and "root workspace" or "workspace root")
  end

  local function pick_workspace_project()
    local site = current_site("c")
    if not site.host and rescue_deleted_cwd() then
      return
    end

    local workspaces, root = list_workspace_destinations(site)
    if #workspaces == 0 then
      vim.notify("no workspace root found", vim.log.levels.WARN)
      return
    end

    local pickers, finders, conf, actions, action_state = telescope_modules()
    if not pickers then return end
    local current = site.cwd()
    local current_destination = root
    for _, workspace in ipairs(workspaces) do
      if not workspace.root and path_is_in_dir(current, workspace.path) then
        current_destination = workspace.path
        break
      end
    end
    workspaces = site.switch_targets(workspaces, function(workspace)
      return workspace.path
    end, current_destination, function(a, b)
      return a.name < b.name
    end)

    pickers.new(compact_picker_opts(), {
      prompt_title = "Workspaces",
      finder = finders.new_table({
        results = workspaces,
        entry_maker = function(workspace)
          local marker = workspace.path == current_destination and "* " or "  "
          local suffix = workspace.empty and " [no code repo yet]" or ""
          return {
            value = workspace,
            display = marker .. workspace.name .. suffix,
            ordinal = workspace.name,
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr, _map)
        actions.select_default:replace(function()
          local selection = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if not selection or not selection.value then
            vim.notify("workspace picker: no selection", vim.log.levels.WARN)
            return
          end
          local workspace = selection.value
          vim.schedule(function()
            activate_workspace(workspace, current_destination, site)
          end)
        end)
        return true
      end,
    }):find()
  end

  -- `panel` is the agents panel showing the instance (default: the tmux agents panel).
  local function activate_agent(instance, agent_windows, opts, panel)
    panel = panel or agents
    if instance.bufnr and not terminal.running(instance.bufnr) then
      return false
    end
    -- A remote pane moves the agents location; Neovim's own folder stays local.
    local location = require("luanphan.host_container")
    if location.parse(instance.path) then
      if instance.path ~= location.current() then location.set(instance.path) end
    else
      if location.host() then location.set(nil) end
      if instance.path ~= safe_getcwd() then
        if not switch_to(instance.path, "agent project", nil, agent_windows) then
          return false
        end
      else
        recent_paths.touch(instance.path)
      end
    end
    if instance.thread_id and not instance.bufnr then
      return panel.resume(instance, opts)
    end
    local focused
    if agent_windows then
      focused = panel.open(instance.kind, instance.bufnr, opts)
    else
      panel.hide(instance.bufnr)
      focused = panel.focus(instance.kind, instance.bufnr, opts)
    end
    if not focused then
      vim.notify("could not focus " .. instance.kind .. " agent", vim.log.levels.ERROR)
    end
    return focused
  end

  local function register_commands()
    pcall(vim.api.nvim_del_user_command, "WorktreeSwitch")
    pcall(vim.api.nvim_del_user_command, "FolderSwitch")
    pcall(vim.api.nvim_del_user_command, "ProjectSwitch")
    pcall(vim.api.nvim_del_user_command, "RepositorySwitch")
    pcall(vim.api.nvim_del_user_command, "RepositoryAdd")
    pcall(vim.api.nvim_del_user_command, "RepositoryRemove")
    vim.api.nvim_create_user_command("WorktreeSwitch", pick_worktree, {
      desc = "Switch nvim instance to another git worktree",
    })
    vim.api.nvim_create_user_command("FolderSwitch", function() pick_folder() end, {
      desc = "Browse folders and switch the current workspace",
    })
    vim.api.nvim_create_user_command("ProjectSwitch", pick_workspace_project, {
      desc = "Pick a local workspace and switch to its root",
    })
    vim.api.nvim_create_user_command("RepositorySwitch", pick_project, {
      desc = "Switch nvim instance to an adjacent workspace or root git repository",
    })
    vim.api.nvim_create_user_command("RepositoryAdd", pick_add_repository, {
      desc = "Add a source repository to the current workspace",
    })
    vim.api.nvim_create_user_command("RepositoryRemove", pick_remove_repository, {
      desc = "Remove a repository from the current workspace",
    })
  end

  register_commands()

  local test_api = {
    switch_to = switch_to,
    pick_worktree = pick_worktree,
    pick_folder = pick_folder,
    pick_host_folder = pick_host_folder,
    pick_add_repository = pick_add_repository,
    pick_remove_repository = pick_remove_repository,
    pick_project = pick_project,
    pick_workspace_project = pick_workspace_project,
    activate_workspace = activate_workspace,
    activate_agent = activate_agent,
    list_sibling_repos = list_sibling_repos,
    list_folder_entries = list_folder_entries,
    folder_picker_entries = folder_picker_entries,
    make_folder_sorter = make_folder_sorter,
    resolve_folder_input = resolve_folder_input,
    folder_path_context = folder_path_context,
    list_worktrees = list_worktrees,
    list_all_project_repos = list_all_project_repos,
    list_addable_repositories = list_addable_repositories,
    list_removable_repositories = list_removable_repositories,
    list_workspace_directories = list_workspace_directories,
    list_workspace_destinations = list_workspace_destinations,
    group_project_entries = group_project_entries,
    make_project_sorter = make_project_sorter,
    move_project_selection = move_project_selection,
    list_agent_sessions = list_agent_sessions,
    agent_workspace = agent_workspace,
    add_repository = add_repository,
    remove_repository = remove_repository,
    refire_filetype_all = refire_filetype_all,
    snapshot = snapshot_buffers,
    restore = restore_buffers,
    rescue_deleted_cwd = rescue_deleted_cwd,
    store_key = BUFSTORE_KEY,
  }
  _G._luanphan_wt_test = test_api
  return test_api
end

local function ensure_setup()
  if not api then
    api = setup()
  end
  return api
end

local function picker(method)
  return function()
    ensure_setup()[method]()
  end
end

local spec = {
  "luanphan-worktree",
  virtual = true,
  init = init,
  cmd = {
    "WorktreeSwitch",
    "FolderSwitch",
    "ProjectSwitch",
    "RepositorySwitch",
    "RepositoryAdd",
    "RepositoryRemove",
  },
  keys = {
    { "<leader>wf", picker("pick_folder"), desc = "Pick workspace folder" },
    { "<leader>wa", picker("pick_add_repository"), desc = "Add repository" },
    { "<leader>wd", picker("pick_remove_repository"), desc = "Remove repository" },
    { "<leader>wr", picker("pick_project"), desc = "Pick repository" },
    { "<leader>wp", picker("pick_workspace_project"), desc = "Pick workspace" },
  },
  config = ensure_setup,
  list_agent_sessions = function(include_saved)
    return ensure_setup().list_agent_sessions(include_saved)
  end,
  agent_workspace = function(cwd)
    return ensure_setup().agent_workspace(cwd)
  end,
  pick_host_folder = function(host, start_path, on_pick)
    return ensure_setup().pick_host_folder(host, start_path, on_pick)
  end,
  activate_agent = function(instance, windows, opts, panel)
    return ensure_setup().activate_agent(instance, windows, opts, panel)
  end,
}

-- Share the same setup between Lazy's spec import and sidebar calls.
package.loaded["luanphan.plugins.worktree"] = spec
return spec
