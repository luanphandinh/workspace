local M = {}
local api = vim.api
local tmux = require("luanphan.view_container.tmux.pane")
local closing_tiles = {}
-- Backends whose panes are Neovim terminals fed by a process that lives elsewhere (hc attach).
local processes = vim.luanphan_view_processes or {}
vim.luanphan_view_processes = processes

function M.register(buf, process)
  processes[buf] = process
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf, once = true, callback = function() processes[buf] = nil end,
  })
end

function M.process(buf)
  return processes[buf]
end

local function local_job(buf)
  if type(buf) ~= "number" or not api.nvim_buf_is_valid(buf) then return end
  local job = vim.b[buf].terminal_job_id
  return type(job) == "number" and job > 0 and job or nil
end

function M.running(buf)
  if type(buf) ~= "number" or not api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "terminal" then return false end
  if processes[buf] then return processes[buf].running(buf) end
  local pane = tmux.for_buffer(buf)
  if pane then
    if pane.process and pane.process.running then return pane.process.running(buf) end
    return pane.client ~= nil and pane.client.job ~= nil
  end
  local job = local_job(buf)
  if not job then return false end
  local ok, status = pcall(vim.fn.jobwait, { job }, 0)
  return ok and status[1] == -1
end

function M.send(buf, bytes)
  if processes[buf] and processes[buf].send then return processes[buf].send(buf, bytes) end
  local pane = tmux.for_buffer(buf)
  if pane then return tmux.input(pane, bytes) end
  local job = local_job(buf)
  if not job then return false end
  local ok, result = pcall(vim.fn.chansend, job, bytes)
  return ok and result > 0
end

function M.stop(buf)
  if processes[buf] then return processes[buf].stop(buf) end
  local pane = tmux.for_buffer(buf)
  if pane then return pane.process and pane.process.stop(buf) or false end
  local job = local_job(buf)
  return job ~= nil and vim.fn.jobstop(job) == 1
end

function M.request_title(sequence)
  return sequence and sequence:match("^\27%][02];(.*)$")
end

local window_options = {
  breakindent = false,
  colorcolumn = "",
  concealcursor = "",
  conceallevel = 0,
  cursorbind = false,
  cursorcolumn = false,
  cursorline = false,
  diff = false,
  foldcolumn = "0",
  foldenable = false,
  foldexpr = "0",
  foldmethod = "manual",
  linebreak = false,
  list = false,
  number = false,
  relativenumber = false,
  scrollbind = false,
  scrolloff = 0,
  signcolumn = "no",
  smoothscroll = false,
  spell = false,
  statuscolumn = "",
  winblend = 0,
  winfixbuf = false,
  winfixheight = false,
  winfixwidth = false,
  wrap = false,
}

function M.configure_buffer(buf)
  pcall(vim.treesitter.stop, buf)
  pcall(api.nvim_buf_call, buf, function()
    vim.bo.syntax = ""
    vim.b.matchparen_timeout = 0
    vim.b.matchparen_insert_timeout = 0
  end)
end

-- Window-local options also become the window's default, so a buffer entering it for the first
-- time gets no editor columns either. Global-local ones stay local: their default is every window's.
local function apply_window_options(win)
  for name, value in pairs(window_options) do
    local global_local = api.nvim_get_option_info2(name, {}).global_local
    pcall(api.nvim_set_option_value, name, value, { win = win, scope = global_local and "local" or nil })
  end
end

function M.configure_window(win, highlights)
  if not win or not api.nvim_win_is_valid(win) then return end
  local buf = api.nvim_win_get_buf(win)
  if vim.bo[buf].buftype == "terminal" then M.configure_buffer(buf) end
  apply_window_options(win)
  api.nvim_set_option_value("winhighlight", highlights, { win = win, scope = "local" })
end

-- A new window shows the current buffer until its own is set, and Neovim sizes a terminal to the
-- largest window showing it. Opened from a terminal, a taller or wider window resizes that
-- terminal and back within one call: its screen is rewrapped, and a backend has to send it whole
-- again, which the program sees as two resizes. So the window opens from one with no terminal.
function M.new_window(buf, enter, config)
  if vim.bo.buftype ~= "terminal" then return api.nvim_open_win(buf, enter, config) end
  local from = vim.iter(api.nvim_tabpage_list_wins(0)):find(function(win)
    return vim.bo[api.nvim_win_get_buf(win)].buftype ~= "terminal" and not vim.wo[win].winfixbuf
  end)
  if not from then return api.nvim_open_win(buf, enter, config) end
  local win = api.nvim_win_call(from, function() return api.nvim_open_win(buf, false, config) end)
  if enter then api.nvim_set_current_win(win) end
  return win
