-- Review notes on an agent's changes: note lines in any file (the file side of a diff too), then
-- send them all to the agent as one message. The note shows under its lines and moves with edits.
--   <leader>vc  note the current line, or the selected lines, in a box over them
--   <leader>ve  edit the note at the cursor, in the same box: all of its lines
--   <leader>vd  delete the note at the cursor: all of its lines
--   <leader>vl  pick a note (Telescope: place, then text)
--   ]v / [v     next / previous note, across files
--   <leader>vs  paste every note into the agent's prompt (Enter is yours), then clear them
--   <leader>vx  clear every note
local M = {}
local api = vim.api
local ns = api.nvim_create_namespace("LuanphanReviewNotes")

-- { buf, id, path, first, last, text }: `first`/`last` are kept for a buffer that was closed.
local notes = {}

-- Lines quoted under each note in the message, at most.
M.quoted_lines = 6

local function range(note)
  if api.nvim_buf_is_valid(note.buf) then
    local mark = api.nvim_buf_get_extmark_by_id(note.buf, ns, note.id, { details = true })
    if mark[1] then
      note.first, note.last = mark[1] + 1, (mark[3].end_row or mark[1]) + 1
    end
  end
  return note.first, note.last
end

local function draw(note)
  local lines = {}
  for index, line in ipairs(vim.split(note.text, "\n", { plain = true })) do
    lines[#lines + 1] = { { (index == 1 and "  󰅺 " or "    ") .. line, "DiagnosticVirtualTextInfo" } }
  end
  api.nvim_buf_set_extmark(note.buf, ns, note.first - 1, 0, {
    id = note.id, end_row = note.last - 1, sign_text = "󰅺", sign_hl_group = "DiagnosticInfo",
    virt_lines = lines, virt_lines_above = false, invalidate = true, undo_restore = true,
  })
end

local function file_buffer(buf)
  local name = api.nvim_buf_get_name(buf)
  return name ~= "" and vim.bo[buf].buftype == "" and not name:match("^%a+://")
end

function M.add(first, last, text)
  local buf = api.nvim_get_current_buf()
  if not file_buffer(buf) then
    return vim.notify("Review notes go on a file: use the file side of the diff", vim.log.levels.WARN)
  end
  if not text or vim.trim(text) == "" then return end
  local note = { buf = buf, path = api.nvim_buf_get_name(buf), first = first, last = last, text = vim.trim(text) }
  note.id = api.nvim_buf_set_extmark(buf, ns, first - 1, 0, {})
  draw(note)
  notes[#notes + 1] = note
  return note
end

-- The note is typed in a box over the noted lines (under them when there is no room above). It
-- grows with the note, up to M.box_rows, and wraps long lines. Enter keeps the note, Shift+Enter
-- (or Ctrl+J) starts a new line of it. Only <C-c>, or q in normal mode, drops it: any other way
-- out of the box (<Esc> in normal mode, :q, another window) keeps what was typed.
M.box_rows = 10

local function note_box(first, last, done, text)
  local win = api.nvim_get_current_win()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  if text then api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true })) end
  -- Rows in the window. The box's border takes 2 more; its text lines up with the file's.
  local win_top, info = vim.fn.win_screenpos(win)[1], vim.fn.getwininfo(win)[1]
  local function offset(line)
    local row = vim.fn.screenpos(win, line, 1).row
    return row > 0 and row - win_top or nil
  end
  local over, under = offset(first), offset(last)
  -- Room for the box's text: over the noted lines, up to the window's top, and under them, down to
  -- its bottom. It goes over them while the note fits there, else where it has more room.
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
  local row, height = placement(1)
  local box = api.nvim_open_win(buf, true, {
    relative = "win", win = win, row = row, col = info.textoff,
    width = math.max(20, math.min(80, info.width - info.textoff - 2)), height = height,
    style = "minimal", border = "rounded", title = (" Note on %d-%d "):format(first, last),
  })
  vim.wo[box].wrap, vim.wo[box].linebreak = true, true
  local function fit()
    if not api.nvim_win_is_valid(box) then return end
    local needed = api.nvim_win_text_height(box, {}).all
    row, height = placement(math.min(needed, M.box_rows))
    if height ~= api.nvim_win_get_height(box) then
      api.nvim_win_set_config(box, { relative = "win", win = win, row = row, col = info.textoff, height = height })
    end
  end
  -- After every change, typed or pasted: its events wait until no keys are queued.
  api.nvim_buf_attach(buf, false, { on_lines = function() vim.schedule(fit) end })
  fit()
  local finished = false
  local function typed() return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
  local function finish(text)
    if finished then return end
    finished = true
    vim.cmd.stopinsert()
    if api.nvim_win_is_valid(box) then api.nvim_win_close(box, true) end
    if api.nvim_win_is_valid(win) then api.nvim_set_current_win(win) end
    done(text)
  end
  local function keep() finish(typed()) end
  local function drop() finish(nil) end
  vim.keymap.set({ "i", "n" }, "<CR>", keep, { buffer = buf })
  vim.keymap.set("i", "<S-CR>", "<C-j>", { buffer = buf })
  vim.keymap.set("n", "<Esc>", keep, { buffer = buf })
  vim.keymap.set({ "i", "n" }, "<C-c>", drop, { buffer = buf })
  vim.keymap.set("n", "q", drop, { buffer = buf })
  -- Left another way: the note is kept on its file, and the focus stays where it went. The text
  -- is read now, before a closed box wipes it.
  api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = function()
    local text = typed()
    vim.schedule(function()
      if finished then return end
      finished = true
      if api.nvim_win_is_valid(box) then api.nvim_win_close(box, true) end
      if api.nvim_win_is_valid(win) then api.nvim_win_call(win, function() done(text) end) end
    end)
  end })
  -- Typing goes on at the end of a note being edited.
  local last_line = api.nvim_buf_line_count(buf)
  api.nvim_win_set_cursor(box, { last_line, #api.nvim_buf_get_lines(buf, last_line - 1, last_line, false)[1] })
  vim.cmd.startinsert({ bang = true })
end

local function prompt(first, last)
  if not file_buffer(api.nvim_get_current_buf()) then
    return vim.notify("Review notes go on a file: use the file side of the diff", vim.log.levels.WARN)
  end
  note_box(first, last, function(text) M.add(first, last, text) end)
end

function M.note_line()
  local line = api.nvim_win_get_cursor(0)[1]
  prompt(line, line)
end

function M.note_selection()
  local first, last = vim.fn.line("v"), vim.fn.line(".")
  vim.cmd.normal({ args = { vim.keycode("<Esc>") }, bang = true })
  prompt(math.min(first, last), math.max(first, last))
end

function M.list()
  local ordered = {}
  for _, note in ipairs(notes) do
    local first, last = range(note)
    ordered[#ordered + 1] = { note = note, first = first, last = last }
  end
  table.sort(ordered, function(a, b)
    if a.note.path ~= b.note.path then return a.note.path < b.note.path end
    return a.first < b.first
  end)
  return ordered
end

-- The note over the cursor's line, whichever of its lines that is.
local function note_at_cursor()
  local buf, line = api.nvim_get_current_buf(), api.nvim_win_get_cursor(0)[1]
  for index, note in ipairs(notes) do
    local first, last = range(note)
    if note.buf == buf and line >= first and line <= last then return note, index end
  end
  vim.notify("No review note on this line", vim.log.levels.INFO)
end

local function delete(note, index)
  pcall(api.nvim_buf_del_extmark, note.buf, ns, note.id)
  table.remove(notes, index)
end

function M.delete_at_cursor()
  local note, index = note_at_cursor()
  if not note then return false end
  delete(note, index)
  return true
end

-- Saved with no text left, the note is deleted; dropped (<C-c>, q), it stays as it was.
function M.edit_at_cursor()
  local note = note_at_cursor()
  if not note then return end
  local first, last = range(note)
  note_box(first, last, function(text)
    local index
    for i, other in ipairs(notes) do if other == note then index = i end end
    if not text or not index then return end
    if vim.trim(text) == "" then return delete(note, index) end
    note.text = vim.trim(text)
    range(note)
    draw(note)
  end, note.text)
end

function M.clear()
  for _, note in ipairs(notes) do
    if api.nvim_buf_is_valid(note.buf) then pcall(api.nvim_buf_del_extmark, note.buf, ns, note.id) end
  end
  notes = {}
end

-- The picker's rows: the note's place ("path:first-last") and its text.
function M.entries()
  local rows = {}
  for _, entry in ipairs(M.list()) do
    local place = entry.first == entry.last and tostring(entry.first) or ("%d-%d"):format(entry.first, entry.last)
    rows[#rows + 1] = {
      place = vim.fn.fnamemodify(entry.note.path, ":.") .. ":" .. place, text = entry.note.text:gsub("\n", " ↵ "),
      path = entry.note.path, first = entry.first,
    }
  end
  return rows
end

function M.pick()
  local rows = M.entries()
  if #rows == 0 then return vim.notify("No review notes", vim.log.levels.INFO) end
  local width = 10
  for _, row in ipairs(rows) do width = math.max(width, vim.fn.strdisplaywidth(row.place)) end
  local displayer = require("telescope.pickers.entry_display").create({
    separator = "  ", items = { { width = math.min(width, 60) }, { remaining = true } },
  })
  local conf = require("telescope.config").values
  require("telescope.pickers").new({}, {
    prompt_title = "Review notes",
    finder = require("telescope.finders").new_table({
      results = rows,
      entry_maker = function(row)
        return {
          value = row, ordinal = row.place .. " " .. row.text, filename = row.path, lnum = row.first, col = 1,
          display = function() return displayer({ { row.place, "TelescopeResultsIdentifier" }, row.text }) end,
        }
      end,
    }),
    sorter = conf.generic_sorter({}),
    previewer = conf.grep_previewer({}),
  }):find()
end

-- Goes to the next note after the cursor (`direction` 1) or the one before it (-1), in note
-- order across files, wrapping around at the ends.
function M.jump(direction)
  local rows = M.entries()
  if #rows == 0 then return vim.notify("No review notes", vim.log.levels.INFO) end
  local here = vim.uv.fs_realpath(api.nvim_buf_get_name(0)) or api.nvim_buf_get_name(0)
  local line = api.nvim_win_get_cursor(0)[1]
  local function key(path, first) return { vim.uv.fs_realpath(path) or path, first } end
  local function before(a, b) return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2]) end
  local cursor = { here, line }
  local target
  if direction > 0 then
    for _, row in ipairs(rows) do
      if before(cursor, key(row.path, row.first)) then target = row break end
    end
    target = target or rows[1]
  else
    for index = #rows, 1, -1 do
      if before(key(rows[index].path, rows[index].first), cursor) then target = rows[index] break end
    end
    target = target or rows[#rows]
  end
  if (vim.uv.fs_realpath(target.path) or target.path) ~= here then vim.cmd("edit " .. vim.fn.fnameescape(target.path)) end
  api.nvim_win_set_cursor(0, { target.first, 0 })
end

local function quoted(note, first, last)
  local lines
  if api.nvim_buf_is_valid(note.buf) and api.nvim_buf_is_loaded(note.buf) then
    lines = api.nvim_buf_get_lines(note.buf, first - 1, math.min(last, first + M.quoted_lines - 1), false)
  else
    local ok, file = pcall(vim.fn.readfile, note.path, "", last)
    lines = ok and vim.list_slice(file, first, math.min(last, first + M.quoted_lines - 1)) or {}
  end
  if last - first + 1 > M.quoted_lines then lines[#lines + 1] = "…" end
  return lines
end

-- The message for the agent: each note with its place (as `@path:first-last`, like a sent
-- selection) and the lines it is about.
function M.message()
  local entries = M.list()
  if #entries == 0 then return nil end
  local out = { ("Review notes on your changes (%d). Address each one:"):format(#entries), "" }
  for index, entry in ipairs(entries) do
    local place = entry.first == entry.last and tostring(entry.first) or ("%d-%d"):format(entry.first, entry.last)
    local text = entry.note.text:gsub("\n", "\n   ")
    out[#out + 1] = ("%d. @%s:%s — %s"):format(index, vim.fn.fnamemodify(entry.note.path, ":."), place, text)
    for _, line in ipairs(quoted(entry.note, entry.first, entry.last)) do out[#out + 1] = "   > " .. line end
    out[#out + 1] = ""
  end
  return table.concat(out, "\n")
end

function M.send(sender)
  local message = M.message()
  if not message then return vim.notify("No review notes to send", vim.log.levels.INFO) end
  sender = sender or function(text) return require("luanphan.agents.main").send_text(text) end
  if sender(message) == false then return vim.notify("No agent to send the notes to", vim.log.levels.WARN) end
  M.clear()
  return true
end

function M.count()
  return #notes
end

function M.setup()
  local set = vim.keymap.set
  set("n", "<leader>vc", M.note_line, { desc = "Note this line" })
  set("x", "<leader>vc", M.note_selection, { desc = "Note these lines" })
  set("n", "<leader>ve", M.edit_at_cursor, { desc = "Edit the note here" })
  set("n", "<leader>vd", M.delete_at_cursor, { desc = "Delete the note here" })
  set("n", "<leader>vl", M.pick, { desc = "Pick a note" })
  set("n", "]v", function() M.jump(1) end, { desc = "Next review note" })
  set("n", "[v", function() M.jump(-1) end, { desc = "Previous review note" })
  set("n", "<leader>vs", function() M.send() end, { desc = "Send notes to the agent" })
  set("n", "<leader>vx", M.clear, { desc = "Clear notes" })
end

return M
