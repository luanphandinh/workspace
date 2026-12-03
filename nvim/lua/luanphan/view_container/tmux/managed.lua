local api, uv = vim.api, vim.uv
local pty = require("luanphan.view_container.tmux.pane")
local client = require("luanphan.view_container.tmux.client")
local connection = require("luanphan.view_container.tmux.connection")
local location = require("luanphan.host_container")

local M = {}

function M.create(opts)
  -- One tmux server per host; a pane's host comes from its location key (data.cwd).
  local servers = {}
  local function server_for(host)
    local key = host or ""
    servers[key] = servers[key] or client.new(function()
      return vim.tbl_extend("force", opts.server(), { host = host })
    end)
    return servers[key]
  end
  -- `state_key` keeps the live state on `vim` so attached panes survive a config reload.
  local state = (opts.state_key and vim[opts.state_key]) or opts.state or { groups = {}, buffers = {} }
  if opts.state_key then vim[opts.state_key] = state end
  local backend = { state = state }
  local metadata = opts.metadata
  local pane_order = "@luanphan-pane-order"
  local pending_order, order_timer = {}, nil
  local history_limit = 10000
  local pane_format = "#{session_id}\t#{session_name}\t#{window_id}\t#{pane_id}\t#{pane_width}\t#{pane_height}\t#{" .. metadata .. "}"
    .. "\t#{" .. pane_order .. "}"
  -- "$2" is the local environment file, or "-" on a remote host, which keeps its own environment.
  local launch = [[
  trap '[ "$2" = - ] || rm -- "$2"' EXIT
  tmux wait-for "$1" || exit
  if [ "$2" = - ]; then
    unset TMUX TMUX_PANE
    export TERM=xterm-256color COLORTERM=truecolor
  else
    . "$2" || exit
    rm -- "$2"
  fi
  trap - EXIT
  shift 2
  exec "$@"
  ]]

  local function run(args, host)
    local result = server_for(host):run(args)
    if result.code == 0 then return vim.trim(result.stdout or "") end
    return nil, vim.trim(result.stderr or "")
  end

  function backend.load_window_order()
    return server_for(location.host()):load_window_order()
  end

  function backend.save_window_order(order)
    return server_for(location.host()):save_window_order(nil, order)
  end

  local function flush_pane_order()
    if order_timer then vim.fn.timer_stop(order_timer) end
    order_timer = nil
    local by_host = {}
    for buf, position in pairs(pending_order) do
      local pane = state.buffers[buf]
      if pane then
        local host = pane.group.host or ""
        local args = by_host[host] or {}
        by_host[host] = args
        if #args > 0 then args[#args + 1] = ";" end
        vim.list_extend(args, { "set-option", "-p", "-t", pane.id, pane_order, tostring(position) })
      end
    end
    pending_order = {}
    for host, args in pairs(by_host) do run(args, host ~= "" and host or nil) end
  end

  function backend.queue_pane_order(buf, position)
    pending_order[buf] = position
    if order_timer then vim.fn.timer_stop(order_timer) end
    order_timer = vim.fn.timer_start(250, flush_pane_order)
  end

  local function launch_file()
    local lines = { "unset TMUX TMUX_PANE TERM_PROGRAM TERM_PROGRAM_VERSION VIM VIMRUNTIME", "export TERM=xterm-256color" }
    local env = vim.fn.environ()
    env.TMUX, env.TMUX_PANE, env.TERM, env.PWD, env.SHLVL, env._ = nil, nil, nil, nil, nil, nil
    env.VIM, env.VIMRUNTIME = nil, nil
    if env.TERM_PROGRAM == "tmux" then
      env.TERM_PROGRAM, env.TERM_PROGRAM_VERSION = nil, nil
    end
    if vim.o.termguicolors then
      env.NO_COLOR, env.COLORTERM = nil, "truecolor"
      lines[#lines + 1] = "unset NO_COLOR"
    end
    for name, value in pairs(env) do
      if name:match("^[%a_][%w_]*$") then
        lines[#lines + 1] = "export " .. name .. "=" .. vim.fn.shellescape(value)
      end
    end
    local path = vim.fn.tempname()
    local fd, err = uv.fs_open(path, "wx", 384)
    if not fd then return nil, err end
    local written, write_err = uv.fs_write(fd, table.concat(lines, "\n") .. "\n")
    uv.fs_close(fd)
    if written then return path end
    uv.fs_unlink(path)
    return nil, write_err
  end

  local function window_title(title)
    return (title:gsub("[%c]", " "):gsub("#", "##"))
  end

  -- Keep the tmux option readable by editor instances using the previous config.
  local function encode_metadata(data)
    local record = vim.tbl_extend("force", data, { agent = data.kind })
    record.kind = nil
    return vim.json.encode(record)
  end

  local function records(session, host)
    local args = { "list-panes", session and "-s" or "-a", "-F", pane_format }
    if session then vim.list_extend(args, { "-t", session }) end
    local output = run(args, host)
    if not output then return nil end
    local result = {}
    for line in output:gmatch("[^\n]+") do
      local columns = vim.split(line, "\t", { plain = true })
      local ok, data = pcall(vim.json.decode, columns[7] or "")
      if ok and type(data) == "table" and type(data.cwd) == "string" and type(data.workspace) == "string"
        and type(data.agent) == "string" then
        data.kind, data.agent = data.agent, nil
        result[#result + 1] = {
          session = columns[1], session_name = columns[2], window = columns[3], id = columns[4],
          width = tonumber(columns[5]), height = tonumber(columns[6]), data = data, pane_order = tonumber(columns[8]),
        }
      end
    end
    return result
  end

  local function finish(pane, lost)
    local buf = pane.bufnr
    if pane.group.panes[pane.id] ~= pane then return end
    pane.group.panes[pane.id], state.buffers[buf], pane.client = nil, nil, nil
    state.pane_index = nil
    if api.nvim_buf_is_valid(buf) and not state.leaving then
      vim.b[buf].luanphan_view_backend_lost = lost
      if pane.on_exit then pane.on_exit() end
    end
  end

  local function forget_group(group)
    if state.groups[group.workspace] == group then state.groups[group.workspace] = nil end
  end

  local function start(pane)
    local gate = pane.data.gate
    if not gate then return end
    pane.client:request({ "wait-for", "-S", gate }, function(ok)
      if not ok then return end
      pane.data.gate = nil
      if pane.client and pane.client.job then
        pane.client:request({ "set-option", "-p", "-t", pane.id, metadata, encode_metadata(pane.data) })
      end
    end)
  end

  local connect
  connect = function(group)
    local client = connection.attach(server_for(group.host), { id = group.id }, {
      flags = "ignore-size",
      ready = function()
        for _, pane in pairs(group.panes) do
          if pane.data.gate then start(pane) else pty.paint(pane) end
        end
      end,
      pane = function(id) return group.panes[id] end,
      event = function(name, payload)
        if name ~= "window-close" and name ~= "unlinked-window-close" then return end
        for _, pane in pairs(group.panes) do
          if pane.window == payload then finish(pane, false) return end
        end
      end,
      exit = function()
        group.client = nil
        if state.leaving or group.dropped then return end
        local current = records(group.id, group.host)
        local healthy = current or run({ "show-options", "-sv", "exit-empty" }, group.host)
        local remaining = {}
        for _, record in ipairs(current or {}) do remaining[record.id] = true end
        for _, pane in pairs(group.panes) do
          pane.client, pane.ready, pane.capturing = nil, false, false
          if not remaining[pane.id] then finish(pane, not healthy) end
        end
        if next(group.panes) then connect(group) else forget_group(group) end
      end,
    })
    group.client = client
    for _, pane in pairs(group.panes) do pane.client = client end
    return client
  end

  local function attach(buf, record, new)
    local group = state.groups[record.data.workspace]
    if not group then
      group = { id = record.session, name = record.session_name, workspace = record.data.workspace, panes = {},
        host = (location.parse(record.data.cwd)) }
      state.groups[group.workspace] = group
    end
    record.group, record.bufnr = group, buf
    record.process = backend
    record.replay_osc = opts.replay_osc
    record.history_limit, record.restore_primary = history_limit, true
    record.client, record.ready = group.client, new or record.data.gate ~= nil
    record.view_width, record.view_height = record.width, record.height
    group.panes[record.id], state.buffers[buf] = record, record
    state.pane_index = nil
    vim.b[buf].luanphan_persist_term = true
    local vars = vim.b[buf]
    vars.luanphan_tmux_pane, vars.luanphan_view_kind, vars.luanphan_view_cwd = record.id, record.data.kind, record.data.cwd
    local win
    if vim.fn.bufwinid(buf) == -1 then
      win = api.nvim_open_win(buf, false, {
        relative = "editor", row = 0, col = 0, width = record.width, height = record.height,
        hide = true, style = "minimal", noautocmd = true,
      })
    end
    pty.open(record)
    if win then api.nvim_win_close(win, true) end

    if not group.client then
      if not connect(group) then
        finish(record, true)
        return false
      end
    elseif group.client.ready then
      if record.data.gate then start(record) else pty.paint(record) end
    end
    return true
  end

  function backend.launch(buf, command, data, width, height, position)
    local host, cwd = location.parse(data.cwd)
    local path, err = "-", nil
    if not host then
      path, err = launch_file()
      if not path then return false, err end
    end
    local gate = "pane-" .. vim.fn.sha256(path .. data.cwd .. uv.hrtime()):sub(1, 16)
    data.gate = gate
    local group = state.groups[data.workspace]
    if group and not next(group.panes) and not run({ "has-session", "-t", group.id }, host) then
      forget_group(group)
      group = nil
    end
    local name = group and group.name or vim.fs.basename(data.workspace):gsub("[:.%c]", "_")
    if name == "" then name = "workspace" end
    if not group and run({ "has-session", "-t", "=" .. name }, host) then
      name = name .. "-" .. vim.fn.sha256(data.workspace):sub(1, 12)
    end
    local args = group and { "new-window", "-d", "-t", group.id .. ":" } or {
      "start-server", ";", "set-option", "-s", "exit-empty", "off",
      ";", "set-option", "-g", "history-limit", tostring(history_limit),
      ";", "new-session", "-d", "-s", name, "-x", tostring(width), "-y", tostring(height),
    }
    vim.list_extend(args, {
      "-c", cwd, "-n", gate, "-P", "-F", "#{session_id}\t#{window_id}\t#{pane_id}",
      "sh", "-c", launch, "sh", gate, path,
    })
    vim.list_extend(args, command)
    local target = name .. ":" .. gate
    vim.list_extend(args, {
      ";", "resize-window", "-t", target, "-x", tostring(width), "-y", tostring(height),
      ";", "set-option", "-p", "-t", target, metadata, encode_metadata(data),
    })
    if position then
      vim.list_extend(args, { ";", "set-option", "-p", "-t", target, pane_order, tostring(position) })
    end
    vim.list_extend(args, { ";", "rename-window", "-t", target, "--", window_title(data.label) })
    local output, error_message = run(args, host)
    local session_id, window, id = (output or ""):match("^(%$%d+)\t(@%d+)\t(%%%d+)$")
    if not id then
      run({ "kill-window", "-t", target }, host)
      if not host then uv.fs_unlink(path) end
      return false, error_message or output
    end
    local attached = attach(buf, { session = session_id, session_name = name, window = window,
      id = id, width = width, height = height, data = data }, true)
    -- Without a connection nothing opens the start gate, so the window would wait forever.
    if not attached then run({ "kill-window", "-t", window }, host) end
    return attached
  end

  -- Adopts the current location's host panes, once per host and server.
  function backend.restore(callback)
    local host = location.host()
    local endpoint = opts.server()
    endpoint = host and (host .. ":" .. endpoint.name) or endpoint.socket or endpoint.name
    state.restored_endpoints = state.restored_endpoints or { [state.restored or ""] = true }
    if state.restored_endpoints[endpoint] then return end
    state.restored_endpoints[endpoint] = true
    for _, record in ipairs(records(nil, host) or {}) do
      if location.parse(record.data.cwd) == host then callback(record) end
    end
  end

  -- Drops a disconnected host's panes from this Neovim; they keep running there.
  local function drop_host(host)
    for workspace, group in pairs(state.groups) do
      if group.host == host then
        group.dropped, state.groups[workspace] = true, nil
        local attached = group.client
        group.client = nil
        for id, pane in pairs(group.panes) do
          group.panes[id], state.buffers[pane.bufnr], pane.client = nil, nil, nil
          if api.nvim_buf_is_valid(pane.bufnr) then pcall(api.nvim_buf_delete, pane.bufnr, { force = true }) end
        end
        if attached then attached:detach() end
      end
    end
    state.pane_index = nil
    for endpoint in pairs(state.restored_endpoints or {}) do
      if vim.startswith(endpoint, host .. ":") then state.restored_endpoints[endpoint] = nil end
    end
  end

  function backend.adopt(buf, record)
    if record.data.title then vim.b[buf].term_title = record.data.title end
    return attach(buf, record, false)
  end

  function backend.running(buf)
    local pane = state.buffers[buf]
    return pane ~= nil and pane.group.panes[pane.id] == pane
  end

  function backend.panes(kind, cwd)
    local index = state.pane_index
    if not index then
      index = { all = {}, by_cwd = {} }
      for _, pane in pairs(state.buffers) do index.all[#index.all + 1] = pane end
      table.sort(index.all, function(a, b) return a.bufnr < b.bufnr end)
      for _, pane in ipairs(index.all) do
        local path = pane.data.cwd
        local group = index.by_cwd[path] or {}
        index.by_cwd[path] = group
        group[#group + 1] = pane
      end
      state.pane_index = index
    end
    local candidates = index.all
    if cwd then candidates = index.by_cwd[cwd] or {} end
    local panes = {}
    for _, pane in ipairs(candidates) do
      local buf = pane.bufnr
      if (not kind or pane.data.kind == kind) and api.nvim_buf_is_valid(buf)
        and api.nvim_get_option_value("buftype", { buf = buf }) == "terminal" then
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

  function backend.focus(buf)
    local pane = state.buffers[buf]
    if not pane or not pane.client or pane.group.active == pane.window then return end
    pane.group.active = pane.window
    pane.client:request({ "select-window", "-t", pane.window })
  end

  function backend.stop(buf)
    local pane = state.buffers[buf]
    if not pane then return false end
    local result = run({ "kill-pane", "-t", pane.id }, pane.group.host)
    if not result then return false end
    finish(pane, false)
    return true
  end

  function backend.update(buf, changes)
    local pane = state.buffers[buf]
    if not pane or not pane.client or not pane.client.job then return end
    local old_label = pane.data.label
    local updated = vim.tbl_extend("force", pane.data, changes)
    if vim.deep_equal(updated, pane.data) then return end
    if updated.cwd ~= pane.data.cwd then state.pane_index = nil end
    pane.data = updated
    local commands = { { "set-option", "-p", "-t", pane.id, metadata, encode_metadata(updated) } }
    if old_label ~= updated.label then
      commands[#commands + 1] = { "rename-window", "-t", pane.window, "--", window_title(updated.label) }
    end
    pane.client:request_batch(commands)
  end

  local events = api.nvim_create_augroup(opts.augroup, { clear = true })
  api.nvim_create_autocmd("User", {
    group = events, pattern = "LuanphanHostDisconnected", callback = function(event) drop_host(event.data.host) end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = events,
    callback = function()
      state.leaving = true
      flush_pane_order()
      for _, group in pairs(state.groups) do
        if group.client then group.client:detach() end
      end
    end,
  })

  for _, pane in pairs(state.buffers) do
    pane.process, pane.replay_osc = backend, opts.replay_osc
  end

  return backend
end

return M
