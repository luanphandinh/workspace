local M = {}
local uv = vim.uv
local pane_order = require("luanphan.view_container.pane_order")
local pending, in_flight, timer, write_seq = {}, {}, nil, 0

local function read(path)
  if not uv.fs_stat(path) then return end
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then return end
  local decoded, record = pcall(vim.json.decode, table.concat(lines, "\n"))
  if decoded and type(record) == "table" then return record end
end

-- Other editor instances may replace or edit these files. Stat before reusing a decode.
local directories = {}

function M.list(dir, accept_id)
  if vim.fn.isdirectory(dir) ~= 1 then
    directories[dir] = nil
    return {}
  end
  local previous, current, records = directories[dir] or {}, {}, {}
  for name, kind in vim.fs.dir(dir) do
    local id = name:match("^(.*)%.json$")
    if kind == "file" and id and accept_id(id) then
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
          local record = vim.deepcopy(entry.record)
          if pending[path] then record.pane_order = pending[path].pane_order end
          records[id] = record
        end
      end
    end
  end
  directories[dir] = current
  return records
end

local function atomic_write_sync(path, payload)
  local tmp = path .. "." .. vim.fn.getpid() .. ".tmp"
  local fd = uv.fs_open(tmp, "w", 384)
  if not fd then return end
  local ok = uv.fs_write(fd, payload, -1) ~= nil
  uv.fs_close(fd)
  if ok and uv.fs_rename(tmp, path) then return end
  uv.fs_unlink(tmp)
end

local function atomic_write_async(path, record, payload)
  write_seq = write_seq + 1
  local seq = write_seq
  in_flight[path] = { seq = seq, record = record }
  local tmp = path .. "." .. vim.fn.getpid() .. "." .. seq .. ".tmp"
  local function finish()
    if in_flight[path] and in_flight[path].seq == seq then in_flight[path] = nil end
  end
  uv.fs_open(tmp, "w", 384, function(open_err, fd)
    if open_err or not fd then return finish() end
    uv.fs_write(fd, payload, -1, function(write_err)
      uv.fs_close(fd, function()
        if write_err then
          uv.fs_unlink(tmp, function() finish() end)
          return
        end
        uv.fs_rename(tmp, path, function(rename_err)
          if rename_err then uv.fs_unlink(tmp, function() finish() end) else finish() end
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
    atomic_write_sync(path, payload)
  end
end

local function capture(item, snapshot, position)
  local path, record = snapshot(item)
  if path then record.pane_order = position or pane_order.get(item) end
  return path, record
end

function M.save(item, snapshot)
  local path, record = capture(item, snapshot)
  if not path then return end
  pending[path], in_flight[path] = nil, nil
  write(path, record)
end

function M.forget(path)
  pending[path], in_flight[path] = nil, nil
  uv.fs_unlink(path)
end

local function flush(sync)
  if timer then vim.fn.timer_stop(timer) end
  timer = nil
  local writes = pending
  pending = {}
  if sync then
    for path, entry in pairs(in_flight) do
      if not writes[path] then writes[path] = entry.record end
    end
    in_flight = {}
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
