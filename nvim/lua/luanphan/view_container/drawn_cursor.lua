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
local M = {}
local api = vim.api

local reverse = "\27[7m"
local position_request = "\27[6n"

-- The last value a mode has in a chunk of output (true: set, false: reset), nil when untouched.
local function last_switch(chunk, mode)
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
  local shown, alternate = last_switch(chunk, "\27[?25"), last_switch(chunk, "\27[?1049")
  if shown ~= nil then self.hidden = not shown end
  if alternate ~= nil then self.alternate = alternate end
  local watching = enabled and self.hidden and not self.alternate

  local restore = self.placed and "\27[?25l\0278" or ""
  self.term, self.placed = term, false
  local at = watching and painted_cell(chunk)
  if at then
    chunk = chunk:sub(1, at - 1) .. position_request .. chunk:sub(at)
    self.turn = (self.turn or 0) + 1
    self.asked[#self.asked + 1] = self.turn
    self.wanted, self.cell = self.turn, nil
  elseif not watching or chunk:find("\27%[[0-3]?[JK]") then
    -- An update that erases lines and paints no cursor has taken the cursor away. Any other
    -- output (a title, a status report) leaves the painted cell where it was.
    self.wanted, self.cell = nil, nil
  end
  self.writing = true
  pcall(api.nvim_chan_send, term, restore .. chunk)
  self.writing = false
  if self.cell then place(self) end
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
    local turn = table.remove(self.asked, 1)
    if not turn then return nil end
    if turn == self.wanted then
      self.cell = { tonumber(row), tonumber(column) }
      if not self.writing then
        vim.schedule(function()
          if self.wanted == turn and self.cell then place(self) end
        end)
      end
    end
    return ""
  end))
end

return M
