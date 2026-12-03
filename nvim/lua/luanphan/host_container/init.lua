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

local function hide_panels()
  for _, name in ipairs(panel_order) do panels[name].hide() end
end

-- Sets the location. A new host first hides every host-bound panel, which still show the old host.
function M.set(key)
  local host, path = M.parse(key)
  local previous = M.host()
  if host ~= previous then hide_panels() end
  current = host and { host = host, path = path } or nil
  if host then
    if not vim.tbl_contains(connected, host) then connected[#connected + 1] = host end
    save_path(host, path)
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
  M.set(key)
  local view = panels[name]
  if not view then return end
  if not moved and view.visible() then
    if view.relocate then view.relocate() end
    return
  end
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
    "-o", "BatchMode=yes",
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
  { desc = "Connect or disconnect a remote host" })

return M
