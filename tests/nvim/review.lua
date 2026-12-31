-- Review and editing tools on Neovim 0.13 built-ins, loaded by tests/nvim-smoke-test.lua with the
-- shared helpers: multiple cursors, images, review notes, workspace changes.
local H = ...
local temp_root = H.temp_root
local assert_true = H.assert_true
local run = H.run
local write = H.write
local wait_until = H.wait_until
local invoke_map = H.invoke_map

local api = vim.api

-- A scratch tab for one test, closed with everything opened in it.
local function in_tab(fn)
  vim.cmd("tabnew")
  local tab = api.nvim_get_current_tabpage()
  local ok, err = xpcall(fn, debug.traceback)
  if api.nvim_tabpage_is_valid(tab) then
    api.nvim_set_current_tabpage(tab)
    pcall(vim.cmd, "tabclose!")
  end
  assert_true(ok, tostring(err))
end

local function feed(keys)
  api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

local function make_repo(path, files)
  vim.fn.mkdir(path, "p")
  run({ "git", "init", "-q", "-b", "main" }, path)
  run({ "git", "config", "user.name", "Example User" }, path)
  run({ "git", "config", "user.email", "example@example.invalid" }, path)
  for name, lines in pairs(files) do write(path .. "/" .. name, lines) end
  run({ "git", "add", "." }, path)
  run({ "git", "commit", "-q", "-m", "initial" }, path)
end

