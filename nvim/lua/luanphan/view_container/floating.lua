local M = {}
local hosts = require("luanphan.host_container")
local backend
-- One panel per host on your regular tmux server, each keeping its connection while hidden.
local tmux = {}

local function tmux_panel()
  local current = hosts.host()
  local key = current or ""
  if not tmux[key] then
    tmux[key] = require("luanphan.view_container.tmux.panel").create({
      name = current and ("@" .. current) or nil, host = current,
      settings = "floating_terminal",
      -- The current host's tab row and folder; a remote host uses its default tmux server.
      header = function() return hosts.header("floating") end,
      cwd = hosts.path,
      server = function()
        if current then return { host = current, config = vim.g.luanphan_floating_tmux_config } end
        local socket = vim.g.luanphan_floating_tmux_socket
        if not socket and vim.env.TMUX then
          local inherited = vim.env.TMUX:match("^(.*),%d+,%d+$")
          if inherited and vim.uv.fs_stat(inherited) then socket = inherited end
        end
        return { socket = socket, config = vim.g.luanphan_floating_tmux_config }
      end,
    })
  end
  return tmux[key]
end

local function open_backend()
  local settings = require("luanphan.global_settings").read().floating_terminal
  if settings.backend == "shell" then
    if hosts.host() then
      vim.notify("The shell backend runs on this machine only; set floating_terminal.backend to \"tmux\"", vim.log.levels.WARN)
    end
    return require("luanphan.view_container.floating_shell")
  end
  if vim.fn.executable("tmux") == 1 then return tmux_panel() end
  vim.notify("tmux is unavailable. Set floating_terminal.backend to \"shell\" to use a local shell.", vim.log.levels.ERROR)
end

function M.hide()
  return backend and backend.hide() or false
end

function M.open()
  backend = open_backend()
  if backend then backend.open() end
end

function M.visible()
  return backend ~= nil and backend.visible() or false
end

hosts.register("floating", { visible = M.visible, show = M.open, hide = M.hide })

function M.toggle()
  return require("luanphan.view_container").toggle_overlay("floating")
end

return M
