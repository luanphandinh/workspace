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
local pending_reads = {} -- bufnr -> { emit = fn, retries = n, again = bool }

local function grok_home()
  return (vim.env.GROK_HOME ~= "" and vim.env.GROK_HOME) or (vim.fn.expand("~") .. "/.grok")
end

local function file_stamp(stat)
  return ("%d.%d:%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size, stat.ino)
end

-- Reads the session's active model asynchronously from Grok's agent-host session directory.
local function read_session_model_async(id, callback)
  if type(id) ~= "string" or id == "" then return callback(nil) end
  local path = grok_home() .. "/agent-host/sessions/" .. id .. "/grok-session-model"
  uv.fs_stat(path, function(stat_err, stat)
    if stat_err or not stat then
      model_cache[path] = nil
      return vim.schedule(function() callback(nil) end)
    end
    local stamp = file_stamp(stat)
    local hit = model_cache[path]
    if hit and hit.stamp == stamp then
      return vim.schedule(function() callback(hit.model) end)
    end
    uv.fs_open(path, "r", 292, function(open_err, fd)
      if open_err or not fd then return vim.schedule(function() callback(nil) end) end
      uv.fs_read(fd, math.min(stat.size, 256), 0, function(read_err, text)
        uv.fs_close(fd, function() end)
        vim.schedule(function()
          if read_err or type(text) ~= "string" then return callback(nil) end
          local model = vim.trim(text)
          model = model ~= "" and model or nil
          model_cache[path] = { stamp = stamp, model = model }
          callback(model)
        end)
      end)
    end)
  end)
end

local function observe_model(bufnr, emit, retries)
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].luanphan_view_kind ~= "grok" then
    pending_reads[bufnr] = nil
    return
  end
  local active = pending_reads[bufnr]
  if active then
    active.emit = emit
    active.retries = math.max(active.retries, retries or 0)
    active.again = true
    return
  end
  local state = { emit = emit, retries = retries or 0, again = false }
  pending_reads[bufnr] = state
  local id = vim.b[bufnr].luanphan_view_thread_id
  read_session_model_async(id, function(model)
    if pending_reads[bufnr] == state then pending_reads[bufnr] = nil end
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].luanphan_view_kind ~= "grok" then return end
    if model then
      if vim.b[bufnr].luanphan_view_model ~= model then state.emit({ model = model }) end
      if state.again then observe_model(bufnr, state.emit, 0) end
      return
    end
    if state.again then
      observe_model(bufnr, state.emit, state.retries)
    elseif state.retries > 0 then
      vim.defer_fn(function() observe_model(bufnr, state.emit, state.retries - 1) end, 500)
    end
  end)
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
  if event.status or event.title then
    vim.schedule(function() observe_model(bufnr, emit, 0) end)
  end
  if not event.title then return end
  local buf = vim.b[bufnr]
  if buf.luanphan_grok_title == event.title then return end
  buf.luanphan_grok_title = event.title
  emit({ refresh_title = true, save_title = true })
end

return M
