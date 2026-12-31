local M = {}
local uv = vim.uv
local pane_order = require("luanphan.view_container.pane_order")
local pending, in_flight, generation, timer, write_seq, active_count = {}, {}, {}, nil, 0, 0

local function next_gen(path)
  write_seq = write_seq + 1
  generation[path] = write_seq
  return write_seq
end

local function read(path)
  if not uv.fs_stat(path) then return end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then return end
  local decoded, record = pcall(vim.json.decode, table.concat(lines, "\n"))
  if decoded and type(record) == "table" then return record end
end

local function clone_record(src)
  local out = {}
  for k, v in pairs(src) do
    out[k] = type(v) == "table" and vim.deepcopy(v) or v
  end
  return out
end

local function overlay_record(path, disk_record)
  local latest = pending[path] or (in_flight[path] and in_flight[path].record)
  if not latest then return clone_record(disk_record) end
  if type(disk_record.last_used) == "number" and type(latest.last_used) == "number"
    and disk_record.last_used > latest.last_used then
    local record = clone_record(disk_record)
    if pending[path] and pending[path].pane_order ~= nil then record.pane_order = pending[path].pane_order end
    return record
  end
  return clone_record(latest)
end

-- Other editor instances create, atomically rename, or unlink session files inside `dir`, all of
-- which advance `dir`'s mtime/ctime. Once the directory stamp is older than the racy window
-- (covering coarse filesystem timestamp ticks) and within the reconcile window, a single
-- `uv.fs_stat(dir)` proves no files were added, replaced, or deleted without stat'ing every file.
local directories = {}
local RACY_WINDOW_SEC = 0.01
local RECONCILE_SEC = 10

local function now_sec()
  local sec, usec = uv.gettimeofday()
  return sec + usec / 1e6
end

local function dir_stamp_matches(cached, dir_stat)
  return cached
    and cached.ino == dir_stat.ino
    and cached.mtime_sec == dir_stat.mtime.sec
    and cached.mtime_nsec == dir_stat.mtime.nsec
    and cached.ctime_sec == dir_stat.ctime.sec
    and cached.ctime_nsec == dir_stat.ctime.nsec
end

local function stat_is_settled(dir_stat, now)
  local mtime = dir_stat.mtime.sec + dir_stat.mtime.nsec / 1e9
  local ctime = dir_stat.ctime.sec + dir_stat.ctime.nsec / 1e9
  return (now - math.max(mtime, ctime)) >= RACY_WINDOW_SEC
end

local function cache_entry_mutated(path, record)
  local dir = vim.fs.dirname(path)
  local cached = directories[dir]
  if not cached then return end
  local id = vim.fs.basename(path):match("^(.*)%.json$")
  if not id then return end
  cached.settled = false
  if record == nil then
    cached.entries[id] = nil
    return
  end
  local stat = uv.fs_stat(path)
  if stat then
    cached.entries[id] = {
      ino = stat.ino, size = stat.size,
      sec = stat.ctime.sec, nsec = stat.ctime.nsec,
      record = clone_record(record),
    }
  else
    cached.entries[id] = nil
  end
end

function M.list(dir, accept_id)
  local dir_stat = uv.fs_stat(dir)
  if not dir_stat or dir_stat.type ~= "directory" then
    directories[dir] = nil
    return {}
  end
  local cached = directories[dir]
  local now = now_sec()
  if cached and cached.settled and (now - cached.scanned_at) < RECONCILE_SEC
    and dir_stamp_matches(cached, dir_stat) then
    local records = {}
    for id, entry in pairs(cached.entries) do
      if accept_id(id) then
        records[id] = overlay_record(dir .. "/" .. id .. ".json", entry.record)
      end
    end
    return records
  end
  local previous = cached and cached.entries or {}
  local current, records = {}, {}
  for name, kind in vim.fs.dir(dir) do
    local id = name:match("^(.*)%.json$")
    if kind == "file" and id then
      local path = dir .. "/" .. name
      local stat = uv.fs_stat(path)
      if stat then
        local entry = previous[id]
        if not entry or entry.ino ~= stat.ino or entry.size ~= stat.size
          or entry.sec ~= stat.ctime.sec or entry.nsec ~= stat.ctime.nsec then
          entry = { ino = stat.ino, size = stat.size, sec = stat.ctime.sec, nsec = stat.ctime.nsec, record = read(path) }
        end
        if entry.record then
          current[id] = entry
          if accept_id(id) then records[id] = overlay_record(path, entry.record) end
        end
      end
    end
  end
  directories[dir] = {
    ino = dir_stat.ino,
    mtime_sec = dir_stat.mtime.sec, mtime_nsec = dir_stat.mtime.nsec,
    ctime_sec = dir_stat.ctime.sec, ctime_nsec = dir_stat.ctime.nsec,
    settled = stat_is_settled(dir_stat, now),
    scanned_at = now,
    entries = current,
  }
  return records
