-- How much of each agent's plan is used, for the row above the agents sidebar. An agent's plugin
-- reads it (its `usage.read`); this file keeps what was read, decides when to read again and words it.
-- Nothing runs on a timer, and nothing is read for a row that is not on screen: a value is read as
-- the row comes on screen and, while it is there, when an agent finishes a turn.
local M = {}
local settings = require("luanphan.global_settings")

-- Seconds a read may take. One that is busy for longer lost its answer: the next no longer waits for it.
local PATIENCE = 60
local window_order = { "session", "weekly", "monthly" }
local window_prefix = { weekly = "W", monthly = "M" }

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

-- What the settings say about an agent's usage: its own section, [agents.usage.<agent>].
local function options_of(kind, all)
  local usage = all or settings.current().agents.usage
  return (usage and usage[kind]) or {}
end

-- `drawing`: the row is being drawn. Then a value younger than the plugin keeps it (`usage.keep`
-- seconds) is not read again unless a turn ended since, and one that is read at once is not told
-- to the listeners: it is in the row they are drawing.
local function read(kind, source, drawing)
  local entry, now = entry_of(kind), os.time()
  if entry.busy and now - entry.busy < PATIENCE then return end
  if drawing and not entry.stale and entry.at and now - entry.at < (source.keep or 0) then return end
  entry.seq = (entry.seq or 0) + 1
  local seq = entry.seq
  entry.busy, entry.stale = now, nil
  local ok, err = pcall(source.read, function(usage)
    if entry.seq ~= seq then return end
    entry.busy, entry.at = nil, os.time()
    -- A read that fails keeps the value before it.
    if usage and not vim.deep_equal(usage, entry.usage) then
      entry.usage = usage
      if not drawing then
        for _, listener in ipairs(listeners) do listener() end
      end
    end
    -- Another turn ended while this read was running: read once more so the newest value shows.
    if entry.stale then
      vim.schedule(function()
        if entry.stale then read(kind, source, false) end
      end)
    end
  end, entry.context or {})
  drawing = false
  -- Other programs write what is read here: a form this code does not know must not break the panel.
  if not ok then
    if entry.seq == seq then entry.busy, entry.at = nil, os.time() end
    vim.notify_once(("Could not read the %s usage: %s"):format(kind, err), vim.log.levels.WARN)
  end
end

-- An agent of this kind finished a turn, so it has used more. context.thread_id: its session.
-- `shown`: the row is on screen. A row that is not reads this as it comes back.
function M.refresh(kind, provider, context, shown)
  if not (provider and provider.usage) then return end
  local entry = entry_of(kind)
  entry.context, entry.stale = context, true
  if shown and options_of(kind).enabled then read(kind, provider.usage) end
end

local function round(value)
  return math.floor(value + 0.5)
end

-- A percentage as the agent's settings ask for it: of what is used, or of what is left.
local function percent(used, options)
  return ("%d%%"):format(round(options.show == "left" and math.max(0, 100 - used) or used))
end

-- An agent's usage as its settings ask for it: the number the row gives first, then what is gray
-- after it, if anything.
--   "42%"        the first available window in display order, with the second in gray
--   "M25%"       how much of a monthly quota; its amounts are gray, "$120/$500" or "120/500"
--   "--"         nothing is known (yet), or the settings turn all of it off
-- `detail`: how much of the gray part there is: "full", "short" (of a quota only the amount, "$120")
-- or nil for none.
function M.texts(usage, options, detail)
  usage = usage or {}
  local quota = usage.quota
  if quota then
    local main = window_prefix.monthly .. percent(quota.used / quota.limit * 100, options)
    if not (detail and options.detail) then return main end
    local unit = quota.unit or ""
    local amount = unit .. round(options.show == "left" and math.max(0, quota.limit - quota.used) or quota.used)
    return main, detail == "short" and amount or amount .. "/" .. unit .. round(quota.limit)
  end
  local windows = {}
  for _, name in ipairs(window_order) do
    local window = options[name] ~= false and usage[name]
    if window then
      -- A window that has ended starts again from nothing.
      local ended = window.resets_at and window.resets_at <= os.time()
      windows[#windows + 1] = (window_prefix[name] or "") .. percent(ended and 0 or window.percent, options)
    end
  end
  return windows[1] or "--", detail and windows[2] or nil
end

-- The row, as `{ text, highlight }` chunks: the icon of each agent whose settings turn it on, then
-- its usage. highlight(kind): the highlight of that agent's icon, if it has one. `appearing`: the
-- row is coming on screen. A row wider than `width` cells gets shorter until it fits: one space
-- between the agents, then less of the gray parts, then none.
function M.chunks(kinds, providers, highlight, width, appearing)
  local shown, options = {}, {}
  local all_usage = settings.current().agents.usage
  for _, kind in ipairs(kinds) do
    local source = providers[kind].usage
    options[kind] = source and options_of(kind, all_usage)
    if source and options[kind].enabled then
      shown[#shown + 1] = kind
      local entry = entries[kind]
      -- Also read for a row that is behind: an agent turned on while the row is on screen, or a
      -- turn that ended while another read was running.
      if appearing or not entry or entry.stale then read(kind, source, true) end
    end
  end
  local function row(detail, gap)
    local chunks, cells = {}, 0
    for index, kind in ipairs(shown) do
      local main, gray = M.texts(entry_of(kind).usage, options[kind], detail)
      if index > 1 then chunks[#chunks + 1] = { gap } end
      chunks[#chunks + 1] = { providers[kind].icon, highlight(kind) }
      chunks[#chunks + 1] = { " " .. main }
      if gray then chunks[#chunks + 1] = { " " .. gray, "Comment" } end
    end
    for _, chunk in ipairs(chunks) do cells = cells + vim.fn.strdisplaywidth(chunk[1]) end
    return chunks, cells
  end
  local chunks
  for _, detail in ipairs({ "full", "short", false }) do
    for _, gap in ipairs({ "  ", " " }) do
      local cells
      chunks, cells = row(detail, gap)
      if not width or cells <= width then return chunks end
    end
  end
  return chunks
end

return M