end

-- Panel floats are plain windows, not style "minimal": Neovim saves a buffer's window options when
-- it leaves a plain window and restores them when it comes back, but never for a minimal one. A
-- terminal that comes back without its winbar gets one more row for a moment, and Neovim pulls a
-- scrollback line onto its screen that tmux does not have. The buffer enters only after the
-- window has the options that "minimal" would set.
function M.open_window(buf, enter, config)
  local placeholder = api.nvim_create_buf(false, true)
  vim.bo[placeholder].bufhidden = "wipe"
  local win = M.new_window(placeholder, enter, config)
  apply_window_options(win)
  -- A float starts with the options of the window it opens from.
  api.nvim_set_option_value("winbar", "", { win = win, scope = "local" })
  if buf then api.nvim_win_set_buf(win, buf) end
  return win
end

function M.live_topline(win, buf)
  local lines = api.nvim_buf_line_count(buf)
  local height = math.max(1, api.nvim_win_get_height(win))
  local start = math.max(0, lines - height)
  local tail = api.nvim_buf_get_lines(buf, start, lines, false)
  local last = lines
  while last > start + 1 and tail[last - start] == "" do last = last - 1 end
  return math.max(1, last - height + 1)
end

function M.save_view(win, buf)
  if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= buf or vim.bo[buf].buftype ~= "terminal" then return end
  local pane = tmux.for_buffer(buf)
  if pane then return tmux.save_view(pane, win) end
  local ok, view = pcall(api.nvim_win_call, win, vim.fn.winsaveview)
  if ok then
    vim.b[buf].luanphan_terminal_view = { follow = view.topline >= M.live_topline(win, buf), view = view }
  end
end

function M.track_view(buf, group)
  api.nvim_create_autocmd({ "WinLeave", "BufWinLeave" }, {
    buffer = buf,
    group = group,
    callback = function() M.save_view(api.nvim_get_current_win(), buf) end,
  })
end

function M.is_scrolled(buf)
  local pane = tmux.for_buffer(buf)
  if pane then return pane.follow_live == false end
  local saved = vim.b[buf].luanphan_terminal_view
  return type(saved) == "table" and saved.follow == false
end

function M.show_view(win, buf, opened)
  if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= buf then return end
  if processes[buf] and processes[buf].show_view then return processes[buf].show_view(win, buf, opened) end
  local pane = tmux.for_buffer(buf)
  if pane then return tmux.show_view(pane, win) end
  local job = vim.b[buf].terminal_job_id
  if type(job) ~= "number" or job <= 0 then return end
  local saved = vim.b[buf].luanphan_terminal_view
  if opened and type(saved) == "table" and saved.follow == false and type(saved.view) == "table" then
    pcall(api.nvim_win_call, win, function() vim.fn.winrestview(saved.view) end)
  end
  local width, height = tmux.grid_size(win)
  local previous = vim.b[buf].luanphan_terminal_grid
  if type(previous) == "table" and previous.width == width and previous.height == height then return end
  if pcall(vim.fn.jobresize, job, width, height) then
    vim.b[buf].luanphan_terminal_grid = { width = width, height = height }
  end
end

function M.set_reference_cwd(buf, cwd)
  if cwd and cwd ~= "" then require("luanphan.terminal_references").attach(buf, cwd) end
end

function M.bind_navigation(buf, navigate)
  local opts = { buffer = buf, silent = true, nowait = true }
  require("luanphan.keybindings").bind_buffer(buf, "pane_focus", function(map)
    local nav = require("luanphan.keybindings").read().view_container_navigation
    for direction, name in pairs({ h = "left", j = "down", k = "up", l = "right" }) do
      map("n", nav["focus_pane_" .. name], function()
        local win = api.nvim_get_current_win()
        if api.nvim_win_get_buf(win) == buf then navigate(win, direction) end
      end, opts)
    end
  end)
end

