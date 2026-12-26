-- Codex's rate limits, as it last wrote them into a session's log. Nothing is asked of the service,
-- and no login is read.
local M = {}
local uv = vim.uv
local uuid = require("luanphan.view_container.uuid").pattern
-- The limits are among a log's last lines, and a log can be hundreds of megabytes: only its end is read.
local TAIL = 256 * 1024
-- Look back this many logs: a resumed session writes new limits into an older file.
local LOOK = 5
-- A session's log, by the session's id.
local logs = {}
-- The newest limits read so far: a session that is resumed writes into its old log.
local latest

local function sessions()
  return (vim.env.CODEX_HOME or (vim.fn.expand("~") .. "/.codex")) .. "/sessions"
end

-- Calls visit(log) for the logs under `dir`, that of the session started last first, until it
-- returns true: sessions/<year>/<month>/<day>/rollout-<time>-<id>.jsonl, all named by their date.
local function each_log(dir, depth, visit)
  local pattern, names = depth > 0 and "^%d+$" or "^rollout%-.*%.jsonl$", {}
  for name in vim.fs.dir(dir) do
    if name:match(pattern) then names[#names + 1] = name end
  end
  table.sort(names, function(a, b) return a > b end)
  for _, name in ipairs(names) do
    local path = dir .. "/" .. name
    local stop
    if depth > 0 then stop = each_log(path, depth - 1, visit) else stop = visit(path) end
    if stop then return true end
  end
end

local function log_of(id)
  if not logs[id] then logs[id] = vim.fn.glob(sessions() .. "/*/*/*/rollout-*-" .. id .. ".jsonl", true, true)[1] end
  return logs[id]
end

-- The last limits in a log, and when they were written.
local function limits_of(path)
  local fd = uv.fs_open(path, "r", 292)
  if not fd then return end
  local size = (uv.fs_fstat(fd) or {}).size or 0
  local text = uv.fs_read(fd, math.min(size, TAIL), math.max(0, size - TAIL)) or ""
  uv.fs_close(fd)
  local lines = vim.split(text, "\n", { plain = true })
  -- The first line of a log's end is cut.
  for index = #lines, size > TAIL and 2 or 1, -1 do
    if lines[index]:find('"rate_limits"', 1, true) then
      local ok, event = pcall(vim.json.decode, lines[index], { luanil = { object = true } })
      local limits = ok and type(event) == "table" and type(event.payload) == "table" and event.payload.rate_limits
      if type(limits) == "table" then return limits, tostring(event.timestamp or "") end
    end
  end
end

local function windows(limits)
  local usage = {}
  for index, name in ipairs({ "primary", "secondary" }) do
    local window = limits[name]
    local percent = type(window) == "table" and tonumber(window.used_percent)
    if percent then
      local minutes = tonumber(window.window_minutes)
      -- A window without a length: the first one is the session's, the second the week's.
      local weekly = minutes and minutes >= 6 * 24 * 60 or (not minutes and index == 2)
      usage[weekly and "weekly" or "session"] = { percent = percent, resets_at = tonumber(window.resets_at) }
    end
  end
  return usage
end

-- Calls done({ weekly = window, session = window }), each `{ percent, resets_at }` or nil; done(nil)
-- when no log has limits. context.thread_id: a session that has just written into its log.
function M.read(done, context)
  local found
  local function consider(path, prefer_tie)
    local limits, written = limits_of(path)
    if limits and (not found or written > found.written or (prefer_tie and written == found.written)) then
      found = { limits = limits, written = written }
    end
  end
  local tried = 0
  each_log(sessions(), 3, function(path)
    tried = tried + 1
    consider(path)
    return tried >= LOOK
  end)
  local id = context.thread_id
  local log = type(id) == "string" and id:match(uuid) and log_of(id)
  if log then consider(log, true) end
  if found and (not latest or found.written >= latest.written) then latest = found end
  done(latest and windows(latest.limits) or nil)
end

return M