end

local atomic_file = require("luanphan.atomic_file")

local function atomic_write_sync(path, record, payload)
  if atomic_file.write_sync(path, payload, 384, 448) then
    cache_entry_mutated(path, record)
  end
end

local function atomic_write_async(path, record, payload)
  local existing = in_flight[path]
  if existing then
    next_gen(path)
    existing.forgotten = nil
    existing.after = { kind = "write", record = record, payload = payload }
    return
  end
  local seq = next_gen(path)
  local state = { seq = seq, record = record, renaming = false }
  in_flight[path] = state
  active_count = active_count + 1
  local tmp = path .. "." .. vim.fn.getpid() .. "." .. seq .. ".tmp"
  local function done()
    active_count = active_count - 1
    if in_flight[path] == state then in_flight[path] = nil end
    local after = state.after
    if not after then return end
    if after.kind == "save" then
      atomic_write_sync(path, after.record, after.payload)
    elseif after.kind == "forget" then
      uv.fs_unlink(path)
      cache_entry_mutated(path, nil)
    elseif after.kind == "write" then
      atomic_write_async(path, after.record, after.payload)
    end
  end
  uv.fs_open(tmp, "w", 384, function(open_err, fd)
    if open_err or not fd then return done() end
    if generation[path] ~= seq then
      uv.fs_close(fd, function() uv.fs_unlink(tmp, done) end)
      return
    end
    uv.fs_write(fd, payload, -1, function(write_err)
      uv.fs_close(fd, function()
        if write_err or generation[path] ~= seq then
          uv.fs_unlink(tmp, done)
          return
        end
        state.renaming = true
        uv.fs_rename(tmp, path, function(rename_err)
          if rename_err then
            uv.fs_unlink(tmp, done)
          else
            cache_entry_mutated(path, record)
            done()
          end
        end)
      end)
    end)
  end)
end

local function write(path, record, delayed, async)
  local previous = read(path)
  if vim.deep_equal(previous, record)
    or (delayed and previous and type(previous.last_used) == "number"
      and type(record.last_used) == "number" and previous.last_used > record.last_used) then
    return
  end
  local dir = vim.fs.dirname(path)
  if not uv.fs_stat(dir) and not pcall(vim.fn.mkdir, dir, "p", 448) then return end
  local payload = vim.json.encode(record) .. "\n"
  if async then
    atomic_write_async(path, record, payload)
  else
    atomic_write_sync(path, record, payload)
  end
  return payload
end

local function capture(item, snapshot, position)
  local path, record = snapshot(item)
  if path then record.pane_order = position or pane_order.get(item) end
  return path, record
end

function M.save(item, snapshot)
  local path, record = capture(item, snapshot)
  if not path then return end
  pending[path] = nil
  next_gen(path)
  local payload = write(path, record, false, false)
  local active = in_flight[path]
  if active then active.forgotten = nil end
  if active and active.renaming and payload then
    active.after = { kind = "save", record = record, payload = payload }
  elseif active then
    active.after = nil
  end
end

function M.forget(path)
  pending[path] = nil
  next_gen(path)
  uv.fs_unlink(path)
  cache_entry_mutated(path, nil)
  local active = in_flight[path]
  if active then
    active.forgotten = true
    active.after = { kind = "forget" }
  end
end

local function flush(sync)
  if timer then vim.fn.timer_stop(timer) end
  timer = nil
  local writes = pending
  pending = {}
  if sync then
    local forgotten = {}
    for path, entry in pairs(in_flight) do
      local was_forgotten = entry.forgotten or (entry.after and entry.after.kind == "forget")
      if was_forgotten then
        forgotten[path] = true
      else
        local fallback = entry.after and entry.after.record or entry.record
        if not writes[path] and fallback then writes[path] = fallback end
      end
      entry.after = nil
      next_gen(path)
    end
    if active_count > 0 then
      vim.wait(500, function() return active_count == 0 end, 5)
    end
    in_flight = {}
    for path in pairs(forgotten) do
      if not writes[path] then
        uv.fs_unlink(path)
        cache_entry_mutated(path, nil)
      end
    end
  end
  for path, record in pairs(writes) do write(path, record, true, not sync) end
end

function M.defer(item, snapshot, position)
  local path, record = capture(item, snapshot, position)
  if not path then return end
  pending[path] = record
  if timer then vim.fn.timer_stop(timer) end
  timer = vim.fn.timer_start(250, function() flush(false) end)
end

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = vim.api.nvim_create_augroup("LuanphanViewPaneState", { clear = true }),
  callback = function() flush(true) end,
})

return M
