-- Panel backend on a herdr server: one herdr workspace per panel workspace, one tab per pane.
-- Same interface as tmux/managed.lua. Pane metadata lives in a local state file, keyed by
-- herdr terminal id. Titles, agent status and exits come from polling `herdr api snapshot`.
local api, uv = vim.api, vim.uv
local pty = require("luanphan.view_container.herdr.pane")
local location = require("luanphan.host_container")

local M = {}

-- The server runs this as its shell. A pane started by the panel waits for its launch file, which
-- the panel writes once the pane has the window's size; any other pane gets the user's shell.
local launcher = [[
f=$LUANPHAN_HERDR_LAUNCH
unset LUANPHAN_HERDR_LAUNCH
if [ -z "$f" ]; then
  export SHELL="${LUANPHAN_HERDR_SHELL:-/bin/sh}"
  unset LUANPHAN_HERDR_SHELL NVIM VIM VIMRUNTIME MYVIMRC
  exec "$SHELL" -l
fi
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
  local state = (opts.state_key and vim[opts.state_key]) or { groups = {}, buffers = {} }
  if opts.state_key then vim[opts.state_key] = state end
  local backend = { state = state }
  local session = opts.session
  local store_path = opts.store or (vim.fn.stdpath("state") .. "/" .. session .. ".json")

  function backend.environment()
    local env = vim.fn.environ()
    for name in pairs(env) do
      if name:match("^HERDR_") or name == "TMUX" or name == "TMUX_PANE" then env[name] = nil end
    end
    return env
  end

  function backend.argv(args)
    return vim.list_extend({ opts.binary or "herdr", "--session", session }, args)
  end

  local function decode(text)
    local ok, value = pcall(vim.json.decode, text or "")
    return ok and type(value) == "table" and value or nil
  end

  local function run(args)
    local ok, job = pcall(vim.system, backend.argv(args), { text = true, clear_env = true, env = backend.environment() })
    if not ok then return nil, job end
    local result = job:wait(3000)
    if result.code ~= 0 then return nil, vim.trim((result.stderr or "") .. (result.stdout or "")) end
    return decode(result.stdout), result.stdout
  end

  -- callback(json, raw_text); `raw` skips JSON decoding.
  function backend.run_async(args, callback, raw)
    local ok = pcall(vim.system, backend.argv(args), { text = true, clear_env = true, env = backend.environment() },
      function(result)
        vim.schedule(function()
          if result.code ~= 0 then return callback(nil, nil) end
          callback(not raw and decode(result.stdout) or nil, result.stdout)
        end)
      end)
    if not ok then callback(nil, nil) end
  end

  -- Pane metadata and the window order, shared by every Neovim using this session.
  local function load_store()
    local ok, lines = pcall(vim.fn.readfile, store_path)
    local data = ok and decode(table.concat(lines, "\n")) or {}
    data.panes, data.workspaces = data.panes or {}, data.workspaces or {}
    return data
  end

  local function save_store(change)
    local data = load_store()
    change(data)
    vim.fn.mkdir(vim.fs.dirname(store_path), "p")
    local temp = store_path .. ".tmp" .. uv.os_getpid()
    if vim.fn.writefile({ vim.json.encode(data) }, temp) == 0 then uv.fs_rename(temp, store_path) end
  end

  local function server_running()
    local _, text = run({ "status", "server" })
    return type(text) == "string" and text:find("status: running", 1, true) ~= nil
  end

  local function ensure_server()
    if state.server_checked and uv.now() - state.server_checked < 5000 then return true end
    if server_running() then
      state.server_checked = uv.now()
      return true
    end
    local script = vim.fn.stdpath("state") .. "/herdr-launch.sh"
    vim.fn.writefile(vim.split(launcher, "\n"), script)
    uv.fs_chmod(script, 448)
    local env = backend.environment()
    env.LUANPHAN_HERDR_SHELL = env.SHELL or "/bin/sh"
    env.SHELL = script
    local ok, err = pcall(vim.system, backend.argv({ "server" }), { detach = true, clear_env = true, env = env })
    if not ok then return false, err end
    for _ = 1, 40 do
      if server_running() then
        state.server_checked = uv.now()
        return true
      end
      vim.wait(50)
    end
    return false, "herdr server did not start"
  end

  local function snapshot()
    local data = run({ "api", "snapshot" })
    return data and data.result and data.result.snapshot
  end

  local function records(snap)
    snap = snap or snapshot()
    if not snap then return {} end
    local store, result = load_store(), {}
    for _, pane in ipairs(snap.panes or {}) do
      local data = store.panes[pane.terminal_id]
      if type(data) == "table" and type(data.cwd) == "string" and type(data.kind) == "string" then
        result[#result + 1] = {
          id = pane.pane_id, terminal_id = pane.terminal_id, workspace_id = pane.workspace_id, tab_id = pane.tab_id,
          height = pane.scroll and pane.scroll.viewport_rows, data = data, pane_order = tonumber(data.pane_order),
        }
      end
    end
    return result
  end

  function backend.load_window_order()
    local order = load_store().window_order
    if vim.islist(order) then return order end
  end

  function backend.save_window_order(order)
    save_store(function(data) data.window_order = order end)
    return true
  end

  -- Writes changed pane metadata once, after a burst of updates.
  local pending, timer = {}, nil
  local function flush()
    if timer then vim.fn.timer_stop(timer) end
    timer = nil
    if not next(pending) then return end
    local changes = pending
    pending = {}
    save_store(function(data)
      for id, value in pairs(changes) do data.panes[id] = value or nil end
    end)
  end
  local function persist(pane, remove)
    pending[pane.terminal_id] = not remove and pane.data or false
    if timer then vim.fn.timer_stop(timer) end
    timer = vim.fn.timer_start(250, flush)
  end

  function backend.queue_pane_order(buf, position)
    local pane = state.buffers[buf]
    if not pane then return end
    pane.data.pane_order = position
    persist(pane)
  end

  local poll

  local function finish(pane, lost)
    local buf = pane.bufnr
    if state.buffers[buf] ~= pane then return end
    state.buffers[buf], state.pane_index = nil, nil
    if pane.group.panes[pane.terminal_id] == pane then pane.group.panes[pane.terminal_id] = nil end
    pty.disconnect(pane)
    if not lost then persist(pane, true) end
    if api.nvim_buf_is_valid(buf) and not state.leaving then
      vim.b[buf].luanphan_view_backend_lost = lost
      if pane.on_exit then pane.on_exit() end
    end
  end

  -- A stream that ends without a takeover: the pane exited, or the server is gone.
  local function disconnected(pane)
    if state.leaving or state.buffers[pane.bufnr] ~= pane then return end
    local info = run({ "pane", "get", pane.id })
    if info then
      vim.defer_fn(function()
        if state.buffers[pane.bufnr] == pane and not pane.job and not pane.taken
          and #vim.fn.win_findbuf(pane.bufnr) > 0 then
          pty.connect(pane)
        end
      end, 500)
      return
    end
    finish(pane, not server_running())
  end

  local function launch_file(path, command)
    local lines = { "unset TMUX TMUX_PANE TERM_PROGRAM TERM_PROGRAM_VERSION VIM VIMRUNTIME NVIM MYVIMRC",
      "export TERM=xterm-256color" }
    local env = backend.environment()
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

  local function attach(buf, record, launch)
    local group = state.groups[record.data.workspace]
    if not group then
      group = { workspace = record.data.workspace, panes = {} }
      state.groups[group.workspace] = group
    end
    group.id = record.workspace_id
    record.group, record.bufnr, record.process = group, buf, backend
    record.width, record.height = record.width or 80, record.height or 24
    group.panes[record.terminal_id], state.buffers[buf], state.pane_index = record, record, nil
    vim.b[buf].luanphan_persist_term = true
    local vars = vim.b[buf]
    vars.luanphan_herdr_pane, vars.luanphan_view_kind, vars.luanphan_view_cwd = record.id, record.data.kind, record.data.cwd
    pty.open(record)
    if launch then
      record.on_first_frame = function()
        record.on_first_frame = nil
        if not launch_file(launch.path, launch.command) then
          vim.notify("herdr: could not write the launch file", vim.log.levels.ERROR)
        end
      end
    end
    record.on_disconnect = disconnected
    -- An adopted pane connects when a window shows it, so a hidden one keeps its size.
    if launch and not pty.connect(record) then
      finish(record, true)
      return false
    end
    poll()
    return true
  end

  local function workspace_id(workspace, snap)
    local id = (state.groups[workspace] or {}).id or load_store().workspaces[workspace]
    for _, item in ipairs((snap or {}).workspaces or {}) do
      if item.workspace_id == id then return id end
    end
  end

  local function tab_label(label)
    return ((label or "pane"):gsub("%c", " "))
  end

  function backend.launch(buf, command, data, width, height, position)
    if location.parse(data.cwd) then return false, "herdr panel runs on this machine only" end
    local ok, err = ensure_server()
    if not ok then return false, err end
    local path = vim.fn.tempname() .. "-herdr-launch"
    local existing = workspace_id(data.workspace, snapshot())
    local args = existing and { "tab", "create", "--workspace", existing } or { "workspace", "create" }
    vim.list_extend(args, { "--cwd", data.cwd, "--env", "LUANPHAN_HERDR_LAUNCH=" .. path, "--no-focus" })
    if existing then
      vim.list_extend(args, { "--label", tab_label(data.label) })
    else
      vim.list_extend(args, { "--label", vim.fs.basename(data.workspace) })
    end
    local reply, message = run(args)
    local result = reply and reply.result
    local root = result and result.root_pane
    if not root then return false, message end
    if not existing then
      save_store(function(store) store.workspaces[data.workspace] = root.workspace_id end)
      run({ "tab", "rename", root.tab_id, tab_label(data.label) })
    end
    data.pane_order = position
    local record = {
      id = root.pane_id, terminal_id = root.terminal_id, workspace_id = root.workspace_id, tab_id = root.tab_id,
      width = width, height = height, data = data,
    }
    save_store(function(store) store.panes[record.terminal_id] = data end)
    local attached = attach(buf, record, { path = path, command = command })
    if not attached then run({ "pane", "close", record.id }) end
    return attached
  end

  -- Adopts this server's panes, once per Neovim.
  function backend.restore(callback)
    if state.restored then return end
    state.restored = true
    if not server_running() then return end
    for _, record in ipairs(records()) do callback(record) end
  end

  function backend.adopt(buf, record)
    if record.data.title then vim.b[buf].term_title = record.data.title end
    return attach(buf, record, nil)
  end

  function backend.running(buf)
    return state.buffers[buf] ~= nil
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

  -- herdr focus only matters to its own clients.
  function backend.focus() end

  function backend.stop(buf)
    local pane = state.buffers[buf]
    if not pane then return false end
    if not run({ "pane", "close", pane.id }) and server_running() then return false end
    finish(pane, false)
    return true
  end

  function backend.update(buf, changes)
    local pane = state.buffers[buf]
    if not pane then return end
    local updated = vim.tbl_extend("force", pane.data, changes)
    if vim.deep_equal(updated, pane.data) then return end
    if updated.cwd ~= pane.data.cwd then state.pane_index = nil end
    local renamed = updated.label ~= pane.data.label
    pane.data = updated
    persist(pane)
    if renamed then backend.run_async({ "tab", "rename", pane.tab_id, tab_label(updated.label) }, function() end) end
  end

  local herdr_status = { idle = "idle", working = "working", done = "done", blocked = "blocked" }

  -- herdr does not forward OSC titles in its frames, so the poll replays them for the panel.
  local function apply_snapshot(snap)
    local live = {}
    for _, item in ipairs(snap.panes or {}) do live[item.terminal_id] = item end
    for _, pane in pairs(state.buffers) do
      local item = live[pane.terminal_id]
      if not item then
        finish(pane, false)
      else
        pane.id, pane.tab_id = item.pane_id, item.tab_id
        vim.b[pane.bufnr].luanphan_herdr_pane = item.pane_id
        local title = item.terminal_title
        if type(title) == "string" and title ~= "" and title ~= pane.title then
          pane.title = title
          pty.output(pane, "\27]0;" .. title:gsub("[%c]", " ") .. "\7")
        end
        local status = herdr_status[item.agent_status]
        if status and status ~= pane.status then
          pane.status = status
          pty.output(pane, "\27]7501;state=" .. status .. "\7")
        end
        local history = item.scroll and tonumber(item.scroll.max_offset_from_bottom)
        if history and pane.history and history ~= pane.history then pty.sync_history(pane) end
      end
    end
  end

  poll = function()
    if state.polling then return end
    state.polling = true
    local function tick()
      if state.leaving or not next(state.buffers) then
        state.polling = false
        return
      end
      backend.run_async({ "api", "snapshot" }, function(data)
        local snap = data and data.result and data.result.snapshot
        if snap then apply_snapshot(snap) end
        vim.defer_fn(tick, opts.poll_ms or 1000)
      end)
    end
    vim.defer_fn(tick, opts.poll_ms or 1000)
  end

  local events = api.nvim_create_augroup(opts.augroup, { clear = true })
  api.nvim_create_autocmd("VimLeavePre", {
    group = events,
    callback = function()
      state.leaving = true
      flush()
      for _, pane in pairs(state.buffers) do pty.disconnect(pane) end
    end,
  })

  -- Rebind surviving panes after a config reload.
  for _, pane in pairs(state.buffers) do pane.process = backend end
  state.polling = false
  if next(state.buffers) then poll() end

  return backend
end

return M
