-- A box typed in over lines of the current window, instead of the command line at the bottom: the
-- review note and the LSP rename. Enter keeps what was typed. Any other way out of the box (<Esc>
-- in normal mode, :q, another window) drops it.
local M = {}
local api = vim.api

-- The most rows the box grows to; past them its text scrolls.
M.rows = 10

-- Where the window's text starts on screen, counted from 0: under its winbar and inside its border.
local function text_origin(win, info)
  local row, col = info.winrow - 1 + info.winbar, info.wincol - 1
  local border = api.nvim_win_get_config(win).border
  -- A floating window's border: clockwise from its top left corner. A side with no character is not there.
  local function side(index)
    local char = type(border) == "table" and border[index] or ""
    return (type(char) == "table" and char[1] or char) ~= "" and 1 or 0
  end
  return row + side(2), col + side(8)
end

-- opts:
--   first, last  the lines the box goes over (under them when there is no room above)
--   title        the box's title
--   text         what the box starts with; typing goes on at its end
--   multiline    Shift+Enter (or Ctrl+J) starts a new line
--   col, width   where the box starts in the window and its width; default: the text's left
--                edge, up to 80 wide
-- done(text) runs in the window the box was opened from: the text on Enter, nil when dropped.
function M.open(opts, done)
  local win = api.nvim_get_current_win()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  if opts.text then api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(opts.text, "\n", { plain = true })) end
  -- Rows of the window's text. The box's border takes 2 more; its text lines up with the file's.
  local info = vim.fn.getwininfo(win)[1]
  -- The box is placed on the screen, not relative to the window: Neovim places a float that is
  -- relative to a window from where that window was last drawn. A window that lost its winbar
  -- since (a file window gets its looks back as a file is shown) would have the box a row lower,
  -- over the lines it is for.
  local top, left = text_origin(win, info)
  local function offset(line)
    local row = vim.fn.screenpos(win, line, 1).row
    return row > 0 and row - 1 - top or nil
  end
  local over, under = offset(opts.first), offset(opts.last)
  -- Room for the box's text: over the lines, up to the window's top, and under them, down to its
  -- bottom. It goes over them while the text fits there, else where it has more room.
  local room_over = over and over - 2 or 0
  local start_under = (under or over or 0) + 1
  local room_under = info.height - start_under - 2
  local function placement(rows)
    local fits_over = room_over >= rows
    if fits_over or (room_over >= 1 and room_over >= room_under) then
      rows = math.max(1, math.min(rows, room_over))
      return over - rows - 2, rows
    end
    return start_under, math.max(1, math.min(rows, room_under))
  end
  local width = opts.width or math.max(20, math.min(80, info.width - info.textoff - 2))
  local col = math.max(0, math.min(opts.col or info.textoff, info.width - width - 2))
  local row, height = placement(1)
  local box = api.nvim_open_win(buf, true, {
    relative = "editor", row = top + row, col = left + col, width = width, height = height,
    style = "minimal", border = "rounded", title = opts.title,
  })
  vim.wo[box].wrap, vim.wo[box].linebreak = true, true
  local function fit()
    if not (api.nvim_win_is_valid(box) and api.nvim_win_is_valid(win)) then return end
    -- The window can have moved under the box, as a panel is laid out again.
    top, left = text_origin(win, vim.fn.getwininfo(win)[1])
    local needed = api.nvim_win_text_height(box, {}).all
    row, height = placement(math.min(needed, M.rows))
    local config = api.nvim_win_get_config(box)
    if config.row ~= top + row or config.col ~= left + col or config.height ~= height then
      api.nvim_win_set_config(box, { relative = "editor", row = top + row, col = left + col, height = height })
    end
  end
  -- After every change, typed or pasted: its events wait until no keys are queued.
  api.nvim_buf_attach(buf, false, { on_lines = function() vim.schedule(fit) end })
  fit()
  local finished = false
  -- Insert mode ends first, in the box: ended back in the window, it would move that window's
  -- cursor a column left, off the word a rename is for.
  local function finish(text)
    if finished then return end
    finished = true
    vim.cmd.stopinsert()
    vim.schedule(function()
      if api.nvim_win_is_valid(box) then api.nvim_win_close(box, true) end
      if api.nvim_win_is_valid(win) then api.nvim_set_current_win(win) end
      done(text)
    end)
  end
  vim.keymap.set({ "i", "n" }, "<CR>", function()
    finish(table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
  end, { buffer = buf })
  if opts.multiline then vim.keymap.set("i", "<S-CR>", "<C-j>", { buffer = buf }) end
  vim.keymap.set("n", "<Esc>", function() finish(nil) end, { buffer = buf })
  -- Left another way: dropped, and the focus stays where it went. A box can't close as it is left.
  api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = function()
    vim.schedule(function()
      if finished then return end
      finished = true
      if api.nvim_win_is_valid(box) then api.nvim_win_close(box, true) end
      done(nil)
    end)
  end })
  local last_line = api.nvim_buf_line_count(buf)
  api.nvim_win_set_cursor(box, { last_line, #api.nvim_buf_get_lines(buf, last_line - 1, last_line, false)[1] })
  vim.cmd.startinsert({ bang = true })
end

return M
