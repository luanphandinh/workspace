-- Grok reports its own status via OSC 7501 (picked up directly by herdr-core and by
-- pane_status.from_osc on tmux). Session IDs for new panes come from the launch script,
-- and the active model is read from Grok's per-session state file under $GROK_HOME.
local uv = vim.uv
local M = {
  -- Material Design circular orbit/swirl (md-atom_variant).
  icon = "\u{f0e7b}",
  icon_color = "fg",
  plugin = "luanphan-grok-agent",
  programs = { "grok" },
  status = { initial = "idle" },
  -- After a restart, opening the panel in a folder brings back every session saved there.
  restore_on_open = true,
  -- Grok with a generated session id for new panes: see the launch script.
  defaults = { cmd = { vim.fn.stdpath("config") .. "/lua/luanphan/agents/plugins/grok/launch" } },
  -- How much of the plan is used, for the row above the agents sidebar: see agents/usage.lua.
  usage = require("luanphan.agents.plugins.grok.usage"),
}

-- Grok can run other makers' models: a pane shows the icon of its model's maker, led by Grok's
-- own galaxy icon. With one of Grok's own models, the galaxy icon stands alone.
M.item_icon = require("luanphan.agents.model_icons").for_host(M.icon, "xai")

local model_cache = {}

local function grok_home()
  return (vim.env.GROK_HOME ~= "" and vim.env.GROK_HOME) or (vim.fn.expand("~") .. "/.grok")
end

local function file_stamp(stat)
  return ("%d.%d:%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size, stat.ino)
end

-- Reads the session's active model from Grok's agent-host session directory.
local function read_session_model(id)
  if type(id) ~= "string" or id == "" then return nil end
  local path = grok_home() .. "/agent-host/sessions/" .. id .. "/grok-session-model"
  local stat = uv.fs_stat(path)
  if not stat then
    model_cache[path] = nil
    return nil
  end
  local stamp = file_stamp(stat)
  local hit = model_cache[path]
  if hit and hit.stamp == stamp then return hit.model end
  local fd = uv.fs_open(path, "r", 292)
  if not fd then return nil end
  local text = uv.fs_read(fd, math.min(stat.size, 256), 0) or ""
  uv.fs_close(fd)
  local model = vim.trim(text)
  model = model ~= "" and model or nil
  model_cache[path] = { stamp = stamp, model = model }
  return model
end

local function observe_model(bufnr, emit, retries)
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].luanphan_view_kind ~= "grok" then return end
  local id = vim.b[bufnr].luanphan_view_thread_id
  local model = read_session_model(id)
  if model then
    if vim.b[bufnr].luanphan_view_model ~= model then emit({ model = model }) end
    return
  end
  if (retries or 0) > 0 then
    vim.defer_fn(function() observe_model(bufnr, emit, retries - 1) end, 500)
  end
end

function M.resume(id)
  return { "--resume", id }
end

function M.display_title(title)
  return title
end

-- The session's name is kept with it: the sidebar lists a saved session by it.
function M.saved_title(bufnr)
  return require("luanphan.view_container").own_label(bufnr, "grok")
end

function M.decode_event(bufnr, event, emit)
  local sequence = event.sequence or ""
  local id = sequence:match("^\27%]39001;grok%-session=([%x-]+)$")
  if id then
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(bufnr) then return end
      emit({ thread_id = id })
      -- Grok writes grok-session-model shortly after creating the session directory.
      vim.defer_fn(function() observe_model(bufnr, emit, 3) end, 250)
    end)
    return
  end
  local model = sequence:match("^\27%]39001;grok%-model=([%w%._ %-]+)$")
  if model then
    emit({ model = model })
    return
  end
  if event.status then
    vim.schedule(function() observe_model(bufnr, emit, 0) end)
  end
  if not event.title then return end
  vim.schedule(function() observe_model(bufnr, emit, 0) end)
  local buf = vim.b[bufnr]
  if buf.luanphan_grok_title == event.title then return end
  buf.luanphan_grok_title = event.title
  emit({ refresh_title = true, save_title = true })
end

return M
