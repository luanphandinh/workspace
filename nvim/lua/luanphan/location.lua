-- Where agent panes run. A location key is a local path ("/home/me/ws") or a remote one
-- ("example-host:/home/me/ws"). Remote commands run over one shared SSH connection per host.
local M = {}
local current
local connected = {}
local saved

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

-- The location agent panes use: the remote one when set, otherwise Neovim's working directory.
function M.current()
  return current and M.key(current.host, current.path) or vim.fn.getcwd()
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

function M.set(key)
  local host, path = M.parse(key)
  local previous = M.host()
  current = host and { host = host, path = path } or nil
  if host then
    if not vim.tbl_contains(connected, host) then connected[#connected + 1] = host end
    local paths = saved_paths()
    if paths[host] ~= path then
      paths[host] = path
      vim.fn.mkdir(vim.fs.dirname(saved_file()), "p")
      vim.fn.writefile({ vim.json.encode(paths) }, saved_file())
    end
  end
  vim.api.nvim_exec_autocmds("User", {
    pattern = "LuanphanLocationChanged", modeline = false, data = { host = host, previous = previous },
  })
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

-- A header strip of these tabs for a panel; `select` gets the picked tab ({ label, key, current }).
function M.tab_header(select)
  return require("luanphan.view_container.header_tabs").create({ tabs = M.tabs, select = select })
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
function M.command(host, argv)
  if not host then return argv end
  local control = vim.fn.stdpath("state") .. "/ssh"
  vim.fn.mkdir(control, "p")
  local command = vim.tbl_map(quote, argv)
  return {
    vim.g.luanphan_ssh_command or "ssh", "-T",
    "-o", "ControlMaster=auto", "-o", "ControlPath=" .. control .. "/%C", "-o", "ControlPersist=10m",
    "-o", "BatchMode=yes", host, "--",
    'exec "${SHELL:-sh}" -lc ' .. quote(remote_path .. table.concat(command, " ")),
  }
end

vim.api.nvim_create_user_command("Host", function(command)
  local key = vim.trim(command.args)
  if key ~= "" and not M.parse(key) then
    vim.notify("Use host:/absolute/path, or no argument for this machine", vim.log.levels.ERROR)
    return
  end
  M.set(key ~= "" and key or nil)
  vim.notify("Agents: " .. M.current())
end, { nargs = "?", desc = "Run agent panes on a host: host:/path, or no argument for this machine" })

vim.keymap.set("n", "<leader>wc", function() require("luanphan.remote_hosts").pick() end,
  { desc = "Connect agents to a remote host" })

return M
