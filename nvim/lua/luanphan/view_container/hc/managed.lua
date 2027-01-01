-- Panel backend on herdr-core (`hc`): one hc terminal per pane, shown in a plain Neovim terminal
-- running `hc attach`. hc passes the program's output through unchanged, so Neovim's terminal
-- handles titles, modes, mouse and scrollback itself, as with tmux control mode. Other hc clients
-- (the herdr app) can attach to the same terminals. Pane metadata lives in an hc label.
local api, uv = vim.api, vim.uv
local atomic_file = require("luanphan.atomic_file")
local backend_panes = require("luanphan.view_container.backend_panes")
local drawn_cursor = require("luanphan.view_container.drawn_cursor")
local hc_events = require("luanphan.view_container.hc.events")
local hc_layout = require("luanphan.view_container.hc.layout")
local hc_screen = require("luanphan.view_container.hc.screen")
local terminal_references = require("luanphan.terminal_references")
local terminal_repeat = require("luanphan.view_container.terminal_repeat")

local M = {}

-- A new terminal runs this, which waits for its launch file: the panel writes it once its attach
-- has given the terminal the window's size. The file sets Neovim's environment and the command.
local launcher = [[
f=$1
i=0
while [ ! -e "$f" ]; do
  i=$((i + 1))
  [ "$i" -gt 600 ] && exit 1
  sleep 0.05
done
. "$f" || exit
rm -f -- "$f"
exec "$@"
]]

