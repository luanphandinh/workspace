-- Mirrors a herdr pane into a Neovim terminal buffer through `herdr terminal session control`.
-- herdr streams screen frames (no scrolling), so the scrollback comes from `pane read`: all of it
-- when the stream (re)connects, then the lines that scrolled off since, appended above the screen
-- (see sync_history).
local M = {}
local api = vim.api
-- Buffers can outlive a config reload.
local panes_by_buffer = vim.luanphan_herdr_panes_by_buffer or setmetatable({}, { __mode = "v" })
vim.luanphan_herdr_panes_by_buffer = panes_by_buffer
local history_limit = 10000

function M.for_buffer(buf)
  return panes_by_buffer[buf]
end

local function write(pane, bytes)
  if not pane.term or not api.nvim_buf_is_valid(pane.bufnr) then return end
  pane.receiving = true
  api.nvim_chan_send(pane.term, bytes)
  pane.receiving = false
end
M.output = write

function M.grid_size(win)
  local height = api.nvim_win_get_height(win) - (vim.wo[win].winbar == "" and 0 or 1)
  return math.max(1, api.nvim_win_get_width(win)), math.max(1, height)
end

-- The smallest window showing the buffer, like Neovim sizes its terminal.
local function view_size(pane)
  local width, height
  for _, win in ipairs(vim.fn.win_findbuf(pane.bufnr)) do
    local w, h = M.grid_size(win)
    width, height = math.min(width or w, w), math.min(height or h, h)
  end
  return width or pane.width or 80, height or pane.height or 24
end

local function command(pane, message)
  if not pane.job then return false end
  return pcall(vim.fn.chansend, pane.job, vim.json.encode(message) .. "\n")
end

function M.connected(pane)
  return pane.job ~= nil
end

function M.disconnect(pane)
  local job = pane.job
  pane.job, pane.hydrating, pane.queued = nil, nil, nil
  if job then pcall(vim.fn.jobstop, job) end
end

