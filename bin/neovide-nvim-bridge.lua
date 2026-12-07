-- Connects Neovide (descriptors 3 and 4) to a remote host's Neovim socket: bin/neovide-nvim runs
-- this with `nvim -l` for a window asked for with such a socket.
--
-- A new Neovide window reads each of its settings from Neovim one call at a time (nvim_get_var
-- "neovide_…", then nvim_set_var for the ones not set): about 140 calls, each a trip to the host
-- and back. Here those settings are fetched in one call and the reads answered on this machine;
-- the writes go to the host without Neovide waiting for them. Everything else passes unchanged,
-- and once Neovide's screen is attached nothing is looked at any more.
local uv = vim.uv
local socket = arg[1]
local PREFIX = "neovide_"
local FETCH_ID = 0x7ffffff0

local from_neovide, to_neovide, host = uv.new_pipe(), uv.new_pipe(), uv.new_pipe()
local done = false
local function finish() done = true end

-- Splits a stream into its messages: each(message, bytes) per whole message. The returned
-- `whole` tells that no part of a message is held back.
local function splitter(each)
  local unpack, held = vim.mpack.Unpacker(), ""
  return function(chunk)
    local pos = 1
    while pos <= #chunk do
      local message, after = unpack(chunk, pos)
      if message == nil then
        held = held .. chunk:sub(pos)
        return
      end
      each(message, held .. chunk:sub(pos, after - 1))
      held, pos = "", after
    end
  end, function() return held == "" end
end

local settings        -- name -> value on the host, while what is known holds
local fetching = false
local waiting = {}    -- messages from Neovide held until the settings arrive
local unanswered = {} -- ids of writes Neovide was already answered for
local unanswered_count = 0
local attached = false

local function answer(id, err, value)
  to_neovide:write(vim.mpack.encode({ 1, id, err or vim.NIL, value == nil and vim.NIL or value }))
end

local function setting_of(message)
  if message[1] ~= 0 or type(message[4]) ~= "table" then return end
  local name = message[4][1]
  if type(name) ~= "string" or name:sub(1, #PREFIX) ~= PREFIX then return end
  if message[3] == "nvim_get_var" or message[3] == "nvim_set_var" then return name end
end

local function from_client(message, bytes)
  local name = setting_of(message)
  if not name then
    -- Any other call, unless it only reads, may change what the host holds.
    if not (message[1] == 0 and tostring(message[3]):find("^nvim_get_")) then settings = nil end
    if message[3] == "nvim_ui_attach" then attached = true end
    return host:write(bytes)
  end
  if not settings then
    waiting[#waiting + 1] = { message, bytes }
    if not fetching then
      fetching = true
      host:write(vim.mpack.encode({ 0, FETCH_ID, "nvim_eval", { [[filter(copy(g:), 'v:key =~# "^neovide_"')]] } }))
    end
    return
  end
  local id = message[2]
  if message[3] == "nvim_get_var" then
    if settings[name] == nil then return answer(id, { 1, "Key not found: " .. name }) end
    return answer(id, nil, settings[name])
  end
  settings[name] = message[4][2]
  unanswered[id] = true
  unanswered_count = unanswered_count + 1
  host:write(bytes)
  answer(id)
end

local split_client, client_whole = splitter(from_client)
local split_host, host_whole

local function from_host(message, bytes)
  if message[1] == 1 and message[2] == FETCH_ID then
    fetching = false
    local held = waiting
    waiting = {}
    if message[3] ~= vim.NIL or type(message[4]) ~= "table" then
      -- The settings could not be read: Neovide asks the host itself.
      for _, entry in ipairs(held) do host:write(entry[2]) end
      return
    end
    settings = message[4]
    for _, entry in ipairs(held) do from_client(entry[1], entry[2]) end
    return
  end
  if message[1] == 1 and unanswered[message[2]] then
    unanswered[message[2]] = nil
    unanswered_count = unanswered_count - 1
    return
  end
  to_neovide:write(bytes)
end

split_host, host_whole = splitter(from_host)

-- Past the start, both directions are copied as they come.
local function plain()
  return attached and not fetching and #waiting == 0 and unanswered_count == 0 and client_whole() and host_whole()
end

local passing = false

host:connect(socket, function(err)
  if err then
    io.stderr:write("Could not connect to " .. socket .. ": " .. err .. "\n")
    return finish()
  end
  from_neovide:open(3)
  to_neovide:open(4)
  from_neovide:read_start(function(read_err, chunk)
    if read_err or not chunk then return host:shutdown(finish) end
    if passing then return host:write(chunk) end
    split_client(chunk)
    passing = plain()
  end)
  host:read_start(function(read_err, chunk)
    if read_err or not chunk then return to_neovide:shutdown(finish) end
    if passing then return to_neovide:write(chunk) end
    split_host(chunk)
    passing = plain()
  end)
end)

while not done do
  vim.wait(60000, function() return done end, 1000)
end