function M.create(opts)
  local state = (opts.state_key and vim[opts.state_key]) or { buffers = {} }
  if opts.state_key then vim[opts.state_key] = state end
  local backend = { state = state }
  local binary = opts.binary or "herdr-core"
  local panel_label = "luanphan-panel=" .. opts.panel
  local script = vim.fn.stdpath("state") .. "/hc-launch.sh"
  local store_path = vim.fn.stdpath("state") .. "/hc-" .. opts.panel .. ".json"

  local function scrollback_limit()
    return opts.scrollback or require("luanphan.global_settings").current().agents.scrollback
  end

  local function idle_detach_ms()
    if opts.idle_detach_ms ~= nil then return opts.idle_detach_ms end
    return math.floor(require("luanphan.global_settings").current().agents.idle_detach_minutes * 60 * 1000)
  end

  local function environment()
    local env = vim.fn.environ()
    env.TMUX, env.TMUX_PANE = nil, nil
    if opts.session then env.HC_SESSION = opts.session end
    return env
  end

  local function decode(text)
    if type(text) ~= "string" or text == "" then return nil end
    local ok, value = pcall(vim.json.decode, text)
    return ok and type(value) == "table" and value or nil
  end

  local function run(args)
    local ok, job = pcall(vim.system, vim.list_extend({ binary }, args), { text = true, clear_env = true, env = environment() })
    if not ok then return nil, job end
    local result = job:wait(5000)
    if result.code ~= 0 then return nil, vim.trim((result.stderr or "") .. (result.stdout or "")) end
    return decode(result.stdout) or {}, result.stdout
  end

  local function run_async(args)
    pcall(vim.system, vim.list_extend({ binary }, args), { text = true, clear_env = true, env = environment() })
  end

  -- A terminal of another machine the core is linked to (its address is "name/t7") belongs to
  -- that machine's own Neovim.
  local function elsewhere(address)
    return address:find("/", 1, true) ~= nil
  end

  local function rpc_command(method, params)
    return { binary, "connect" }, {
      text = true, clear_env = true, env = environment(),
      stdin = vim.json.encode({ jsonrpc = "2.0", id = 1, method = method, params = params }) .. "\n",
    }
  end

  local function rpc_reply(result)
    return decode(vim.split(result.stdout or "", "\n")[1]) or {}
  end

  local function rpc(method, params, callback)
    local command, options = rpc_command(method, params)
    local ok = pcall(vim.system, command, options, vim.schedule_wrap(function(result) callback(rpc_reply(result)) end))
    if not ok then callback({}) end
  end

  -- Writes changed metadata once, after a burst of updates.
  local pending, label_timer = {}, nil
  local function flush_labels()
    if label_timer then vim.fn.timer_stop(label_timer) end
    label_timer = nil
    for address, data in pairs(pending) do run_async({ "label", address, "luanphan=" .. vim.json.encode(data) }) end
    pending = {}
  end
  local function persist(pane)
    pending[pane.address] = pane.data
    if label_timer then vim.fn.timer_stop(label_timer) end
    label_timer = vim.fn.timer_start(250, flush_labels)
  end

  local tracker, detached, sync_idle_timer
  local last_ls_check = 0

  local layout = hc_layout.create({
    state = state,
    app_layout = opts.app_layout,
    binary = binary,
    environment = environment,
    rpc = rpc,
    rpc_command = rpc_command,
    rpc_reply = rpc_reply,
    on_placed = function(address)
      if tracker then tracker.consider(address) end
    end,
    has_external = function()
      return tracker ~= nil and tracker.has_external()
    end,
  })

  tracker = hc_events.create({
    state = state,
    panel = opts.panel,
    panel_label = panel_label,
    binary = binary,
    environment = environment,
    decode = decode,
    run_async = run_async,
    elsewhere = elsewhere,
    persist = persist,
    detached = function(pane) detached(pane) end,
    on_stream_start = function() last_ls_check = 0 end,
    layout = layout,
  })

  backend.on_pages = layout.on_pages
  backend.page_info = layout.page_info
  backend.rename_page = layout.rename_page
  backend.order_pages = layout.order_pages
  backend.on_status = tracker.on_status
  backend.on_external = tracker.on_external
  backend.shows_commands = tracker.shows_commands
  backend.reports_status = tracker.reports_status

  -- The window order is this Neovim's layout, so it stays in a local file.
  function backend.load_window_order()
    if not uv.fs_stat(store_path) then return end
    local ok, lines = pcall(vim.fn.readfile, store_path)
    local data = ok and decode(table.concat(lines, "\n"))
    if data and vim.islist(data.window_order) then return data.window_order end
  end

  function backend.save_window_order(order)
    return atomic_file.write_sync(store_path, vim.json.encode({ window_order = order }) .. "\n", 420)
  end

  function backend.queue_pane_order(buf, position)
    local pane = state.buffers[buf]
    if not pane then return end
    pane.data.pane_order = position
    persist(pane)
  end

  local function finish(pane, lost)
    local buf = pane.bufnr
    if state.buffers[buf] ~= pane then return end
    state.buffers[buf], state.pane_index = nil, nil
    pane.flush_output = nil
    if pane.job then pcall(vim.fn.jobstop, pane.job) end
    if sync_idle_timer then sync_idle_timer() end
    if api.nvim_buf_is_valid(buf) and not state.leaving then
      vim.b[buf].luanphan_view_backend_lost = lost
      if pane.on_exit then pane.on_exit() end
    end
  end

  local function launch_file(path, command)
    local lines = { "unset TMUX TMUX_PANE TERM_PROGRAM TERM_PROGRAM_VERSION VIM VIMRUNTIME NVIM MYVIMRC",
      "export TERM=xterm-256color" }
    local env = environment()
    env.TERM, env.PWD, env.SHLVL, env._, env.VIM, env.VIMRUNTIME, env.NVIM, env.MYVIMRC = nil, nil, nil, nil, nil, nil, nil, nil
    if env.TERM_PROGRAM == "tmux" then env.TERM_PROGRAM, env.TERM_PROGRAM_VERSION = nil, nil end
    if vim.o.termguicolors then
      env.NO_COLOR, env.COLORTERM = nil, "truecolor"
      lines[#lines + 1] = "unset NO_COLOR"
    end
    for name, value in pairs(env) do
      if name:match("^[%a_][%w_]*$") then lines[#lines + 1] = "export " .. name .. "=" .. vim.fn.shellescape(value) end
    end
    lines[#lines + 1] = "set -- " .. table.concat(vim.tbl_map(vim.fn.shellescape, command), " ")
    return atomic_file.write_sync(path, table.concat(lines, "\n") .. "\n", 384)
  end

  -- The attach ended: the program exited (the terminal is gone with --rm), or this client was
  -- detached. A detached pane is dropped here; the next restore adopts it again.
  -- "Not found" alone does not say the program exited: a core that was stopped has lost its
  -- terminals too, and asking starts a new, empty one. So only a pane that hc says exited or was
  -- closed did; any other is lost, and its saved session is kept.
  detached = function(pane)
    if state.leaving or state.buffers[pane.bufnr] ~= pane then return end
    local info = run({ "get", pane.address, "--json" })
    local live = info and info.state == "live"
    if not live and info then run_async({ "rm", pane.address }) end
    if not live then
      layout.hide(pane.address)
      -- The event can arrive just after the attach ends.
      vim.wait(500, function() return tracker.has_ended(pane.address) or not state.status_job end, 10)
    end
    local reason = tracker.take_ended(pane.address)
    finish(pane, live or not (reason == "exited" or reason == "killed"))
  end

  -- TODO(nvim-terminal-engine): the reattach below exists because libvterm rewraps a pane on every
  -- resize. The libghostty-vt terminal of the next Neovim version keeps windows on the same lines
  -- when resized: recheck whether the reattach, the held first screen and the alternate screen
  -- handling are still needed, and fix them properly then.
  local function window_size(pane)
    local width, height, sole, raw_width, raw_height = backend_panes.terminal_size(pane.bufnr)
    if width and width >= 2 and height >= 2 then return width, height, sole, raw_width, raw_height end
  end

  local refresh, sync_view, paints_cursor

  local function attach_ended(pane, job)
    if pane.job ~= job then return end
    pane.job = nil
    vim.schedule(function() detached(pane) end)
  end

  local function is_visible(pane)
    local win = pane.checked_win
    if win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == pane.bufnr then
      return true
    end
    return vim.fn.bufwinid(pane.bufnr) ~= -1
  end

  -- Neovim's terminal only keeps a window pinned to the bottom across `CSI 3 J` (scrollback
  -- clear) when the window cursor is on the very last buffer line. Inline TUIs whose input prompt
  -- sits a few rows above the bottom leave `lnum < line_count` even when `topline` is at the
  -- bottom, so every full-clear reprint snaps unfocused / normal-mode windows back to line 1.
  -- Pin `lnum` to the bottom before the write for live-following windows, and preserve distance
  -- from the bottom for windows intentionally scrolled into scrollback.
  local function preserve_clear_views(pane)
    local buf = pane.bufnr
    if not buf or not api.nvim_buf_is_valid(buf) then return end
    local wins = vim.fn.win_findbuf(buf)
    if #wins == 0 then return end
    local prev_lines = api.nvim_buf_line_count(buf)
    local cur_win = api.nvim_get_current_win()
    local in_term = api.nvim_get_mode().mode == "t"
    local tracked
    local terminal = require("luanphan.view_container.terminal")
    for _, win in ipairs(wins) do
      if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf and not (win == cur_win and in_term) then
        local live_top = terminal.live_topline(win, buf)
        local ok, view = pcall(api.nvim_win_call, win, vim.fn.winsaveview)
        if ok and view then
          tracked = tracked or {}
          if view.topline >= live_top then
            if view.lnum < prev_lines then
              pcall(api.nvim_win_call, win, function()
                vim.fn.winrestview({ topline = view.topline, lnum = prev_lines, col = 0, leftcol = 0 })
              end)
            end
            tracked[#tracked + 1] = { win = win, follow = true }
          else
            tracked[#tracked + 1] = {
              win = win,
              follow = false,
              from_bottom = math.max(0, prev_lines - view.topline),
              offset = math.max(0, view.lnum - view.topline),
              col = view.col or 0,
            }
          end
        end
      end
    end
    if tracked then pane.pending_clear_views = tracked end
  end

  local function restore_clear_views(pane, views)
    local buf = pane.bufnr
    if state.buffers[buf] ~= pane or not api.nvim_buf_is_valid(buf) then return end
    local new_lines = api.nvim_buf_line_count(buf)
    local cur_win = api.nvim_get_current_win()
    local in_term = api.nvim_get_mode().mode == "t"
    local terminal = require("luanphan.view_container.terminal")
    for _, item in ipairs(views) do
      local win = item.win
      if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf and not (win == cur_win and in_term) then
        if item.follow then
          local top = terminal.live_topline(win, buf)
          local cell = pane.drawn and pane.drawn.cell
          local lnum = cell and math.min(new_lines, top + cell[1] - 1) or new_lines
          local col = cell and math.max(0, cell[2] - 1) or 0
          pcall(api.nvim_win_call, win, function()
            vim.fn.winrestview({ topline = top, lnum = lnum, col = col, leftcol = 0 })
          end)
        else
          local height = api.nvim_win_get_height(win)
          local max_top = math.max(1, new_lines - height + 1)
          local target_top = math.max(1, math.min(max_top, new_lines - item.from_bottom))
          local target_lnum = math.min(new_lines, target_top + item.offset)
          pcall(api.nvim_win_call, win, function()
            vim.fn.winrestview({ topline = target_top, lnum = target_lnum, col = item.col, leftcol = 0 })
          end)
        end
      end
    end
  end

  -- Feeds attach output to the terminal. A program that paints its own cursor gets the
  -- terminal's real one put on it while visible (see drawn_cursor.lua); hidden panes skip
  -- cursor tracking and position queries so background output does not do extra channel writes.
  local function show_output(pane, job, chunk)
    chunk = terminal_repeat.expand(chunk)
    if chunk:find("\27[3J", 1, true) then preserve_clear_views(pane) end
    local track = paints_cursor ~= nil and paints_cursor(pane.data.kind) and is_visible(pane)
    local alt = drawn_cursor.write(pane.drawn, pane.term, chunk, track)
    terminal_references.record_links(pane.bufnr, chunk)
    if alt ~= nil then
      -- The attach's first screen is whole; a later return to the main screen after an
      -- attach during a full-screen program shows Neovim's stale copy, so attach again.
      if pane.painted == job and pane.alt and not alt and pane.stale_main then
        pane.stale_main = nil
        vim.schedule(function() pane.dirty = true; refresh(pane) end)
      end
      pane.alt = alt
    end
    local launch = pane.launch
    if launch and not launch.written then
      launch.written = true
      if not launch_file(launch.path, launch.command) then
        vim.notify("herdr-core: could not write the launch file", vim.log.levels.ERROR)
      end
      if sync_idle_timer then sync_idle_timer() end
    end
  end

  local screen_deps = {
    state = state,
    binary = binary,
    environment = environment,
    is_visible = is_visible,
    show_output = show_output,
    sync_view = function(pane) sync_view(pane) end,
    attach_ended = attach_ended,
  }

  local function connect(pane, width, height, history, replaced)
    return hc_screen.connect(pane, width, height, history, replaced, screen_deps)
  end

  -- Attaches again at the window's size, when Neovim's copy may differ from hc's (pane.dirty) or
  -- that size is not the attach's.
  refresh = function(pane)
    -- A job started while Neovim ends its jobs is one it waits for forever.
    if not pane.job or state.leaving then return end
    local width, height = window_size(pane)
    if not width then return end
    if not pane.dirty and width == pane.width and height == pane.height then return end
    pane.dirty = nil
    if pane.alt then pane.stale_main = true end
    local old = pane.job
    -- hc's first screen leaves the alternate screen, which restores the saved cursor: save a
    -- visible one first, or Neovim hides the cursor.
    pcall(api.nvim_chan_send, pane.term, "\27[?25h\0277")
    if not connect(pane, width, height, 0, old) then
      pane.job = nil
      attach_ended(pane, nil)
    end
  end

  local function settle_then_refresh(pane)
    if pane.settle then vim.fn.timer_stop(pane.settle) end
    pane.settle = vim.fn.timer_start(60, function()
      pane.settle = nil
      if state.buffers[pane.bufnr] == pane then refresh(pane) end
    end)
  end

  -- Keeps a window showing a live terminal at the bottom of scrollback (instead of Neovim's
  -- default line 1 on a newly filled buffer), while respecting an explicit user scrollback view.
  sync_view = function(pane, target_win, opened)
    local buf = pane.bufnr
    if not buf or not api.nvim_buf_is_valid(buf) then return end
    local saved = vim.b[buf].luanphan_terminal_view
    local scrolled = type(saved) == "table" and saved.follow == false
    local wins = target_win and { target_win } or vim.fn.win_findbuf(buf)
    for _, win in ipairs(wins) do
      if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
        if scrolled then
          if opened and type(saved.view) == "table" then
            pcall(api.nvim_win_call, win, function() vim.fn.winrestview(saved.view) end)
          end
        elseif not (win == api.nvim_get_current_win() and api.nvim_get_mode().mode == "t") then
          local lines = api.nvim_buf_line_count(buf)
          local height = api.nvim_win_get_height(win)
          local top = math.max(1, lines - height + 1)
          pcall(api.nvim_win_call, win, function()
            local view = vim.fn.winsaveview()
            if view.topline < top or view.lnum < top then
              local cell = pane.drawn and pane.drawn.cell
              local lnum = cell and math.min(lines, top + cell[1] - 1) or lines
              local col = cell and math.max(0, cell[2] - 1) or 0
              vim.fn.winrestview({ topline = top, lnum = lnum, col = col, leftcol = 0 })
            end
          end)
        end
      end
    end
  end

  local function start_pending(pane, width, height)
    pane.pending_attach = nil
    pane.dirty = nil
    pane.seen = true
    local limit = scrollback_limit()
    if api.nvim_buf_is_valid(pane.bufnr) then vim.bo[pane.bufnr].scrollback = limit end
    if not connect(pane, width, height, limit) then
      attach_ended(pane, nil)
      return false
    end
    return true
  end

  -- Neovim rewraps a terminal as soon as a window showing it changes size, even when the change
  -- is undone at once, and hc never learns of it. A pane whose terminal was at another size than
  -- its attach's is dirty: it attaches again once the layout settles, or when it is next shown.
  -- A pane that only went out of view and came back is untouched, so showing it costs nothing.
  local function check_size(pane, win)
    if win and pane.seen and not pane.dirty and not pane.pending_attach and pane.checked_win == win
      and api.nvim_win_get_width(win) == pane.win_width
      and api.nvim_win_get_height(win) == pane.win_height
    then
      return
    end
    local width, height, sole, raw_width, raw_height = window_size(pane)
    if not width then
      pane.checked_win = nil
      if pane.job and not pane.hidden_since then pane.hidden_since = uv.now() end
      if sync_idle_timer then sync_idle_timer() end
      return
    end
    if pane.hidden_since then
      pane.hidden_since = nil
      if sync_idle_timer then sync_idle_timer() end
    end
    if pane.pending_attach then
      pane.checked_win = nil
      start_pending(pane, width, height)
      return
    end
    if width ~= pane.width or height ~= pane.height then pane.dirty = true end
    local first = not pane.seen
    pane.seen = true
    if not pane.dirty and sole then
      pane.checked_win, pane.win_width, pane.win_height = sole, raw_width, raw_height
    else
      pane.checked_win = nil
    end
    if not (pane.dirty and pane.job) or pane.settle then return end
    -- A pane that attached before its first window has another size: attach at the window's size
    -- once the code that opened the window returns. The new attach holds its screen until whole
    -- so it replaces the old frame in one paint without a blank wipe or cursor jump.
    if first and pane.whole == pane.job then
      return vim.schedule(function() refresh(pane) end)
    end
    vim.schedule(function() settle_then_refresh(pane) end)
  end

  local function check_sizes()
    for _, pane in pairs(state.buffers) do check_size(pane) end
  end

  function backend.show_view(win, buf, opened)
    local pane = state.buffers[buf]
    if not pane then return end
    if pane.flush_output then pane.flush_output() end
    check_size(pane)
    sync_view(pane, win, opened)
  end

  -- Each redraw too, measured during it: a size can change and change back between autocmds.
  local size_watch = api.nvim_create_namespace(opts.augroup .. "Size")
  api.nvim_set_decoration_provider(size_watch, {
    on_win = function(_, win, buf)
      local pane = state.buffers[buf]
      if pane then check_size(pane, win) end
      return false
    end,
  })

  function backend.send(buf, bytes)
    local pane = state.buffers[buf]
    if not pane then return false end
    if pane.pending_attach then
      local width, height = window_size(pane)
      if not start_pending(pane, width or pane.width or 80, height or pane.height or 24) then return false end
    end
    if not pane.job then return false end
    if pane.end_resize_hold then pane.end_resize_hold() end
    local ok, sent = pcall(vim.fn.chansend, pane.job, bytes)
    return ok and sent > 0
  end

  -- test(kind) tells whether that kind of program hides the cursor and paints its own.
  function backend.paints_cursor(test)
    paints_cursor = test
  end

  local function attach(buf, record, launch)
    record.bufnr, record.process = buf, backend
    state.buffers[buf], state.pane_index = record, nil
    tracker.watch()
    local status = tracker.status_of(record.address)
    if status then tracker.tell_status(record, status) end
    tracker.tell_command(record.address, true)
    local vars = vim.b[buf]
    vars.luanphan_persist_term = true
    vars.luanphan_hc_terminal, vars.luanphan_view_kind, vars.luanphan_view_cwd = record.address, record.data.kind, record.data.cwd
    local limit = scrollback_limit()
    vim.bo[buf].scrollback = limit
    record.term = api.nvim_open_term(buf, {
      force_crlf = false,
      on_input = function(_, _, _, data)
        if record.drawn then data = drawn_cursor.take_answers(record.drawn, data) end
        if record.job and data ~= "" then
          if record.end_resize_hold then record.end_resize_hold() end
          pcall(vim.fn.chansend, record.job, data)
        end
      end,
    })
    pcall(api.nvim_chan_send, record.term, "\0277")
    -- hc asks for the terminal's colors as it attaches, and gives its programs the answer.
    require("luanphan.terminal_colors").reply_to(buf, function(data)
      if record.job then pcall(vim.fn.chansend, record.job, data) end
    end)
    -- Output only changes or appends lines, and scrollback is trimmed at the top. Lines removed
    -- further down mean Neovim resized the terminal and back, with no size left to notice.
    -- Before an attach's first screen they do not matter: that screen replaces what was resized.
    api.nvim_buf_attach(buf, false, {
      on_lines = function(_, _, _, first, last, new_last)
        if state.buffers[buf] ~= record then return true end
        local pending_views = record.pending_clear_views
        if pending_views then
          record.pending_clear_views = nil
          vim.schedule(function() restore_clear_views(record, pending_views) end)
        end
        if new_last < last and first > 0 and not record.dirty and record.job and record.painted == record.job then
          record.dirty = true
          vim.schedule(function() check_size(record) end)
        end
      end,
    })
    local width, height = window_size(record)
    record.launch = launch
    if not width and not launch then
      -- Defer attaching adopted panes until their first window opens at its exact size: attaching
      -- into a hidden 80x24 buffer at hc's unattached 200x120 size would force a second attach and
      -- full redraw on first show.
      record.pending_attach = true
      require("luanphan.view_container.terminal").register(buf, backend)
      return true
    end
    if not width then width, height = record.width or 80, record.height or 24 end
    if not connect(record, width, height, limit) then
      state.buffers[buf] = nil
      return false
    end
    require("luanphan.view_container.terminal").register(buf, backend)
    return true
  end

  function backend.launch(buf, command, data, width, height, position)
    atomic_file.write_sync(script, launcher, 420)
    data.pane_order = position
    local path = vim.fn.tempname() .. "-hc-launch"
    local info, err = run({
      "run", "--bg", "--json", "--rm", "--no-parent", "--no-notify", "--cwd", data.cwd,
      "--label", panel_label, "--label", "luanphan=" .. vim.json.encode(data),
      "--", "/bin/sh", script, path,
    })
    if not info or not info.address then return false, err end
    local record = { address = info.address, width = width, height = height, data = data }
    local attached = attach(buf, record, { path = path, command = command })
    if not attached then run({ "kill", record.address }) end
    if attached then layout.place(record.address, data, true) end
    return attached
  end

  -- Adopts this panel's live terminals that no buffer shows yet, including ones another Neovim
  -- started or one whose attach was detached.
  -- Runs on every panel toggle. Only the first listing blocks; later reconciliation runs at most
  -- every 15s while `hc events` is live so toggles and pane switches never call `uv_spawn` on hot paths.
  local listed, unknown_seen, checking
  local LS_CHECK_INTERVAL_MS = 15000

  local function adopt_async(address, callback)
    pcall(vim.system, { binary, "get", address, "--json" },
      { text = true, clear_env = true, env = environment(), timeout = 5000 }, function(result)
      local info = decode(result.stdout)
      vim.schedule(function()
        if state.leaving or not info or info.state ~= "live" or tracker.pane_at(address) then return end
        local record = tracker.record_of(info)
        if record then callback(layout.settle_page(record)) end
      end)
    end)
  end

  function backend.restore(callback)
    layout.read_first()
    -- What the event stream already told needs no listing: asking hc takes a noticeable moment.
    -- A listing is still made periodically (or when the stream is down) to catch anything missed.
    if not listed and not unknown_seen and not state.known_all then
      if not state.status_job then tracker.watch() end
      vim.wait(3000, function() return state.known_all or not state.status_job end, 10)
    end
    if state.known_all and state.status_job and not unknown_seen then
      local shown, addresses = {}, vim.tbl_keys(tracker.known)
      table.sort(addresses)
      for _, pane in pairs(state.buffers) do shown[pane.address] = true end
      for _, address in ipairs(addresses) do
        local item = tracker.known[address]
        if item.live and not shown[address] and item.labels["luanphan-panel"] == opts.panel then
          local record = tracker.record_of({
            address = address, labels = item.labels, cols = item.cols, rows = item.rows, title = item.title,
          })
          if record then callback(layout.settle_page(record)) end
        end
      end
      listed = true
    end
    unknown_seen = nil
    if listed then
      if checking then return end
      local now = uv.now()
      if state.status_job and state.known_all and last_ls_check > 0 and (now - last_ls_check) < LS_CHECK_INTERVAL_MS then
        return
      end
      last_ls_check = now
      checking = pcall(vim.system, { binary, "ls", "--json", "--label", panel_label },
        { text = true, clear_env = true, env = environment(), timeout = 5000 }, function(result)
        local list = decode(result.stdout)
        vim.schedule(function()
          checking = false
          if state.leaving or not listed then return end
          local shown = {}
          for _, pane in pairs(state.buffers) do shown[pane.address] = true end
          for _, item in ipairs(list and list.terminals or {}) do
            if item.state == "live" and not shown[item.address] and not elsewhere(item.address)
              and not (tracker.known[item.address] and state.known_all) then
              adopt_async(item.address, callback)
            end
          end
        end)
      end)
      return
    end
    local list = run({ "ls", "--json", "--label", panel_label })
    if not list then return end
    listed = true
    last_ls_check = uv.now()
    local shown = {}
    for _, pane in pairs(state.buffers) do shown[pane.address] = true end
    for _, item in ipairs(list.terminals or {}) do
      if item.state == "live" and not shown[item.address] and not elsewhere(item.address) then
        local info = run({ "get", item.address, "--json" })
        local record = info and tracker.record_of(info)
        if record then callback(layout.settle_page(record)) end
      end
    end
  end

  function backend.adopt(buf, record)
    local title = record.title or record.data.title
    if title then vim.b[buf].term_title = title end
    if not attach(buf, record, nil) then return false end
    tracker.follow_program(record.address)
    return true
  end

  function backend.running(buf)
    local pane = state.buffers[buf]
    return pane ~= nil and (pane.job ~= nil or pane.pending_attach == true)
  end

  function backend.panes(kind, cwd) return backend_panes.list(state, kind, cwd) end

  function backend.on_exit(buf, callback)
    local pane = state.buffers[buf]
    if not pane then return false end
    pane.on_exit = callback
    return true
  end

  -- hc has no focus of its own.
  function backend.focus() end

  function backend.stop(buf)
    local pane = state.buffers[buf]
    if not pane then return false end
    run({ "kill", pane.address })
    run_async({ "rm", pane.address })
    layout.hide(pane.address)
    finish(pane, false)
    return true
  end

  function backend.update(buf, changes)
    local pane = state.buffers[buf]
    if not pane then return end
    local updated = vim.tbl_extend("force", pane.data, changes)
    if vim.deep_equal(updated, pane.data) then return end
    if updated.cwd ~= pane.data.cwd then state.pane_index = nil end
    pane.data = updated
    persist(pane)
  end

  local events = api.nvim_create_augroup(opts.augroup, { clear = true })
  -- Not WinNew: a window being opened lists the current buffer for a moment, at the new window's
  -- size. Only a larger one resizes the terminal; the panel's own windows avoid that
  -- (terminal.new_window), and the line watch in `attach` notices any other.
  api.nvim_create_autocmd({ "WinResized", "WinClosed", "VimResized" }, { group = events, callback = check_sizes })
  api.nvim_create_autocmd("BufWinEnter", {
    group = events,
    callback = function(args)
      local pane = state.buffers[args.buf]
      if pane then check_size(pane) end
    end,
  })

  local idle_timer, idle_interval = nil, nil
  local function stop_idle_timer()
    if idle_timer then
      pcall(idle_timer.stop, idle_timer)
      if not idle_timer:is_closing() then pcall(idle_timer.close, idle_timer) end
      idle_timer, idle_interval = nil, nil
    end
    state.idle_timer = nil
  end
  local detach_idle_panes
  local function has_hidden_attached_pane()
    for _, pane in pairs(state.buffers) do
      if pane.job and not pane.pending_attach and (not pane.launch or pane.launch.written)
        and (pane.hidden_since ~= nil or not is_visible(pane)) then
        return true
      end
    end
    return false
  end
  sync_idle_timer = function()
    if state.leaving then stop_idle_timer(); return end
    local limit = idle_detach_ms()
    if limit <= 0 or not has_hidden_attached_pane() then stop_idle_timer(); return end
    local interval = math.min(30000, math.max(50, math.floor(limit / 2)))
    if idle_timer and idle_interval == interval then return end
    stop_idle_timer()
    idle_timer, idle_interval = uv.new_timer(), interval
    state.idle_timer = idle_timer
    idle_timer:start(interval, interval, vim.schedule_wrap(detach_idle_panes))
  end

  -- A window is often resized for the next layout just before it shows another buffer, and this
  -- is the last moment that size can be seen.
  api.nvim_create_autocmd("BufWinLeave", {
    group = events,
    callback = function(event)
      local pane = state.buffers[event.buf]
      if not pane then return end
      check_size(pane)
      if pane.job and idle_detach_ms() > 0 then
        vim.schedule(function()
          if state.buffers[pane.bufnr] == pane and pane.job and not is_visible(pane) and not pane.hidden_since then
            pane.hidden_since = uv.now()
          end
          sync_idle_timer()
        end)
      else
        sync_idle_timer()
      end
    end,
  })

  -- Hidden panes that stay off-screen for `idle_detach_ms()` stop their `hc attach` client and
  -- drop back to `pending_attach` so background PTY output and scrollback stop consuming Neovim's
  -- main thread and RAM. Showing the pane again re-attaches seamlessly via `start_pending`.
  detach_idle_panes = function()
    local limit = idle_detach_ms()
    if state.leaving or limit <= 0 then stop_idle_timer(); return end
    local now = uv.now()
    for _, pane in pairs(state.buffers) do
      if pane.job and not pane.pending_attach and (not pane.launch or pane.launch.written) then
        if is_visible(pane) then
          pane.hidden_since = nil
        else
          pane.hidden_since = pane.hidden_since or now
          if now - pane.hidden_since >= limit then
            local job = pane.job
            pane.job, pane.painted, pane.whole, pane.checked_win = nil, nil, nil, nil
            pane.dirty, pane.hidden_since, pane.pending_attach, pane.flush_output = nil, nil, true, nil
            if pane.settle then vim.fn.timer_stop(pane.settle); pane.settle = nil end
            pcall(vim.fn.jobstop, job)
            if pane.term then pcall(api.nvim_chan_send, pane.term, "\27c\27[3J") end
          end
        end
      end
    end
    sync_idle_timer()
  end

  if state.idle_timer then
    pcall(state.idle_timer.stop, state.idle_timer)
    if not state.idle_timer:is_closing() then pcall(state.idle_timer.close, state.idle_timer) end
    state.idle_timer = nil
  end
  sync_idle_timer()

  -- Back from the herdr app, which may have resized a pane this Neovim shows.
  -- Debounced and batched into one `terminal.list` RPC instead of N `hc get` spawns inside
  -- FocusGained (on macOS with endpoint security, each synchronous posix_spawn stalls the loop).
  local focus_timer, focus_checking = nil, false
  api.nvim_create_autocmd("FocusGained", {
    group = events,
    callback = function()
      if state.leaving or focus_checking then return end
      local any_visible = false
      for _, pane in pairs(state.buffers) do
        if pane.job and is_visible(pane) then any_visible = true; break end
      end
      if not any_visible then return end
      if focus_timer then focus_timer:stop() else focus_timer = uv.new_timer() end
      focus_timer:start(40, 0, vim.schedule_wrap(function()
        if state.leaving or focus_checking then return end
        local visible = {}
        for _, pane in pairs(state.buffers) do
          if pane.job and is_visible(pane) then visible[pane.address] = pane end
        end
        if not next(visible) then return end
        focus_checking = true
        rpc("terminal.list", {}, function(reply)
          focus_checking = false
          local items = reply and type(reply.result) == "table" and reply.result.terminals
          if type(items) ~= "table" then return end
          for _, info in ipairs(items) do
            local pane = type(info) == "table" and visible[info.address]
            if pane and state.buffers[pane.bufnr] == pane and pane.job
              and (info.cols ~= pane.width or info.rows ~= pane.height) then
              pane.dirty = true
              refresh(pane)
            end
          end
        end)
      end))
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = events,
    callback = function()
      state.leaving = true
      stop_idle_timer()
      if focus_timer then focus_timer:stop(); focus_timer:close(); focus_timer = nil end
      if state.status_job then pcall(vim.fn.jobstop, state.status_job) end
      if state.layout_job then pcall(vim.fn.jobstop, state.layout_job) end
      flush_labels()
      -- A tab closed or made just before leaving is still on its way to the layout.
      vim.wait(1000, function() return not layout.is_editing() end, 5)
    end,
  })

  for buf, pane in pairs(state.buffers) do
    pane.process = backend
    require("luanphan.view_container.terminal").register(buf, backend)
  end
  -- A reloaded config starts its own stream: the old one feeds the old callbacks.
  if state.status_job then
    local old = state.status_job
    state.status_job = nil
    pcall(vim.fn.jobstop, old)
  end
  if state.layout_job then
    local old = state.layout_job
    state.layout_job = nil
    pcall(vim.fn.jobstop, old)
  end
  if next(state.buffers) then tracker.watch() end

  return backend
end

return M
