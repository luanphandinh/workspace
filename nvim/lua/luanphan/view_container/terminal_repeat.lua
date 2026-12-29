-- Neovim's terminal (0.12) mishandles a repeat (REP, `CSI n b`: the last character again n
-- times) that ends one column short of the right edge: it takes the line for full, and the next
-- character wraps to the next row. At the bottom of the screen the whole screen then moves up a
-- row, and the program's later updates land a row off. Claude Code draws its full-width rules as
-- a character, a repeat, and the same character again. So each repeat is written out as the
-- characters it stands for before Neovim's terminal reads it.
-- TODO(nvim-terminal-engine): Neovim after 0.13 runs :terminal on libghostty-vt in place of libvterm, which
-- repeats as plain printing does. On that version, run the repeat smoke tests without this
-- expansion and delete this module and its two callers if they pass.
local M = {}

local escapes = {
  "^\27%[[0-?]*[ -/]*[@-~]", -- CSI
  "^\27%][^\7\27]*\7", "^\27%][^\27]*\27\\", -- OSC, ended by BEL or ST
  "^\27[PX^_][^\27]*\27\\", -- DCS and the other strings
  "^\27[ -/]*[0-~]", -- other escapes
}

-- The last character in plain text (no escapes), or nil when it has none to repeat.
local function last_character(text)
  text = text:gsub("[%z\1-\31\127]", "")
  local start = #text
  while start > 1 and text:byte(start) >= 0x80 and text:byte(start) < 0xC0 do start = start - 1 end
  local character = text:sub(start)
  -- A mark that joins the character before it (an accent, an emoji selector) is not repeated alone.
  if character == "" then return nil end
  if character:byte(1) >= 0x80 and vim.fn.strdisplaywidth("a" .. character) == 1 then return nil end
  return character
end

-- `chunk` with each repeat whose character is in the same chunk written out. A repeat whose
-- character came in an earlier chunk is left to the terminal.
function M.expand(chunk)
  if not chunk:find("\27%[%d*b") then return chunk end
  local out, last, at = {}, nil, 1
  while at <= #chunk do
    local escape = chunk:find("\27", at, true) or #chunk + 1
    if escape > at then
      local text = chunk:sub(at, escape - 1)
      out[#out + 1] = text
      last = last_character(text) or last
    end
    if escape > #chunk then break end
    local _, finish, count = chunk:find("^\27%[(%d*)b", escape)
    if finish and last then
      local times = tonumber(count) or 1
      out[#out + 1] = last:rep(times > 0 and times or 1)
    else
      for _, pattern in ipairs(escapes) do
        if finish then break end
        _, finish = chunk:find(pattern, escape)
      end
      -- An escape cut off at the end of the chunk goes through as it is.
      finish = finish or #chunk
      out[#out + 1] = chunk:sub(escape, finish)
    end
    at = finish + 1
  end
  return table.concat(out)
end

return M
