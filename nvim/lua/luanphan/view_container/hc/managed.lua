-- Panel backend on herdr-core (`hc`): one hc terminal per pane, shown in a plain Neovim terminal
-- running `hc attach`. hc passes the program's output through unchanged, so Neovim's terminal
-- handles titles, modes, mouse and scrollback itself, as with tmux control mode. Other hc clients
-- (the herdr app) can attach to the same terminals. Pane metadata lives in an hc label.
local api, uv = vim.api, vim.uv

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

  -- A remote host is an hc machine: its terminals have addresses like "name/t7" and otherwise
  -- behave as local ones. Machines are matched to hosts by the ssh target they were added with.
  local location = require("luanphan.host_container")
  -- With opts.machine_via (a custom ssh command) the machine is reached through that command and
  -- named after the host instead.
  local machines
  local via_hosts = {}
  local function via_name(host)
    return (host:lower():gsub("[^a-z0-9_-]", "-"):sub(1, 32))
  end
  local function read_machines(list)
    machines = { by_host = {}, by_name = {}, state = {} }
    for _, machine in ipairs(list and list.machines or {}) do
      if type(machine.name) == "string" and type(machine.target) == "string" then
        machines.state[machine.name] = machine.state or ""
        if not machine.via then machines.by_host[machine.target], machines.by_name[machine.name] = machine.name, machine.target end
      end
    end
  end
  -- The machine's name for a host among the machines read last, or nil.
  local function known_machine(host)
    if machines.by_host[host] then return machines.by_host[host] end
    local name = via_name(host)
    if opts.machine_via and opts.machine_via(host) and machines.state[name] then
      via_hosts[name] = host
      return name
    end
  end
  local function machine_of(host)
    local name = machines and known_machine(host)
    if name then return name end
    read_machines(run({ "machine", "ls", "--json" }))
    return known_machine(host)
  end
  -- The host of a terminal's address: nil for this machine, false for a machine no host matches.
  local function host_of(address)
    local name = address:match("^(.-)/")
    if not name then return nil end
    if not machines or not (machines.by_name[name] or via_hosts[name]) then read_machines(run({ "machine", "ls", "--json" })) end
    return machines.by_name[name] or via_hosts[name] or false
  end

  -- What hc said went wrong, from its JSON error or its plain output.
  local function failure(result)
    for _, text in ipairs({ result.stdout or "", result.stderr or "" }) do
      local reply = decode(vim.trim(text))
      local err = reply and reply.error
      if type(err) == "table" and err.message then
        return err.message .. (err.hint and (" (" .. err.hint .. ")") or "")
      end
    end
    local text = vim.trim((result.stderr or "") .. (result.stdout or ""))
    return text ~= "" and text or ("herdr-core ended with code " .. tostring(result.code))
  end

  -- Connecting to a host adds it as a machine, which also copies herdr-core there when the host
  -- has none or an older one.
  location.prepare("herdr-core", function(host, done)
    local function call(args, timeout, callback)
      local ok, err = pcall(vim.system, vim.list_extend({ binary }, args),
        { text = true, clear_env = true, env = environment(), timeout = timeout }, callback)
      if not ok then done(false, "herdr-core could not run here, so agents will not start on " .. host .. ": " .. tostring(err)) end
    end
    local unusable = "; agents will not start on " .. host .. " until this is fixed"
    call({ "machine", "ls", "--json" }, 10000, function(listing)
      if listing.code ~= 0 then return done(false, "herdr-core did not list its machines: " .. failure(listing) .. unusable) end
      vim.schedule(function()
        read_machines(decode(listing.stdout))
        local name = known_machine(host)
        if name then
          local state = machines.state[name]
          if state == "connected" or state == "connecting" then return done(true) end
          return done(true, ("herdr-core cannot reach %s (%s). Run `herdr-core machine login %s`, or `herdr-core machine update %s` when it asks for an update")
            :format(host, tostring(state), name, name))
        end
        vim.notify("Setting up herdr-core on " .. host .. "…")
        local add = { "machine", "add", "--install", "--json" }
        local via = opts.machine_via and opts.machine_via(host)
        if via then vim.list_extend(add, { "--via", via, "--name", via_name(host) }) else add[#add + 1] = host end
        if opts.machine_session then vim.list_extend(add, { "--session", opts.machine_session }) end
        call(add, 180000, function(added)
          if added.code ~= 0 then
            return done(false, "herdr-core could not be set up on " .. host .. ": " .. failure(added) .. unusable)
          end
          vim.schedule(function()
            machines = nil
            vim.notify("herdr-core is ready on " .. host)
            done(true)
          end)
        end)
      end)
    end)
  end)

  -- The herdr app shows only terminals in its layout document: spaces > tabs > panes. Each pane
  -- gets a tab in the space for its workspace folder, made when missing.
  -- With a callback the call does not wait: callback(result, error) runs later.
  local function rpc(method, params, callback)
    local request = vim.json.encode({ jsonrpc = "2.0", id = 1, method = method, params = params }) .. "\n"
    local function answer(result)
      local reply = decode(vim.split(result.stdout or "", "\n")[1])
      return reply and reply.result, reply and reply.error
    end
    local options = { text = true, stdin = request, clear_env = true, env = environment() }
    if callback then
      options.timeout = 20000
      local ok = pcall(vim.system, { binary, "connect" }, options, function(result)
        vim.schedule(function() callback(answer(result)) end)
      end)
      if not ok then callback(nil) end
      return
    end
    local ok, job = pcall(vim.system, { binary, "connect" }, options)
    if not ok then return end
    return answer(job:wait(5000))
  end

  local function new_id(prefix, seed)
    return prefix .. vim.fn.sha256(seed .. uv.hrtime() .. math.random()):sub(1, 32)
  end

  local function each_block(node, callback)
    if type(node) ~= "table" then return end
    if node.type == "block" then callback(node) end
    for _, child in ipairs(node.children or {}) do each_block(child, callback) end
  end

  -- change(spaces) edits the layout in place and returns true when it changed. Each machine
  -- keeps its own layout document; another machine's is edited without waiting for it.
  local function edit_layout(change, machine, attempt)
    if not opts.app_layout then return end
    if machine then
      rpc("doc.get", { name = opts.app_layout, on = machine }, function(current)
        if not current then return end
        local layout = type(current.value) == "table" and current.value or {}
        layout.spaces = type(layout.spaces) == "table" and layout.spaces or {}
        if not change(layout.spaces) then return end
        rpc("doc.set", { name = opts.app_layout, on = machine, value = layout, version = current.version }, function(_, err)
          if err and vim.tbl_get(err, "data", "kind") == "conflict" and (attempt or 1) < 3 then
            edit_layout(change, machine, (attempt or 1) + 1)
          end
        end)
      end)
      return
    end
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

  -- A terminal's name inside its own machine's layout: "t7" for "name/t7".
  local function local_address(address)
    return (address:gsub("^.-/", ""))
  end

  local function show_in_app(panes)
    -- Each machine's panes go into that machine's layout, with that machine's folders.
    local groups = {}
    for _, pane in ipairs(panes) do
      local machine = pane.address:match("^(.-)/") or false
      groups[machine] = groups[machine] or {}
      table.insert(groups[machine], pane)
    end
    for machine, group in pairs(groups) do
      edit_layout(function(spaces)
        local shown = {}
        for _, space in ipairs(spaces) do
          for _, tab in ipairs(space.tabs or {}) do
            each_block(tab.root, function(block) shown[vim.tbl_get(block, "content", "terminal") or ""] = true end)
          end
        end
        local changed = false
        for _, pane in ipairs(group) do
          local address = local_address(pane.address)
          if not shown[address] then
            local _, folder = location.parse(pane.data.workspace or pane.data.cwd)
            local space = vim.iter(spaces):find(function(item) return item.folder == folder and not item.machine end)
            if not space then
              space = { id = new_id("sp", folder), name = "", folder = folder, tabs = {} }
              spaces[#spaces + 1] = space
            end
            space.tabs = space.tabs or {}
            local tab = new_id("tb", address)
            space.tabs[#space.tabs + 1] = { id = tab, name = "", root = {
              id = tab, type = "row",
              children = { { id = new_id("pd", address), type = "block", content = { terminal = address } } },
            } }
            shown[address], changed = true, true
          end
        end
        return changed
      end, machine or nil)
    end
  end

  -- Drops the terminal's tab, and its space when that was the last tab.
  local function hide_in_app(address)
    local machine = address:match("^(.-)/")
    address = local_address(address)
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
    end, machine)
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

  -- The launch file of a terminal on another machine, written there. That machine keeps its own
  -- environment: the program starts from its login shell, plus the setup's tool folders.
  local function remote_launch_file(launch)
    local start = { "${SHELL:-sh}", "-lc", vim.fn.shellescape(location.remote_path .. 'exec "$@"'), "sh" }
    vim.list_extend(start, vim.tbl_map(vim.fn.shellescape, launch.command))
    local lines = { "unset TMUX TMUX_PANE", "export TERM=xterm-256color COLORTERM=truecolor",
      'set -- "' .. start[1] .. '" ' .. table.concat(start, " ", 2), "" }
    local write = [[cat > "$1.part" && mv "$1.part" "$1"]]
    local ok, err = pcall(vim.system,
      { binary, "exec", "--on", launch.machine, "-i", "--", "sh", "-c", write, "sh", launch.path },
      { text = true, stdin = table.concat(lines, "\n"), clear_env = true, env = environment() },
      function(result)
        if result.code == 0 then return end
        local reason = vim.trim((result.stderr or "") .. (result.stdout or ""))
        vim.schedule(function()
          vim.notify("herdr-core: could not start the program on " .. launch.machine .. ": " .. reason, vim.log.levels.ERROR)
        end)
      end)
    if not ok then vim.notify("herdr-core: could not write the launch file: " .. tostring(err), vim.log.levels.ERROR) end
  end

  -- The attach ended: the program exited (the terminal is gone with --rm), or this client was
  -- detached. A detached pane is dropped here; the next restore adopts it again.
  local function detached(pane)
    if state.leaving or state.buffers[pane.bufnr] ~= pane then return end
    local info = run({ "get", pane.address, "--json" })
    local live = info and info.state == "live"
    if not live and info then run_async({ "rm", pane.address }) end
    if not live then hide_in_app(pane.address) end
    finish(pane, live)
  end

  -- Each pane is a Neovim terminal fed by `hc attach`, which runs in its own pty. hc sends a
  -- whole screen only when a client attaches; after that it sends changes to the screen it
  -- thinks this client shows. Neovim rewraps its own copy whenever the window size changes, even
  -- for a moment during a layout switch, and hc never learns of it. So once the layout settles at
  -- a new size, the pane attaches again at that size and gets a whole screen. A new attach also
  -- takes the size back from another client (the herdr app).
  -- Neovim sizes a terminal to the smallest window showing it (as tmux/pane.lua measures it).
  local function window_size(pane)
    local width, height
    for _, win in ipairs(vim.fn.win_findbuf(pane.bufnr)) do
      local info = vim.fn.getwininfo(win)[1]
      width = math.min(width or math.huge, info.width - info.textoff)
      height = math.min(height or math.huge, info.height)
    end
    if width and width >= 2 and height >= 2 then return width, height end
  end

  local connect, refresh

  -- The attach ended on its own: the program exited (the terminal is gone with --rm), or this
  -- client was detached. A detached pane is dropped here; the next restore adopts it again.
  local function attach_ended(pane, job)
    if pane.job ~= job then return end
    pane.job = nil
    vim.schedule(function() detached(pane) end)
  end

  -- Whether a chunk of output ends on the alternate screen, or nil when it does not switch.
  -- A plain search from the left: a pattern with a leading `.*` takes time that grows with the
  -- square of the chunk, which froze Neovim for seconds on a whole screen with history.
  local alt_switch = "\27[?1049"
  local function ends_on_alt_screen(chunk)
    local alt
    local from = chunk:find(alt_switch, 1, true)
    while from do
      local mode = chunk:sub(from + #alt_switch, from + #alt_switch)
      if mode == "h" then alt = true elseif mode == "l" then alt = false end
      from = chunk:find(alt_switch, from + #alt_switch, true)
    end
    return alt
  end

  -- Feeds attach output to the terminal.
  local function show_output(pane, job, chunk)
    pcall(api.nvim_chan_send, pane.term, chunk)
    local alt = ends_on_alt_screen(chunk)
    if alt ~= nil then
      -- The attach's first screen is whole; a later return to the main screen after an
      -- attach during a full-screen program shows Neovim's stale copy, so attach again.
      if pane.painted == job and pane.alt and not alt and pane.stale_main then
        pane.stale_main = nil
        vim.schedule(function() pane.dirty = true; refresh(pane) end)
      end
      pane.alt = alt
    end
    pane.painted = job
    local launch = pane.launch
    if launch and not launch.written then
      launch.written = true
      if launch.machine then
        remote_launch_file(launch)
      elseif not launch_file(launch.path, launch.command) then
        vim.notify("herdr-core: could not write the launch file", vim.log.levels.ERROR)
      end
    end
  end

  -- hc sends an attach's first screen as a clear and then the rows, in several reads, and
  -- Neovim can redraw between them: a blank pane for a frame. So until that screen is in, output
  -- is held and sent when it pauses for a few milliseconds (at least every 50ms).
  local screen_start = "\27[!p"
  connect = function(pane, width, height, history)
    local job
    local held = { data = {}, since = vim.uv.now(), flushed = vim.uv.now(), timer = vim.uv.new_timer() }
    local function flush()
      if not held then return end
      local data = table.concat(held.data)
      held.data, held.flushed = {}, vim.uv.now()
      if data:find(screen_start, 1, true) or vim.uv.now() - held.since > 1000 or pane.job ~= job then
        held.timer:stop()
        held.timer:close()
        held = nil
      end
      if pane.job == job and data ~= "" then show_output(pane, job, data) end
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
      on_exit = function() attach_ended(pane, job) end,
    })
    if job <= 0 then
      held.timer:close()
      return false
    end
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
    pane.job = nil
    pcall(vim.fn.jobstop, old)
    -- hc's first screen leaves the alternate screen, which restores the saved cursor: save a
    -- visible one first, or Neovim hides the cursor.
    pcall(api.nvim_chan_send, pane.term, "\27[?25h\0277")
    if not connect(pane, width, height, 0) then attach_ended(pane, nil) end
  end
  backend.refresh = refresh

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
    if pane.dirty and pane.job and not pane.settle then vim.schedule(function() settle_then_refresh(pane) end) end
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

  -- Terminals of other hc clients. One that the herdr app placed in a space (it carries a
  -- `herdr.space` label) becomes a pane of this panel: it gets the panel's labels, so every Neovim
  -- lists it from then on, and its kind follows the program hc sees running in it.
  local known, external = {}, nil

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
    if not labels["herdr.space"] then return end
    local record
    if labels["luanphan-panel"] == opts.panel then
      record = record_of({ address = address, labels = labels, cols = item.cols, rows = item.rows })
      if not record or not record.data.external then return end
    elseif labels["luanphan-panel"] == nil and type(item.cwd) == "string" then
      local kind = external.kind(program_names(item))
      if not kind then return end
      local host = host_of(address)
      if host == false then return end
      local data = external.describe(location.key(host, item.cwd), kind)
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
    local item = known[address] or { labels = {} }
    known[address] = item
    if whole then
      item.labels = type(data.labels) == "table" and data.labels or {}
      item.cwd, item.cols, item.rows, item.live = data.cwd, data.cols, data.rows, data.state == "live"
      item.foreground = type(data.foreground) == "table" and data.foreground or nil
      data = { status = data.status }
    end
    if data.status ~= nil then
      item.app = type(data.status) == "table" and data.status.app or nil
      set_status(address, data.status)
    end
    if type(data.labels) == "table" then item.labels = data.labels end
    if type(data.argv) == "table" then item.foreground = data end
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
    local vars = vim.b[buf]
    vars.luanphan_persist_term = true
    vars.luanphan_hc_terminal, vars.luanphan_view_kind, vars.luanphan_view_cwd = record.address, record.data.kind, record.data.cwd
    record.term = api.nvim_open_term(buf, {
      force_crlf = false,
      on_input = function(_, _, _, data)
        if record.job then pcall(vim.fn.chansend, record.job, data) end
      end,
    })
    pcall(api.nvim_chan_send, record.term, "\0277")
    -- Output only changes or appends lines, and scrollback is trimmed at the top. Lines removed
    -- further down mean Neovim resized the terminal and back, with no size left to notice.
    api.nvim_buf_attach(buf, false, {
      on_lines = function(_, _, _, first, last, new_last)
        if state.buffers[buf] ~= record then return true end
        if new_last < last and first > 0 and not record.dirty then
          record.dirty = true
          record.rewraps = (record.rewraps or 0) + 1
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
    local host, cwd = location.parse(data.cwd)
    data.pane_order = position
    local args = { "run", "--bg", "--json", "--rm", "--no-parent", "--no-notify", "--cwd", cwd,
      "--label", panel_label, "--label", "luanphan=" .. vim.json.encode(data) }
    local launch = { command = command }
    if host then
      launch.machine = machine_of(host)
      if not launch.machine then
        return false, "herdr-core is not set up on " .. host .. "; connect to it again (<leader>wc) to set it up"
      end
      launch.path = "/tmp/hc-launch-" .. vim.fn.sha256(data.cwd .. uv.hrtime() .. math.random()):sub(1, 24)
      vim.list_extend(args, { "--on", launch.machine, "--", "/bin/sh", "-c", launcher, "sh", launch.path })
    else
      vim.fn.mkdir(vim.fs.dirname(script), "p")
      vim.fn.writefile(vim.split(launcher, "\n"), script)
      launch.path = vim.fn.tempname() .. "-hc-launch"
      vim.list_extend(args, { "--", "/bin/sh", script, launch.path })
    end
    local info, err = run(args)
    if not info or not info.address then return false, err end
    local record = { address = info.address, width = width, height = height, data = data }
    local attached = attach(buf, record, launch)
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
    -- What the event stream already told needs no listing: asking hc, and another machine
    -- through it, takes a noticeable moment. A listing is still made when the background check
    -- below finds a terminal the stream never mentioned.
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
            if item.state == "live" and not shown[item.address] and not (known[item.address] and state.known_all) then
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
      if item.state == "live" and not shown[item.address] then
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

  function backend.panes(kind, cwd)
    local index = state.pane_index
    if not index then
      index = { all = {}, by_cwd = {} }
      for _, pane in pairs(state.buffers) do index.all[#index.all + 1] = pane end
      table.sort(index.all, function(a, b) return a.bufnr < b.bufnr end)
      for _, pane in ipairs(index.all) do
        local group = index.by_cwd[pane.data.cwd] or {}
        index.by_cwd[pane.data.cwd] = group
        group[#group + 1] = pane
      end
      state.pane_index = index
    end
    local panes = {}
    for _, pane in ipairs(cwd and (index.by_cwd[cwd] or {}) or index.all) do
      if (not kind or pane.data.kind == kind) and api.nvim_buf_is_valid(pane.bufnr)
        and vim.bo[pane.bufnr].buftype == "terminal" then
        panes[#panes + 1] = pane
      end
    end
    return panes
  end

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
  -- size, but Neovim does not resize the terminal for it.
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
  -- A host shown for the first time may have terminals this Neovim has not listed yet. Later
  -- switches to it do not wait for a listing: the check after each panel toggle covers them.
  local seen_hosts = {}
  api.nvim_create_autocmd("User", {
    group = events, pattern = "LuanphanHostChanged",
    callback = function(event)
      local host = event.data.host or ""
      if not seen_hosts[host] then seen_hosts[host], listed = true, nil end
    end,
  })
  -- Drops a disconnected host's panes from this Neovim; they keep running there.
  api.nvim_create_autocmd("User", {
    group = events, pattern = "LuanphanHostDisconnected",
    callback = function(event)
      for buf, pane in pairs(state.buffers) do
        if location.parse(pane.data.cwd) == event.data.host then
          state.buffers[buf] = nil
          local job = pane.job
          pane.job = nil
          if job then pcall(vim.fn.jobstop, job) end
          if api.nvim_buf_is_valid(buf) then pcall(api.nvim_buf_delete, buf, { force = true }) end
        end
      end
      state.pane_index, listed, seen_hosts[event.data.host] = nil, nil, nil
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = events,
    callback = function()
      state.leaving = true
      if state.status_job then pcall(vim.fn.jobstop, state.status_job) end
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
  if next(state.buffers) then watch_status() end

  return backend
end

return M
