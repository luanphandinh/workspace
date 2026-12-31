-- Herdr-core event stream (`hc events --json`): tracks live terminals, program status,
-- foreground shell commands, external terminal adoption, and program-kind changes.
local api = vim.api

local M = {}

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

---Decodes pane metadata from a herdr-core terminal info table.
---@param info table
---@return table|nil
function M.record_of(info)
  local ok, data = pcall(vim.json.decode, (info.labels or {}).luanphan or "")
  if not ok or type(data) ~= "table" or type(data.cwd) ~= "string" or type(data.kind) ~= "string" then return end
  return {
    address = info.address, width = info.cols, height = info.rows, data = data,
    title = type(info.title) == "string" and info.title ~= "" and info.title or nil,
    pane_order = tonumber(data.pane_order),
  }
end

---@class HcEventsDeps
---@field state table
---@field panel string
---@field panel_label string
---@field binary string
---@field environment fun(): table
---@field decode fun(text: string): table|nil
---@field run_async fun(args: string[])
---@field elsewhere fun(address: string): boolean
---@field persist fun(pane: table)
---@field detached fun(pane: table)
---@field on_stream_start fun()
---@field layout table

---Creates the event stream and terminal-state tracker for a managed herdr-core panel.
---@param deps HcEventsDeps
function M.create(deps)
  local state, layout = deps.state, deps.layout
  local statuses, status_listener = {}, nil
  -- Why each terminal that is gone ended, from hc's events ("exited", "killed", "server_stop"...).
  local ended = {}
  local known, external, shows_commands = {}, nil, nil

  local tracker = { known = known, record_of = M.record_of }

  function tracker.pane_at(address)
    for _, pane in pairs(state.buffers) do
      if pane.address == address then return pane end
    end
  end

  function tracker.tell_status(pane, status)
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
      if pane.address == address then tracker.tell_status(pane, status or "clear") end
    end
  end

  -- A shell pane runs a command while another program holds its terminal's foreground. Its
  -- shell marks (OSC 133) say so only to a Neovim that saw the command start: one opened since
  -- takes it from hc. Panes whose program reports its own status keep that status.
  local function command_status(address)
    local item, pane = known[address], tracker.pane_at(address)
    if not item or not pane or statuses[address] or not item.pid or not item.foreground then return end
    if not shows_commands or not shows_commands(pane.data.kind) then return end
    return item.foreground.pid ~= item.pid and "working" or "clear"
  end

  -- running_only: hc listed the terminal, nothing changed. A command that ended unseen leaves
  -- the pane's saved status, as tmux does. The command's name is the pane's label while it runs.
  function tracker.tell_command(address, running_only)
    local status, pane = command_status(address), tracker.pane_at(address)
    if not status or (running_only and status ~= "working") then return end
    local name = status == "working" and program_names({ foreground = known[address].foreground })[1] or nil
    vim.schedule(function()
      if state.buffers[pane.bufnr] == pane and api.nvim_buf_is_valid(pane.bufnr) then
        vim.b[pane.bufnr].luanphan_view_command = name
      end
    end)
    tracker.tell_status(pane, status)
  end

  function tracker.follow_program(address)
    local item, pane = known[address], tracker.pane_at(address)
    if not external or not item or not pane or not pane.data.external then return end
    local kind = external.kind(program_names(item))
    if not kind or kind == pane.data.kind then return end
    pane.data = vim.tbl_extend("force", pane.data, { kind = kind, label = kind })
    state.pane_index = nil
    deps.persist(pane)
    local buf = pane.bufnr
    if not api.nvim_buf_is_valid(buf) then return end
    vim.b[buf].luanphan_view_kind = kind
    vim.schedule(function()
      if state.buffers[buf] == pane and api.nvim_buf_is_valid(buf) then external.changed(buf) end
    end)
  end

  -- Terminals of other hc clients. One that the herdr app placed in a space (its layout document
  -- lists it, or it carries a `herdr.space` label), or any other one running an agent, becomes a
  -- pane of this panel: it gets the panel's labels, and its kind follows the program hc sees.
  function tracker.consider(address)
    local item = known[address]
    if not external or not item or not item.live or item.adopting or tracker.pane_at(address) then return end
    local labels = item.labels
    local record
    if labels["luanphan-panel"] == deps.panel then
      record = M.record_of({ address = address, labels = labels, cols = item.cols, rows = item.rows, title = item.title })
      if not record or not record.data.external then return end
    elseif labels["luanphan-panel"] == nil and type(item.cwd) == "string" then
      -- Outside the app's spaces only an agent joins; it may show as a shell until hc sees it.
      local kind = external.kind(program_names(item), not (labels["herdr.space"] or layout.placed_page(address)))
      if not kind then return end
      local data = external.describe(item.cwd, kind)
      data.external = true
      record = { address = address, width = item.cols, height = item.rows, title = item.title, data = data }
      deps.run_async({ "label", address, deps.panel_label, "luanphan=" .. vim.json.encode(data) })
    else
      return
    end
    item.adopting = true
    -- The app writes a terminal it started into its layout a moment after hc reports it: give it
    -- that moment before the pane gets a tab of its own.
    vim.defer_fn(function()
      item.adopting = nil
      if known[address] ~= item or not item.live or tracker.pane_at(address) then return end
      layout.read_first()
      external.added(layout.settle_page(record))
    end, layout.placed_page(address) and 0 or 300)
  end

  -- whole: `data` is a terminal's full record (the first line lists every terminal that way).
  local function see(address, data, whole)
    if deps.elsewhere(address) then return end
    local item = known[address] or { labels = {} }
    known[address] = item
    if whole then
      item.labels = type(data.labels) == "table" and data.labels or {}
      item.cwd, item.cols, item.rows, item.live = data.cwd, data.cols, data.rows, data.state == "live"
      item.title = type(data.title) == "string" and data.title ~= "" and data.title or nil
      item.pid = data.pid
      item.foreground = type(data.foreground) == "table" and data.foreground or nil
      data = { status = data.status }
      tracker.tell_command(address, true)
    end
    if data.status ~= nil then
      item.app = type(data.status) == "table" and data.status.app or nil
      set_status(address, data.status)
    end
    if type(data.labels) == "table" then item.labels = data.labels end
    if type(data.title) == "string" then
      item.title = data.title ~= "" and data.title or nil
      local pane = tracker.pane_at(address)
      if pane and pane.pending_attach and item.title and api.nvim_buf_is_valid(pane.bufnr) then
        vim.b[pane.bufnr].term_title = item.title
      end
    end
    if type(data.argv) == "table" then
      item.foreground = data
      tracker.tell_command(address)
    end
    -- Title-only events fire several times a second for animated titles and cannot change
    -- adoption or program kind.
    if whole or data.status ~= nil or type(data.labels) == "table" or type(data.argv) == "table" then
      tracker.consider(address)
      tracker.follow_program(address)
    end
  end

  local function terminal_event(line)
    local message = deps.decode(line)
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
          vim.schedule(function() deps.detached(pane) end)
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
      local pane = tracker.pane_at(address)
      if pane and pane.pending_attach then
        pane.pending_attach = nil
        vim.schedule(function() deps.detached(pane) end)
      end
    end
  end

  function tracker.watch(delay)
    if state.status_job or state.leaving then return end
    state.known_all = nil
    deps.on_stream_start()
    local partial, heard = "", false
    local ok, job = pcall(vim.fn.jobstart, { deps.binary, "events", "--json" }, {
      clear_env = true, env = deps.environment(),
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
            vim.schedule(function() deps.detached(pane) end)
          end
        end
        -- The core restarted or is not there yet: listen again, slower while it stays away.
        local wait = heard and 1000 or math.min((delay or 1000) * 2, 30000)
        vim.defer_fn(function()
          if next(state.buffers) or external then tracker.watch(wait) end
        end, wait)
      end,
    })
    if ok and job > 0 then state.status_job = job end
  end

  function tracker.on_status(callback)
    status_listener = callback
  end

  function tracker.on_external(handler)
    external = handler
    tracker.watch()
    layout.watch()
  end

  function tracker.has_external()
    return external ~= nil
  end

  function tracker.shows_commands(test)
    shows_commands = test
  end

  function tracker.status_of(address)
    return statuses[address]
  end

  function tracker.reports_status(buf)
    local pane = state.buffers[buf]
    return pane ~= nil and statuses[pane.address] ~= nil
  end

  function tracker.has_ended(address)
    return ended[address] ~= nil
  end

  function tracker.take_ended(address)
    local reason = ended[address]
    ended[address] = nil
    return reason
  end

  return tracker
end

return M
