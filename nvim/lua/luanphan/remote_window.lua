-- <leader>wc: a host's own Neovim in Neovide. Neovim runs on the host, with the host's config,
-- files, language servers and agents, so nothing in the editor needs to know it is remote. Neovide
-- here only draws it, through the host's Neovim socket forwarded over SSH.
--
-- It shows as a tab of this Neovide when Neovide starts Neovim through bin/neovide-nvim, which
-- connects a window asked for with the socket to it; otherwise as a Neovide window of its own.
--
-- The host's Neovim keeps running when the connection drops: opening the host again shows it
-- where it was. Closing its tab ends it, as closing a tab ends this machine's Neovim; a window
-- of its own leaves it running.
local M = {}

local function quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

-- ssh argv through one shared connection per host, so only the first call logs in.
local function ssh(host, extra, command)
  local control = vim.fn.stdpath("state") .. "/ssh"
  vim.fn.mkdir(control, "p")
  local args = {
    vim.g.luanphan_ssh_command or "ssh", "-T",
    "-o", "ControlMaster=auto", "-o", "ControlPath=" .. control .. "/%C", "-o", "ControlPersist=10m",
    "-o", "BatchMode=yes", "-o", "ServerAliveInterval=30",
  }
  vim.list_extend(args, extra or {})
  args[#args + 1] = host
  if command then vim.list_extend(args, { "--", command }) end
  return args
end

-- Runs on the host, in sh under its login shell (for PATH): starts its Neovim unless one already
-- listens, and prints where. `host` is set first: the name the host was opened by, for its tab.
local start_script = [[
command -v nvim >/dev/null 2>&1 || { echo "no nvim on PATH there" >&2; exit 3; }
dir="${XDG_STATE_HOME:-$HOME/.local/state}/nvim"
sock="$dir/remote-window.sock"
mkdir -p "$dir" || exit 4
listening() { nvim --server "$sock" --remote-expr 1 >/dev/null 2>&1; }
if ! listening; then
  rm -f "$sock"
  cd "$HOME" || exit 4
  run=nohup
  command -v setsid >/dev/null 2>&1 && run="setsid nohup"
  LUANPHAN_REMOTE_WINDOW=1 LUANPHAN_REMOTE_HOST="$host" $run nvim --headless --listen "$sock" >/dev/null 2>&1 </dev/null &
  i=0
  while [ "$i" -lt 150 ] && ! listening; do sleep 0.1; i=$((i + 1)); done
fi
listening || { echo "Neovim did not start there" >&2; exit 4; }
printf 'socket\t%s\n' "$sock"
]]

local function local_socket(host)
  local dir = vim.g.luanphan_remote_window_dir or (vim.fn.stdpath("state") .. "/remote-window")
  vim.fn.mkdir(dir, "p")
  return dir .. "/" .. host:gsub("[^%w._-]", "_") .. ".sock"
end

-- Asks the Neovim behind a socket how many screens show it; nil when nothing answers there.
local function screens(path)
  local ok, channel = pcall(vim.fn.sockconnect, "pipe", path, { rpc = true })
  if not ok or channel <= 0 then return nil end
  local answered, count = pcall(vim.rpcrequest, channel, "nvim_exec_lua", "return #vim.api.nvim_list_uis()", {})
  pcall(vim.fn.chanclose, channel)
  return answered and count or nil
end

local function reason_of(result)
  local reason = vim.trim(result.stderr or "")
  if reason == "" then reason = vim.trim(result.stdout or "") end
  return reason ~= "" and reason or ("ssh ended with code " .. result.code)
end

-- Runs argv, then next(result) on the main loop; a program that cannot start reports as a failure.
local function run(argv, opts, next)
  local ok, err = pcall(vim.system, argv, vim.tbl_extend("force", { text = true }, opts or {}), vim.schedule_wrap(next))
  if not ok then vim.schedule(function() next({ code = 127, stdout = "", stderr = tostring(err) }) end) end
end

-- Hosts opened before, kept across restarts: a host typed by hand is offered again.
local function saved_file()
  return vim.g.luanphan_remote_hosts_file or (vim.fn.stdpath("state") .. "/remote-hosts.json")
end

local function saved_hosts()
  local ok, data = pcall(function() return vim.json.decode(table.concat(vim.fn.readfile(saved_file()), "\n")) end)
  return ok and type(data) == "table" and data or {}
end

local function remember(host)
  local hosts = saved_hosts()
  if hosts[host] then return end
  hosts[host] = true
  vim.fn.mkdir(vim.fs.dirname(saved_file()), "p")
  vim.fn.writefile({ vim.json.encode(hosts) }, saved_file())
end

local opening = {}

-- Shows `host`'s Neovim in a Neovide window. done(ok) runs when the window was asked for, or the
-- reason it could not be was told.
function M.open(host, done)
  done = done or function() end
  if opening[host] then return end
  opening[host] = true
  local function finish(ok, message, level)
    opening[host] = nil
    if message then vim.notify(message, level or (ok and vim.log.levels.INFO or vim.log.levels.ERROR)) end
    done(ok)
  end
  vim.notify("Connecting to " .. host .. "…")
  run(ssh(host, nil, 'exec "${SHELL:-sh}" -lc ' .. quote("exec sh -s")), { stdin = "host=" .. quote(host) .. "\n" .. start_script }, function(started)
    local remote = (started.stdout or ""):match("socket\t([^\n]+)")
    if started.code ~= 0 or not remote then
      local what = started.code == 255 and "Could not connect to " or "Could not start Neovim on "
      return finish(false, what .. host .. ": " .. reason_of(started))
    end
    local path = local_socket(host)
    local function show()
      local shown = screens(path)
      if not shown then return finish(false, "Could not reach Neovim on " .. host .. " through the SSH connection") end
      if shown > 0 then return finish(true, host .. " is already open in another window") end
      local neovide = vim.g.luanphan_neovide_command or "neovide"
      if vim.fn.executable(neovide) ~= 1 then
        return finish(false, "Neovide is not on PATH; " .. host .. " is ready at " .. path
          .. " (nvim --server " .. path .. " --remote-ui)", vim.log.levels.WARN)
      end
      -- This Neovim came through bin/neovide-nvim: the running Neovide gives the socket a tab.
      local ask = vim.env.LUANPHAN_NEOVIDE_NVIM == "1" and { neovide, "--reuse-instance", "--new-window", path }
        or { neovide, "--fork", "--server", path }
      local ok, err = pcall(vim.system, ask, { detach = true })
      if not ok then return finish(false, "Could not start Neovide: " .. tostring(err)) end
      remember(host)
      finish(true)
    end
    if screens(path) then return show() end
    -- Nothing answers here: forward this machine's socket to the host's, replacing a stale one.
    local forward = { "-L", path .. ":" .. remote }
    run(ssh(host, vim.list_extend({ "-O", "cancel" }, forward)), nil, function()
      vim.fn.delete(path)
      run(ssh(host, vim.list_extend({ "-O", "forward" }, forward)), nil, function(forwarded)
        if forwarded.code ~= 0 then
          return finish(false, "Could not forward Neovim from " .. host .. ": " .. reason_of(forwarded))
        end
        show()
      end)
    end)
  end)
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
        if not pattern:match("^[/~]") then pattern = vim.fn.expand("~/.ssh") .. "/" .. pattern end
        for _, file in ipairs(vim.fn.glob(vim.fn.expand(pattern), false, true)) do read_config(file, hosts, seen) end
      end
    end
  end
end

-- SSH config hosts, then hosts opened before that the config does not list.
function M.list()
  local hosts = { by_name = {} }
  read_config(vim.g.luanphan_ssh_config or "~/.ssh/config", hosts, {})
  local saved = vim.tbl_keys(saved_hosts())
  table.sort(saved)
  for _, name in ipairs(saved) do
    if not hosts.by_name[name] then hosts[#hosts + 1] = { host = name } end
  end
  hosts.by_name = nil
  return hosts
end

function M.pick()
  local items = {}
  for _, entry in ipairs(M.list()) do
    local label = entry.address and entry.address ~= entry.host and (entry.host .. " (" .. entry.address .. ")") or entry.host
    items[#items + 1] = { id = entry.host, ordinal = label, label = label }
  end
  items[#items + 1] = { id = false, label = "Other host…", ordinal = "other" }
  local views = require("luanphan.view_container")
  views.select("Remote hosts", items, function(choice)
    if choice.id then return M.open(choice.id) end
    vim.ui.input({ prompt = "Host (ssh name or user@address): " }, function(host)
      host = vim.trim(host or "")
      if host ~= "" then M.open(host) end
    end)
  end, views.compact_picker_opts())
end

vim.keymap.set("n", "<leader>wc", M.pick, { desc = "Open a remote host in its own window" })

return M