local function test_builtin_multicursor_keys()
  -- Search messages ("/\\<foo\\>  [2/3]") can pile up into a hit-enter prompt that takes the next keys.
  local shortmess = vim.o.shortmess
  vim.o.shortmess = shortmess .. "sS"
  vim.cmd("messages clear")
  local ok, err = pcall(in_tab, function()
    local mc = require("luanphan.multicursor")
    assert_true(vim.fn.exists(":VMDebug") == 0, "vim-visual-multi is still installed")
    api.nvim_buf_set_lines(0, 0, -1, false, { "foo x", "foo y", "foo z", "bar" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    vim.v.errmsg = ""
    feed("1Q")
    local probe = { count = mc.count(), errmsg = vim.v.errmsg, messages = vim.fn.execute("messages"):sub(-300),
      lazyredraw = vim.o.lazyredraw, eventignore = vim.o.eventignore, follow = vim.o.follow }
    feed("<Esc>")
    assert_true(probe.count == 1, "1Q placed no cursor: " .. vim.inspect(probe))
    -- <C-n> picks the word, then each press adds a cursor and moves on, as vim-visual-multi did.
    feed("<C-n><C-n><C-n>")
    assert_true(mc.count() == 2, "two cursors after three <C-n>, got " .. mc.count() .. " "
      .. vim.inspect({ cn = vim.fn.maparg("<C-n>", "n", false, true).desc, q = vim.fn.maparg("Q", "n"),
        bq = vim.fn.maparg("Q", "n", false, true).buffer, search = vim.fn.getreg("/"), ft = vim.bo.filetype,
        cursor = api.nvim_win_get_cursor(0), mode = api.nvim_get_mode().mode }))
    feed("ciwbar<Esc>")
    assert_true(vim.deep_equal(api.nvim_buf_get_lines(0, 0, -1, false), { "bar x", "bar y", "bar z", "bar" }),
      "<C-n> cursors did not all change: " .. vim.inspect(api.nvim_buf_get_lines(0, 0, -1, false)))
    feed("<Esc>")
    assert_true(mc.count() == 0, "<Esc> left " .. mc.count() .. " cursors")
    -- <C-x> skips a match.
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed("<C-n><C-n><C-x>")
    feed("ciwqux<Esc><Esc>")
    assert_true(vim.deep_equal(api.nvim_buf_get_lines(0, 0, 3, false), { "qux x", "bar y", "qux z" }),
      "<C-x> did not skip the second match: " .. vim.inspect(api.nvim_buf_get_lines(0, 0, 3, false)))
    -- <S-Down> adds a cursor and moves down.
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed("<S-Down><S-Down>i-<Esc><Esc>")
    assert_true(vim.deep_equal(api.nvim_buf_get_lines(0, 0, 3, false), { "-qux x", "-bar y", "-qux z" }),
      "<S-Down> cursors: " .. vim.inspect(api.nvim_buf_get_lines(0, 0, 3, false)))
    -- Without cursors the keys keep their own meaning: <C-x> decrements.
    api.nvim_buf_set_lines(0, 0, -1, false, { "7" })
    api.nvim_win_set_cursor(0, { 1, 0 })
    feed("<C-x>")
    assert_true(api.nvim_buf_get_lines(0, 0, 1, false)[1] == "6", "<C-x> without cursors did not decrement")
    vim.bo.modified = false
  end)
  vim.o.shortmess = shortmess
  assert_true(ok, tostring(err))
end

-- A PNG of 80x40 pixels: what the viewer reads of it is the signature and the size.
local function fake_png(path)
  local function u32(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256) end
  local file = assert(io.open(path, "wb"))
  file:write("\137PNG\r\n\26\n" .. u32(13) .. "IHDR" .. u32(80) .. u32(40) .. "\8\6\0\0\0" .. u32(0))
  file:close()
end

local function test_image_files_show_in_their_window()
  local image_view = require("luanphan.image_view")
  local img = vim.ui.img
  local real_set, real_del, real_supported, real_max = img.set, img.del, image_view.terminal_supported, image_view.max_pixels
  local placed, deleted, next_id = {}, {}, 0
  img.set = function(data_or_id, opts)
    if type(data_or_id) == "number" then
      placed[data_or_id] = opts
      return data_or_id
    end
    next_id = next_id + 1
    placed[next_id] = opts
    return next_id
  end
  img.del = function(id) deleted[#deleted + 1] = id; placed[id] = nil; return true end
  image_view.terminal_supported = function() return true end
  local function shown()
    local id, opts = next(placed)
    return id, opts
  end
  local saved_path = vim.env.PATH
  local ok, err = xpcall(function()
    in_tab(function()
      local path = temp_root .. "/example-image.png"
      fake_png(path)
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
      assert_true(api.nvim_buf_get_lines(buf, 0, 1, false)[1]:find("80×40 px", 1, true) ~= nil,
        "image caption: " .. api.nvim_buf_get_lines(buf, 0, 1, false)[1])
      wait_until("image placed", function() return shown() ~= nil end, 2000)
      local _, opts = shown()
      local pos = vim.fn.win_screenpos(win)
      local width, height = api.nvim_win_get_width(win), api.nvim_win_get_height(win)
      assert_true(opts.row > pos[1] and opts.row + opts.height <= pos[1] + height
        and opts.col >= pos[2] and opts.col + opts.width <= pos[2] + width,
        "image outside its window: " .. vim.inspect({ opts = opts, pos = pos, width = width, height = height }))
      -- 80x40 pixels in cells twice as tall as wide: four columns to a row.
      assert_true(math.abs(opts.width - 4 * opts.height) <= 4, "image lost its shape: " .. vim.inspect(opts))
      -- A float over it takes it down; it comes back when the float closes.
      local float = api.nvim_open_win(api.nvim_create_buf(false, true), false, {
        relative = "editor", row = pos[1], col = pos[2] + 1, width = 10, height = 3,
      })
      wait_until("image hidden under a float", function() return shown() == nil end, 2000)
      api.nvim_win_close(float, true)
      wait_until("image back after the float", function() return shown() ~= nil end, 2000)
      -- A file buffer for buffer tools (closing others, folder switches); :w and <leader>fs leave the file alone.
      assert_true(vim.bo[buf].buftype == "" and vim.bo[buf].buflisted, "image buffer is not a file buffer")
      local original_bytes = vim.fn.readblob(path)
      local size = vim.uv.fs_stat(path).size
      vim.cmd("silent write")
      assert_true(vim.uv.fs_stat(path).size == size and not vim.bo[buf].modified, ":w changed the image file")
      local save_map = vim.fn.maparg("<leader>fs", "n", false, true)
      assert_true(type(save_map.callback) == "function", "missing <leader>fs mapping")
      save_map.callback()
      assert_true(vim.fn.readblob(path) == original_bytes, "<leader>fs overwrote the image bytes")
      -- Another buffer in its window takes it down.
      vim.cmd("enew")
      wait_until("image removed with its buffer", function() return shown() == nil end, 2000)
      -- :bdelete closes it like any file.
      vim.cmd("buffer " .. buf)
      wait_until("image shown again", function() return shown() ~= nil end, 2000)
      vim.cmd("bdelete " .. buf)
      assert_true(not vim.bo[buf].buflisted, ":bdelete did not close the image buffer")
      wait_until("image removed by :bdelete", function() return shown() == nil end, 2000)
      pcall(api.nvim_buf_delete, buf, { force = true })
      -- Non-PNG images show a loading caption immediately and convert asynchronously; unloading
      -- cancels an in-flight conversion cleanly. On hosts without sips/magick (e.g. Linux CI),
      -- provide a tiny fake magick on PATH so the full async subprocess + cancel path is tested.
      if vim.fn.executable("sips") == 0 and vim.fn.executable("magick") == 0 then
        local fake_bin = temp_root .. "/fake-img-bin"
        vim.fn.mkdir(fake_bin, "p")
        local fake_magick = fake_bin .. "/magick"
        write(fake_magick, {
          "#!/bin/sh",
          "sleep 0.05",
          'out="${4#png:}"',
          string.format('cp %q "$out"', path),
        })
        vim.uv.fs_chmod(fake_magick, 493) -- 0755
        vim.env.PATH = fake_bin .. ":" .. (vim.env.PATH or "")
      end
      local function u16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
      local function u32le(n)
        return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
      end
      local bmp_path = temp_root .. "/example-convert.bmp"
      local bmp = assert(io.open(bmp_path, "wb"))
      -- Valid 4x2 24-bit BMP (14-byte file header + 40-byte DIB header + 24 bytes pixel data = 78 bytes).
      bmp:write("BM" .. u32le(78) .. u32le(0) .. u32le(54)
        .. u32le(40) .. u32le(4) .. u32le(2) .. u16(1) .. u16(24) .. u32le(0) .. u32le(24)
        .. u32le(2835) .. u32le(2835) .. u32le(0) .. u32le(0) .. string.rep("\0", 24))
      bmp:close()
      vim.cmd("edit " .. vim.fn.fnameescape(bmp_path))
      local bmp_buf = api.nvim_get_current_buf()
      local initial_caption = api.nvim_buf_get_lines(bmp_buf, 0, 1, false)[1]
      assert_true(initial_caption:find("loading…", 1, true) ~= nil,
        "non-PNG image did not start async conversion: " .. tostring(initial_caption))
      wait_until("async image conversion finished", function()
        local line = api.nvim_buf_get_lines(bmp_buf, 0, 1, false)[1] or ""
        return line:find("×", 1, true) ~= nil and line:find("px", 1, true) ~= nil
      end, 5000)
      wait_until("async image placed", function() return shown() ~= nil end, 2000)
      pcall(api.nvim_buf_delete, bmp_buf, { force = true })
      -- Cancelling an in-flight conversion via :bdelete leaves no errors or stale placement.
      vim.cmd("edit " .. vim.fn.fnameescape(bmp_path))
      local cancel_buf = api.nvim_get_current_buf()
      pcall(api.nvim_buf_delete, cancel_buf, { force = true })
      vim.wait(100)
      assert_true(shown() == nil, "cancelled conversion still placed an image")
    end)
  end, debug.traceback)
  vim.env.PATH = saved_path
  img.set, img.del, image_view.terminal_supported, image_view.max_pixels = real_set, real_del, real_supported, real_max
  assert_true(ok, tostring(err))
end

local function test_review_notes_follow_edits_and_become_a_message()
  local notes = require("luanphan.review_notes")
  notes.clear()
  local path = temp_root .. "/example-review.go"
  write(path, { "package main", "", "func a() {}", "func b() {}", "func c() {}" })
  -- <leader>vc as typed, then the note and Enter: the box opens in insert mode over the noted
  -- lines. Where it opened is read as it opens.
  local opened
  local function note(keys, map)
    opened = nil
    local file_win = api.nvim_get_current_win()
    local group = api.nvim_create_augroup("ReviewNoteBoxTest", { clear = true })
    api.nvim_create_autocmd("InsertEnter", { group = group, once = true, callback = function()
      local win = api.nvim_get_current_win()
      -- Rows on screen: the box's border top and bottom, the noted lines' first and last.
      local top = vim.fn.win_screenpos(win)[1]
      local first, last = vim.fn.line("v", file_win), vim.fn.line(".", file_win)
      opened = { win = win, top = top, bottom = top + api.nvim_win_get_height(win) + 1,
        relative = api.nvim_win_get_config(win).relative,
        first = vim.fn.screenpos(file_win, math.min(first, last), 1).row, last = vim.fn.screenpos(file_win, math.max(first, last), 1).row }
    end })
    api.nvim_feedkeys(api.nvim_replace_termcodes((map or "<leader>vc") .. keys, true, false, true), "mx", false)
    api.nvim_del_augroup_by_id(group)
    assert_true(opened and opened.win ~= file_win and opened.relative == "editor", "no note box opened")
    -- Left for another window, the box closes on the next tick: not while it is being left.
    vim.wait(1000, function() return not api.nvim_win_is_valid(opened.win) end)
    assert_true(api.nvim_get_current_win() == file_win and not api.nvim_win_is_valid(opened.win), "the note box stayed open")
  end
  local ok, err = xpcall(function()
    in_tab(function()
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      local file_win = api.nvim_get_current_win()
      api.nvim_win_set_cursor(0, { 3, 0 })
      feed("Vj")
      note("rename this<CR>")
      -- No room over lines 3-4 at the top of the window: the box goes under them.
      assert_true(opened.top > opened.last, "the note box near the top is not under the noted lines: " .. vim.inspect(opened))
      assert_true(notes.count() == 1, "the selection got no note")
      local marks = api.nvim_buf_get_extmarks(0, api.nvim_create_namespace("LuanphanReviewNotes"), 0, -1, { details = true })
      assert_true(#marks == 1 and marks[1][4].virt_lines ~= nil, "the note is not shown with its lines")
      -- Over the first noted line, on its own screen row: the line before it is 2 rows up.
      local file_row = function(line) return vim.fn.screenpos(file_win, line, 1).row end
      assert_true(file_row(3) - file_row(2) == 2 and file_row(4) - file_row(3) == 1,
        "the note is not shown over its first line: rows " .. vim.inspect({ file_row(2), file_row(3), file_row(4) }))
      -- Lines added above move the note with its code.
      api.nvim_buf_set_lines(0, 1, 1, false, { "// one", "// two" })
      -- ]v / [v go from note to note; the picker lists each as its place and its text.
      api.nvim_win_set_cursor(0, { 7, 0 })
      feed("V")
      note("rename this<CR>")
      -- The box with its border ends above the noted line.
      assert_true(opened.bottom < opened.first, "the note box is not over the noted line: " .. vim.inspect(opened))
      -- A window that lost its winbar and was not drawn since: Neovim still has it a row lower, which
      -- is where a box placed relative to the window would go. A file window gets its looks back like
      -- this as a file is shown in it.
      vim.wo.winbar = "bar"
      vim.cmd.redraw()
      vim.wo.winbar = ""
      note("dropped<Esc><Esc>")
      assert_true(opened.bottom < opened.first, "the note box is over the noted line of a window not drawn since it lost its winbar: " .. vim.inspect(opened))
      -- A file in a floating window with a border, as in a panel's editor tile.
      local float = api.nvim_open_win(0, true, { relative = "editor", row = 3, col = 4, width = 70, height = 14, border = "single" })
      api.nvim_win_set_cursor(float, { 7, 0 })
      note("dropped<Esc><Esc>")
      assert_true(opened.bottom < opened.first, "the note box is over the noted line of a floating window: " .. vim.inspect(opened))
      assert_true(opened.bottom == opened.first - 1, "the note box is not next to the noted line of a floating window: " .. vim.inspect(opened))
      -- The window moves under the open box, as a panel is laid out again: the box goes with it
      -- when its text changes. Typed, then left in normal mode: the box is still open.
      api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>vcmoved", true, false, true), "mx", false)
      local moved = api.nvim_get_current_win()
      local before = api.nvim_win_get_config(moved)
      assert_true(moved ~= float and before.relative == "editor", "no note box in the floating window")
      api.nvim_win_set_config(float, { relative = "editor", row = 5, col = 9 })
      api.nvim_feedkeys(api.nvim_replace_termcodes("a!", true, false, true), "mx", false)
      wait_until("the note box to follow its window", function()
        local config = api.nvim_win_get_config(moved)
        return config.row == before.row + 2 and config.col == before.col + 5
      end, 2000)
      feed("<Esc>")
      vim.wait(1000, function() return not api.nvim_win_is_valid(moved) end)
      assert_true(not api.nvim_win_is_valid(moved) and api.nvim_get_current_win() == float, "the moved note box stayed open")
      api.nvim_win_close(float, true)
      assert_true(notes.count() == 2, "a dropped note was kept")
      -- Only Enter keeps a note: any other way out of the box drops it.
      api.nvim_win_set_cursor(0, { 1, 0 })
      for _, way in ipairs({ { "<Esc><Esc>", "Esc in normal mode" }, { "<Esc>:q<CR>", ":q" }, { "<Esc><C-w>p", "another window" } }) do
        note("dropped" .. way[1])
        vim.wait(100, function() return notes.count() ~= 2 end)
        assert_true(notes.count() == 2, way[2] .. " out of the note box kept a note")
      end
      -- A note on two lines is edited and deleted whole, from either of its lines.
      local function texts() return vim.tbl_map(function(entry) return entry.text end, notes.entries()) end
      feed("Vj")
      note("two lines<CR>")
      api.nvim_win_set_cursor(0, { 2, 0 })
      note(" edited<CR>", "<leader>ve")
      assert_true(notes.count() == 3 and vim.tbl_contains(texts(), "two lines edited"),
        "<leader>ve on the note's second line did not edit it: " .. vim.inspect(texts()))
      local marks_now = api.nvim_buf_get_extmarks(0, api.nvim_create_namespace("LuanphanReviewNotes"), { 0, 0 }, { 1, 0 }, { details = true })
      assert_true(#marks_now == 1 and marks_now[1][4].end_row == 1
        and marks_now[1][4].virt_lines[1][1][1]:find("two lines edited", 1, true) ~= nil,
        "the edited note is not shown over its two lines: " .. vim.inspect(marks_now))
      note(" dropped<Esc><Esc>", "<leader>ve")
      assert_true(vim.tbl_contains(texts(), "two lines edited"), "a dropped edit changed the note: " .. vim.inspect(texts()))
      invoke_map("<leader>vd", "n")
      assert_true(notes.count() == 2 and not vim.tbl_contains(texts(), "two lines edited"),
        "<leader>vd on the note's second line did not delete it: " .. vim.inspect(texts()))
      -- Saved with no text left, an edited note goes.
      note("short lived<CR>")
      note("<Esc>ggdG<CR>", "<leader>ve")
      assert_true(notes.count() == 2, "a note edited to nothing stayed: " .. vim.inspect(texts()))
      api.nvim_win_set_cursor(0, { 1, 0 })
      feed("]v")
      assert_true(api.nvim_win_get_cursor(0)[1] == 5, "]v went to line " .. api.nvim_win_get_cursor(0)[1])
      feed("]v")
      assert_true(api.nvim_win_get_cursor(0)[1] == 7, "]v again went to line " .. api.nvim_win_get_cursor(0)[1])
      feed("]v")
      assert_true(api.nvim_win_get_cursor(0)[1] == 5, "]v did not wrap around")
      feed("[v")
      assert_true(api.nvim_win_get_cursor(0)[1] == 7, "[v did not wrap back")
      local rows = notes.entries()
      assert_true(#rows == 2 and rows[1].place:find("example-review.go:5-6", 1, true) and rows[1].text == "rename this",
        "picker rows: " .. vim.inspect(rows))
      invoke_map("<leader>vl", "n")
      wait_until("note picker", function() return vim.bo.filetype == "TelescopePrompt" end, 3000)
      local picker = require("telescope.actions.state").get_current_picker(api.nvim_get_current_buf())
      wait_until("note picker rows", function() return picker.manager and picker.manager:num_results() == 2 end, 3000)
      require("telescope.actions").close(api.nvim_get_current_buf())
      -- The picker's prompt was in insert mode as the test closed it: the next key settles that.
      feed("<Esc>")
      notes.delete_at_cursor()
      local sent
      assert_true(notes.send(function(text) sent = text end), "send failed")
      assert_true(sent and sent:find("example-review.go:5-6 — rename this", 1, true) ~= nil,
        "message: " .. tostring(sent))
      assert_true(sent:find("   > func a() {}", 1, true) and sent:find("   > func b() {}", 1, true),
        "the message does not quote the noted lines: " .. sent)
      assert_true(notes.count() == 0, "sending did not clear the notes")
      -- A note of several lines: Shift+Enter starts the next one, a long line wraps, and the box
      -- grows to show all of it.
      api.nvim_win_set_cursor(0, { 7, 0 })
      local long = vim.trim(string.rep("word ", 40))
      local line_row = vim.fn.screenpos(api.nvim_get_current_win(), 7, 1).row
      -- Typed, then left in normal mode: the box is still open to measure; Enter there keeps it.
      api.nvim_feedkeys(api.nvim_replace_termcodes("<leader>vcfirst line<S-CR>second line<S-CR>" .. long, true, false, true), "mx", false)
      local box = api.nvim_get_current_win()
      assert_true(api.nvim_win_get_config(box).relative == "editor", "no note box for the long note")
      assert_true(#api.nvim_buf_get_lines(0, 0, -1, false) == 3, "Shift+Enter did not start new lines in the note")
      vim.wait(1000, function() return api.nvim_win_get_height(box) >= 5 end)
      local box_top, box_height = vim.fn.win_screenpos(box)[1], api.nvim_win_get_height(box)
      assert_true(vim.wo[box].wrap and box_height >= 5, "the note box did not grow to its 3 lines, wrapped: height " .. box_height)
      -- Too tall for the 4 rows over line 7: it moved under the line, where all of it fits.
      assert_true(box_top > line_row, "the grown note box is not under the noted line")
      feed("<CR>")
      vim.wait(1000, function() return notes.count() == 1 end)
      assert_true(notes.count() == 1 and notes.list()[1].note.text == "first line\nsecond line\n" .. long,
        "the note lost its lines: " .. vim.inspect(notes.list()[1] and notes.list()[1].note.text))
      local shown = api.nvim_buf_get_extmarks(0, api.nvim_create_namespace("LuanphanReviewNotes"), 0, -1, { details = true })
      assert_true(#shown == 1 and #shown[1][4].virt_lines == 3, "the note is not shown as 3 lines over its code")
      assert_true(notes.entries()[1].text == "first line ↵ second line ↵ " .. long, "the picker row is not one line")
      sent = nil
      notes.send(function(text) sent = text end)
      assert_true(sent:find("— first line\n   second line\n   word", 1, true) ~= nil, "message: " .. tostring(sent))
      -- A file side of a diff only: a scratch buffer takes no note.
      vim.cmd("enew")
      local scratch_win = api.nvim_get_current_win()
      invoke_map("<leader>vc", "n")
      assert_true(api.nvim_get_current_win() == scratch_win and notes.count() == 0, "a scratch buffer took a note")
      vim.cmd("bwipeout! " .. vim.fn.bufnr(path))
    end)
  end, debug.traceback)
  notes.clear()
  assert_true(ok, tostring(err))
end

local function test_workspace_changes_count_only_when_a_diff_opens()
  local changes = require("luanphan.workspace_changes")
  local workspace = temp_root .. "/example-changes-workspace"
  local repo_a, repo_b = workspace .. "/repo-a", workspace .. "/group/repo-b"
  make_repo(repo_a, { ["a.txt"] = { "1", "2", "3" } })
  make_repo(repo_b, { ["b.txt"] = { "x" } })
  -- Uncommitted: repo-a loses a line (-1) and gains a new file (+2); repo-b changes one (+1 -1).
  write(repo_a .. "/a.txt", { "1", "2" })
  write(repo_a .. "/new.txt", { "n1", "n2" })
  write(repo_b .. "/b.txt", { "y" })
  local cwd, system, spawns = vim.fn.getcwd(), vim.system, 0
  vim.system = function(...) spawns = spawns + 1; return system(...) end
  local ok, err = pcall(function()
    -- The sidebar asking for a note runs nothing and shows nothing before a diff.
    local redrawn = false
    assert_true(changes.note(workspace, function() redrawn = true end) == nil, "a note before any diff")
    assert_true(spawns == 0, "asking for a note ran " .. spawns .. " processes")
    vim.cmd("cd " .. vim.fn.fnameescape(workspace))
    invoke_map("<leader>gd", "n")
    wait_until("workspace count after <leader>gd", function() return changes.get(workspace) ~= nil end, 10000)
    local total = changes.get(workspace)
    assert_true(total.additions == 3 and total.deletions == 2, "workspace changes: " .. vim.inspect(total))
    assert_true(redrawn, "the sidebar heading was not redrawn")
    local note = changes.note(workspace)
    assert_true(note and note[1][1] == "+3" and note[2][1] == " −2", "sidebar note: " .. vim.inspect(note))
  end)
  vim.system = system
  for _ = 1, 20 do
    if not pcall(require, "diffview.lib") or not require("diffview.lib").get_current_view() then break end
    pcall(vim.cmd, "DiffviewClose")
    vim.wait(50)
  end
  vim.cmd("cd " .. vim.fn.fnameescape(cwd))
  assert_true(ok, tostring(err))
end

local function test_review_notes_preserved_on_failed_delivery()
  local notes = require("luanphan.review_notes")
  notes.clear()
  local path = temp_root .. "/example-failed-send.go"
  write(path, { "package main", "", "func target() {}" })
  local real_main = package.loaded["luanphan.agents.main"]
  local ok, err = xpcall(function()
    in_tab(function()
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      api.nvim_win_set_cursor(0, { 3, 0 })
      notes.add(3, 3, "check edge case")
      assert_true(notes.count() == 1, "note was not added")

      -- Synchronous failure from sender preserves notes.
      assert_true(notes.send(function() return false end) == false, "failing custom sender returned success")
      assert_true(notes.count() == 1 and notes.message() ~= nil, "notes were cleared on sync sender failure")

      -- Default path: agents.main.send_text returning false preserves notes.
      package.loaded["luanphan.agents.main"] = {
        send_text = function(_, _, on_done)
          if on_done then on_done(false) end
          return false
        end,
      }
      assert_true(notes.send() == false, "failing agents.main.send_text returned success")
      assert_true(notes.count() == 1, "notes were cleared when agents.main.send_text returned false")

      -- Async delivery failure via on_done(false) preserves notes.
      local pending_cb
      package.loaded["luanphan.agents.main"] = {
        send_text = function(_, _, on_done)
          pending_cb = on_done
          return nil
        end,
      }
      notes.send()
      assert_true(notes.count() == 1, "notes were cleared before async delivery completed")
      pending_cb(false)
      assert_true(notes.count() == 1, "notes were cleared after async delivery failed")

      -- Async delivery success via on_done(true) clears notes.
      notes.send()
      pending_cb(true)
      assert_true(notes.count() == 0, "notes were not cleared after async delivery succeeded")
    end)
  end, debug.traceback)
  package.loaded["luanphan.agents.main"] = real_main
  notes.clear()
  assert_true(ok, tostring(err))
end

return {
  test_builtin_multicursor_keys = test_builtin_multicursor_keys,
  test_image_files_show_in_their_window = test_image_files_show_in_their_window,
  test_review_notes_follow_edits_and_become_a_message = test_review_notes_follow_edits_and_become_a_message,
  test_review_notes_preserved_on_failed_delivery = test_review_notes_preserved_on_failed_delivery,
  test_workspace_changes_count_only_when_a_diff_opens = test_workspace_changes_count_only_when_a_diff_opens,
}
