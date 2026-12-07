-- The host the host-bound panels (agents, floating terminal) show: this machine or one connected SSH
-- host. It owns the host state, the host tab row above those panels, and switching: a switch hides
-- every host-bound panel and shows the one that was in front again, for the new host. Panels only
-- read the current location.
-- A location key is a local path ("/home/me/ws") or a remote one ("example-host:/home/me/ws").
-- Remote commands run over one shared SSH connection per host.
local M = {}
local current
local connected = {}
local saved
local panels, panel_order, headers = {}, {}, {}

function M.parse(key)
  local host, path = (key or ""):match("^([^/][^:]*):(/.*)$")
  if host then return host, path end
  return nil, key
end

function M.key(host, path)
  return host and (host .. ":" .. path) or path
end

function M.host()
  return current and current.host
end

-- The location panes use: the remote one when set, otherwise Neovim's working directory.
function M.current()
  return current and M.key(current.host, current.path) or vim.fn.getcwd()
end

-- The folder new panes start in, on the current host.
function M.path()
  return current and current.path or vim.fn.getcwd()
end

function M.connected()
  return vim.list_slice(connected)
end

-- Last folder used on each host, kept across restarts.
local function saved_file()
  return vim.g.luanphan_remote_hosts_file or (vim.fn.stdpath("state") .. "/remote-hosts.json")
end

local function saved_paths()
  if not saved then
    local ok, data = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(saved_file()), "\n")) end)
    saved = ok and type(data) == "table" and data or {}
  end
  return saved
end

function M.saved_path(host)
  return saved_paths()[host]
end

function M.saved_hosts()
  local hosts = vim.tbl_keys(saved_paths())
  table.sort(hosts)
  return hosts
end

local function save_path(host, path)
  local paths = saved_paths()
  if paths[host] == path then return end
  paths[host] = path
  vim.fn.mkdir(vim.fs.dirname(saved_file()), "p")
  vim.fn.writefile({ vim.json.encode(paths) }, saved_file())
end

local function hide_panels(keep)
  for _, name in ipairs(panel_order) do
    if name ~= keep then panels[name].hide() end
  end
end

