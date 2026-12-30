-- Codex's rate limits, as it last wrote them into a session's log. Nothing is asked of the service,
-- and no login is read.
local M = {}
local uv = vim.uv
local uuid = require("luanphan.view_container.uuid").pattern
local uuid_in_name = "(" .. uuid:sub(2, -2) .. ")%.jsonl$"
-- The limits are among a log's last lines, and a log can be hundreds of megabytes: only its end is read.
local QUICK_TAIL = 16 * 1024
local TAIL = 256 * 1024
-- Look back this many logs: a resumed session writes new limits into an older file.
local LOOK = 5
-- Known session logs, by sessions directory then session id (`false` when looked up and absent).
local logs = {}
-- Parsed limits per log path, keyed by file stamp so unchanged logs are not re-read.
local parsed = {}
-- The newest limits read so far: a session that is resumed writes into its old log.
local latest

local function sessions()
  return (vim.env.CODEX_HOME or (vim.fn.expand("~") .. "/.codex")) .. "/sessions"
end

local function dir_logs(dir)
  logs[dir] = logs[dir] or {}
  return logs[dir]
end

local function file_stamp(stat)
  return ("%d.%d:%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size, stat.ino)
end

-- Calls cb(names) with matching entries sorted newest-first without blocking the main thread.
local function list_dir_async(dir, pattern, cb)
  uv.fs_scandir(dir, function(err, req)
    if err or not req then return cb({}) end
    local names = {}
    while true do
      local name = uv.fs_scandir_next(req)
      if not name then break end
      if name:match(pattern) then names[#names + 1] = name end
    end
    table.sort(names, function(a, b) return a > b end)
    cb(names)
  end)
end

-- Walks sessions/<year>/<month>/<day>/rollout-<time>-<id>.jsonl newest-first until `visit(path)`
-- returns true (or all matching logs are visited), then calls `finish()`.
local function walk_logs_async(dir, depth, leaf_pattern, visit, finish)
  local pattern = depth > 0 and "^%d+$" or leaf_pattern
  list_dir_async(dir, pattern, function(names)
    local index = 0
    local function next_entry()
      index = index + 1
      local name = names[index]
      if not name then return finish(false) end
      local path = dir .. "/" .. name
      if depth > 0 then
        walk_logs_async(path, depth - 1, leaf_pattern, visit, function(stopped)
          if stopped then return finish(true) end
          next_entry()
        end)
      else
        if visit(path) then return finish(true) end
        next_entry()
      end
    end
    next_entry()
  end)
end

local function find_log_by_id_async(dir, id, cb)
  local known = dir_logs(dir)
  if known[id] ~= nil then return cb(known[id] or nil) end
  local leaf = "^rollout%-.*%-" .. id:gsub("%-", "%%-") .. "%.jsonl$"
  local found
  walk_logs_async(dir, 3, leaf, function(path)
    found = path
    return true
  end, function()
    known[id] = found or false
    cb(found)
  end)
end

local function parse_limits(text, start)
  local lines = vim.split(text, "\n", { plain = true })
  -- When the read starts mid-file, the first line is cut.
  for index = #lines, start > 0 and 2 or 1, -1 do
    if lines[index]:find('"rate_limits"', 1, true) then
      local ok, event = pcall(vim.json.decode, lines[index], { luanil = { object = true } })
      local limits = ok and type(event) == "table" and type(event.payload) == "table" and event.payload.rate_limits
      if type(limits) == "table" then return limits, tostring(event.timestamp or "") end
    end
  end
end

-- Reads the tail of a log asynchronously and parses its last rate_limits event.
local function limits_of_async(path, cb)
  uv.fs_stat(path, function(stat_err, stat)
    if stat_err or not stat then
      parsed[path] = nil
      return cb(nil, nil)
    end
    local stamp = file_stamp(stat)
    local hit = parsed[path]
    if hit and hit.stamp == stamp then return cb(hit.limits, hit.written) end

    uv.fs_open(path, "r", 292, function(open_err, fd)
      if open_err or not fd then return cb(nil, nil) end
      uv.fs_fstat(fd, function(fstat_err, fstat)
        local final_stat = (not fstat_err and fstat) or stat
        local size = final_stat.size or 0
        local final_stamp = file_stamp(final_stat)

        local function read_window(window, on_parsed)
          local start = math.max(0, size - window)
          local length = size - start
          if length <= 0 then return on_parsed(nil, nil) end
          uv.fs_read(fd, length, start, function(read_err, text)
            if read_err or not text then return on_parsed(nil, nil) end
            vim.schedule(function()
              on_parsed(parse_limits(text, start))
            end)
          end)
        end

        local function finish(limits, written)
          uv.fs_close(fd, function() end)
          parsed[path] = { stamp = final_stamp, limits = limits, written = written }
          cb(limits, written)
        end

        read_window(QUICK_TAIL, function(limits, written)
          if limits or size <= QUICK_TAIL then return finish(limits, written) end
          read_window(TAIL, finish)
        end)
      end)
    end)
  end)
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
  local dir = sessions()
  local known = dir_logs(dir)
  local id = context and context.thread_id
  local valid_id = type(id) == "string" and id:match(uuid) and id or nil
  local candidates = {}

  walk_logs_async(dir, 3, "^rollout%-.*%.jsonl$", function(path)
    local lid = path:match(uuid_in_name)
    if lid then known[lid] = path end
    candidates[#candidates + 1] = { path = path, prefer_tie = false }
    return #candidates >= LOOK
  end, function()
    local function scan_candidates()
      local found
      local index = 0
      local function next_candidate()
        index = index + 1
        local item = candidates[index]
        if not item then
          vim.schedule(function()
            if found and (not latest or found.written >= latest.written) then latest = found end
            done(latest and windows(latest.limits) or nil)
          end)
          return
        end
        limits_of_async(item.path, function(limits, written)
          if limits and (not found or written > found.written or (item.prefer_tie and written == found.written)) then
            found = { limits = limits, written = written }
          end
          next_candidate()
        end)
      end
      next_candidate()
    end

    if not valid_id then return scan_candidates() end
    find_log_by_id_async(dir, valid_id, function(log)
      if log then candidates[#candidates + 1] = { path = log, prefer_tie = true } end
      scan_candidates()
    end)
  end)
end

return M
