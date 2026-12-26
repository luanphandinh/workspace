-- How much of each agent's plan is used, for the row above the agents sidebar. An agent's plugin
-- reads it (its `usage.read`); this file keeps what was read, decides when to read again and words it.
-- Nothing runs on a timer, and nothing is read for a row that is not on screen: a value is read as
-- the row comes on screen and, while it is there, when an agent finishes a turn.
local M = {}
local settings = require("luanphan.global_settings")

-- Seconds a read may take. One that is busy for longer lost its answer: the next no longer waits for it.
local PATIENCE = 60

-- By agent: usage (what was read last), at (when), busy (when the read that is running started),
-- stale (a turn ended since the last read started), context (the session whose turn ended last).
local entries = {}
local listeners = {}

-- `listener` runs when there is a new value that the row does not show yet.
function M.on_change(listener)
  listeners[#listeners + 1] = listener
end

local function entry_of(kind)
  entries[kind] = entries[kind] or {}
  return entries[kind]
end

-- `drawing`: the row is being drawn. Then a value younger than the plugin keeps it (`usage.keep`
-- seconds) is not read again unless a turn ended since, and one that is read at once is not told
-- to the listeners: it is in the row they are drawing.
local function read(kind, source, drawing)
  local entry, now = entry_of(kind), os.time()
  if entry.busy and now - entry.busy < PATIENCE then return end
  if drawing and not entry.stale and entry.at and now - entry.at < (source.keep or 0) then return end
  entry.busy, entry.stale = now, nil
  local ok, err = pcall(source.read, function(usage)
    entry.busy, entry.at = nil, os.time()
    -- A read that fails keeps the value before it.
    if not usage or vim.deep_equal(usage, entry.usage) then return end
    entry.usage = usage
    if not drawing then
      for _, listener in ipairs(listeners) do listener() end
    end
  end, entry.context or {})
  drawing = false
  -- Other programs write what is read here: a form this code does not know must not break the panel.
  if not ok then
    entry.busy, entry.at = nil, os.time()
    vim.notify_once(("Could not read the %s usage: %s"):format(kind, err), vim.log.levels.WARN)
  end
end

-- An agent of this kind finished a turn, so it has used more. context.thread_id: its session.
-- `shown`: the row is on screen. A row that is not reads this as it comes back.
function M.refresh(kind, provider, context, shown)
  if not (provider and provider.usage) then return end
  local entry = entry_of(kind)
  entry.context, entry.stale = context, true
  if shown and settings.read().display_usage[kind] then read(kind, provider.usage) end
end

local function round(value)
  return math.floor(value + 0.5)
end

-- "42%": the week's window, else the session's. "$146/$584" or "120/500": a plan with a quota, which
-- is a percentage too when `compact`. "--": nothing is known (yet).
function M.text(usage, compact)
  if not usage then return "--" end
  local quota = usage.quota
  if quota and compact then return ("%d%%"):format(round(quota.used / quota.limit * 100)) end
  if quota then
    local unit = quota.unit or ""
    return ("%s%d/%s%d"):format(unit, round(quota.used), unit, round(quota.limit))
  end
  local window = usage.weekly or usage.session or usage.monthly
  if not window then return "--" end
  -- A window that has ended starts again from nothing.
  local ended = window.resets_at and window.resets_at <= os.time()
  return ("%d%%"):format(ended and 0 or round(window.percent))
end

-- The row, as `{ text, highlight }` chunks: the icon of each agent that [display_usage] turns on,
-- then its usage. highlight(kind): the highlight of that agent's icon, if it has one. A row wider
-- than `width` cells is written shorter. `appearing`: the row is coming on screen.
function M.chunks(kinds, providers, highlight, width, appearing)
  local display, shown = settings.read().display_usage, {}
  for _, kind in ipairs(kinds) do
    local source = providers[kind].usage
    if source and display[kind] then
      shown[#shown + 1] = kind
      local entry = entries[kind]
      -- Also read for a row that is behind: an agent turned on while the row is on screen, or a
      -- turn that ended while another read was running.
      if appearing or not entry or entry.stale then read(kind, source, true) end
    end
  end
  local function row(compact)
    local chunks, cells = {}, 0
    for index, kind in ipairs(shown) do
      if index > 1 then chunks[#chunks + 1] = { compact and " " or "  " } end
      chunks[#chunks + 1] = { providers[kind].icon, highlight(kind) }
      chunks[#chunks + 1] = { " " .. M.text(entry_of(kind).usage, compact) }
    end
    for _, chunk in ipairs(chunks) do cells = cells + vim.fn.strdisplaywidth(chunk[1]) end
    return chunks, cells
  end
  local chunks, cells = row(false)
  if width and cells > width then chunks = row(true) end
  return chunks
end

return M
