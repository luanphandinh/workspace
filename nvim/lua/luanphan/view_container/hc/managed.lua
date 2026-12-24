-- Panel backend on herdr-core (`hc`): one hc terminal per pane, shown in a plain Neovim terminal
-- running `hc attach`. hc passes the program's output through unchanged, so Neovim's terminal
-- handles titles, modes, mouse and scrollback itself, as with tmux control mode. Other hc clients
-- (the herdr app) can attach to the same terminals. Pane metadata lives in an hc label.
local api, uv = vim.api, vim.uv
local backend_panes = require("luanphan.view_container.backend_panes")
local drawn_cursor = require("luanphan.view_container.drawn_cursor")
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
  local history = 10000
  local script = vim.fn.stdpath("state") .. "/hc-launch.sh"
  local store_path = vim.fn.stdpath("state") .. "/hc-" .. opts.panel .. ".json"

  local function environment()
    local env = vim.fn.environ()
    env.TMUX, env.TMUX_PANE = nil, nil
    if opts.session then env.HC_SESSION = opts.session end
    return env
  end

  local function decode(text)
    local ok, value = pcall(vim.json.decode, text or "")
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

  -- The herdr app shows only terminals in its layout document: spaces > tabs > panes. Each pane
  -- gets a tab in the space for its workspace folder, made when missing.
  local function rpc(method, params)
    local request = vim.json.encode({ jsonrpc = "2.0", id = 1, method = method, params = params }) .. "\n"
    local ok, job = pcall(vim.system, { binary, "connect" }, { text = true, stdin = request, clear_env = true, env = environment() })
    if not ok then return end
    local reply = decode(vim.split(job:wait(5000).stdout or "", "\n")[1])
    return reply and reply.result, reply and reply.error
  end

  local function new_id(prefix, seed)
    return prefix .. vim.fn.sha256(seed .. uv.hrtime() .. math.random()):sub(1, 32)
  end

  local function each_block(node, callback)
    if type(node) ~= "table" then return end
    if node.type == "block" then callback(node) end
    for _, child in ipairs(node.children or {}) do each_block(child, callback) end
  end

  -- change(spaces) edits the layout in place and returns true when it changed.
  local function edit_layout(change)
    if not opts.app_layout then return end
    for _ = 1, 3 do
      local current = rpc("doc.get", { name = opts.app_layout })
      if not current then return end
      local layout = type(current.value) == "table" and current.value or {}
      layout.spaces = type(layout.spaces) == "table" and layout.spaces or {}
      if not change(layout.spaces) then return end
      local _, err = rpc("doc.set", { name = opts.app_layout, value = layout, version = current.version })
      if not err or vim.tbl_get(err, "data", "kind") ~= "conflict" then return end
    end
  end

  local function show_in_app(panes)
    edit_layout(function(spaces)
      local shown = {}
      for _, space in ipairs(spaces) do
        for _, tab in ipairs(space.tabs or {}) do
          each_block(tab.root, function(block) shown[vim.tbl_get(block, "content", "terminal") or ""] = true end)
        end
      end
      local changed = false
      for _, pane in ipairs(panes) do
        if not shown[pane.address] then
          local folder = pane.data.workspace or pane.data.cwd
          local space = vim.iter(spaces):find(function(item) return item.folder == folder and not item.machine end)
          if not space then
            space = { id = new_id("sp", folder), name = "", folder = folder, tabs = {} }
            spaces[#spaces + 1] = space
          end
          space.tabs = space.tabs or {}
          local tab = new_id("tb", pane.address)
          space.tabs[#space.tabs + 1] = { id = tab, name = "", root = {
            id = tab, type = "row",
            children = { { id = new_id("pd", pane.address), type = "block", content = { terminal = pane.address } } },
          } }
          shown[pane.address], changed = true, true
        end
      end
      return changed
    end)
  end

  -- Drops the terminal's tab, and its space when that was the last tab.
  local function hide_in_app(address)
    edit_layout(function(spaces)
      local changed = false
      for index = #spaces, 1, -1 do
        local space, emptied = spaces[index], false
        for tab_index = #(space.tabs or {}), 1, -1 do
          local only = true
          local found = false
          each_block(space.tabs[tab_index].root, function(block)
            if vim.tbl_get(block, "content", "terminal") == address then found = true else only = false end
          end)
          if found and only then
            table.remove(space.tabs, tab_index)
            changed, emptied = true, true
          end
        end
        if emptied and #space.tabs == 0 then table.remove(spaces, index) end
      end
      return changed
    end)
  end

  -- The window order is this Neovim's layout, so it stays in a local file.
  function backend.load_window_order()
    local ok, lines = pcall(vim.fn.readfile, store_path)
    local data = ok and decode(table.concat(lines, "\n"))
    if data and vim.islist(data.window_order) then return data.window_order end
  end

  function backend.save_window_order(order)
    vim.fn.mkdir(vim.fs.dirname(store_path), "p")
    return vim.fn.writefile({ vim.json.encode({ window_order = order }), }, store_path) == 0
  end

  -- Writes changed metadata once, after a burst of updates.
  local pending, timer = {}, nil
  local function flush()
    if timer then vim.fn.timer_stop(timer) end
    timer = nil
    for address, data in pairs(pending) do run_async({ "label", address, "luanphan=" .. vim.json.encode(data) }) end
    pending = {}
  end
  local function persist(pane)
    pending[pane.address] = pane.data
    if timer then vim.fn.timer_stop(timer) end
    timer = vim.fn.timer_start(250, flush)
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
    if pane.job then pcall(vim.fn.jobstop, pane.job) end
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
    local temp = path .. ".part"
    if vim.fn.writefile(lines, temp) ~= 0 then return false end
    return uv.fs_rename(temp, path) ~= nil
  end

  -- Why each terminal that is gone ended, from hc's events ("exited", "killed", "server_stop"...).
  local ended = {}

  -- The attach ended: the program exited (the terminal is gone with --rm), or this client was
  -- detached. A detached pane is dropped here; the next restore adopts it again.
  -- "Not found" alone does not say the program exited: a core that was stopped has lost its
  -- terminals too, and asking starts a new, empty one. So only a pane that hc says exited or was
  -- closed did; any other is lost, and its saved session is kept.
  local function detached(pane)
    if state.leaving or state.buffers[pane.bufnr] ~= pane then return end
    local info = run({ "get", pane.address, "--json" })
    local live = info and info.state == "live"
    if not live and info then run_async({ "rm", pane.address }) end
    if not live then
      hide_in_app(pane.address)
      -- The event can arrive just after the attach ends.
      vim.wait(500, function() return ended[pane.address] or not state.status_job end, 10)
    end
    local reason = ended[pane.address]
    finish(pane, live or not (reason == "exited" or reason == "killed"))
  end

  -- TODO(nvim-terminal-engine): the reattach below exists because libvterm rewraps a pane on every
  -- resize. The libghostty-vt terminal of the next Neovim version keeps windows on the same lines
  -- when resized: recheck whether the reattach, the held first screen and the alternate screen
  -- handling are still needed, and fix them properly then.
  -- Each pane is a Neovim terminal fed by `hc attach`, which runs in its own pty. hc sends a
  -- whole screen only when a client attaches; after that it sends changes to the screen it
  -- thinks this client shows. Neovim rewraps its own copy whenever the window size changes, even
  -- for a moment during a layout switch, and hc never learns of it. So once the layout settles at
  -- a new size, the pane attaches again at that size and gets a whole screen. A new attach also
  -- takes the size back from another client (the herdr app).
  local function window_size(pane)
    local width, height = backend_panes.terminal_size(pane.bufnr)
    if width and width >= 2 and height >= 2 then return width, height end
  end

  local connect, refresh
  local paints_cursor

  -- The attach ended on its own: the program exited (the terminal is gone with --rm), or this
  -- client was detached. A detached pane is dropped here; the next restore adopts it again.
  local function attach_ended(pane, job)
    if pane.job ~= job then return end
    pane.job = nil
    vim.schedule(function() detached(pane) end)
  end

  -- Feeds attach output to the terminal. A program that paints its own cursor gets the
  -- terminal's real one put on it (see drawn_cursor.lua).
  local function show_output(pane, job, chunk)
    chunk = terminal_repeat.expand(chunk)
    drawn_cursor.write(pane.drawn, pane.term, chunk, paints_cursor ~= nil and paints_cursor(pane.data.kind))
    require("luanphan.terminal_references").record_links(pane.bufnr, chunk)
    local alt = drawn_cursor.last_switch(chunk, "\27[?1049")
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
    end
  end

  -- hc sends an attach's first screen as a clear and then the rows, in several reads, and
  -- Neovim can redraw between them: a blank pane for a frame. So until that screen is in, output
  -- is held and sent when it pauses for a few milliseconds (at least every 50ms).
  -- `replaced` is the attach this one takes over from. It stops once this one's screen is in (hc
  -- knows the new client by then): a terminal left without a client goes to hc's own size and
  -- comes back with the next attach, two size changes for the program, and one that draws all
  -- its output again on each (the cursor agent) floods the pane twice.
  local screen_start = "\27[!p"
  connect = function(pane, width, height, history, replaced)
    local job
    local function stop_replaced()
      if replaced then pcall(vim.fn.jobstop, replaced) end
      replaced = nil
    end
    local held = { data = {}, since = vim.uv.now(), flushed = vim.uv.now(), timer = vim.uv.new_timer() }
    local function flush()
      if not held then return end
      local data = table.concat(held.data)
      held.data, held.flushed = {}, vim.uv.now()
      if data:find(screen_start, 1, true) then pane.whole = job end
      if pane.whole == job or vim.uv.now() - held.since > 1000 or pane.job ~= job then
        held.timer:stop()
        held.timer:close()
        held = nil
        stop_replaced()
      end
      if pane.job == job and data ~= "" then show_output(pane, job, data) end
      -- Only now: hc greets a client a few milliseconds before the screen, and lines that change
      -- in between are still those of the size before.
      if not held and pane.job == job then pane.painted = job end
    end
    job = vim.fn.jobstart({ binary, "attach", pane.address, "--history", tostring(history) }, {
      pty = true, width = width, height = height, clear_env = true, env = environment(),
      on_stdout = function(_, data)
        if pane.job ~= job then return end
        local chunk = table.concat(data, "\n")
        if not held then return show_output(pane, job, chunk) end
        held.data[#held.data + 1] = chunk
        if vim.uv.now() - held.flushed >= 50 then return flush() end
        held.timer:stop()
        held.timer:start(5, 0, vim.schedule_wrap(flush))
      end,
      on_exit = function()
        stop_replaced()
        attach_ended(pane, job)
      end,
    })
    if job <= 0 then
      held.timer:close()
      stop_replaced()
      return false
    end
    -- The attach writes the whole screen and the cursor's place again.
    pane.drawn = drawn_cursor.new(pane.drawn)
    pane.job, pane.width, pane.height = job, width, height
    return true
  end

  -- Attaches again at the window's size, when Neovim's copy may differ from hc's (pane.dirty) or
  -- that size is not the attach's.
  refresh = function(pane)
    if not pane.job then return end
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

  -- Neovim rewraps a terminal as soon as a window showing it changes size, even when the change
  -- is undone at once, and hc never learns of it. A pane whose terminal was at another size than
  -- its attach's is dirty: it attaches again once the layout settles, or when it is next shown.
  -- A pane that only went out of view and came back is untouched, so showing it costs nothing.
  local function check_size(pane)
    local width, height = window_size(pane)
    if not width then return end
    if width ~= pane.width or height ~= pane.height then pane.dirty = true end
    local first = not pane.seen
    pane.seen = true
    if not (pane.dirty and pane.job) or pane.settle then return end
    -- A pane adopted at a start has hc's size until its first window, so its first show always
    -- attaches again. Nothing is settling then: the screen made for the other size is cleared, and
    -- the attach starts as soon as the code that opened the window returns. (Not before the first
    -- attach's screen is in: its history comes ahead of that screen and is not sent again.)
    if first and pane.whole == pane.job then
      pcall(api.nvim_chan_send, pane.term, "\27[H\27[2J")
      return vim.schedule(function() refresh(pane) end)
    end
    vim.schedule(function() settle_then_refresh(pane) end)
  end

  local function check_sizes()
    for _, pane in pairs(state.buffers) do check_size(pane) end
  end

  function backend.show_view(_, buf)
    local pane = state.buffers[buf]
    if pane then check_size(pane) end
  end

  -- Each redraw too, measured during it: a size can change and change back between autocmds.
  local size_watch = api.nvim_create_namespace(opts.augroup .. "Size")
  api.nvim_set_decoration_provider(size_watch, {
    on_win = function(_, _, buf)
      local pane = state.buffers[buf]
      if pane then check_size(pane) end
      return false
    end,
  })

  function backend.send(buf, bytes)
    local pane = state.buffers[buf]
    if not pane or not pane.job then return false end
    local ok, sent = pcall(vim.fn.chansend, pane.job, bytes)
    return ok and sent > 0
  end

  -- Status. hc records what each program reports about itself (OSC 7501: idle, working, done,
  -- blocked or error) and drops it when that program ends. One `hc events` stream follows every
  -- terminal, so a pane's status is hc's own: right for panes that changed
  -- while hidden or while Neovim was closed, and the same as other hc clients show.
  local statuses, status_listener = {}, nil
  local tell_command

  local function tell_status(pane, status)
    if status_listener then vim.schedule(function()
      if state.buffers[pane.bufnr] == pane then status_listener(pane.bufnr, status) end
    end) end
  end

  local function set_status(address, record)
    local status = type(record) == "table" and type(record.state) == "string" and record.state or nil
    if statuses[address] == status then return end
    statuses[address] = status
    for _, pane in pairs(state.buffers) do
      -- A program that ended has no status left: "clear" removes the one it last reported.
      if pane.address == address then tell_status(pane, status or "clear") end
    end
  end

  local function record_of(info)
    local ok, data = pcall(vim.json.decode, (info.labels or {}).luanphan or "")
    if not ok or type(data) ~= "table" or type(data.cwd) ~= "string" or type(data.kind) ~= "string" then return end
    return {
      address = info.address, width = info.cols, height = info.rows, data = data,
      pane_order = tonumber(data.pane_order),
    }
  end

  -- Terminals of other hc clients. One that the herdr app placed in a space (its layout document
  -- lists it, or it carries a `herdr.space` label), or any other one running an agent (an agent
  -- started with `hc run`),
  -- becomes a pane of this panel: it gets the panel's labels, so every Neovim lists it from then
  -- on, and its kind follows the program hc sees running in it. Other programs stay out.
  local known, external = {}, nil
  -- Terminals in this core's spaces of the app's layout document: the app keeps a terminal's
  -- space there (older apps also labelled it `herdr.space`), so a shell it opens counts as placed.
  local in_app = {}

  -- Names hc gives the running program: what it reports as itself, then its process.
  local function program_names(item)
    local names = {}
    local function add(name)
      if type(name) == "string" and name ~= "" then names[#names + 1] = (vim.fs.basename(name):gsub("%.exe$", "")) end
    end
    add(item.app)
    if item.foreground then
      add(item.foreground.name)
      add(type(item.foreground.argv) == "table" and item.foreground.argv[1])
    end
    return names
  end

  local function pane_at(address)
    for _, pane in pairs(state.buffers) do
      if pane.address == address then return pane end
    end
  end

  -- A shell pane runs a command while another program holds its terminal's foreground. Its
  -- shell marks (OSC 133) say so only to a Neovim that saw the command start: one opened since
  -- takes it from hc. Panes whose program reports its own status keep that status.
  local shows_commands
  local function command_status(address)
    local item, pane = known[address], pane_at(address)
    if not item or not pane or statuses[address] or not item.pid or not item.foreground then return end
    if not shows_commands or not shows_commands(pane.data.kind) then return end
    return item.foreground.pid ~= item.pid and "working" or "clear"
  end

  -- running_only: hc listed the terminal, nothing changed. A command that ended unseen leaves
  -- the pane's saved status, as tmux does. The command's name is the pane's label while it runs.
  function tell_command(address, running_only)
    local status, pane = command_status(address), pane_at(address)
    if not status or (running_only and status ~= "working") then return end
    local name = status == "working" and program_names({ foreground = known[address].foreground })[1] or nil
    vim.schedule(function()
      if state.buffers[pane.bufnr] == pane and api.nvim_buf_is_valid(pane.bufnr) then
        vim.b[pane.bufnr].luanphan_view_command = name
      end
    end)
    tell_status(pane, status)
  end

  local function follow_program(address)
    local item, pane = known[address], pane_at(address)
    if not external or not item or not pane or not pane.data.external then return end
    local kind = external.kind(program_names(item))
    if not kind or kind == pane.data.kind then return end
    pane.data = vim.tbl_extend("force", pane.data, { kind = kind, label = kind })
    state.pane_index = nil
    persist(pane)
    local buf = pane.bufnr
    if not api.nvim_buf_is_valid(buf) then return end
    vim.b[buf].luanphan_view_kind = kind
    vim.schedule(function()
      if state.buffers[buf] == pane and api.nvim_buf_is_valid(buf) then external.changed(buf) end
    end)
  end

  local function consider(address)
    local item = known[address]
    if not external or not item or not item.live or item.adopting or pane_at(address) then return end
    local labels = item.labels
    local record
    if labels["luanphan-panel"] == opts.panel then
      record = record_of({ address = address, labels = labels, cols = item.cols, rows = item.rows })
      if not record or not record.data.external then return end
    elseif labels["luanphan-panel"] == nil and type(item.cwd) == "string" then
      -- Outside the app's spaces only an agent joins; it may show as a shell until hc sees it.
      local kind = external.kind(program_names(item), not (labels["herdr.space"] or in_app[address]))
      if not kind then return end
      local data = external.describe(item.cwd, kind)
      data.external = true
      record = { address = address, width = item.cols, height = item.rows, data = data }
      run_async({ "label", address, panel_label, "luanphan=" .. vim.json.encode(data) })
    else
      return
    end
    item.adopting = true
    vim.schedule(function()
      item.adopting = nil
      if known[address] == item and item.live and not pane_at(address) then external.added(record) end
    end)
  end

  -- whole: `data` is a terminal's full record (the first line lists every terminal that way).
  local function see(address, data, whole)
    if elsewhere(address) then return end
    local item = known[address] or { labels = {} }
    known[address] = item
    if whole then
      item.labels = type(data.labels) == "table" and data.labels or {}
      item.cwd, item.cols, item.rows, item.live = data.cwd, data.cols, data.rows, data.state == "live"
      item.pid = data.pid
      item.foreground = type(data.foreground) == "table" and data.foreground or nil
      data = { status = data.status }
      tell_command(address, true)
    end
    if data.status ~= nil then
      item.app = type(data.status) == "table" and data.status.app or nil
      set_status(address, data.status)
    end
    if type(data.labels) == "table" then item.labels = data.labels end
    if type(data.argv) == "table" then
      item.foreground = data
      tell_command(address)
    end
    consider(address)
    follow_program(address)
  end

  local function terminal_event(line)
    local message = decode(line)
    if not message then return end
    -- The stream starts with every terminal there is: from then on `known` is complete.
    if type(message.terminals) == "table" then state.known_all = true end
    for _, item in ipairs(type(message.terminals) == "table" and message.terminals or {}) do
      if type(item) == "table" and item.address then see(item.address, item, true) end
    end
    local params = message.method == "event" and type(message.params) == "table" and message.params
    local data = params and params.terminal and type(params.data) == "table" and params.data
    if not data then return end
    local address, kind = params.terminal, params.type
    if kind == "created" then
      see(address, data, true)
    elseif kind == "status" then
      see(address, { status = data.status == nil and vim.NIL or data.status })
    elseif kind == "labels" then
      see(address, { labels = data.labels })
    elseif kind == "foreground" then
      see(address, data)
    elseif kind == "finished" or kind == "removed" then
      if kind == "finished" then ended[address] = data.reason end
      known[address] = nil
      set_status(address, nil)
    end
  end

  local function watch_status(delay)
    if state.status_job or state.leaving then return end
    state.known_all = nil
    local partial, heard = "", false
    local ok, job = pcall(vim.fn.jobstart, { binary, "events", "--json" }, {
      clear_env = true, env = environment(),
      on_stdout = function(_, data)
        heard = true
        data[1] = partial .. data[1]
        partial = table.remove(data)
        for _, line in ipairs(data) do terminal_event(line) end
      end,
      on_exit = function(job)
        if state.status_job ~= job then return end
        state.status_job = nil
        -- The core restarted or is not there yet: listen again, slower while it stays away.
        local wait = heard and 1000 or math.min((delay or 1000) * 2, 30000)
        vim.defer_fn(function()
          if next(state.buffers) or external then watch_status(wait) end
        end, wait)
      end,
    })
    if ok and job > 0 then state.status_job = job end
  end

  -- Reads which terminals the app's layout places in this core's spaces, then considers each:
  -- the app may list a terminal only after hc reported it created.
  local function read_app_layout()
    if state.leaving then return end
    local request = vim.json.encode({ jsonrpc = "2.0", id = 1, method = "doc.get", params = { name = opts.app_layout } }) .. "\n"
    pcall(vim.system, { binary, "connect" }, { text = true, stdin = request, clear_env = true, env = environment() }, function(result)
      local reply = decode(vim.split(result.stdout or "", "\n")[1])
      if not reply or type(reply.result) ~= "table" then return end
      local layout = reply.result.value
      local listed = {}
      for _, space in ipairs(type(layout) == "table" and type(layout.spaces) == "table" and layout.spaces or {}) do
        -- A space of another machine names that machine's terminals.
        if type(space) == "table" and not space.machine and type(space.tabs) == "table" then
          for _, tab in ipairs(space.tabs) do
            each_block(type(tab) == "table" and tab.root, function(block)
              local address = vim.tbl_get(block, "content", "terminal")
              if type(address) == "string" then listed[address] = true end
            end)
          end
        end
      end
      vim.schedule(function()
        in_app = listed
        for address in pairs(listed) do consider(address) end
      end)
    end)
  end

  -- The layout stream's first line, and each change after it, mean the layout is read again.
  local function watch_layout(delay)
    if not opts.app_layout or state.layout_job or state.leaving then return end
    local heard, pending_read = false, false
    local ok, job = pcall(vim.fn.jobstart, { binary, "events", "--json", "--doc", opts.app_layout }, {
      clear_env = true, env = environment(),
      on_stdout = function(_, data)
        if table.concat(data) == "" then return end
        heard = true
        if pending_read then return end
        pending_read = true
        vim.defer_fn(function()
          pending_read = false
          read_app_layout()
        end, 100)
      end,
      on_exit = function(job)
        if state.layout_job ~= job then return end
        state.layout_job = nil
        local wait = heard and 1000 or math.min((delay or 1000) * 2, 30000)
        vim.defer_fn(function()
          if external then watch_layout(wait) end
        end, wait)
      end,
    })
    if ok and job > 0 then state.layout_job = job end
  end

  -- callback(buf, status) runs when hc's status for a pane changes.
  function backend.on_status(callback)
    status_listener = callback
  end

  -- Takes in the terminals the herdr app starts. handler.kind(names) gives the pane kind for a
  -- running program, handler.describe(cwd, kind) the pane's metadata; handler.added(record) adopts
  -- a terminal and handler.changed(buf) runs when a pane's kind followed its program.
  function backend.on_external(handler)
    external = handler
    watch_status()
    watch_layout()
  end

  -- test(kind) tells whether that kind of pane is a shell whose running command is its status.
  function backend.shows_commands(test)
    shows_commands = test
  end

  -- test(kind) tells whether that kind of program hides the cursor and paints its own.
  function backend.paints_cursor(test)
    paints_cursor = test
  end

  -- Whether hc has a status for the pane, so nothing else should guess one.
  function backend.reports_status(buf)
    local pane = state.buffers[buf]
    return pane ~= nil and statuses[pane.address] ~= nil
  end

  local function attach(buf, record, launch)
    record.bufnr, record.process = buf, backend
    state.buffers[buf], state.pane_index = record, nil
    watch_status()
    if statuses[record.address] then tell_status(record, statuses[record.address]) end
    tell_command(record.address, true)
    local vars = vim.b[buf]
    vars.luanphan_persist_term = true
    vars.luanphan_hc_terminal, vars.luanphan_view_kind, vars.luanphan_view_cwd = record.address, record.data.kind, record.data.cwd
    record.term = api.nvim_open_term(buf, {
      force_crlf = false,
      on_input = function(_, _, _, data)
        if record.drawn then data = drawn_cursor.take_answers(record.drawn, data) end
        if record.job and data ~= "" then pcall(vim.fn.chansend, record.job, data) end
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
        if new_last < last and first > 0 and not record.dirty and record.painted == record.job then
          record.dirty = true
          vim.schedule(function() check_size(record) end)
        end
      end,
    })
    local width, height = window_size(record)
    if not width then width, height = record.width or 80, record.height or 24 end
    record.launch = launch
    if not connect(record, width, height, history) then
      state.buffers[buf] = nil
      return false
    end
    require("luanphan.view_container.terminal").register(buf, backend)
    return true
  end

  function backend.launch(buf, command, data, width, height, position)
    vim.fn.mkdir(vim.fs.dirname(script), "p")
    vim.fn.writefile(vim.split(launcher, "\n"), script)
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
    if attached then show_in_app({ record }) end
    return attached
  end

  -- Adopts this panel's live terminals that no buffer shows yet, including ones another Neovim
  -- started or one whose attach was detached.
  -- Runs on every panel toggle. Only the first listing blocks; later ones run in the background
  -- and, when they find a terminal this Neovim does not show, make the next call block again.
  local listed, unknown_seen
  function backend.restore(callback)
    -- What the event stream already told needs no listing: asking hc takes a noticeable moment.
    -- A listing is still made when the background check below finds a terminal the stream never
    -- mentioned.
    if not state.status_job and not listed and not unknown_seen then
      -- The stream's first message tells every terminal in one answer; a listing would then ask
      -- about each terminal in turn.
      watch_status()
      vim.wait(3000, function() return state.known_all or not state.status_job end, 10)
    end
    if state.known_all and state.status_job and not unknown_seen then
      local shown, addresses = {}, vim.tbl_keys(known)
      table.sort(addresses)
      for _, pane in pairs(state.buffers) do shown[pane.address] = true end
      for _, address in ipairs(addresses) do
        local item = known[address]
        if item.live and not shown[address] and item.labels["luanphan-panel"] == opts.panel then
          local record = record_of({ address = address, labels = item.labels, cols = item.cols, rows = item.rows })
          if record then callback(record) end
        end
      end
      listed = true
    end
    unknown_seen = nil
    if listed then
      listed = "checking"
      pcall(vim.system, { binary, "ls", "--json", "--label", panel_label }, { text = true, clear_env = true, env = environment() }, function(result)
        local list = decode(result.stdout)
        vim.schedule(function()
          if listed ~= "checking" then return end
          listed = true
          local shown = {}
          for _, pane in pairs(state.buffers) do shown[pane.address] = true end
          for _, item in ipairs(list and list.terminals or {}) do
            if item.state == "live" and not shown[item.address] and not elsewhere(item.address)
              and not (known[item.address] and state.known_all) then
              listed, unknown_seen = nil, true
            end
          end
        end)
      end)
      return
    end
    local list = run({ "ls", "--json", "--label", panel_label })
    if not list then return end
    listed = true
    local shown = {}
    for _, pane in pairs(state.buffers) do shown[pane.address] = true end
    for _, item in ipairs(list.terminals or {}) do
      if item.state == "live" and not shown[item.address] and not elsewhere(item.address) then
        local info = run({ "get", item.address, "--json" })
        local record = info and record_of(info)
        if record then callback(record) end
      end
    end
  end

  function backend.adopt(buf, record)
    if record.data.title then vim.b[buf].term_title = record.data.title end
    if not attach(buf, record, nil) then return false end
    show_in_app({ record })
    follow_program(record.address)
    return true
  end

  function backend.running(buf)
    local pane = state.buffers[buf]
    return pane ~= nil and pane.job ~= nil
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
    hide_in_app(pane.address)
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
  api.nvim_create_autocmd({ "WinResized", "WinClosed", "VimResized", "BufWinEnter" }, { group = events, callback = check_sizes })
  -- A window is often resized for the next layout just before it shows another buffer, and this
  -- is the last moment that size can be seen.
  api.nvim_create_autocmd("BufWinLeave", {
    group = events,
    callback = function(event)
      local pane = state.buffers[event.buf]
      if pane then check_size(pane) end
    end,
  })
  -- Back from the herdr app, which may have resized a pane this Neovim shows.
  api.nvim_create_autocmd("FocusGained", {
    group = events,
    callback = function()
      for _, pane in pairs(state.buffers) do
        if pane.job and vim.fn.bufwinid(pane.bufnr) ~= -1 then
          pcall(vim.system, { binary, "get", pane.address, "--json" }, { text = true, clear_env = true, env = environment() }, function(result)
            local info = decode(result.stdout)
            vim.schedule(function()
              if info and state.buffers[pane.bufnr] == pane and (info.cols ~= pane.width or info.rows ~= pane.height) then
                pane.dirty = true
                refresh(pane)
              end
            end)
          end)
        end
      end
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = events,
    callback = function()
      state.leaving = true
      if state.status_job then pcall(vim.fn.jobstop, state.status_job) end
      if state.layout_job then pcall(vim.fn.jobstop, state.layout_job) end
      flush()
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
  if next(state.buffers) then watch_status() end

  return backend
end

return M