-- Herdr's history above the screen, as ANSI rows at the stream's width.
local function read_history(pane, callback)
  local process = pane.process
  process.run_async({ "pane", "get", pane.id }, function(info)
    local scroll = info and info.result and info.result.pane and info.result.pane.scroll or {}
    local count = math.min(history_limit, tonumber(scroll.max_offset_from_bottom) or 0)
    local rows = tonumber(scroll.viewport_rows) or pane.height
    if count == 0 then return callback({}, 0) end
    process.run_async({ "pane", "read", pane.id, "--source", "recent", "--ansi", "--lines", tostring(count + rows) },
      function(_, text)
        local lines = vim.split(text or "", "\n", { plain = true })
        if lines[#lines] == "" then lines[#lines] = nil end
        callback(vim.list_slice(lines, 1, math.min(count, #lines)), scroll.max_offset_from_bottom)
      end, true)
  end)
end

local function hydrate(pane, job)
  read_history(pane, function(lines, offset)
    if pane.job ~= job then return end
    local output = { "\27[3J\27[H\27[2J\27[0m" }
    if #lines > 0 then
      output[#output + 1] = table.concat(lines, "\27[0m\r\n")
      output[#output + 1] = "\27[0m" .. string.rep("\r\n", pane.height)
    end
    -- One write: Neovim applies a scrollback clear on its next refresh.
    write(pane, table.concat(output) .. table.concat(pane.queued or {}))
    pane.hydrating, pane.queued, pane.history = nil, nil, tonumber(offset) or 0
    if pane.on_ready then pane.on_ready(pane) end
  end)
end

local function frame(pane, job, message)
  if message.type == "terminal.frame" then
    local bytes = vim.base64.decode(message.bytes or "")
    if pane.first_frame == job then
      pane.first_frame = nil
      if pane.on_first_frame then pane.on_first_frame(pane) end
      hydrate(pane, job)
    end
    if pane.hydrating then
      pane.queued[#pane.queued + 1] = bytes
    else
      write(pane, bytes)
    end
  elseif message.type == "terminal.closed" then
    pane.closed_reason = message.reason
  end
end

function M.connect(pane)
  M.disconnect(pane)
  local width, height = view_size(pane)
  pane.width, pane.height, pane.closed_reason, pane.taken = width, height, nil, nil
  local fragment, job = "", nil
  job = vim.fn.jobstart(pane.process.argv({
    "terminal", "session", "control", pane.id, "--takeover", "--cols", tostring(width), "--rows", tostring(height),
  }), {
    clear_env = true, env = pane.process.environment(),
    on_stdout = function(_, data)
      if pane.job ~= job or #data == 0 then return end
      data[1] = fragment .. data[1]
      fragment = table.remove(data)
      for _, line in ipairs(data) do
        if pane.job ~= job then return end
        local ok, message = pcall(vim.json.decode, line)
        if ok and type(message) == "table" then frame(pane, job, message) end
      end
    end,
    on_exit = function()
      if pane.job ~= job then return end
      pane.job = nil
      local reason = pane.closed_reason or ""
      if reason:find("taken over", 1, true) then
        pane.taken = true
        write(pane, "\r\n\27[0;7m attached in another herdr client; type here to take it back \27[0m")
        return
      end
      if pane.on_disconnect then pane.on_disconnect(pane, reason) end
    end,
  })
  if job <= 0 then return false end
  pane.job, pane.first_frame, pane.hydrating, pane.queued = job, job, true, {}
  return true
end

local function position(row)
  return ("\27[%d;1H"):format(row)
end

-- Paints `lines` into the top rows and scrolls them into Neovim's scrollback, a screen at a time,
-- then repaints the screen. The cursor and its attributes are saved around it, and later frames
-- carry on from the repainted screen.
local function append_history(pane, lines, screen)
  local height, output = pane.height, { "\0277" }
  for start = 1, #lines, height do
    local count = math.min(height, #lines - start + 1)
    for row = 1, count do
      output[#output + 1] = position(row) .. "\27[0m\27[2K" .. lines[start + row - 1] .. "\27[0m"
    end
    output[#output + 1] = position(height) .. string.rep("\r\n", count)
  end
  for row = 1, height do
    output[#output + 1] = position(row) .. "\27[0m\27[2K" .. (screen[row] or "") .. "\27[0m"
  end
  output[#output + 1] = "\0278"
  write(pane, table.concat(output))
end

-- Appends the lines that scrolled off herdr's screen since the last sync. Fewer lines than
-- before means herdr's history was cleared or reflowed, so the pane reconnects and reloads it.
function M.sync_history(pane)
  if not pane.job or pane.hydrating or pane.syncing or not pane.history then return end
  local job, process = pane.job, pane.process
  local function done() pane.syncing = nil end
  pane.syncing = true
  process.run_async({ "pane", "get", pane.id }, function(info)
    local scroll = info and info.result and info.result.pane and info.result.pane.scroll
    local total = scroll and tonumber(scroll.max_offset_from_bottom)
    -- While herdr shows its own scrolled view, `pane read` returns that view, not the screen.
    if pane.job ~= job or not total or total == pane.history or (tonumber(scroll.offset_from_bottom) or 0) > 0 then
      return done()
    end
    if total < pane.history or tonumber(scroll.viewport_rows) ~= pane.height then
      done()
      return M.connect(pane)
    end
    local added = math.min(total - pane.history, history_limit)
    -- `--lines` counts from the end of the history plus the screen without its blank last rows.
    process.run_async({ "pane", "read", pane.id, "--source", "visible", "--ansi" }, function(_, visible)
      if pane.job ~= job or not visible then return done() end
      local screen = vim.split(visible, "\n", { plain = true })
      if screen[#screen] == "" then screen[#screen] = nil end
      process.run_async({ "pane", "read", pane.id, "--source", "recent", "--ansi", "--lines", tostring(added + #screen) },
        function(_, recent)
          done()
          if pane.job ~= job or not recent then return end
          local lines = vim.split(recent, "\n", { plain = true })
          if lines[#lines] == "" then lines[#lines] = nil end
          append_history(pane, vim.list_slice(lines, 1, math.max(0, #lines - #screen)), screen)
          pane.history = total
        end, true)
    end, true)
  end)
end

-- herdr keeps the app's mouse mode to itself, so Neovim never forwards the mouse. herdr passes a
-- wheel scroll to an app that asked for the mouse; for any other app it scrolls its own view, which
-- is undone here in favor of Neovim's scrollback, as with tmux.
local wheel_lines = 3

local function native_scroll(pane, key)
  local win = vim.fn.win_findbuf(pane.bufnr)[1]
  if not win then return end
  -- Leaving terminal mode is the same as a wheel over an app without the mouse in Neovim.
  if api.nvim_get_current_win() == win and api.nvim_get_mode().mode == "t" then
    api.nvim_feedkeys(vim.keycode("<C-\\><C-n>") .. wheel_lines .. key, "n", false)
  elseif api.nvim_win_is_valid(win) then
    api.nvim_win_call(win, function() vim.cmd(("normal! %d%s"):format(wheel_lines, key)) end)
  end
end

function M.wheel(pane, direction)
  if not pane.job then return end
  command(pane, { type = "terminal.scroll", direction = direction, lines = wheel_lines, source = "wheel" })
  if direction ~= "up" then return end
  local job = pane.job
  pane.process.run_async({ "pane", "get", pane.id }, function(info)
    local scroll = info and info.result and info.result.pane and info.result.pane.scroll
    local offset = scroll and tonumber(scroll.offset_from_bottom) or 0
    if pane.job ~= job then return end
    -- herdr scrolls its own view only for an app that did not ask for the mouse.
    pane.app_mouse = offset == 0
    if offset == 0 then return end
    command(pane, { type = "terminal.scroll", direction = "down", lines = offset, source = "wheel" })
    native_scroll(pane, vim.keycode("<C-y>"))
  end)
end

local buttons = { Left = "left", Right = "right", Middle = "middle" }
local actions = { Mouse = "down", Drag = "drag", Release = "up" }

-- Clicks go to an app that took the wheel (see M.wheel); otherwise Neovim handles them.
function M.click(pane, key, button, action)
  if not pane.app_mouse or not pane.job or api.nvim_get_mode().mode ~= "t" then return key end
  local mouse = vim.fn.getmousepos()
  if mouse.winid == 0 or api.nvim_win_get_buf(mouse.winid) ~= pane.bufnr then return key end
  local row = mouse.winrow - 1 - (vim.wo[mouse.winid].winbar == "" and 0 or 1)
  if row < 0 or mouse.wincol < 1 then return key end
  command(pane, { type = "terminal.mouse", action = action, button = button, column = mouse.wincol - 1, row = row })
  return ""
end

function M.input(pane, data)
  if not pane.job and not M.connect(pane) then return false end
  return command(pane, { type = "terminal.input", bytes = vim.base64.encode(data) })
end

function M.resize(pane)
  if not pane.job then return end
  local width, height = view_size(pane)
  if width == pane.width and height == pane.height then return end
  -- Neovim and herdr rewrap their copies differently, so reload the pane at the new size.
  M.connect(pane)
end

function M.show_view(pane)
  if not pane.job then return M.connect(pane) end
  M.resize(pane)
end

function M.open(pane)
  pane.term = api.nvim_open_term(pane.bufnr, {
    force_crlf = false,
    on_input = function(_, _, _, data)
      if pane.receiving or data == "\27[I" or data == "\27[O" then return end
      M.input(pane, data)
    end,
  })
  panes_by_buffer[pane.bufnr] = pane
  for key, direction in pairs({ ["<ScrollWheelUp>"] = "up", ["<ScrollWheelDown>"] = "down" }) do
    vim.keymap.set("t", key, function()
      local mouse = vim.fn.getmousepos()
      if mouse.winid ~= 0 and api.nvim_win_get_buf(mouse.winid) ~= pane.bufnr then return key end
      vim.schedule(function() M.wheel(pane, direction) end)
      return ""
    end, { buffer = pane.bufnr, expr = true, replace_keycodes = true })
  end
  for name, button in pairs(buttons) do
    for suffix, action in pairs(actions) do
      local key = "<" .. name .. suffix .. ">"
      vim.keymap.set("t", key, function() return M.click(pane, key, button, action) end,
        { buffer = pane.bufnr, expr = true, replace_keycodes = true })
    end
  end
  -- Catch up before the user scrolls in normal mode.
  api.nvim_create_autocmd("TermLeave", { buffer = pane.bufnr, callback = function() M.sync_history(pane) end })
end

api.nvim_create_autocmd({ "WinNew", "WinResized", "BufWinEnter", "WinClosed", "VimResized" }, {
  group = api.nvim_create_augroup("LuanphanHerdrTerminalSize", { clear = true }),
  callback = function()
    vim.schedule(function()
      for buf, pane in pairs(panes_by_buffer) do
        if api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) > 0 then M.resize(pane) end
      end
    end)
  end,
})

return M
