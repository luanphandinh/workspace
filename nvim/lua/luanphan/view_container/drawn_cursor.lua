-- Some programs hide the terminal's cursor and paint their own: one cell in reverse video,
-- written again with every screen update. Neovim then has no cursor in that terminal, and the
-- terminal emulator around Neovim has none to animate.
--
-- This puts the terminal's real cursor on the painted cell. The terminal is asked where its
-- cursor is at the moment it writes that cell (a position report, which Neovim answers before
-- the write returns), and after the update the cursor is moved there and shown. The program
-- draws from where it left the cursor, so before its next bytes the cursor is hidden and put
-- back. The painted cell stays as it is: the real cursor covers it, and it shows again whenever
-- the real cursor does not.
-- TODO(nvim-terminal-engine): written for libvterm: how Neovim answers the position report and
-- shows the cursor. Recheck against the libghostty-vt terminal of the next Neovim version.
local M = {}
local api = vim.api

local reverse = "\27[7m"
local position_request = "\27[6n"

-- The last value a mode has in a chunk of output (true: set, false: reset), nil when untouched.
-- A plain search from the left: a pattern with a leading `.*` takes time that grows with the
-- square of the chunk, which froze Neovim for seconds on a whole screen with history.
function M.last_switch(chunk, mode)
  local value
  local from = chunk:find(mode, 1, true)
  while from do
    local switch = chunk:sub(from + #mode, from + #mode)
    if switch == "h" then value = true elseif switch == "l" then value = false end
    from = chunk:find(mode, from + #mode, true)
  end
  return value
end

-- Where a chunk writes a single cell in reverse video: the index of that cell's character.
-- Reverse video on, any other colours, one character, reverse video (or everything) off.
local function painted_cell(chunk)
  local found
  local from = chunk:find(reverse, 1, true)
  while from do
    local at = from + #reverse
    while true do
      local _, last = chunk:find("^\27%[[%d;]*m", at)
      if not last then break end
      at = last + 1
    end
    local _, last = chunk:find("^[\32-\126\194-\244][\128-\191]*", at)
    if last and (chunk:find("^\27%[27m", last + 1) or chunk:find("^\27%[0?m", last + 1)) then found = at end
    from = chunk:find(reverse, from + #reverse, true)
  end
  return found
end

-- Follows a program's output from index `from` on. `below` is how many rows under the painted
-- cell the cursor is: these programs erase their lines going up a row at a time and write them
-- again with line feeds, and often only the lines under the cell (a menu under an input box).
-- Returns the new count; false when a line erase hits the cell's own row, so the cell is gone;
-- nil when the output puts the cursor somewhere outright and the count is lost.
local function follow(chunk, from, below)
  if #chunk - from > 65536 then return nil end
  local at = chunk:find("[\n\27]", from)
  while at do
    if chunk:byte(at) == 10 then
      below = below + 1
    else
      local count, final = chunk:match("^%[([%d;?]*)(%a)", at + 1)
      if final == "A" then
        below = below - math.max(1, tonumber(count) or 1)
      elseif final == "B" then
        below = below + math.max(1, tonumber(count) or 1)
      elseif final == "K" then
        if below == 0 then return false end
      elseif final == "J" then
        return false
      elseif final == "H" or final == "f" or final == "d" or final == "E" or final == "F"
        or (not final and chunk:find("^[78M]", at + 1)) then
        return nil
      end
    end
    at = chunk:find("[\n\27]", at + 1)
  end
  return below
end

-- Returns the start of an escape sequence or UTF-8 character that the next output chunk completes.
-- Scanned backwards from the end rather than with an unanchored `.*`: on a large chunk with no
-- escape byte, `.*()\27` backtracks quadratically and freezes the editor.
function M.unfinished_tail(data)
  local start
  for index = #data, math.max(1, #data - 65535), -1 do
    if data:byte(index) == 27 then start = index break end
  end
  if start then
    local kind = data:sub(start + 1, start + 1)
    local rest = data:sub(start + 1)
    if kind == "" or (kind == "[" and rest:find("^%[[\48-\63]*[\32-\47]*$"))
      or (kind:find("^[%]P_%^X]") and not rest:find("\7", 2, true))
      or (kind:find("^[\32-\47]") and rest:find("^[\32-\47]*$")) then
      return data:sub(start)
    end
  end
  for back = 1, math.min(3, #data) do
    local byte = data:byte(#data - back + 1)
    if byte >= 0xC0 then
      local size = byte >= 0xF0 and 4 or byte >= 0xE0 and 3 or 2
      return size > back and data:sub(-back) or ""
    elseif byte < 0x80 then
      break
    end
  end
  return ""
end

-- One per terminal, and a new one whenever the terminal's screen is written afresh (`previous`
-- is the one it replaces: answers still on their way to it are not the program's to see).
function M.new(previous)
  return { asked = {}, stray = previous and #previous.asked + previous.stray or 0 }
end

local function place(self)
  local cell = self.cell
  -- The cursor's own place is saved once, when the real cursor leaves it.
  local save = self.placed and "" or "\0277"
  self.placed = true
  pcall(api.nvim_chan_send, self.term, ("%s\27[%d;%dH\27[?25h"):format(save, cell[1], cell[2]))
end

-- Writes a program's output to a terminal made by nvim_open_term. With `enabled`, the real
-- cursor ends on the cell the program painted as its cursor.
function M.write(self, term, chunk, enabled)
  -- A read can end inside an escape sequence or a character. The cursor moves written after it
  -- would cut that sequence, and the program's next move up would be lost (each redraw then
  -- leaves a line behind): the unfinished end waits for the rest.
  chunk = (self.tail or "") .. chunk
  self.tail = nil
  if enabled then
    local tail = M.unfinished_tail(chunk)
    if tail ~= "" then
      self.tail, chunk = tail, chunk:sub(1, #chunk - #tail)
      if chunk == "" then return end
    end
  end
  local shown, alternate = M.last_switch(chunk, "\27[?25"), M.last_switch(chunk, "\27[?1049")
  if shown ~= nil then self.hidden = not shown end
  if alternate ~= nil then self.alternate = alternate end
  local watching = enabled and self.hidden and not self.alternate

  local restore = self.placed and "\27[?25l\0278" or ""
  self.term, self.placed = term, false
  local at = watching and painted_cell(chunk)
  if at then
    chunk = chunk:sub(1, at - 1) .. position_request .. chunk:sub(at)
    self.turn = (self.turn or 0) + 1
    self.asked[#self.asked + 1] = { turn = self.turn }
    self.wanted, self.cell = self.turn, nil
    self.below = follow(chunk, at, 0)
  elseif not watching then
    self.below = false
  elseif self.below then
    -- An update that paints no cursor has taken it away when it erases the cell's row. Output
    -- that leaves that row alone (the lines under it, a title, a status report) has not.
    self.below = follow(chunk, 1, self.below)
  end
  -- With the count lost, any erase may have been the cell's row.
  if not at and self.below == nil and chunk:find("\27%[[0-3]?[JK]") then self.below = false end
  if self.below == false then self.wanted, self.cell, self.below = nil, nil, nil end
  -- Lines written under the cell can scroll the screen, and the cell with it. So after a whole
  -- update (it ends with its last line's end, not inside a sequence) the terminal is asked where
  -- the cursor is now: the cell is `below` rows above that.
  if self.wanted and self.below and chunk:sub(-1) == "\n" then
    chunk = chunk .. position_request
    self.asked[#self.asked + 1] = { turn = self.wanted, below = self.below }
  end
  self.writing = true
  pcall(api.nvim_chan_send, term, restore .. chunk)
  self.writing = false
  if self.cell then place(self) end
  return alternate
end

-- Takes the terminal's answers to the position requests out of what it sends to the program,
-- and returns the rest. Neovim answers while it reads the write, or later when the write also
-- held a request the terminal passes on to Neovim (a title, a colour query): then the answer
-- comes joined to the terminal's other answers.
function M.take_answers(self, data)
  return (data:gsub("\27%[(%d+);(%d+)R", function(row, column)
    if self.stray > 0 then
      self.stray = self.stray - 1
      return ""
    end
    local asked = table.remove(self.asked, 1)
    if not asked then return nil end
    local turn = asked.turn
    if turn == self.wanted then
      if not asked.below then
        self.cell = { tonumber(row), tonumber(column) }
      elseif self.cell then
        self.cell[1] = tonumber(row) - asked.below
        -- Scrolled off the top of the screen.
        if self.cell[1] < 1 then self.wanted, self.cell, self.below = nil, nil, nil end
      end
      if self.cell and not self.writing then
        vim.schedule(function()
          if self.wanted == turn and self.cell then place(self) end
        end)
      end
    end
    return ""
  end))
end

return M
