-- Panel backend on herdr-core (`hc`): one hc terminal per pane, shown in a plain Neovim terminal
-- running `hc attach`. hc passes the program's output through unchanged, so Neovim's terminal
-- handles titles, modes, mouse and scrollback itself, as with tmux control mode. Other hc clients
-- (the herdr app) can attach to the same terminals. Pane metadata lives in an hc label.
local api, uv = vim.api, vim.uv
local backend_panes = require("luanphan.view_container.backend_panes")
local drawn_cursor = require("luanphan.view_container.drawn_cursor")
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

-- What a program tells its terminal about itself (its session, a title, a status: OSC sequences)
-- is on no screen. Returns the whole ones in `data` as one string, and the start of one that
-- `data` ends inside. Left out: a hyperlink, which colors the text after it, and a question,
-- which the terminal would answer.
local function reports(data)
  local found, at = {}, 1
  while true do
    local start = data:find("\27]", at, true)
    if not start then return table.concat(found), data:sub(-1) == "\27" and "\27" or "" end
    local stop = data:find("[\7\27]", start + 2)
    if not stop or (stop == #data and data:byte(stop) == 27) then
      return table.concat(found), #data - start < 65536 and data:sub(start) or ""
    end
    local finish = data:byte(stop) == 7 and stop or data:byte(stop + 1) == 92 and stop + 1 or nil
    local body = data:sub(start + 2, stop - 1)
    if finish and not body:find("^8;") and not body:find(";%?$") then found[#found + 1] = data:sub(start, finish) end
    -- Another escape inside one ends it without a report.
    at = finish and finish + 1 or stop
  end
end

function M.create(opts)
  local state = (opts.state_key and vim[opts.state_key]) or { buffers = {} }
  if opts.state_key then vim[opts.state_key] = state end
  local backend = { state = state }
  local binary = opts.binary or "herdr-core"
  local panel_label = "luanphan-panel=" .. opts.panel
  local function scrollback_limit()
    return opts.scrollback or require("luanphan.global_settings").current().agents.scrollback
  end
  local function idle_detach_ms()
    if opts.idle_detach_ms ~= nil then return opts.idle_detach_ms end
    return math.floor(require("luanphan.global_settings").current().agents.idle_detach_minutes * 60 * 1000)
  end
  local script = vim.fn.stdpath("state") .. "/hc-launch.sh"
  local store_path = vim.fn.stdpath("state") .. "/hc-" .. opts.panel .. ".json"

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

  -- Tabs. The herdr app keeps its layout in a document of the core: spaces > tabs > a tree of
  -- panes. It is where this panel's tabs come from too: a pane is in the tab the document has it in,
  -- and what changes here is written there. The app's splits and sizes are its own: a pane added here
  -- takes an equal share of its tab.
  -- `placed` has the tab of each terminal, `pages` each tab's name and place in its space.
  local placed, pages, layout_read, page_listener = {}, {}, false, nil
  local consider, read_app_layout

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

  local function each_block(node, callback)
    if type(node) ~= "table" then return end
    if node.type == "block" then callback(node) end
    for _, child in ipairs(node.children or {}) do each_block(child, callback) end
  end

  local function terminal_of(block)
    return vim.tbl_get(block, "content", "terminal")
  end

  -- Calls visit(tab, space, index) for this core's tabs until it returns true. A space of another
  -- machine names that machine's terminals.
  local function each_tab(spaces, visit)
    for _, space in ipairs(type(spaces) == "table" and spaces or {}) do
      if type(space) == "table" and not space.machine and type(space.tabs) == "table" then
        for index, tab in ipairs(space.tabs) do
          if type(tab) == "table" and visit(tab, space, index) then return end
        end
      end
    end
  end

  -- Takes in the layout, and tells the panel when it moved one of its panes or changed their tabs.
  local function apply_layout(layout)
    local old = pages
    placed, pages, layout_read = {}, {}, true
    each_tab(type(layout) == "table" and layout.spaces, function(tab, _, index)
      if type(tab.id) ~= "string" then return end
      pages[tab.id] = { name = type(tab.name) == "string" and tab.name or "", position = index }
      each_block(tab.root, function(block)
        local address = terminal_of(block)
        if type(address) == "string" then placed[address] = tab.id end
      end)
    end)
    local changed = false
    for _, pane in pairs(state.buffers) do
      local page = placed[pane.address]
      if page and page ~= pane.data.page then pane.data.page, changed = page, true end
      if page and not vim.deep_equal(old[page], pages[page]) then changed = true end
    end
    if changed and page_listener then page_listener() end
    for address in pairs(placed) do consider(address) end
  end

  -- Changes to the document are made one after the other, in the background. Each one is applied to
  -- the document as it is then, and again when another program wrote it in between.
  local edits, editing, edited = {}, false, 0
  local function run_edits(attempt)
    rpc("doc.get", { name = opts.app_layout }, function(reply)
      local current, count = reply.result, #edits
      local layout = current and type(current.value) == "table" and current.value or {}
      layout.spaces = type(layout.spaces) == "table" and layout.spaces or {}
      local function finish(written)
        edits, edited = vim.list_slice(edits, count + 1), edited + 1
        if #edits > 0 then return run_edits(1) end
        editing = false
        if written and not state.leaving then apply_layout(layout) else read_app_layout() end
      end
      if not current then return finish(false) end
      local changed = false
      for index = 1, count do changed = edits[index](layout.spaces) or changed end
      if not changed then return finish(true) end
      rpc("doc.set", { name = opts.app_layout, value = layout, version = current.version }, function(answer)
        if vim.tbl_get(answer, "error", "data", "kind") == "conflict" and attempt < 8 then return run_edits(attempt + 1) end
        finish(answer.error == nil and answer.result ~= nil)
      end)
    end)
  end

  -- change(spaces) edits the layout in place and returns true when it changed.
  local function edit_layout(change)
    if not opts.app_layout then return end
    edits[#edits + 1] = change
    if editing then return end
    editing = true
    run_edits(1)
  end

  local function scale(children, factor)
    for _, child in ipairs(children) do
      if vim.tbl_get(child, "size", "weight") then child.size.weight = child.size.weight * factor end
    end
  end

  -- Adds a terminal to a tab, at an equal share of the room.
  local function add_block(tab, address)
    local root = tab.root
    if type(root) ~= "table" or type(root.children) ~= "table" then
      root = { id = tab.id, type = "row", children = { root } }
      tab.root = root
    end
    local children = root.children
    local count, total = #children, 0
    for _, child in ipairs(children) do total = total + (vim.tbl_get(child, "size", "weight") or 0) end
    if total == 0 then
      total = 1
      for _, child in ipairs(children) do child.size = child.size or { weight = 1 / count } end
    end
    scale(children, count / (count + 1))
    children[count + 1] = {
      id = "pd" .. vim.fn.sha256(address .. uv.hrtime()):sub(1, 32), type = "block", content = { terminal = address },
      size = count > 0 and { weight = total / (count + 1) } or nil,
    }
  end

  -- Takes a terminal out of a tab's tree; the panes beside it share its room.
  local function drop_block(node, address)
    local children = type(node.children) == "table" and node.children or {}
    for index = #children, 1, -1 do
      local child = children[index]
      if type(child) == "table" then
        local gone = child.type == "block" and terminal_of(child) == address
        if not gone and drop_block(child, address) then
          if #child.children > 0 then
            if #child.children == 1 then
              child.children[1].size = child.size
              children[index] = child.children[1]
            end
            return true
          end
          gone = true
        end
        if gone then
          table.remove(children, index)
          local left, taken = 0, vim.tbl_get(child, "size", "weight") or 0
          for _, other in ipairs(children) do left = left + (vim.tbl_get(other, "size", "weight") or 0) end
          if left > 0 then scale(children, (left + taken) / left) end
          return true
        end
      end
    end
    return false
  end

  -- Drops the terminal's pane, its tab when that was the last pane, and its space with the last tab.
  local function drop_terminal(spaces, address)
    local tab, space, index
    each_tab(spaces, function(candidate, owner, position)
      each_block(candidate.root, function(block)
        if terminal_of(block) == address then tab, space, index = candidate, owner, position end
      end)
      return tab ~= nil
    end)
    if not tab then return false end
    local empty = tab.root.type == "block"
    if not empty then
      drop_block(tab.root, address)
      empty = #tab.root.children == 0
    end
    if empty then table.remove(space.tabs, index) end
    if #space.tabs == 0 then
      for position, candidate in ipairs(spaces) do
        if candidate == space then table.remove(spaces, position) break end
      end
    end
    return true
  end

  -- Puts a pane's terminal in its tab, which is made in the space of its workspace when the layout
  -- has no such tab. One that the app placed itself stays there, unless Neovim just started it.
  local function place(address, data, started)
    local folder, page = data.workspace or data.cwd, data.page
    placed[address] = page
    edit_layout(function(spaces)
      if type(folder) ~= "string" then return false end
      local target, present
      each_tab(spaces, function(tab)
        if tab.id == page then target = tab end
        each_block(tab.root, function(block) present = present or terminal_of(block) == address end)
      end)
      if present and not started then return false end
      if present then
        drop_terminal(spaces, address)
        target = nil
        each_tab(spaces, function(tab) if tab.id == page then target = tab return true end end)
      end
      if not target then
        local space = vim.iter(spaces):find(function(item) return item.folder == folder and not item.machine end)
        if not space then
          space = { id = "sp" .. vim.fn.sha256(folder .. uv.hrtime()):sub(1, 32), name = "", folder = folder, tabs = {} }
          spaces[#spaces + 1] = space
        end
        space.tabs = type(space.tabs) == "table" and space.tabs or {}
        target = { id = page, name = "", root = { id = page, type = "row", children = {} } }
        space.tabs[#space.tabs + 1] = target
      end
      add_block(target, address)
      return true
    end)
  end

  local function hide_in_app(address)
    placed[address] = nil
    edit_layout(function(spaces) return drop_terminal(spaces, address) end)
  end

  -- Gives an adopted terminal its tab: the app's, or else the one it was last in, or one of its own.
  local function settle_page(record)
    local page = placed[record.address]
    if page then
      record.data.page = page
    else
      record.data.page = record.data.page or backend_panes.new_page()
      place(record.address, record.data)
    end
    return record
  end

  -- The first panes are laid out by tab, so they wait for the layout, once.
  local function read_layout_first()
    if layout_read or not opts.app_layout then return end
    layout_read = true
    local command, options = rpc_command("doc.get", { name = opts.app_layout })
    local ok, job = pcall(vim.system, command, options)
    local reply = ok and rpc_reply(job:wait(5000)) or {}
    if reply.result then apply_layout(reply.result.value) end
  end

  -- callback() runs when a pane is in another tab, or a tab got another name or place.
  function backend.on_pages(callback)
    page_listener = callback
  end

  function backend.page_info(id)
    return pages[id]
  end

  function backend.rename_page(id, name)
    edit_layout(function(spaces)
      local found
      each_tab(spaces, function(tab)
        if tab.id == id then tab.name, found = name, true end
        return found
      end)
      return found
    end)
  end

  -- Puts these tabs of one space in this order; its other tabs keep their places.
  function backend.order_pages(ids)
    edit_layout(function(spaces)
      local by_id, places, owner = {}, {}, nil
      each_tab(spaces, function(tab, space, index)
        if vim.tbl_contains(ids, tab.id) and (not owner or owner == space) then
          by_id[tab.id], places[#places + 1], owner = tab, index, space
        end
      end)
      local next_place = 1
      for _, id in ipairs(ids) do
        if by_id[id] then owner.tabs[places[next_place]], next_place = by_id[id], next_place + 1 end
      end
      return next_place > 2
    end)
  end

  -- The window order is this Neovim's layout, so it stays in a local file.
  function backend.load_window_order()
    if not uv.fs_stat(store_path) then return end
    local ok, lines = pcall(vim.fn.readfile, store_path)
    local data = ok and decode(table.concat(lines, "\n"))
    if data and vim.islist(data.window_order) then return data.window_order end
  end

  function backend.save_window_order(order)
    local dir = vim.fs.dirname(store_path)
    if not uv.fs_stat(dir) then vim.fn.mkdir(dir, "p") end
    local tmp = store_path .. "." .. vim.fn.getpid() .. ".tmp"
    local fd = uv.fs_open(tmp, "w", 420)
    if not fd then return false end
    local ok = uv.fs_write(fd, vim.json.encode({ window_order = order }) .. "\n", -1) ~= nil
    uv.fs_close(fd)
    if not ok or not uv.fs_rename(tmp, store_path) then
      uv.fs_unlink(tmp)
      return false
    end
    return true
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

  local sync_idle_timer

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
    local temp = path .. ".part"
    local fd = uv.fs_open(temp, "w", 384)
    if not fd then return false end
    local ok = uv.fs_write(fd, table.concat(lines, "\n") .. "\n", -1) ~= nil
    uv.fs_close(fd)
    if not ok then
      uv.fs_unlink(temp)
      return false
    end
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
    ended[pane.address] = nil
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
    local width, height, sole, raw_width, raw_height = backend_panes.terminal_size(pane.bufnr)
    if width and width >= 2 and height >= 2 then return width, height, sole, raw_width, raw_height end
  end

  local connect, refresh, sync_view
  local paints_cursor

  -- The attach ended on its own: the program exited (the terminal is gone with --rm), or this
  -- client was detached. A detached pane is dropped here; the next restore adopts it again.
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

  -- Feeds attach output to the terminal. A program that paints its own cursor gets the
  -- terminal's real one put on it while visible (see drawn_cursor.lua); hidden panes skip
  -- cursor tracking and position queries so background output does not do extra channel writes.
  local function show_output(pane, job, chunk)
    chunk = terminal_repeat.expand(chunk)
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

  -- hc sends an attach's first screen as a clear and then the rows, in several reads, and
  -- Neovim can redraw between them: a blank pane for a frame. So until that screen is in, output
  -- is held until a quiet gap (short before `screen_start` so greeting queries get answered
  -- quickly, longer once `screen_start` arrives so scheduling pauses under load do not split the
  -- clear from its rows) and capped per burst rather than since the previous flush.
  -- `replaced` is the attach this one takes over from. It stops once this one's screen is in (hc
  -- knows the new client by then): a terminal left without a client goes to hc's own size and
  -- comes back with the next attach, two size changes for the program, and one that draws all
  -- its output again on each (the cursor agent) floods the pane twice.
  local screen_start = "\27[!p"
  local full_clear = "\27[2J"
  local full_clear_scrollback = "\27[2J\27[3J\27[H"
  local CLEAR_QUIET_MS = 25
  local CLEAR_CAP_MS = 350
  local CLEAR_MAX_BYTES = 4 * 1024 * 1024
  local function screen_start_prefix(data)
    for length = #screen_start - 1, 1, -1 do
      if data:sub(-length) == screen_start:sub(1, length) then return length end
    end
    return 0
  end
  local function last_plain(data, needle)
    local pos, found = 1, nil
    while true do
      local at = data:find(needle, pos, true)
      if not at then return found end
      found, pos = at, at + #needle
    end
  end
  -- Inline Ink TUIs (e.g. cursor-agent) redraw via `CSI 2 J CSI 3 J CSI H` plus the whole
  -- transcript whenever a changed line is more than `rows` lines above the bottom, without
  -- `CSI ? 2026 h..l`. When several full wipes queue up in one burst, everything before the last
  -- wipe is erased anyway; keep only its OSC reports and cursor visibility.
  local function collapse_clears(data)
    local at = last_plain(data, full_clear_scrollback)
    if not at or at <= 1 then return data end
    local prefix = data:sub(1, at - 1)
    if prefix:find("\27[?1049", 1, true) or prefix:find("\27[?1047", 1, true) or prefix:find("\27[?47", 1, true) then
      return data
    end
    local osc = reports(prefix)
    local shown = drawn_cursor.last_switch(prefix, "\27[?25")
    local cursor_mode = shown == true and "\27[?25h" or shown == false and "\27[?25l" or ""
    return "\24" .. osc .. cursor_mode .. data:sub(at)
  end
  connect = function(pane, width, height, history, replaced)
    local job
    local is_resize = replaced ~= nil
    local function stop_replaced()
      if replaced then pcall(vim.fn.jobstop, replaced) end
      replaced = nil
    end
    local held = { data = {}, tail = "", since = vim.uv.now(), seq = 0, timer = vim.uv.new_timer() }
    local function release()
      if not held then return end
      held.timer:stop()
      held.timer:close()
      held = nil
    end
    -- Coalesce streaming output after the initial screen: visible panes flush immediately unless
    -- mid-synchronized-update (CSI ? 2026 h..l, capped at 16 ms so frames never tear or blink),
    -- mid-full-screen-clear reprint (`CSI 2 J`, coalesced until a 25 ms quiet gap / 350 ms cap so
    -- unsynchronized inline TUI reprints arrive in one atomic write instead of streaming line by
    -- line), or inside a post-resize reprint burst (35 ms quiet gap / 400 ms cap); hidden panes
    -- batch at 200 ms.
    local stream = {
      chunks = {}, bytes = 0, timer = nil, scheduled = false, sync = false, tail = "",
      clear_since = nil, clear_seq = 0,
      resize_until = nil, resize_since = nil, resize_seq = 0,
    }
    local function close_stream()
      if stream.timer then
        pcall(stream.timer.stop, stream.timer)
        if not stream.timer:is_closing() then pcall(stream.timer.close, stream.timer) end
        stream.timer = nil
      end
      stream.scheduled, stream.tail = false, ""
      stream.clear_since, stream.resize_until, stream.resize_since = nil, nil, nil
    end
    -- An attach that another one takes over from is the only one the program's output reaches
    -- until hc sends the new one its screen, and that screen has none of what the program
    -- reported meanwhile. So until the new screen is in, the reports in the output of the
    -- attaches before it still go to the terminal (twice, when both attaches got one).
    local shown, cut
    local function keep_reports(data)
      if not pane.job or pane.painted == pane.job or state.buffers[pane.bufnr] ~= pane then return end
      -- One can start at the end of the last output this attach showed.
      if shown then cut, shown = drawn_cursor.unfinished_tail(shown), nil end
      local found
      found, cut = reports((cut or "") .. data)
      -- After a cancel: the terminal may be inside a sequence that was cut off.
      if found ~= "" then pcall(api.nvim_chan_send, pane.term, "\24" .. found) end
    end
    local function flush_stream(keep_in_progress)
      if stream.timer then pcall(stream.timer.stop, stream.timer) end
      stream.clear_seq, stream.resize_seq = stream.clear_seq + 1, stream.resize_seq + 1
      stream.scheduled, stream.sync, stream.resize_since, stream.clear_since, stream.tail = false, false, nil, nil, ""
      if #stream.chunks == 0 then return end
      local data = table.concat(stream.chunks)
      stream.chunks, stream.bytes = {}, 0
      if keep_in_progress then
        -- When a cap fires mid-burst and an earlier complete full-clear frame is buffered, flush
        -- only up to the latest clear so Neovim never paints a half-received reprint.
        local at = last_plain(data, full_clear_scrollback)
        if at and at > 1 then
          local rest = data:sub(at)
          data = data:sub(1, at - 1)
          stream.chunks, stream.bytes = { rest }, #rest
          stream.clear_since = uv.now()
          stream.tail = rest:sub(-3)
        end
      end
      data = collapse_clears(data)
      if pane.job == job then
        shown = data
        show_output(pane, job, data)
      else
        keep_reports(data)
      end
    end
    local function schedule_clear_flush()
      stream.clear_seq = stream.clear_seq + 1
      local seq = stream.clear_seq
      stream.scheduled = true
      if not stream.timer then stream.timer = uv.new_timer() end
      stream.timer:stop()
      stream.timer:start(CLEAR_QUIET_MS, 0, vim.schedule_wrap(function()
        if stream.clear_seq ~= seq then return end
        flush_stream()
      end))
    end
    local function end_resize_hold()
      if not stream.resize_until then return end
      stream.resize_until = nil
      if not stream.clear_since and #stream.chunks > 0 then flush_stream() end
    end
    local function flush()
      if not held then return end
      local data = table.concat(held.data)
      local whole = held.screen_since ~= nil or data:find(screen_start, 1, true) ~= nil
      local done = whole or vim.uv.now() - held.since > 1000
      local keep = not done and screen_start_prefix(data) or 0
      if keep > 0 then
        local tail = data:sub(-keep)
        data = data:sub(1, #data - keep)
        held.data, held.tail = { tail }, tail
      else
        held.data, held.tail = {}, ""
      end
      held.burst_since, held.screen_since = nil, nil
      if whole and pane.job == job then pane.whole = job end
      if done then
        release()
        stop_replaced()
      end
      if pane.job ~= job then return keep_reports(data) end
      if data ~= "" then
        shown = data
        show_output(pane, job, data)
      end
      -- Only now: hc greets a client a few milliseconds before the screen, and lines that change
      -- in between are still those of the size before.
      if not held then
        pane.painted = job
        if is_resize then stream.resize_until = uv.now() + 500 end
        sync_view(pane)
      end
    end
    job = vim.fn.jobstart({ binary, "attach", pane.address, "--history", tostring(history) }, {
      pty = true, width = width, height = height, clear_env = true, env = environment(),
      on_stdout = function(_, data)
        local chunk = table.concat(data, "\n")
        if held then
          if chunk == "" then return end
          local now = vim.uv.now()
          if not held.burst_since then held.burst_since = now end
          held.data[#held.data + 1] = chunk
          if not held.screen_since then
            local joined = held.tail .. chunk
            if joined:find(screen_start, 1, true) then
              held.screen_since = now
            else
              held.tail = joined:sub(-(#screen_start - 1))
            end
          end
          local since = held.screen_since or held.burst_since
          local cap = held.screen_since and 60 or 50
          local quiet = held.screen_since and 25 or 5
          held.seq = held.seq + 1
          if now - since >= cap then return flush() end
          local seq = held.seq
          held.timer:stop()
          held.timer:start(quiet, 0, vim.schedule_wrap(function()
            if held and held.seq == seq then flush() end
          end))
        elseif pane.job == job then
          if chunk == "" then return end
          stream.chunks[#stream.chunks + 1] = chunk
          stream.bytes = stream.bytes + #chunk
          local sync = drawn_cursor.last_switch(chunk, "\27[?2026")
          if sync ~= nil then stream.sync = sync end
          local joined = stream.tail .. chunk
          local has_clear = joined:find(full_clear, 1, true) ~= nil
          stream.tail = #chunk >= 3 and chunk:sub(-3) or joined:sub(-3)
          local visible = is_visible(pane)
          local needs_launch = pane.launch and not pane.launch.written
          local now = (has_clear or stream.clear_since or stream.resize_until) and uv.now() or nil
          if has_clear and not stream.clear_since then stream.clear_since = now end
          if stream.resize_until and not stream.resize_since and now >= stream.resize_until then
            stream.resize_until = nil
          end
          if not needs_launch and stream.clear_since then
            if visible then
              if now - stream.clear_since >= CLEAR_CAP_MS or stream.bytes >= CLEAR_MAX_BYTES then
                flush_stream(true)
                if #stream.chunks > 0 then schedule_clear_flush() end
              else
                schedule_clear_flush()
              end
            else
              if stream.bytes >= CLEAR_MAX_BYTES then flush_stream(true) end
              if #stream.chunks > 0 and not stream.scheduled then
                stream.scheduled = true
                if not stream.timer then stream.timer = uv.new_timer() end
                stream.timer:start(200, 0, vim.schedule_wrap(flush_stream))
              end
            end
          elseif not needs_launch and visible and stream.resize_until then
            stream.resize_since = stream.resize_since or now
            if now - stream.resize_since >= 400 then
              stream.resize_until = now + 500
              flush_stream()
            else
              stream.resize_seq = stream.resize_seq + 1
              local seq = stream.resize_seq
              stream.scheduled = true
              if not stream.timer then stream.timer = uv.new_timer() end
              stream.timer:stop()
              stream.timer:start(35, 0, vim.schedule_wrap(function()
                if stream.resize_seq ~= seq then return end
                stream.resize_until = nil
                flush_stream()
              end))
            end
          elseif needs_launch or stream.bytes >= 65536 or (visible and not stream.sync) then
            flush_stream()
          elseif not stream.scheduled then
            stream.scheduled = true
            if not stream.timer then stream.timer = uv.new_timer() end
            stream.timer:start(visible and 16 or 200, 0, vim.schedule_wrap(flush_stream))
          end
        else
          flush_stream()
          keep_reports(chunk)
        end
      end,
      on_exit = function()
        release()
        flush_stream()
        close_stream()
        stop_replaced()
        if pane.flush_output == flush_stream then pane.flush_output = nil end
        if pane.end_resize_hold == end_resize_hold then pane.end_resize_hold = nil end
        attach_ended(pane, job)
      end,
    })
    if job <= 0 then
      release()
      close_stream()
      stop_replaced()
      return false
    end
    -- The attach writes the whole screen and the cursor's place again.
    pane.drawn = drawn_cursor.new(pane.drawn)
    pane.job, pane.width, pane.height, pane.checked_win = job, width, height, nil
    pane.flush_output = flush_stream
    pane.end_resize_hold = end_resize_hold
    return true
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
      title = type(info.title) == "string" and info.title ~= "" and info.title or nil,
      pane_order = tonumber(data.pane_order),
    }
  end

  -- Terminals of other hc clients. One that the herdr app placed in a space (its layout document
  -- lists it, or it carries a `herdr.space` label), or any other one running an agent (an agent
  -- started with `hc run`),
  -- becomes a pane of this panel: it gets the panel's labels, so every Neovim lists it from then
  -- on, and its kind follows the program hc sees running in it. Other programs stay out.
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

  function consider(address)
    local item = known[address]
    if not external or not item or not item.live or item.adopting or pane_at(address) then return end
    local labels = item.labels
    local record
    if labels["luanphan-panel"] == opts.panel then
      record = record_of({ address = address, labels = labels, cols = item.cols, rows = item.rows, title = item.title })
      if not record or not record.data.external then return end
    elseif labels["luanphan-panel"] == nil and type(item.cwd) == "string" then
      -- Outside the app's spaces only an agent joins; it may show as a shell until hc sees it.
      local kind = external.kind(program_names(item), not (labels["herdr.space"] or placed[address]))
      if not kind then return end
      local data = external.describe(item.cwd, kind)
      data.external = true
      record = { address = address, width = item.cols, height = item.rows, title = item.title, data = data }
      run_async({ "label", address, panel_label, "luanphan=" .. vim.json.encode(data) })
    else
      return
    end
    item.adopting = true
    -- The app writes a terminal it started into its layout a moment after hc reports it: give it
    -- that moment before the pane gets a tab of its own.
    vim.defer_fn(function()
      item.adopting = nil
      if known[address] ~= item or not item.live or pane_at(address) then return end
      read_layout_first()
      external.added(settle_page(record))
    end, placed[address] and 0 or 300)
  end

  -- whole: `data` is a terminal's full record (the first line lists every terminal that way).
  local function see(address, data, whole)
    if elsewhere(address) then return end
    local item = known[address] or { labels = {} }
    known[address] = item
    if whole then
      item.labels = type(data.labels) == "table" and data.labels or {}
      item.cwd, item.cols, item.rows, item.live = data.cwd, data.cols, data.rows, data.state == "live"
      item.title = type(data.title) == "string" and data.title ~= "" and data.title or nil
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
    if type(data.title) == "string" then
      item.title = data.title ~= "" and data.title or nil
      local pane = pane_at(address)
      if pane and pane.pending_attach and item.title and api.nvim_buf_is_valid(pane.bufnr) then
        vim.b[pane.bufnr].term_title = item.title
      end
    end
    if type(data.argv) == "table" then
      item.foreground = data
      tell_command(address)
    end
    -- Title-only events fire several times a second for animated titles and cannot change
    -- adoption or program kind.
    if whole or data.status ~= nil or type(data.labels) == "table" or type(data.argv) == "table" then
      consider(address)
      follow_program(address)
    end
  end

  local function terminal_event(line)
    local message = decode(line)
    if not message then return end
    -- The stream starts with every terminal there is: from then on `known` is complete.
    if type(message.terminals) == "table" then state.known_all = true end
    for _, item in ipairs(type(message.terminals) == "table" and message.terminals or {}) do
      if type(item) == "table" and item.address then see(item.address, item, true) end
    end
    if type(message.terminals) == "table" then
      for _, pane in pairs(state.buffers) do
        if pane.pending_attach and not (known[pane.address] and known[pane.address].live) then
          pane.pending_attach = nil
          vim.schedule(function() detached(pane) end)
        end
      end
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
    elseif kind == "title" then
      see(address, { title = data.title })
    elseif kind == "foreground" then
      see(address, data)
    elseif kind == "finished" or kind == "removed" then
      if kind == "finished" then ended[address] = data.reason end
      known[address] = nil
      set_status(address, nil)
      local pane = pane_at(address)
      if pane and pane.pending_attach then
        pane.pending_attach = nil
        vim.schedule(function() detached(pane) end)
      end
    end
  end

  local last_ls_check = 0
  local function watch_status(delay)
    if state.status_job or state.leaving then return end
    state.known_all = nil
    last_ls_check = 0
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
        for _, pane in pairs(state.buffers) do
          if pane.pending_attach then
            pane.pending_attach = nil
            vim.schedule(function() detached(pane) end)
          end
        end
        -- The core restarted or is not there yet: listen again, slower while it stays away.
        local wait = heard and 1000 or math.min((delay or 1000) * 2, 30000)
        vim.defer_fn(function()
          if next(state.buffers) or external then watch_status(wait) end
        end, wait)
      end,
    })
    if ok and job > 0 then state.status_job = job end
  end

  -- Reads the app's layout. A read that a change made here overtook is dropped: that change ends
  -- with the newer layout.
  function read_app_layout()
    if state.leaving or editing then return end
    local before = edited
    rpc("doc.get", { name = opts.app_layout }, function(reply)
      if reply.result and not state.leaving and not editing and edited == before then apply_layout(reply.result.value) end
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
    local dir = vim.fs.dirname(script)
    if not uv.fs_stat(dir) then vim.fn.mkdir(dir, "p") end
    local fd = uv.fs_open(script, "w", 420)
    if fd then
      uv.fs_write(fd, launcher, -1)
      uv.fs_close(fd)
    end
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
    if attached then place(record.address, data, true) end
    return attached
  end

  -- Adopts this panel's live terminals that no buffer shows yet, including ones another Neovim
  -- started or one whose attach was detached.
  -- Runs on every panel toggle. Only the first listing blocks; later reconciliation runs at most
  -- every 15s while `hc events` is live so toggles and pane switches never call `uv_spawn` (which
  -- blocks the main thread under Endpoint Security) on hot paths.
  local listed, unknown_seen, checking
  local LS_CHECK_INTERVAL_MS = 15000

  local function adopt_async(address, callback)
    pcall(vim.system, { binary, "get", address, "--json" },
      { text = true, clear_env = true, env = environment(), timeout = 5000 }, function(result)
      local info = decode(result.stdout)
      vim.schedule(function()
        if state.leaving or not info or info.state ~= "live" or pane_at(address) then return end
        local record = record_of(info)
        if record then callback(settle_page(record)) end
      end)
    end)
  end

  function backend.restore(callback)
    read_layout_first()
    -- What the event stream already told needs no listing: asking hc takes a noticeable moment.
    -- A listing is still made periodically (or when the stream is down) to catch anything missed.
    if not listed and not unknown_seen and not state.known_all then
      -- The stream's first message tells every terminal in one answer; a listing would then ask
      -- about each terminal in turn.
      if not state.status_job then watch_status() end
      vim.wait(3000, function() return state.known_all or not state.status_job end, 10)
    end
    if state.known_all and state.status_job and not unknown_seen then
      local shown, addresses = {}, vim.tbl_keys(known)
      table.sort(addresses)
      for _, pane in pairs(state.buffers) do shown[pane.address] = true end
      for _, address in ipairs(addresses) do
        local item = known[address]
        if item.live and not shown[address] and item.labels["luanphan-panel"] == opts.panel then
          local record = record_of({ address = address, labels = item.labels, cols = item.cols, rows = item.rows, title = item.title })
          if record then callback(settle_page(record)) end
        end
      end
      listed = true
    end
    unknown_seen = nil
    if listed then
      -- One check at a time, and throttled while `hc events` is already live: even an async
      -- `vim.system` calls `posix_spawn` on the main thread.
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
              and not (known[item.address] and state.known_all) then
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
        local record = info and record_of(info)
        if record then callback(settle_page(record)) end
      end
    end
  end

  function backend.adopt(buf, record)
    local title = record.title or record.data.title
    if title then vim.b[buf].term_title = title end
    if not attach(buf, record, nil) then return false end
    follow_program(record.address)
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
      flush()
      -- A tab closed or made just before leaving is still on its way to the layout.
      vim.wait(1000, function() return not editing end, 5)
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
