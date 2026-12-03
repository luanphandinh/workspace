-- <leader>wc: pick a host from the SSH config (or type one), pick its folder, and show it. Picking a
-- connected host disconnects it.
local M = {}
local location = require("luanphan.host_container")

local function ssh_dir()
  return vim.fn.expand("~/.ssh")
end

-- Host aliases with their HostName, in file order. Follows Include; skips wildcard patterns.
local function read_config(path, hosts, seen)
  path = vim.fn.expand(path)
  if seen[path] or vim.fn.filereadable(path) ~= 1 then return end
  seen[path] = true
  local block = {}
  for _, line in ipairs(vim.fn.readfile(path)) do
    local key, value = line:match("^%s*(%S+)%s*=?%s*(.-)%s*$")
    key = key and key:lower()
    if key == "host" or key == "match" then
      block = {}
      for alias in (key == "host" and value or ""):gmatch("%S+") do
        if not alias:find("[*?!]") then
          if not hosts.by_name[alias] then
            hosts.by_name[alias] = { host = alias }
            hosts[#hosts + 1] = hosts.by_name[alias]
          end
          block[#block + 1] = hosts.by_name[alias]
        end
      end
    elseif key == "hostname" then
      for _, host in ipairs(block) do host.address = host.address or value end
    elseif key == "include" then
      for pattern in value:gmatch("%S+") do
        if not pattern:match("^[/~]") then pattern = ssh_dir() .. "/" .. pattern end
        for _, file in ipairs(vim.fn.glob(vim.fn.expand(pattern), false, true)) do read_config(file, hosts, seen) end
      end
    end
  end
end

-- SSH config hosts, then hosts used before that the config does not list.
function M.list()
  local hosts = { by_name = {} }
  read_config(vim.g.luanphan_ssh_config or (ssh_dir() .. "/config"), hosts, {})
  for _, name in ipairs(location.saved_hosts()) do
    if not hosts.by_name[name] then hosts[#hosts + 1] = { host = name } end
  end
  hosts.by_name = nil
  return hosts
end

-- Connects once and checks the host can run agents. Returns its home folder (where the login shell
-- starts), or nil after telling why not.
local function check(host)
  local script = [[pwd; for tool in tmux mcodex mclaude; do command -v "$tool" >/dev/null || echo "missing:$tool"; done]]
  local result = vim.system(location.command(host, { "sh", "-c", script }), { text = true }):wait(20000)
  local output = vim.trim(result.stdout or "")
  local home = output:match("^(/[^\n]*)")
  if result.code ~= 0 or not home then
    local reason = vim.trim(result.stderr or "")
    vim.notify("Could not connect to " .. host .. (reason ~= "" and (": " .. reason) or ""), vim.log.levels.ERROR)
    return
  end
  local missing = {}
  for tool in output:gmatch("missing:(%S+)") do missing[#missing + 1] = tool end
  if vim.tbl_contains(missing, "tmux") then
    vim.notify(host .. " has no tmux on PATH; agents need it there", vim.log.levels.ERROR)
    return
  end
  if #missing > 0 then
    vim.notify(host .. " is missing " .. table.concat(missing, ", ")
      .. "; run `make workspace-bin` there to start those agents", vim.log.levels.WARN)
  end
  return home
end

function M.connect(host)
  local home = check(host)
  if not home then return end
  vim.ui.input({ prompt = "Folder on " .. host .. ": ", default = location.saved_path(host) or home },
    function(path)
      path = vim.trim(path or "")
      if path == "" then return end
      if not path:match("^/") then
        vim.notify("Use an absolute folder on " .. host, vim.log.levels.ERROR)
        return
      end
      location.switch(location.key(host, path), "agents")
    end)
end

function M.pick()
  local items = { { id = false, label = "local (this machine)", ordinal = "local", local_machine = true } }
  local connected = location.connected()
  local hosts = M.list()
  -- A host typed in by hand is not in the SSH config, but can still be connected.
  for _, host in ipairs(connected) do
    if not vim.iter(hosts):find(function(entry) return entry.host == host end) then hosts[#hosts + 1] = { host = host } end
  end
  for _, entry in ipairs(hosts) do
    local label = entry.address and entry.address ~= entry.host and (entry.host .. " (" .. entry.address .. ")") or entry.host
    local is_connected = vim.tbl_contains(connected, entry.host)
    items[#items + 1] = {
      id = entry.host, ordinal = label, connected = is_connected,
      label = label .. (is_connected and "  · connected" or "  · disconnected"),
    }
  end
  items[#items + 1] = { id = false, label = "Other host…", ordinal = "other" }
  local views = require("luanphan.view_container")
  views.select("Remote hosts", items, function(choice)
    if choice.local_machine then return location.switch(nil, "agents") end
    if choice.connected then return location.disconnect(choice.id) end
    if choice.id then return M.connect(choice.id) end
    vim.ui.input({ prompt = "Host (ssh name or user@address): " }, function(host)
      host = vim.trim(host or "")
      if host ~= "" then M.connect(host) end
    end)
  end, views.compact_picker_opts())
end

return M