-- With `fit_first`, a reused window keeps its old buffer: the caller's layout resizes the window
-- and then puts the terminal in. Entering at the old size would make Neovim rewrap it twice.
function M.mount(buf, win, open, prepare, highlights, fit_first, fit_new)
  -- Open the window empty: the panel fits it around its sidebar before the terminal enters.
  local reused = win and api.nvim_win_is_valid(win)
  if not reused then win = open() end
  -- Drop editor columns first: a narrower window would make Neovim rewrap the terminal and move its cursor.
  M.configure_window(win, highlights)
  -- The caller's layout puts the terminal in once the window has its size: with fit_first for a
  -- reused window, with fit_new for a new one. A new window opens at the whole panel's size; a
  -- terminal that is one of several tiles would be resized to that for a moment, and a backend
  -- that follows sizes would paint it again.
  local fit = (reused and fit_first) or (not reused and fit_new)
  if api.nvim_win_get_buf(win) ~= buf and not fit then api.nvim_win_set_buf(win, buf) end
  prepare(win)
  api.nvim_set_current_win(win)
  M.configure_window(win, highlights)
  return win
end

function M.focus_input(win, buf, view_mode)
  local function focused()
    return api.nvim_get_current_win() == win and api.nvim_win_get_buf(win) == buf
  end
  if view_mode then
    vim.schedule(function() if focused() then vim.cmd.stopinsert() end end)
  elseif not M.is_scrolled(buf) then
    vim.defer_fn(function() if focused() then vim.cmd.startinsert() end end, 10)
  end
end

function M.is_closing_tile(win)
  return closing_tiles[vim.w[win].luanphan_view_anchor]
end

-- Another pane is shown before the closing one's replacement took over: the panel is laid out for it.
function M.clear_closing_tile(win)
  local anchor = vim.w[win].luanphan_view_anchor
  if anchor then closing_tiles[anchor] = nil end
end

function M.bind_process(buf, group, process, on_close, replacement)
  local windows = require("luanphan.view_container.window")
  process.on_exit(buf, function()
    local win = vim.fn.win_findbuf(buf)[1]
    local anchor = win and vim.w[win].luanphan_view_anchor
    -- The only tile on screen always gives its place to another pane: without one the panel closes.
    local alone = anchor and not vim.iter(windows.group_windows(anchor)):any(function(other)
      return other ~= win and vim.w[other].luanphan_view_anchor == anchor
    end)
    local action = win and (not anchor or alone or win == api.nvim_get_current_win()) and replacement(buf)
    -- Give the replacement a chance to take focus before a resize rebuilds the panel.
    if action and anchor then closing_tiles[anchor] = true end
    on_close(buf)
    vim.schedule(function()
      if action and anchor then closing_tiles[anchor] = nil end
      local function showing()
        return win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf
      end
      if action and showing() then pcall(action) end
      if showing() then
        if anchor and win ~= anchor then
          pcall(api.nvim_win_close, win, true)
        else
          pcall(windows.close_window, win)
        end
      end
      if api.nvim_buf_is_valid(buf) then pcall(api.nvim_buf_delete, buf, { force = true }) end
    end)
  end)
  api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    once = true,
    callback = function()
      if type(vim.v.exiting) == "number" or not process.running(buf) then return end
      on_close(buf)
      vim.schedule(function() process.stop(buf) end)
    end,
  })
  M.bind_quit(buf, group, function(direct)
    if not process.running(buf) then return end
    local action = direct and replacement(buf)
    return function()
      if process.stop(buf) and action then pcall(action) end
    end
  end)
end

function M.bind_quit(buf, group, prepare)
  api.nvim_create_autocmd({ "CmdlineLeave", "QuitPre" }, {
    buffer = buf,
    group = group,
    callback = function(event)
      local typed = event.event == "CmdlineLeave"
      if typed then
        if vim.fn.getcmdtype() ~= ":" or vim.v.event.abort then return end
        local command = vim.trim(vim.fn.getcmdline()):gsub("!$", "")
        if command == "" or not vim.startswith("quit", command) then return end
      end
      local close = prepare(not typed)
      if not close then return end
      if typed then vim.cmd("let v:event.abort = v:true") end
      local win = api.nvim_get_current_win()
      vim.schedule(function()
        if type(vim.v.exiting) == "number" then return end
        -- A quit that left the window open did not ask to close this terminal: leaving Neovim
        -- (:qa, closing the app) that waits for an answer about unsaved files, or was refused.
        -- A refused :qa can even show the unsaved file in this window, to ask about it.
        if not typed and api.nvim_win_is_valid(win) then return end
        close()
      end)
    end,
  })
end

return M
