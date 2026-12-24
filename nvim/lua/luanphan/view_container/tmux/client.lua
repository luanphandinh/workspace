local M = {}
local Client = {}
Client.__index = Client

local Server = {}
Server.__index = Server
local window_order, last_session = "@luanphan-window-order", "@luanphan-last-session"

function M.new(options)
  return setmetatable({ options = options }, Server)
end

function Server:argv(args)
  local command = { "tmux" }
  local options = self.options()
  if options.socket and options.socket ~= "" then
    vim.list_extend(command, { "-S", options.socket })
  elseif options.name then
    vim.list_extend(command, { "-L", options.name })
  end
  if options.config then vim.list_extend(command, { "-f", options.config }) end
  return vim.list_extend(command, args)
end

local function environment()
  local env = vim.fn.environ()
  env.TMUX, env.TMUX_PANE = nil, nil
  return env
end

function Server:run(args)
  return vim.system(self:argv(args), { text = true, clear_env = true, env = environment() }):wait(2000)
end

function Server:load_window_order(session)
  local args = session and { "show-options", "-v", "-t", session } or { "show-options", "-sv" }
  args[#args + 1] = window_order
  local result = self:run(args)
  if result.code ~= 0 then return end
  local ok, order = pcall(vim.json.decode, vim.trim(result.stdout or ""))
  if ok and vim.islist(order) and vim.iter(order):all(function(id) return type(id) == "string" end) then return order end
end

function Server:save_window_order(session, order)
  local args = session and { "set-option", "-t", session } or { "set-option", "-s" }
  vim.list_extend(args, { window_order, vim.json.encode(order) })
  return self:run(args).code == 0
end

local function quote(value)
  return '"' .. tostring(value):gsub('[\\"$]', '\\%0'):gsub("\n", "\\n"):gsub("\r", "\\r") .. '"'
end

function Server:sessions()
  local result = self:run({ "list-sessions", "-F", "#{session_id}\t#{session_attached}\t#{session_activity}\t#{session_name}" })
  local sessions = {}
  for line in (result.stdout or ""):gmatch("[^\n]+") do
    local id, attached, activity, name = line:match("^(%$%d+)\t(%d+)\t(%d+)\t(.*)$")
    if id then
      sessions[#sessions + 1] = { id = id, title = name, label = name, attached = tonumber(attached), activity = tonumber(activity) }
    end
  end
  table.sort(sessions, function(a, b)
    if a.activity ~= b.activity then return a.activity > b.activity end
    return a.id < b.id
  end)
  return sessions
end

-- Returns the new session, or nil and what tmux said.
function Server:new_session(name, width, height)
  local result = self:run({
    "new-session", "-d", "-P", "-F", "#{session_id}", "-s", (name:gsub("#", "##")), "-c", vim.fn.getcwd(),
    "-x", tostring(width), "-y", tostring(height),
  })
  local id = result.code == 0 and (result.stdout or ""):match("%$%d+")
  if id then return { id = id, title = name } end
  local reason = vim.trim(result.stderr or "")
  return nil, reason ~= "" and reason or "Could not create a tmux session"
end

-- The session the panel showed last, for the next Neovim: with a connection to each session, tmux's own
-- activity times say nothing about it.
function M.save_last_session(id)
  return { "set-option", "-s", last_session, id }
end

function Server:ensure_session(previous, width, height)
  local sessions = self:sessions()
  previous = previous or #sessions > 1 and vim.trim(self:run({ "show-options", "-sqv", last_session }).stdout or "")
  for _, session in ipairs(sessions) do
    if session.id == previous then return session end
  end
  if sessions[1] then return sessions[1] end
  local result = self:run({
    "new-session", "-dA", "-s", "terminal", "-c", vim.fn.getcwd(),
    "-x", tostring(width), "-y", tostring(height),
  })
  -- Another client may have created the first session after list-sessions.
  local session = self:sessions()[1]
  if session then return session end
  local reason = vim.trim(result.stderr or "")
  vim.notify(reason ~= "" and reason or "Could not create a tmux session", vim.log.levels.ERROR)
end

-- tmux answers commands in the order it receives them, so requests are sent right away and
-- replies are matched to the oldest request still waiting. Keystrokes don't wait behind captures.
function Client:flush()
  if not self.ready or not self.job then return end
  while #self.queue > 0 do
    local request = table.remove(self.queue, 1)
    self.waiting[#self.waiting + 1] = request
    self.pending = self.waiting[1]
    vim.api.nvim_chan_send(self.job, request.command .. "\n")
  end
end

function Client:request_batch(commands, callback)
  local lines = vim.tbl_map(function(args) return table.concat(vim.tbl_map(quote, args), " ") end, commands)
  self.queue[#self.queue + 1] = {
    command = table.concat(lines, "\n"), count = #commands, replies = {}, callback = callback,
  }
  self:flush()
end

function Client:request(args, callback)
  self:request_batch({ args }, callback and function(replies) callback(replies[1].ok, replies[1].lines) end)
end

local function decode(bytes)
  return (bytes:gsub("\\([0-7][0-7][0-7])", function(octal) return string.char(tonumber(octal, 8)) end))
end

function Client:line(line)
  local id = line:match("^%%begin (%d+ %d+ %d+)$")
  if self.block then
    local ending = line:match("^%%end (%d+ %d+ %d+)$")
    local failure = line:match("^%%error (%d+ %d+ %d+)$")
    if ending == self.block or failure == self.block then
      local lines = self.lines
      local request = tonumber(self.block:match("%d+$")) % 2 == 1 and self.waiting[1]
      self.block, self.lines = nil, nil
      if request then
        request.replies[#request.replies + 1] = { ok = ending ~= nil, lines = lines }
        if #request.replies == request.count then
          table.remove(self.waiting, 1)
          self.pending = self.waiting[1]
          if request.callback then request.callback(request.replies) end
        end
      end
    else
      self.lines[#self.lines + 1] = line
    end
  elseif id then
    self.block, self.lines = id, {}
  else
    local pane, bytes = line:match("^%%output (%%%d+) (.*)$")
    if not pane then pane, bytes = line:match("^%%extended%-output (%%%d+) .- : (.*)$") end
    if pane then
      self.handlers.output(pane, decode(bytes))
      return
    end
    local event, payload = line:match("^%%([%w%-]+) *(.*)$")
    if event == "session-changed" and not self.ready then
      self.ready = true
      self.handlers.ready()
      self:flush()
    elseif event then
      self.handlers.event(event, payload)
    end
  end
end

function Client:detach()
  local job = self.job
  self.job, self.queue, self.waiting, self.pending, self.ready = nil, {}, {}, nil, false
  if job then
    pcall(vim.api.nvim_chan_send, job, "\n")
    local closed = pcall(vim.fn.chanclose, job, "stdin")
    if not closed then pcall(vim.fn.jobstop, job) end
  end
end

function Server:attach(session, handlers)
  local client = setmetatable({ queue = {}, waiting = {}, handlers = handlers }, Client)
  local flags = handlers.flags or (session.attached > 0 and "ignore-size,pause-after=5" or "pause-after=5")
  local fragment = ""
  local job = vim.fn.jobstart(self:argv({ "-C", "attach-session", "-f", flags, "-t", session.id }), {
    clear_env = true,
    env = environment(),
    on_stdout = function(_, data)
      if not client.job or #data == 0 then return end
      data[1] = fragment .. data[1]
      fragment = table.remove(data)
      for _, line in ipairs(data) do
        if not client.job then return end
        client:line(line)
      end
    end,
    on_stderr = function(_, data)
      local message = vim.trim(table.concat(data, "\n"))
      if message ~= "" then client.error = message end
    end,
    on_exit = function(_, code)
      local attached = client.job
      client.job = nil
      if attached then handlers.exit(code, client.error) end
    end,
  })
  if job <= 0 then
    vim.notify("Could not attach to tmux", vim.log.levels.ERROR)
    return
  end
  client.job = job
  return client
end

return M
