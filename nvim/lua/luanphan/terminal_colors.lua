-- Programs in a terminal buffer ask the terminal for its colors (OSC 10: text, OSC 11:
-- background) and build their own colors from the answer. Neovim's own answer is plain black or
-- white, by 'background'. This one gives the colorscheme's own colors (its Normal highlight), so
-- such programs match the editor. herdr-core asks Neovim the same way when Neovim attaches, and
-- answers its programs with what Neovim said.
local M = {}

-- How to answer in a terminal made by nvim_open_term: it has no channel of its own to the program
-- ('channel' is 0), so whoever feeds it says where answers go.
local replies = {}

function M.reply_to(buf, send)
  replies[buf] = send
  vim.api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = function() replies[buf] = nil end })
end

local requests = { ["\27]10;?"] = { 10, "fg" }, ["\27]11;?"] = { 11, "bg" } }

-- A color as the terminal reports it: each part as four hex digits.
local function report(command, color, terminator)
  local red, green, blue = math.floor(color / 65536) % 256, math.floor(color / 256) % 256, color % 256
  return ("\27]%d;rgb:%02x%02x/%02x%02x/%02x%02x%s"):format(command, red, red, green, green, blue, blue, terminator)
end

-- The color Neovim's own answer gives when the colorscheme sets none.
local function fallback(part)
  local dark = vim.o.background == "dark"
  if part == "fg" then return dark and 0xFFFFFF or 0 end
  return dark and 0 or 0xFFFFFF
end

function M.answer(sequence, terminator)
  local request = requests[sequence]
  if not request then return nil end
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  return report(request[1], normal[request[2]] or fallback(request[2]), terminator or "\27\\")
end

function M.setup()
  -- Neovim's own handler would answer too, and its answer would come first.
  for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = "TermRequest" })) do
    if autocmd.group_name == "nvim.terminal" and autocmd.desc == "Handles OSC foreground/background color requests" then
      vim.api.nvim_del_autocmd(autocmd.id)
    end
  end
  vim.api.nvim_create_autocmd("TermRequest", {
    group = vim.api.nvim_create_augroup("LuanphanTerminalColors", { clear = true }),
    desc = "Answers terminal color requests with the colorscheme's colors",
    callback = function(ev)
      local channel, send = vim.bo[ev.buf].channel, replies[ev.buf]
      if channel == 0 and not send then return end
      local data = M.answer(ev.data.sequence, ev.data.terminator)
      if not data then return end
      if channel ~= 0 then
        pcall(vim.api.nvim_chan_send, channel, data)
      else
        send(data)
      end
    end,
  })
end

return M
