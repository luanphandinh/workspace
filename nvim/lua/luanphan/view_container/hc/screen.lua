-- Herdr-core attach output stream framing: initial screen hold, OSC report preservation,
-- synchronized-update and full-clear coalescing, and post-resize reprint damping.
local api, uv = vim.api, vim.uv
local drawn_cursor = require("luanphan.view_container.drawn_cursor")

local M = {}

local SCREEN_START = "\27[!p"
local FULL_CLEAR = "\27[2J"
local FULL_CLEAR_SCROLLBACK = "\27[2J\27[3J\27[H"
local CLEAR_TAIL_BYTES = #FULL_CLEAR_SCROLLBACK - 1
local CLEAR_QUIET_MS = 50
local CLEAR_CAP_MS = 350
local CLEAR_HARD_CAP_MS = 1200
local CLEAR_MAX_BYTES = 8 * 1024 * 1024

-- What a program tells its terminal about itself (its session, a title, a status: OSC sequences)
-- is on no screen. Returns the whole ones in `data` as one string, and the start of one that
-- `data` ends inside. Left out: a hyperlink, which colors the text after it, and a question,
-- which the terminal would answer.
---@param data string
---@return string whole
---@return string tail
function M.reports(data)
  local found, at = {}, 1
  while true do
    local start = data:find("\27]", at, true)
    if not start then return table.concat(found), data:sub(-1) == "\27" and "\27" or "" end
    local stop = data:find("[\7\27]", start + 2)
    if not stop or (stop == #data and data:byte(stop) == 27) then
      return table.concat(found), #data - start < 65536 and data:sub(start) or ""
    end
    local finish = data:byte(stop) == 7 and stop or data:byte(stop + 1) == 92 and stop + 1 or nil
    local body = data:sub(start + 2, stop - 1)
    if finish and not body:find("^8;") and not body:find(";%?$") then found[#found + 1] = data:sub(start, finish) end
    -- Another escape inside one ends it without a report.
    at = finish and finish + 1 or stop
  end
end

local function screen_start_prefix(data)
  for length = #SCREEN_START - 1, 1, -1 do
    if data:sub(-length) == SCREEN_START:sub(1, length) then return length end
  end
  return 0
end

local function last_plain(data, needle)
  local pos, found = 1, nil
  while true do
    local at = data:find(needle, pos, true)
    if not at then return found end
    found, pos = at, at + #needle
  end
end

-- Inline Ink TUIs redraw via `CSI 2 J CSI 3 J CSI H` plus the whole transcript whenever a changed
-- line is more than `rows` lines above the bottom, without `CSI ? 2026 h..l`. When several full
-- wipes queue up in one burst, everything before the last wipe is erased anyway; keep only its
-- OSC reports and cursor visibility.
---@param data string
---@return string
function M.collapse_clears(data)
  local at = last_plain(data, FULL_CLEAR_SCROLLBACK)
  if not at or at <= 1 then return data end
  local prefix = data:sub(1, at - 1)
  if prefix:find("\27[?1049", 1, true) or prefix:find("\27[?1047", 1, true) or prefix:find("\27[?47", 1, true) then
    return data
  end
  local osc = M.reports(prefix)
  local shown = drawn_cursor.last_switch(prefix, "\27[?25")
  local cursor_mode = shown == true and "\27[?25h" or shown == false and "\27[?25l" or ""
  return "\24" .. osc .. cursor_mode .. data:sub(at)
end

---@class HcScreenDeps
---@field state table
---@field binary string
---@field environment fun(): table
---@field is_visible fun(pane: table): boolean
---@field show_output fun(pane: table, job: integer, chunk: string)
---@field sync_view fun(pane: table)
---@field attach_ended fun(pane: table, job: integer)

-- Starts `hc attach` for `pane` at (`width`, `height`), holding its initial screen until complete
-- and coalescing subsequent streaming output so frames never tear or starve the main loop.
-- `replaced` is the attach this one takes over from; it stops once this one's screen is in.
---@param pane table
---@param width integer
---@param height integer
---@param history integer
---@param replaced? integer
---@param deps HcScreenDeps
---@return boolean
function M.connect(pane, width, height, history, replaced, deps)
  local state = deps.state
  local job
  local is_resize = replaced ~= nil
  local function stop_replaced()
    if replaced then pcall(vim.fn.jobstop, replaced) end
    replaced = nil
  end

  -- hc sends an attach's first screen as a clear and then the rows, in several reads, and
  -- Neovim can redraw between them: a blank pane for a frame. Hold until a quiet gap.
  local held = { data = {}, tail = "", since = uv.now(), seq = 0, timer = uv.new_timer() }
  local function release()
    if not held then return end
    held.timer:stop()
    held.timer:close()
    held = nil
  end

  -- Coalesce streaming output after the initial screen: visible panes flush immediately unless
  -- mid-synchronized-update (CSI ? 2026 h..l, capped at 16 ms), mid-full-screen-clear reprint
  -- (`CSI 2 J`, coalesced until a 50 ms quiet gap / 350 ms multi-frame cap / 1200 ms hard cap),
  -- or inside a post-resize reprint burst (35 ms quiet gap / 400 ms cap); hidden panes batch at 200 ms.
  local stream = {
    chunks = {}, bytes = 0, timer = nil, scheduled = false, sync = false, tail = "",
    clear_since = nil, clear_seq = 0, full_clears = 0,
    resize_until = nil, resize_since = nil, resize_seq = 0,
  }
  local function close_stream()
    if stream.timer then
      pcall(stream.timer.stop, stream.timer)
      if not stream.timer:is_closing() then pcall(stream.timer.close, stream.timer) end
      stream.timer = nil
    end
    stream.scheduled, stream.tail, stream.full_clears = false, "", 0
    stream.clear_since, stream.resize_until, stream.resize_since = nil, nil, nil
  end

  -- An attach that another one takes over from is the only one the program's output reaches
  -- until hc sends the new one its screen, and that screen has none of what the program
  -- reported meanwhile. So until the new screen is in, keep forwarding its OSC reports.
  local shown, cut
  local function keep_reports(data)
    if not pane.job or pane.painted == pane.job or state.buffers[pane.bufnr] ~= pane then return end
    if shown then cut, shown = drawn_cursor.unfinished_tail(shown), nil end
    local found
    found, cut = M.reports((cut or "") .. data)
    -- After a cancel: the terminal may be inside a sequence that was cut off.
    if found ~= "" then pcall(api.nvim_chan_send, pane.term, "\24" .. found) end
  end

  local function flush_stream(keep_in_progress, force_flush)
    if stream.timer then pcall(stream.timer.stop, stream.timer) end
    local clear_since = stream.clear_since
    local full_clears = stream.full_clears
    stream.clear_seq, stream.resize_seq = stream.clear_seq + 1, stream.resize_seq + 1
    stream.scheduled, stream.sync, stream.resize_since, stream.clear_since, stream.tail, stream.full_clears =
      false, false, nil, nil, "", 0
    if #stream.chunks == 0 then return end
    local data = table.concat(stream.chunks)
    stream.chunks, stream.bytes = {}, 0
    if keep_in_progress then
      -- When a cap fires mid-burst and an earlier complete full-clear frame is buffered, flush
      -- only up to the latest clear so Neovim never paints a half-received reprint. If only a
      -- single full-clear reprint is still streaming, keep holding it until quiet or hard cap.
      local first_at = data:find(FULL_CLEAR_SCROLLBACK, 1, true)
      local at = last_plain(data, FULL_CLEAR_SCROLLBACK)
      if first_at and at and at > first_at then
        local rest = data:sub(at)
        data = data:sub(1, at - 1)
        stream.chunks, stream.bytes = { rest }, #rest
        stream.clear_since = uv.now()
        stream.full_clears = 1
        stream.tail = #rest > CLEAR_TAIL_BYTES and rest:sub(-CLEAR_TAIL_BYTES) or rest
      elseif not force_flush and first_at then
        stream.chunks, stream.bytes = { data }, #data
        stream.clear_since = clear_since
        stream.full_clears = full_clears
        stream.tail = #data > CLEAR_TAIL_BYTES and data:sub(-CLEAR_TAIL_BYTES) or data
        return
      end
    end
    data = M.collapse_clears(data)
    if pane.job == job then
      shown = data
      deps.show_output(pane, job, data)
    else
      keep_reports(data)
    end
  end

  local function schedule_clear_flush()
    stream.clear_seq = stream.clear_seq + 1
    local seq = stream.clear_seq
    stream.scheduled = true
    if not stream.timer then stream.timer = uv.new_timer() end
    stream.timer:stop()
    stream.timer:start(CLEAR_QUIET_MS, 0, vim.schedule_wrap(function()
      if stream.clear_seq ~= seq then return end
      flush_stream()
    end))
  end

  local function end_resize_hold()
    if not stream.resize_until then return end
    stream.resize_until = nil
    if not stream.clear_since and #stream.chunks > 0 then flush_stream() end
  end

  local function flush_held()
    if not held then return end
    local data = table.concat(held.data)
    local whole = held.screen_since ~= nil or data:find(SCREEN_START, 1, true) ~= nil
    local done = whole or uv.now() - held.since > 1000
    local keep = not done and screen_start_prefix(data) or 0
    if keep > 0 then
      local tail = data:sub(-keep)
      data = data:sub(1, #data - keep)
      held.data, held.tail = { tail }, tail
    else
      held.data, held.tail = {}, ""
    end
    held.burst_since, held.screen_since = nil, nil
    if whole and pane.job == job then pane.whole = job end
    if done then
      release()
      stop_replaced()
    end
    if pane.job ~= job then return keep_reports(data) end
    if data ~= "" then
      shown = data
      deps.show_output(pane, job, data)
    end
    -- Only now: hc greets a client a few milliseconds before the screen, and lines that change
    -- in between are still those of the size before.
    if not held then
      pane.painted = job
      if is_resize then stream.resize_until = uv.now() + 500 end
      deps.sync_view(pane)
    end
  end

  job = vim.fn.jobstart({ deps.binary, "attach", pane.address, "--history", tostring(history) }, {
    pty = true, width = width, height = height, clear_env = true, env = deps.environment(),
    on_stdout = function(_, data)
      local chunk = table.concat(data, "\n")
      if held then
        if chunk == "" then return end
        local now = uv.now()
        if not held.burst_since then held.burst_since = now end
        held.data[#held.data + 1] = chunk
        if not held.screen_since then
          local joined = held.tail .. chunk
          if joined:find(SCREEN_START, 1, true) then
            held.screen_since = now
          else
            held.tail = joined:sub(-(#SCREEN_START - 1))
          end
        end
        local since = held.screen_since or held.burst_since
        local cap = held.screen_since and 60 or 50
        local quiet = held.screen_since and 25 or 5
        held.seq = held.seq + 1
        if now - since >= cap then return flush_held() end
        local seq = held.seq
        held.timer:stop()
        held.timer:start(quiet, 0, vim.schedule_wrap(function()
          if held and held.seq == seq then flush_held() end
        end))
      elseif pane.job == job then
        if chunk == "" then return end
        stream.chunks[#stream.chunks + 1] = chunk
        stream.bytes = stream.bytes + #chunk
        local sync = drawn_cursor.last_switch(chunk, "\27[?2026")
        if sync ~= nil then stream.sync = sync end
        local joined = stream.tail .. chunk
        local has_clear = joined:find(FULL_CLEAR, 1, true) ~= nil
        local pos = 1
        while true do
          local at = joined:find(FULL_CLEAR_SCROLLBACK, pos, true)
          if not at then break end
          stream.full_clears = stream.full_clears + 1
          pos = at + #FULL_CLEAR_SCROLLBACK
        end
        stream.tail = #joined > CLEAR_TAIL_BYTES and joined:sub(-CLEAR_TAIL_BYTES) or joined
        local visible = deps.is_visible(pane)
        local needs_launch = pane.launch and not pane.launch.written
        local now = (has_clear or stream.clear_since or stream.resize_until) and uv.now() or nil
        if has_clear and not stream.clear_since then stream.clear_since = now end
        if stream.resize_until and not stream.resize_since and now >= stream.resize_until then
          stream.resize_until = nil
        end
        if not needs_launch and stream.clear_since then
          if visible then
            local elapsed = now - stream.clear_since
            local hard = elapsed >= CLEAR_HARD_CAP_MS or stream.bytes >= CLEAR_MAX_BYTES
            if hard or (elapsed >= CLEAR_CAP_MS and stream.full_clears >= 2) then
              flush_stream(true, hard)
              if #stream.chunks > 0 then schedule_clear_flush() end
            else
              schedule_clear_flush()
            end
          else
            if stream.bytes >= CLEAR_MAX_BYTES then flush_stream(true, true) end
            if #stream.chunks > 0 and not stream.scheduled then
              stream.scheduled = true
              if not stream.timer then stream.timer = uv.new_timer() end
              stream.timer:start(200, 0, vim.schedule_wrap(flush_stream))
            end
          end
        elseif not needs_launch and visible and stream.resize_until then
          stream.resize_since = stream.resize_since or now
          if now - stream.resize_since >= 400 then
            stream.resize_until = now + 500
            flush_stream()
          else
            stream.resize_seq = stream.resize_seq + 1
            local seq = stream.resize_seq
            stream.scheduled = true
            if not stream.timer then stream.timer = uv.new_timer() end
            stream.timer:stop()
            stream.timer:start(35, 0, vim.schedule_wrap(function()
              if stream.resize_seq ~= seq then return end
              stream.resize_until = nil
              flush_stream()
            end))
          end
        elseif needs_launch or stream.bytes >= 65536 or (visible and not stream.sync) then
          flush_stream()
        elseif not stream.scheduled then
          stream.scheduled = true
          if not stream.timer then stream.timer = uv.new_timer() end
          stream.timer:start(visible and 16 or 200, 0, vim.schedule_wrap(flush_stream))
        end
      else
        flush_stream()
        keep_reports(chunk)
      end
    end,
    on_exit = function()
      release()
      flush_stream()
      close_stream()
      stop_replaced()
      if pane.flush_output == flush_stream then pane.flush_output = nil end
      if pane.end_resize_hold == end_resize_hold then pane.end_resize_hold = nil end
      deps.attach_ended(pane, job)
    end,
  })
  if job <= 0 then
    release()
    close_stream()
    stop_replaced()
    return false
  end
  -- The attach writes the whole screen and the cursor's place again.
  pane.drawn = drawn_cursor.new(pane.drawn)
  pane.job, pane.width, pane.height, pane.checked_win = job, width, height, nil
  pane.flush_output = flush_stream
  pane.end_resize_hold = end_resize_hold
  return true
end

return M
