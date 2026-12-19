-- Multiple cursors: Neovim's own (0.13, `:help multicursor`), on the keys vim-visual-multi had.
-- Built in: `Q` toggles a cursor, `zq{motion}` adds one at every target ("zq*": every match of
-- the word), `{Visual}Q` one per line, `gQ` brings the last ones back, CTRL-L clears them.
local M = {}

local ns = vim.api.nvim_create_namespace("nvim.multicursor")

function M.count(buf)
  return #vim.api.nvim_buf_get_extmarks(buf or 0, ns, 0, -1, {})
end

-- The search for the word under the cursor, as `*` makes it.
local function word_search()
  local word = vim.fn.expand("<cword>")
  return word ~= "" and "\\<" .. word .. "\\>" or nil
end

-- <C-n> picks the word under the cursor first, then adds a cursor there and goes to the next
-- match: two presses give two cursors, as in vim-visual-multi. Edits then apply at every cursor.
function M.next_match()
  local search = word_search()
  if not search then return "" end
  if M.count() == 0 and vim.fn.getreg("/") ~= search then return "*N" end
  return "1Qn"
end

-- Clearing the namespace ends the cursors (`:help mcursor-clear`); `gQ` brings them back.
function M.clear(buf)
  vim.api.nvim_buf_clear_namespace(buf or 0, ns, 0, -1)
end

local function when_active(keys, otherwise)
  return function() return M.count() > 0 and keys or otherwise end
end

-- Neovim lets a terminal that says it can (kitty's multiple-cursors protocol) draw the extra
-- cursors, and stops drawing them itself. kitty here draws only the main one (its custom cursor
-- shader), so the extra cursors were invisible. Neovim draws them instead, as MCursor cells.
-- `vim._core.mcursor` is internal: without it, the terminal keeps drawing them.
local function draw_cursors_in_neovim()
  local ok, core = pcall(require, "vim._core.mcursor")
  if not ok or type(core.tty_cursors) ~= "function" then return end
  local set_tty_cursors = core.tty_cursors
  -- The terminal's answer comes after startup and turns them on: keep them off.
  core.tty_cursors = function() return set_tty_cursors(false) end
  pcall(set_tty_cursors, false)
end

function M.setup()
  draw_cursors_in_neovim()
  local set = vim.keymap.set
  set("n", "<C-n>", M.next_match, { expr = true, desc = "Cursor at the next match" })
  set("n", "<C-x>", when_active("n", "<C-x>"), { expr = true, desc = "Skip this match" })
  set("n", "<C-p>", when_active("N2Q", "<C-p>"), { expr = true, desc = "Remove the last cursor" })
  for _, keys in ipairs({ { "<S-Down>", "j" }, { "<C-Down>", "j" }, { "<S-Up>", "k" }, { "<C-Up>", "k" } }) do
    set("n", keys[1], "1Q" .. keys[2], { desc = "Add a cursor and move " .. (keys[2] == "j" and "down" or "up") })
  end
  set("n", "<Esc>", function() if M.count() > 0 then M.clear() end end, { desc = "Clear cursors" })
end

return M