-- Sets the location. A new host first hides every host-bound panel, which still show the old
-- host, except `keep`: the caller shows the new host in that panel in place.
function M.set(key, keep)
  local host, path = M.parse(key)
  local previous = M.host()
  if host ~= previous then hide_panels(keep) end
  current = host and { host = host, path = path } or nil
  if host then
    if not vim.tbl_contains(connected, host) then connected[#connected + 1] = host end
    save_path(host, path)
    -- The host's helper shell starts now, so the first lookup does not wait for it.
    if host ~= previous then M.warm(host) end
  end
  vim.api.nvim_exec_autocmds("User", {
    pattern = "LuanphanHostChanged", modeline = false, data = { host = host, previous = previous },
  })
end

-- A panel that shows the current host. view: { visible, show, hide, relocate? }; relocate shows a
-- new folder on the same host in place. The panel also joins the overlay toggles.
function M.register(name, view)
  if not panels[name] then panel_order[#panel_order + 1] = name end
  panels[name] = view
  require("luanphan.view_container").register_overlay(name, view)
end

-- Sets the location and shows it in the host-bound panel in front, or in `fallback` (default: the
-- first registered panel) when none is.
function M.switch(key, fallback)
  local front = require("luanphan.view_container").front_overlay()
  local name = panels[front] and front or fallback or panel_order[1]
  local moved = M.parse(key) ~= M.host()
  local view = panels[name]
  -- A shown panel that can relocate moves to the new host in its own windows: closing and
  -- opening it again would flash what is behind it.
  local in_place = view ~= nil and view.relocate ~= nil and view.visible()
  M.set(key, in_place and name or nil)
  if not view then return end
  if in_place then return view.relocate() end
  if not moved and view.visible() then return end
  return require("luanphan.view_container").toggle_overlay(name)
end

-- Switches to the index-th host tab (1 is this machine), as shown in the host tab row.
function M.switch_tab(index)
  local tab = M.tabs()[index]
  if not tab then return false end
  M.switch(tab.key or nil)
  return true
end

-- Forgets a host: back to this machine if it is shown, its tab goes away, and panels drop its panes.
-- Its panes keep running there; connecting again shows them.
function M.disconnect(host)
  if M.host() == host then M.set(nil) end
  connected = vim.tbl_filter(function(name) return name ~= host end, connected)
  for _, header in pairs(headers) do header:render() end
  vim.api.nvim_exec_autocmds("User", { pattern = "LuanphanHostDisconnected", modeline = false, data = { host = host } })
  M.stop_helper(host)
  vim.system(M.ssh_args(host, { "-O", "exit" }), { text = true })
end

-- This machine, then each host connected in this Neovim, in connect order.
function M.tabs()
  local host = M.host()
  local tabs = { { label = "local", key = false, current = host == nil } }
  for _, name in ipairs(connected) do
    tabs[#tabs + 1] = { label = name, key = M.key(name, M.saved_path(name)), current = name == host }
  end
  return tabs
end

-- Panels show the host tab row once a host is connected.
function M.has_tabs()
  return #connected > 0
end

-- The host tab row of panel `name`: each panel has its own row window, all switching the same host.
function M.header(name)
  headers[name] = headers[name] or require("luanphan.view_container.header_tabs").create({
    tabs = M.tabs,
    select = function(tab) M.switch(tab.key or nil, name) end,
  })
  return headers[name]
end

local function quote(value)
  return "'" .. tostring(value):gsub("'", [['\'']]) .. "'"
end

-- Where a workspace setup installs tools. A login shell may not list them when PATH is set in an
-- interactive-only file such as .zshrc.
local remote_path = 'PATH="$PATH:$HOME/.nix-profile/bin:/nix/var/nix/profiles/default/bin:$HOME/.local/bin:$HOME/bin"; '
  .. "export PATH; "

-- argv to run `argv` at `host`, or `argv` itself for a local location. The remote side runs it from
-- a login shell, plus the setup's tool folders.
-- ssh argv through the host's shared connection, with `extra` options before the host.
function M.ssh_args(host, extra)
  local control = vim.fn.stdpath("state") .. "/ssh"
  vim.fn.mkdir(control, "p")
  local args = {
    vim.g.luanphan_ssh_command or "ssh", "-T",
    "-o", "ControlMaster=auto", "-o", "ControlPath=" .. control .. "/%C", "-o", "ControlPersist=10m",
    "-o", "BatchMode=yes", "-o", "ServerAliveInterval=30",
  }
  vim.list_extend(args, extra or {})
  args[#args + 1] = host
  return args
end

function M.command(host, argv)
  if not host then return argv end
  local command = vim.tbl_map(quote, argv)
  return vim.list_extend(M.ssh_args(host), {
    "--", 'exec "${SHELL:-sh}" -lc ' .. quote(remote_path .. table.concat(command, " ")),
  })
end

-- One long-lived shell per host, over the shared SSH connection. A lookup sent to it costs one
-- network round trip, where a command of its own costs a new SSH session each time (several round
-- trips), and the open shell keeps the connection from closing when idle: logging in again can
-- take seconds. Requests are answered in order; each runs in a subshell with no input.
local helpers = {}

local function settle(helper)
  while helper.queue[1] do
    local request = helper.queue[1]
    local out_start, out_end, code = helper.out:find("\30" .. request.id .. " (%d+)\n")
    local err_start, err_end = helper.err:find("\30" .. request.id .. "\n", 1, true)
    if not out_start or not err_start then return end
    table.remove(helper.queue, 1)
    local result = {
      code = tonumber(code), signal = 0,
      stdout = helper.out:sub(1, out_start - 1), stderr = helper.err:sub(1, err_start - 1),
    }
    helper.out, helper.err = helper.out:sub(out_end + 1), helper.err:sub(err_end + 1)
    request.done(result)
  end
end

local function stop_helper(host)
  local helper = helpers[host]
  helpers[host] = nil
  if helper and helper.job then pcall(vim.fn.jobstop, helper.job) end
end

local function helper_for(host)
  local helper = helpers[host]
  if helper then return helper end
  helper = { queue = {}, out = "", err = "", last_id = 0 }
  local function feed(stream)
    return function(_, data)
      helper[stream] = helper[stream] .. table.concat(data, "\n")
      settle(helper)
    end
  end
  local ok, job = pcall(vim.fn.jobstart, M.command(host, { "sh" }), {
    on_stdout = feed("out"), on_stderr = feed("err"),
    on_exit = function(_, code)
      helper.job = nil
      if helpers[host] == helper then helpers[host] = nil end
      -- The connection ended: what ssh said answers everything still waiting.
      local queue = helper.queue
      helper.queue = {}
      for _, request in ipairs(queue) do
        request.done({ code = code == 0 and 255 or code, signal = 0, stdout = "", stderr = vim.trim((helper.err:gsub("\30%d+\n", ""))) })
      end
    end,
  })
  if not ok or job <= 0 then return nil end
  helper.job = job
  helpers[host] = helper
  -- Whatever the login shell printed while starting ends up in this first answer, not in a lookup's.
  M.request(host, { "true" }, function() end)
  return helper
end

-- Runs `argv` at `host` through its helper shell; done(result) runs when it answered, with the
-- same fields as vim.system's result. Returns false when the helper could not start.
function M.request(host, argv, done)
  local helper = helper_for(host)
  if not helper then return false end
  helper.last_id = helper.last_id + 1
  local id = tostring(helper.last_id)
  helper.queue[#helper.queue + 1] = { id = id, done = done }
  local line = "( " .. table.concat(vim.tbl_map(quote, argv), " ") .. " ) </dev/null; "
    .. "printf '\\036" .. id .. " %s\\n' \"$?\"; printf '\\036" .. id .. "\\n' >&2\n"
  if not pcall(vim.fn.chansend, helper.job, line) then
    stop_helper(host)
    return false
  end
  return true
end

-- Runs `argv` at `host` (or here) and waits. Returns the result, or nil and the reason when the
-- program could not start or did not answer in time.
function M.run(host, argv, timeout)
  if host then
    local result
    if M.request(host, argv, function(answer) result = answer end) then
      vim.wait(timeout or 10000, function() return result ~= nil end, 5)
      if result then return result end
      -- A helper that does not answer is not asked again.
      stop_helper(host)
      return nil, "no answer from " .. host
    end
  end
  local ok, job = pcall(vim.system, M.command(host, argv), { text = true })
  if not ok then return nil, tostring(job) end
  local result = job:wait(timeout or 10000)
  if result.signal ~= 0 then return nil, "no answer from " .. (host or "this machine") end
  return result
end

-- Folders used on each host, newest first, kept across restarts.
local recent
local function recent_file()
  return vim.g.luanphan_remote_folders_file or (vim.fn.stdpath("state") .. "/remote-folders.json")
end

function M.recent_paths(host)
  if not recent then
    local ok, data = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(recent_file()), "\n")) end)
    recent = ok and type(data) == "table" and data or {}
  end
  local paths = vim.list_slice(type(recent[host]) == "table" and recent[host] or {})
  local last = M.saved_path(host)
  if last and not vim.tbl_contains(paths, last) then table.insert(paths, 1, last) end
  return paths
end

local function remember_path(host, path)
  local paths = vim.tbl_filter(function(item) return item ~= path end, M.recent_paths(host))
  table.insert(paths, 1, path)
  recent[host] = vim.list_slice(paths, 1, 20)
  vim.fn.mkdir(vim.fs.dirname(recent_file()), "p")
  vim.fn.writefile({ vim.json.encode(recent) }, recent_file())
end

function M.forget_path(host, path)
  local paths = M.recent_paths(host)
  local kept = vim.tbl_filter(function(item) return item ~= path end, paths)
  if #kept == #paths then return false end
  recent[host] = kept
  vim.fn.writefile({ vim.json.encode(recent) }, recent_file())
  return true
end

vim.api.nvim_create_autocmd("User", {
  group = vim.api.nvim_create_augroup("LuanphanHostRecentPaths", { clear = true }),
  pattern = "LuanphanHostChanged",
  callback = function() if current then remember_path(current.host, current.path) end end,
})

-- Folder lookups on `host`, or on this machine without one, so one folder picker serves both.
-- A remote lookup goes over the shared SSH connection once per folder and is remembered for as
-- long as the returned table lives. `failed(reason)` runs once when the host stops answering.
-- Returns { host, home(), normalize(path), expand(input), children(path), is_dir(path) }.
function M.files(host, failed)
  local uv = vim.uv
  local files = { host = host }

  function files.normalize(path)
    local normalized = vim.fs.normalize(host and path or vim.fn.fnamemodify(path, ":p"))
    if normalized ~= "/" then normalized = normalized:gsub("/+$", "") end
    return normalized
  end

  if not host then
    function files.home() return files.normalize(vim.fn.expand("~")) end
    function files.expand(input) return vim.fn.expand(input) end
    function files.is_dir(path)
      if path == "" then return false end
      local stat = uv.fs_stat(path)
      return stat and stat.type == "directory" or false
    end
    -- Names of the folders in `path` that are not hidden, or nil when it is not a folder.
    function files.children(path)
      if not files.is_dir(path) then return nil end
      local names = {}
      local handle = uv.fs_scandir(path)
      while handle do
        local name = uv.fs_scandir_next(handle)
        if not name then break end
        if name:sub(1, 1) ~= "." and files.is_dir(path .. (path == "/" and "" or "/") .. name) then names[#names + 1] = name end
      end
      table.sort(names)
      return names
    end
    return files
  end

  local listed, home, down = {}, nil, false
  local function ask(script, argument)
    if down then return nil end
    local result, reason = M.run(host, { "sh", "-c", script, "sh", argument or "" })
    -- 255 is ssh's own failure; the script's codes are 0 and 3.
    if not result or result.code == 255 then
      down = true
      if failed then failed(reason or vim.trim(result.stderr or "")) end
      return nil
    end
    return result
  end

  function files.home()
    if not home then
      local result = ask('cd && pwd')
      home = result and result.code == 0 and vim.trim(result.stdout):match("^/[^\n]*") or "/"
    end
    return home
  end

  function files.expand(input)
    if input == "~" or input:sub(1, 2) == "~/" then return files.home() .. input:sub(2) end
    return input
  end

  function files.children(path)
    if listed[path] == nil then
      local result = ask([[cd -- "$1" 2>/dev/null || exit 3; for d in */; do [ -d "$d" ] && printf '%s\n' "${d%/}"; done; exit 0]], path)
      if not result then return nil end
      listed[path] = result.code == 0 and vim.split(vim.trim(result.stdout), "\n", { trimempty = true }) or false
      if listed[path] then table.sort(listed[path]) end
    end
    return listed[path] or nil
  end

  function files.is_dir(path)
    if path == "" then return false end
    if path == "/" or listed[path] then return true end
    -- A listed parent answers for its visible folders; hidden ones and unknown parents are asked.
    local parent, name = vim.fs.dirname(path), vim.fs.basename(path)
    if listed[parent] and name:sub(1, 1) ~= "." then return vim.tbl_contains(listed[parent], name) end
    return files.children(path) ~= nil
  end

  return files
end

-- Steps a connect runs before the host is shown, such as installing a tool there. Each is
-- prepare(host, done) and calls done(ok, message): a message is shown as an error when not ok, as
-- a warning otherwise. A failed step does not stop the connect; it says what will not work.
local preparers, preparer_order = {}, {}

function M.prepare(name, step)
  if not preparers[name] then preparer_order[#preparer_order + 1] = name end
  preparers[name] = step
end

function M.run_prepare(host, done)
  local index = 0
  local function next_step()
    index = index + 1
    local step = preparers[preparer_order[index]]
    if not step then return done() end
    local called = false
    local ok, err = pcall(step, host, function(success, message)
      if called then return end
      called = true
      vim.schedule(function()
        if message then vim.notify(message, success and vim.log.levels.WARN or vim.log.levels.ERROR) end
        next_step()
      end)
    end)
    if not ok and not called then
      called = true
      vim.notify(tostring(err), vim.log.levels.ERROR)
      next_step()
    end
  end
  next_step()
end

M.stop_helper = stop_helper
function M.warm(host) helper_for(host) end

-- Shell text that adds the setup's tool folders to PATH on a host.
M.remote_path = remote_path

vim.api.nvim_create_user_command("Host", function(command)
  local key = vim.trim(command.args)
  if key ~= "" and not M.parse(key) then
    vim.notify("Use host:/absolute/path, or no argument for this machine", vim.log.levels.ERROR)
    return
  end
  M.set(key ~= "" and key or nil)
  vim.notify("Host: " .. M.current())
end, { nargs = "?", desc = "Show panels for a host: host:/path, or no argument for this machine" })

vim.keymap.set("n", "<leader>wc", function() require("luanphan.host_container.picker").pick() end,
  { desc = "Open a remote host in its own window" })
vim.api.nvim_create_user_command("HostConnectHere", function(command)
  require("luanphan.host_container.picker").connect(command.args)
end, { nargs = 1, desc = "Show a remote host's folders and agents inside this Neovim" })

return M
