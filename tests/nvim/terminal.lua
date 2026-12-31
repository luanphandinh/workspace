-- Terminal smoke tests, loaded by tests/nvim-smoke-test.lua with the shared helpers.
local H = ...
local uv = H.uv
local agent_socket = H.agent_socket
local temp_root = H.temp_root
local assert_true = H.assert_true
local rendered_winbar = H.rendered_winbar
local realpath = H.realpath
local write = H.write
local child_nvim_luafile_command = H.child_nvim_luafile_command
local wait_until = H.wait_until
local visible_toggleterm_window_count = H.visible_toggleterm_window_count
local close_toggleterm_terminals = H.close_toggleterm_terminals
local invoke_map = H.invoke_map
local worktree_test_api = H.worktree_test_api

local function test_tmux_floating_terminal()
  if vim.fn.executable("tmux") == 0 then return end
  local root = H.short_temp("nvim-tmux")
  local script, socket = root .. "/test.lua", root .. "/socket"
  write(root .. "/tmux.conf", {
    "set -g default-shell /bin/sh", "set -g default-command 'exec /bin/sh'",
    "set -g focus-events on", "set -g window-size latest", "set -g renumber-windows on",
  })
  -- The fixtures put the terminal back as they found it when they end: a shell without line
  -- editing (dash, /bin/sh on Linux) reads a raw terminal's Enter as no end of line.
  write(root .. "/redraw.py", {
    "import atexit, os, subprocess, termios, tty",
    "atexit.register(termios.tcsetattr, 0, termios.TCSADRAIN, termios.tcgetattr(0))",
    "tty.setraw(0)",
    [[os.write(1, b"\033[38;2;255;80;20mBEFORE_CLEAR\033[0m plain\r\n" + b"OLD_OUTPUT\r\n" * 10)]],
    [[if os.read(0, 1) == b"\x0c":]],
    -- The pane's width as tmux has it: tmux gives the pty a new size a moment after the pane.
    [[    width = int(subprocess.check_output(["tmux", "display-message", "-p", "-t", os.environ["TMUX_PANE"], "#{pane_width}"]))]],
    [[    os.write(1, b"\033[H\033[2J\033[38;2;255;80;20mAFTER_CLEAR\033[0m plain")]],
    [[    os.write(1, f"\033[7;{width - 14}HCURSOR_TEST_ROW\033[H".encode())]],
    [[if os.read(0, 1) == b"x":]],
    [[    os.write(1, f"\033[7;{width}H".encode())]],
    "os.read(0, 1)",
  })
  write(root .. "/prompt.py", {
    "import atexit, os, termios, tty",
    "atexit.register(termios.tcsetattr, 0, termios.TCSADRAIN, termios.tcgetattr(0))",
    "tty.setraw(0)",
    [[os.write(1, b"HISTORY_PROMPT\r\n> \r\n" * 90 + b"\033[H\033[2JLIVE_PROMPT\r\n> ")]],
    "os.read(0, 1)",
  })
  write(root .. "/focus.py", {
    "import atexit, os, termios, tty",
    "atexit.register(termios.tcsetattr, 0, termios.TCSADRAIN, termios.tcgetattr(0))",
    "tty.setraw(0)",
    [[os.write(1, b"HISTORY_FOCUS\r\n" * 90 + b"\033[H\033[2JFOCUS_PROMPT\r\n> ")]],
    [[if os.read(0, 1) == b"e":]],
    [[    os.write(1, b"\033[?1004hFOCUS_ENABLED")]],
    [[while True:]],
    [[    key = os.read(0, 1)]],
    [[    if key == b"\033" and os.read(0, 1) == b"[":]],
    [[        report = os.read(0, 1)]],
    [[        if report in (b"I", b"O"):]],
    [[            os.write(1, b"\033[999;1H\r\nUNEXPECTED_FOCUS")]],
    [[    elif key == b"x":]],
    [[        os.write(1, b"USER_INPUT")]],
  })
  local setup = {
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_floating_tmux_socket = root .. '/socket'",
    "vim.g.luanphan_floating_tmux_config = root .. '/tmux.conf'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.o.columns, vim.o.lines = 160, 48",
  }
  local function run_child(body)
    write(script, vim.list_extend(vim.list_slice(setup), vim.split(body, "\n", { plain = true })))
    local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
    assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  end
  local ok, err = xpcall(function()
    run_child([=[
local api = vim.api
local panel = require("luanphan.view_container.floating")
local function tmux(...)
  local argv = vim.list_extend({ "tmux", "-S", vim.g.luanphan_floating_tmux_socket }, { ... })
  local result = vim.system(argv, { text = true }):wait(2000)
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
local function active() return vim.b.luanphan_tmux_pane end
local function pane_window(id)
  return vim.iter(api.nvim_list_wins()):find(function(win)
    return vim.b[api.nvim_win_get_buf(win)].luanphan_tmux_pane == id
  end)
end
-- Without the title: it follows the program that runs in the pane.
local function config(id)
  local now = api.nvim_win_get_config(assert(pane_window(id)))
  now.title, now.title_pos = nil, nil
  return now
end
local function same_grid(id)
  local cfg = config(id)
  return tmux("display-message", "-p", "-t", id, "#{pane_width}x#{pane_height}")
    == ("%dx%d"):format(cfg.width, cfg.height)
end
local function wait(predicate, label)
  assert(vim.wait(4000, predicate), "timeout " .. label)
end
local function key(keys)
  api.nvim_feedkeys(vim.keycode(keys:gsub("<leader>", vim.g.mapleader)), "xt", false)
end
local source_win = api.nvim_get_current_win()
vim.wo[source_win].list, vim.wo[source_win].spell, vim.wo[source_win].wrap = true, true, true
vim.wo[source_win].foldmethod, vim.wo[source_win].signcolumn, vim.wo[source_win].scrolloff = "marker", "yes", 8
key("<leader>t")
wait(function() return active() and vim.bo.buftype == "terminal" end, "create and attach")
local first = active()
local first_win = pane_window(first)
local terminal = require("luanphan.view_container.terminal")
assert(terminal.send(api.nvim_win_get_buf(first_win), "printf 'SHARED_%s\\n' INPUT\r"), "shared terminal input rejected a tmux pane")
wait(function() return tmux("capture-pane", "-p", "-t", first):find("SHARED_INPUT", 1, true) end, "shared input reached tmux")
assert(not vim.wo[first_win].list and not vim.wo[first_win].spell and not vim.wo[first_win].wrap
  and vim.wo[first_win].foldmethod == "manual" and vim.wo[first_win].signcolumn == "no"
  and vim.wo[first_win].scrolloff == 0, "floating terminal inherited editor window options")
assert(vim.bo[api.nvim_win_get_buf(first_win)].syntax == "" and vim.b.matchparen_timeout == 0,
  "floating terminal inherited syntax or matchparen")
assert(vim.wo[source_win].foldmethod == "marker" and vim.wo[source_win].scrolloff == 8,
  "terminal setup changed the source editor options")
require("luanphan.global_settings").open_editor()
local settings_buf = api.nvim_get_current_buf()
local settings_lines = api.nvim_buf_get_lines(settings_buf, 0, -1, false)
local floating_section = vim.fn.index(settings_lines, "[terminal.float.layout]") + 1
for index = floating_section + 1, #settings_lines do
  if settings_lines[index]:match("^%[") then break end
  settings_lines[index] = settings_lines[index]:gsub("^total_width = 100$", "total_width = 80")
end
api.nvim_buf_set_lines(settings_buf, 0, -1, false, settings_lines)
key("q")
wait(function()
  local cfg = config(first)
  return cfg.col == 48 and cfg.width + 2 == 96
    and tmux("display-message", "-p", "-t", first, "#{pane_width}x#{pane_height}") ==
      ("%dx%d"):format(cfg.width, cfg.height)
end, "saving floating terminal width resized the tmux grid")
local full = config(first)
assert(vim.deep_equal(full.border[1], { "┏", "DiagnosticOk" }), "single pane lacks the view mode border")
local bar_win = vim.w[pane_window(first)].luanphan_window_bar
local sidebar = api.nvim_win_get_config(bar_win)
assert(sidebar.col == 16 and sidebar.width + 2 == 32, "tmux sidebar did not resize and center with the terminal")
-- A shell's command marks show in the sidebar: a spinner while it runs, a cross when it failed.
local status_ns = api.nvim_create_namespace("LuanphanWindowBarStatus")
local function status_icon()
  local buf = api.nvim_win_get_buf(pane_window(first))
  local mark = api.nvim_buf_get_extmark_by_id(api.nvim_win_get_buf(bar_win), status_ns, buf, { details = true })
  return mark[3] and mark[3].virt_text[1][1]
end
assert(status_icon() == nil, "a shell that ran no marked command has a status")
assert(terminal.send(api.nvim_win_get_buf(first_win), "printf '\\033]133;C\\007'; sleep 2; printf '\\033]133;D;2\\007'\r"))
local frame
wait(function()
  frame = status_icon()
  return frame and vim.fn.char2nr(frame) >= 0x2800 and vim.fn.char2nr(frame) <= 0x28ff
end, "a running command's spinner in the tmux sidebar")
wait(function()
  local next_frame = status_icon()
  return next_frame and next_frame ~= frame and vim.fn.char2nr(next_frame) >= 0x2800 and vim.fn.char2nr(next_frame) <= 0x28ff
end, "the spinner in the tmux sidebar turning")
wait(function() return status_icon() == "✗" end, "a failed command's cross in the tmux sidebar")
assert(terminal.send(api.nvim_win_get_buf(first_win), "printf '\\033]133;C\\007\\033]133;D;0\\007'\r"))
wait(function() return status_icon() == "✓" end, "a finished command's checkmark in the tmux sidebar")
local shell_pid = tmux("display-message", "-p", "-t", first, "#{pane_pid}")
local first_buf = api.nvim_get_current_buf()
local single_input_border
vim.defer_fn(function()
  if api.nvim_get_mode().mode == "t" then single_input_border = config(first).border[1] end
  api.nvim_input("printf 'RESULT_%s\\n' PROBE_TEXT<CR><Esc>")
end, 20)
api.nvim_feedkeys("i", "xt!", false)
assert(vim.deep_equal(single_input_border, { "┏", "LuanphanTileInputBorder" }), "single pane lacks the input mode border")
assert(vim.deep_equal(config(first), full), "single pane did not return to the view mode border")
wait(function()
  return table.concat(api.nvim_buf_get_lines(first_buf, 0, -1, false), "\n"):find("RESULT_PROBE_TEXT", 1, true)
end, "terminal input and output")
tmux("send-keys", "-l", "-t", first, "cd /tmp")
tmux("send-keys", "-t", first, "Enter")
wait(function()
  return tmux("display-message", "-p", "-t", first, "#{pane_current_path}") == vim.uv.fs_realpath("/tmp")
end, "update the first shell working directory")
key("<leader>np")
wait(function() return active() and active() ~= first end, "new terminal tile")
local second = active()
assert(tmux("display-message", "-p", "-t", second, "#{pane_current_path}") == vim.uv.fs_realpath("/tmp"),
  "new tile did not inherit the source shell's working directory")
assert(vim.b[api.nvim_win_get_buf(pane_window(first))].luanphan_terminal_reference_cwd == vim.uv.fs_realpath("/tmp"),
  "a terminal cwd change did not update relative references")
assert(tmux("display-message", "-p", "-t", first, "#{window_id}")
  ~= tmux("display-message", "-p", "-t", second, "#{window_id}"), "tiles share a tmux window")
wait(function() return same_grid(first) and same_grid(second) end, "exact PTY sizes for two tiles")
local left, right = config(first), config(second)
assert(type(left.border) == "table" and type(right.border) == "table", "split panes lack their Neovim borders")
assert(left.col == full.col and left.col + left.width + 2 == right.col
  and right.col + right.width == full.col + full.width and left.height == full.height,
  "split panes did not fill the Neovim tile area")
assert(vim.deep_equal(right.border[1], { "┏", "DiagnosticOk" }) and left.border[1] == "┌",
  "view mode should show a heavy green border only on the focused tile")
-- Dragging the line between the two tiles with the mouse moves it, and the tmux panes follow.
-- The line is both borders: the right tile's left one, then the left tile's right one.
local function drag_line(from_col, to_col)
  for index, step in ipairs({ { "press", from_col }, { "drag", to_col }, { "release", to_col } }) do
    vim.defer_fn(function() api.nvim_input_mouse("left", step[1], "", 0, left.row + 5, step[2]) end, 40 * index)
  end
  vim.defer_fn(function() api.nvim_input("<Esc>") end, 160)
  api.nvim_feedkeys("i", "xt!", false)
end
drag_line(right.col, right.col - 10)
wait(function()
  local narrow, wide = config(first), config(second)
  return narrow.width == left.width - 10 and wide.col == right.col - 10 and wide.width == right.width + 10
    and same_grid(first) and same_grid(second)
end, "dragging the line between two tiles resized them")
assert(active() == second, "dragging the line between two tiles moved the focus")
drag_line(right.col - 11, right.col - 1)
wait(function()
  return vim.deep_equal(config(first), left) and vim.deep_equal(config(second), right)
    and same_grid(first) and same_grid(second)
end, "dragging the line back gave the tiles their sizes back")
drag_line(right.col, right.col - 10)
wait(function() return config(second).col == right.col - 10 end, "dragging the line a second time")
key("-=")
wait(function()
  return vim.deep_equal(config(first), left) and vim.deep_equal(config(second), right)
    and same_grid(first) and same_grid(second)
end, "the key for equal tiles split them evenly again")
-- The right tile is focused: -> still gives the left one the larger share.
for _, shift in ipairs({ { "->", 0.7 }, { "-<lt>", 0.3 } }) do
  key(shift[1])
  local total = left.width + right.width + 4
  wait(function()
    return config(first).width + 2 == math.floor(total * shift[2] + 0.5)
      and config(first).width + config(second).width + 4 == total and same_grid(first) and same_grid(second)
  end, shift[1] .. " gave the left tile its share")
  assert(active() == second, shift[1] .. " moved the focus")
end
key("-=")
wait(function()
  return vim.deep_equal(config(first), left) and vim.deep_equal(config(second), right)
    and same_grid(first) and same_grid(second)
end, "the key for equal tiles undid the shifts")
local pane = require("luanphan.view_container.tmux.pane").for_buffer(api.nvim_get_current_buf())
local client = pane.client
vim.wait(50, function() return false end)
wait(function() return not client.pending and #client.queue == 0 end, "finish opening both tiles")
local request, scans = client.request, 0
client.request = function(self, args, ...)
  if args[1] == "list-panes" then scans = scans + 1 end
  return request(self, args, ...)
end
key("<C-h>")
wait(function() return active() == first and tmux("display-message", "-p", "#{pane_id}") == first end,
  "focus and select the visible left tmux tile")
key("<C-l>")
wait(function() return active() == second and tmux("display-message", "-p", "#{pane_id}") == second end,
  "focus and select the visible right tmux tile")
vim.wait(50, function() return false end)
client.request = request
assert(scans == 0, "focus between visible tmux tiles requested a pane listing")
key("<leader>e")
assert(api.nvim_get_current_win() == bar_win, "could not focus the tmux sidebar")
api.nvim_win_set_cursor(bar_win, { 1, 0 })
key("<leader>e")
assert(active() == second and api.nvim_win_get_cursor(bar_win)[1] == 3,
  "leaving the tmux sidebar did not restore the row for the focused pane")
local editing_border
vim.defer_fn(function()
  if api.nvim_get_mode().mode == "t" then editing_border = config(second).border end
  api.nvim_input("<Esc>")
end, 20)
api.nvim_feedkeys("i", "xt!", false)
assert(editing_border and vim.deep_equal(editing_border[1], { "┏", "LuanphanTileInputBorder" }),
  "focused tile did not switch to orange in terminal input mode")
assert(vim.deep_equal(config(second), right), "leaving terminal input did not restore the view mode border and layout")

local function screen_position(label, offset)
  vim.cmd.redraw({ bang = true })
  local cfg = config(second)
  local x = cfg.col + 2 + (offset or 0)
  for y = cfg.row + 2, cfg.row + cfg.height + 1 do
    local text = {}
    for col = x, x + #label - 1 do text[#text + 1] = vim.fn.screenstring(y, col) end
    if table.concat(text) == label then return y, x end
  end
end
tmux("send-keys", "-l", "-t", second, "python3 " .. vim.fn.shellescape(root .. "/redraw.py"))
tmux("send-keys", "-t", second, "Enter")
wait(function() return screen_position("BEFORE_CLEAR") end, "colored text on the tile")
vim.defer_fn(function() api.nvim_input("<C-l><Esc>") end, 20)
api.nvim_feedkeys("i", "xt!", false)
wait(function() return screen_position("AFTER_CLEAR") and not screen_position("OLD_OUTPUT") end,
  "Ctrl+l should show the cleared screen without a second input")
local row, col = screen_position("AFTER_CLEAR")
assert(vim.fn.screenattr(row, col) ~= vim.fn.screenattr(row, col + #"AFTER_CLEAR "),
  "the streamed tmux redraw lost terminal RGB colors")

local cursor_matches, observed
local started = vim.uv.now()
local timer = assert(vim.uv.new_timer())
vim.defer_fn(function() api.nvim_input("x") end, 20)
timer:start(50, 20, vim.schedule_wrap(function()
  if vim.uv.now() - started < 3000 and api.nvim_get_mode().mode ~= "t" then return end
  local pos = api.nvim_win_get_cursor(0)
  observed = { pos[1] - vim.fn.line("w0"), pos[2] }
  cursor_matches = observed[1] == 6 and observed[2] == right.width - 1
    and screen_position("CURSOR_TEST_ROW", right.width - #"CURSOR_TEST_ROW") ~= nil
  if cursor_matches or vim.uv.now() - started >= 3000 then
    timer:stop()
    api.nvim_input("<Esc>")
  end
end))
api.nvim_feedkeys("i", "xt!", false)
timer:close()
assert(cursor_matches, "the caret did not follow a cursor-only tmux redraw: " .. vim.inspect(observed))

key("<leader>np")
wait(function() return active() and active() ~= first and active() ~= second end, "third terminal tile")
local bottom = active()
wait(function() return same_grid(bottom) end, "exact PTY size for the small tile")
local bottom_buf = api.nvim_get_current_buf()
local function bottom_lines()
  return api.nvim_buf_get_lines(bottom_buf, 0, -1, false)
end
for first_row = 1, 81, 80 do
  local last_row = first_row + 79
  local command = ("i=%d; while [ $i -le %d ]; do printf 'SCROLL_%%03d\\n' $i; i=$((i+1)); done")
    :format(first_row, last_row)
  tmux("send-keys", "-l", "-t", bottom, command)
  tmux("send-keys", "-t", bottom, "Enter")
  local marker = ("SCROLL_%03d"):format(last_row)
  wait(function()
    return vim.iter(bottom_lines()):any(function(line) return vim.trim(line) == marker end)
  end, "scrollback burst reached the small tile")
end
local next_row = 1
for _, line in ipairs(bottom_lines()) do
  local row = tonumber(line:match("^SCROLL_(%d+)%s*$"))
  if row then
    assert(row == next_row, ("small tile scrollback skipped row %d and resumed at row %d"):format(next_row, row))
    next_row = next_row + 1
  end
end
assert(next_row == 161, "small tile scrollback lost output")
tmux("resize-window", "-t", second, "-x", "100", "-y", "30")
wait(function() return same_grid(second) end, "restore the tile grid after a native resize")
local main, upper, lower = config(first), config(second), config(bottom)
assert(main.row == upper.row and main.col < upper.col and upper.col == lower.col
  and upper.row + upper.height + 2 == lower.row and lower.row + lower.height + 2 == main.row + main.height + 2,
  "Neovim lost its left/top-right/bottom-right tile layout after an external tmux layout change")
tmux("send-keys", "-l", "-t", first, "printf 'LIVE_%s\\n' MATCHING_TILE")
tmux("send-keys", "-t", first, "Enter")
wait(function()
  local win = pane_window(first)
  return win and table.concat(api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, -1, false), "\n")
    :find("LIVE_MATCHING_TILE", 1, true)
end, "the matching tmux grid still streams into the Neovim tile")
local lower_win = pane_window(bottom)
for _, move in ipairs({ { "<C-S-k>", upper.row }, { "<C-S-j>", lower.row } }) do
  key(move[1])
  wait(function() return config(bottom).row == move[2] end, "move the tmux pane vertically")
  assert(active() == bottom and api.nvim_get_current_win() == lower_win
    and tmux("display-message", "-p", "-t", bottom, "#{pane_active}") == "1",
    "moving vertically left focus in the original tile slot")
end
key(":q<CR>")
wait(function() return active() == second and not pane_window(bottom) end, "quit focuses the neighboring tile")
assert(not vim.tbl_contains(vim.split(tmux("list-panes", "-a", "-F", "#{pane_id}"), "\n"), bottom),
  ":q left the selected tmux process running")
assert(tmux("display-message", "-p", "-t", first, "#{pane_pid}") == shell_pid, ":q stopped another tile")
local tile = api.nvim_get_current_win()
assert(vim.w[tile].luanphan_view_anchor ~= tile, "the split did not open a separate tile")
api.nvim_win_close(tile, true)
assert(not vim.iter(api.nvim_list_wins()):any(function(win)
  return vim.b[api.nvim_win_get_buf(win)].luanphan_tmux_pane
end), "closing a tile left other panes visible")
panel.toggle()
wait(function() return active() == second end, "reattach after closing a tile")
key("<C-h>")
wait(function() return active() == first end, "select the first tile for insertion")
key("<leader>np")
wait(function() return active() and active() ~= first and active() ~= second end, "create a tile for direct quit")
local disposable = active()
for order, id in ipairs({ first, disposable, second }) do
  local metadata = tmux("display-message", "-p", "-t", id, "#{@luanphan-view-window}")
  assert(vim.json.decode(metadata).pane_order == order, "new tile order was not saved after the focused tile")
end
vim.cmd.quit()
wait(function() return active() == first and pane_window(second) and not pane_window(disposable) end,
  "direct quit reopens the remaining panes")
assert(not vim.tbl_contains(vim.split(tmux("list-panes", "-a", "-F", "#{pane_id}"), "\n"), disposable),
  "direct quit left the selected tmux process running")
key("<C-l>")
wait(function() return active() == second end, "restore focus to the second tile")
local moved_win = api.nvim_get_current_win()
local right_edge = api.nvim_win_get_config(0).col
key("<C-S-h>")
wait(function()
  return active() == second and api.nvim_win_get_config(0).col < right_edge
    and vim.json.decode(tmux("display-message", "-p", "-t", second, "#{@luanphan-view-window}")).pane_order == 1
end, "tmux pane move")
key("<C-S-l>")
wait(function() return config(second).col == right_edge end, "move the tmux pane right")
assert(active() == second and api.nvim_get_current_win() == moved_win
  and tmux("display-message", "-p", "-t", second, "#{pane_active}") == "1",
  "moving right left focus in the original tile slot")
key("<C-S-h>")
wait(function() return active() == second and config(second).col < right_edge end, "move the tmux pane left again")
key("<C-l>")
wait(function() return active() == first end, "tile navigation")
key("<leader>ntp")
wait(function() return active() and active() ~= first and active() ~= second end, "native window")
local third = active()
-- The history holds windows, not panes: the second <C-o> has no older window to go to.
vim.fn.writefile(vim.tbl_map(function(line) return (line:gsub("^jump_history = false$", "jump_history = true")) end,
  vim.fn.readfile(vim.g.luanphan_global_settings_path)), vim.g.luanphan_global_settings_path)
for _, jump in ipairs({ { "<C-o>", first }, { "<C-o>", first }, { "<C-i>", third } }) do
  vim.fn.maparg(jump[1], "n", false, true).callback()
  wait(function() return active() == jump[2] end, "tmux pane jump history")
end
-- The row of tabs: the session's windows. gt goes through them, and comes back to the pane it left.
local function tab_row()
  for _, win in ipairs(api.nvim_list_wins()) do
    if vim.bo[api.nvim_win_get_buf(win)].filetype == "tab-row" then return (dofile(vim.env.SMOKE_TAB_ROW)(win)) end
  end
  return ""
end
assert(tab_row():find("^ 1 .*%[2 "), "the row of tabs does not show two windows: " .. tab_row())
for _, move in ipairs({ { "<Tab>", first }, { "<S-Tab>", third }, { "<D-S-l>", first }, { "<D-S-h>", third }, { "gt", first }, { "2gt", third }, { "gT", first }, { "g2", third }, { "g1", first } }) do
  key(move[1])
  wait(function() return active() == move[2] end, move[1] .. " between the tabs")
end
assert(pane_window(second), "a tab came back without its other pane")
key("<C-h>")
wait(function() return active() == second end, "tile navigation within the tab")
key("<C-l>")
wait(function() return active() == first end, "tile navigation back")
key("2gt")
wait(function() return active() == third end, "the second tab")
local prompt, rename
local input = vim.ui.input
vim.ui.input = function(opts, callback) prompt, rename = opts, callback end
key("<leader>nr")
vim.ui.input = input
-- Nobody named this tab yet: it goes by the program in its pane.
assert(prompt and prompt.default == tmux("display-message", "-p", "-t", third, "#{pane_current_command}"),
  "rename prompt did not use the selected tab's program: " .. vim.inspect(prompt))
local new_name = "-Example 100% #{window_id}"
rename(new_name)
wait(function() return tab_row():find("[2 -Example 100% #{window", 1, true) end, "renamed window in the row of tabs")
assert(tmux("display-message", "-p", "-t", third, "#{window_name}") == new_name, "tmux did not store the literal name")
assert(active() == third, "rename moved the focus")
key("<leader>n<lt>")
wait(function() return tab_row():find("^%[1 %-Example") end, "the tab moved left")
key("<leader>n>")
wait(function() return tab_row():find("%[2 %-Example") end, "the tab moved back")
assert(active() == third, "moving a tab moved the focus")
local session_a = tmux("new-session", "-d", "-s", "example-a", "-P", "-F", "#{pane_id}")
local session_b = tmux("new-session", "-d", "-s", "example-b", "-P", "-F", "#{pane_id}")
local function session_sidebar(id)
  local win = pane_window(id)
  return win and vim.w[vim.w[win].luanphan_view_anchor or win].luanphan_window_bar == api.nvim_get_current_win()
end
key("<leader>e")
-- The sidebar lists every session with its panes, and each stays connected.
local function session_rows()
  return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end
wait(function() return session_rows():find("%[2%] example%-a") and session_rows():find("%[3%] example%-b") end,
  "the other sessions in the sidebar")
-- Three sessions: the first one's tab with two panes and its tab with one, then a line for each other pane.
wait(function() return #vim.split(session_rows(), "\n") == 9 end, "the panes of every session: " .. session_rows())
local function connections()
  return vim.split(tmux("list-clients", "-F", "#{session_name}"), "\n")
end
wait(function() return #connections() == 3 end, "a connection to each session: " .. vim.inspect(connections()))
-- A command that ends in a session that was never opened shows in the sidebar.
local function session_status(id)
  local bar = vim.iter(pairs(vim.luanphan_window_bars)):find(function(item) return item:on_screen() end)
  local row = vim.iter(bar.rows):find(function(item) return item.item and item.item.id == id end)
  return row and row.item.status
end
tmux("send-keys", "-t", session_b, "printf '\\033]133;C\\007\\033]133;D;1\\007'", "Enter")
wait(function() return session_status(session_b) == "error" end, "the status of a session that is not on screen")
local first_buffer = api.nvim_win_get_buf(assert(pane_window(third)))
for _, switch in ipairs({ { "<C-S-l>", session_a }, { "<C-S-l>", session_b },
  { "<C-S-h>", session_a }, { "<C-S-h>", third } }) do
  key(switch[1])
  wait(function() return session_sidebar(switch[2]) end, "session switch kept focus in the sidebar")
end
assert(terminal.running(api.nvim_win_get_buf(assert(pane_window(third)))), "session switch lost the selected shell")
assert(api.nvim_win_get_buf(pane_window(third)) == first_buffer, "coming back to a session loaded its pane again")
-- Output that arrives while another session is on screen is there right away.
key("<C-S-l>")
wait(function() return session_sidebar(session_a) end, "the second session again")
tmux("send-keys", "-t", third, "printf 'AWAY_%s\\n' OUTPUT", "Enter")
wait(function() return table.concat(api.nvim_buf_get_lines(first_buffer, 0, -1, false), "\n"):find("AWAY_OUTPUT", 1, true) end,
  "output of a session that is not on screen")
key("<C-S-h>")
wait(function() return session_sidebar(third) end, "the first session again")
-- Split windows of another program's session keep their splits until the session is opened.
tmux("split-window", "-d", "-t", session_b)
local function split_panes() return #vim.split(tmux("list-panes", "-t", "=example-b:", "-F", "#{pane_id}"), "\n") end
wait(function() return #vim.split(session_rows(), "\n") == 10 end, "the panes of a split window")
assert(split_panes() == 2, "a session that is not open lost its split")
-- Enter on a pane of another session opens that session at the pane.
local function pane_line(id)
  local bar = vim.iter(pairs(vim.luanphan_window_bars)):find(function(item) return item:on_screen() end)
  return (vim.iter(bar.rows):enumerate():find(function(_, row) return row.item and row.item.id == id end))
end
api.nvim_win_set_cursor(0, { pane_line(session_b), 0 })
key("<CR>")
wait(function() return active() == session_b end, "the pane of another session")
wait(function() return split_panes() == 1 end, "the opened session's panes in windows of their own")
api.nvim_feedkeys(vim.keycode("<D-1>"), "xt", false)
wait(function() return active() == third end, "Cmd+1 back to the first session")
key("<leader>e")
tmux("kill-session", "-t", "=example-a")
tmux("kill-session", "-t", "=example-b")
-- <leader>nw makes a session and opens it; on its heading in the sidebar e renames it.
vim.ui.input = function(opts, callback) prompt, rename = opts, callback end
key("<leader>nw")
assert(prompt.default == vim.fs.basename(vim.fn.getcwd()), "the new session's name: " .. prompt.default)
rename("example #1")
wait(function() return active() and active() ~= third and tmux("display-message", "-p", "-t", active(), "#{session_name}") == "example #1" end,
  "the new session's shell")
local made = tmux("display-message", "-p", "-t", active(), "#{session_id}")
assert(tab_row():find("^%[1 "), "the new session does not start with one tab: " .. tab_row())
-- A name that is taken makes nothing and leaves the open session alone.
local notify, message = vim.notify, nil
vim.notify = function(text) message = text end
key("<leader>nw")
rename("example #1")
vim.notify = notify
assert(message and message:find("duplicate session", 1, true), "a taken name was accepted: " .. tostring(message))
key("<leader>e")
wait(function() return session_rows():find("[2] example #1", 1, true) end, "the new session in the sidebar")
local heading = vim.iter(vim.split(session_rows(), "\n")):enumerate():find(function(_, line) return line:find("[2] example #1", 1, true) end)
api.nvim_win_set_cursor(0, { heading, 0 })
key("e")
assert(prompt.default == "example #1", "e on a session's heading offered to rename " .. prompt.default)
rename("-Renamed 100% #{session_id}")
wait(function() return session_rows():find("[2] -Renamed 100% #{ses", 1, true) end, "the renamed session in the sidebar")
assert(tmux("display-message", "-p", "-t", made, "#{session_name}") == "-Renamed 100% #{session_id}", "tmux did not store the literal session name")
assert(api.nvim_win_get_cursor(0)[1] == heading, "the cursor left the renamed session")
key("<C-S-h>")
wait(function() return session_sidebar(third) end, "back to the first session")
tmux("kill-session", "-t", made)
-- The same key renames the tab or the pane under the cursor. Its rows: session, tab, two panes, and a
-- tab with its only pane.
assert(vim.fn.maparg("<leader>nr", "n") == "", "the sidebar has a second key to rename")
-- A row without its indent and jump number.
local function row_text(row) return (vim.trim(vim.split(session_rows(), "\n")[row]):gsub("^%-?%d+%s+", "")) end
local function rename_row(row, before, name, shown)
  api.nvim_win_set_cursor(0, { row, 0 })
  key("e")
  assert(prompt.default == before, "e on row " .. row .. " offered to rename " .. prompt.default)
  rename(name)
  wait(function() return row_text(row) == (shown or name) end, name .. " in the sidebar")
  assert(api.nvim_win_get_cursor(0)[1] == row, "the cursor left the renamed row")
end
local names = { row_text(2), row_text(3), row_text(4) }
assert(names[1] == names[2], "a tab without a name does not go by its first pane: " .. session_rows())
local both, program = row_text(5), tmux("display-message", "-p", "-t", third, "#{pane_current_command}")
assert(vim.startswith(both, "-Example 100%"), "the tab with one pane is not a line of its own: " .. session_rows())
rename_row(5, "-Example 100% #{window_id}", "logs", "logs - " .. program)
assert(tab_row():find("2 logs", 1, true) and tmux("display-message", "-p", "-t", third, "#{window_name}") == "logs",
  "e on a tab with one pane did not rename the tab: " .. tab_row())
rename_row(2, names[1], "servers")
assert(tab_row():find("1 servers", 1, true), "the row of tabs kept the old name: " .. tab_row())
rename_row(3, names[2], 'worker "#1" #{pane_id}')
assert(row_text(4) == names[3], "renaming a pane renamed its neighbor: " .. row_text(4))
-- An empty name brings the pane's own title back.
rename_row(4, names[3], "scratch")
key("e")
rename("")
wait(function() return row_text(4) == names[3] end, "the pane's own title")
vim.ui.input = input
panel.hide()
assert(tmux("display-message", "-p", "-t", first, "#{pane_pid}") == shell_pid, "detach stopped the shell")
tmux("send-keys", "-l", "-t", first, "printf 'DETACHED_%s\\n' OUTPUT")
tmux("send-keys", "-t", first, "Enter")
wait(function()
  return tmux("capture-pane", "-p", "-t", first):find("DETACHED_OUTPUT", 1, true)
end, "tmux accepted output while the panel was hidden")
tmux("send-keys", "-l", "-t", first,
  [==[printf '資料 \033]8;;https://example.com/first\033\\%s\033]8;;\033\\ and \033]8;;https://example.com/second?q=1\033\\%s\033]8;;\033\\ end\n' 'Guide' 'Guide'; seq 1 60]==])
tmux("send-keys", "-t", first, "Enter")
wait(function()
  return tmux("capture-pane", "-p", "-t", first, "-S", "-80"):find("資料 Guide and Guide end", 1, true)
end, "hyperlink fixture appeared in tmux")
-- Statuses for the next Neovim. The shown pane's failed command is kept in tmux as its marks
-- arrive. One pane runs a command no Neovim saw start. In the last, an earlier Neovim saw one
-- start, and its shell is back at its prompt (it ended with no Neovim to see how).
local function stored(id) return tmux("display-message", "-p", "-t", id, "#{@luanphan-status}") end
tmux("send-keys", "-l", "-t", third, "printf '\\033]133;C\\007\\033]133;D;3\\007'")
tmux("send-keys", "-t", third, "Enter")
wait(function() return stored(third) == "error" end, "a pane's status kept in tmux")
tmux("send-keys", "-t", second, "Enter") -- ends a fixture that still waits for a key there
tmux("send-keys", "-l", "-t", second, "sleep 300")
tmux("send-keys", "-t", second, "Enter")
wait(function() return tmux("display-message", "-p", "-t", second, "#{pane_current_command}") == "sleep" end,
  "a long command running in the second pane")
tmux("set-option", "-p", "-t", first, "@luanphan-status", "working")
vim.fn.writefile({ first, shell_pid, third, second }, root .. "/panes")
]=])
    run_child([=[
local api = vim.api
local saved = vim.fn.readfile(root .. "/panes")
local panel = require("luanphan.view_container.floating")
panel.toggle()
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane == saved[3] end), "reopen lost selected pane")
-- Statuses of all panes are back, also in the window that was not shown yet: the command that
-- still runs and the one that failed. The one that ended while no Neovim watched shows nothing.
local status_ns = api.nvim_create_namespace("LuanphanWindowBarStatus")
local function statuses()
  local shown = {}
  local marks = api.nvim_buf_get_extmarks(api.nvim_win_get_buf(vim.w.luanphan_window_bar), status_ns, 0, -1, { details = true })
  for _, mark in ipairs(marks) do
    local glyph = mark[4].virt_text[1][1]
    local code = vim.fn.char2nr(glyph)
    shown[#shown + 1] = code >= 0x2800 and code <= 0x28ff and "running" or glyph
  end
  table.sort(shown)
  return table.concat(shown, " ")
end
assert(vim.wait(4000, function() return statuses() == "running ✗" end),
  "pane statuses after a restart are '" .. statuses() .. "', not a running and a failed command")
assert(vim.b.luanphan_tmux_pane == saved[3], "the other window was shown before its statuses were read")
-- A command in a pane that was not shown yet reports how it ended.
vim.system({ "tmux", "-S", vim.g.luanphan_floating_tmux_socket, "send-keys", "-t", saved[1],
  "printf '\\033]133;C\\007\\033]133;D;0\\007'", "Enter" }):wait()
assert(vim.wait(4000, function() return statuses() == "running ✓ ✗" end),
  "a command that finished in a pane not shown yet left the statuses at '" .. statuses() .. "'")
-- Below the session: the first tab and its panes in their order, then the second tab.
vim.fn.maparg("<leader>e", "n", false, true).callback()
local named = api.nvim_buf_get_lines(0, 0, 3, false)
assert(vim.trim(named[2]) == "servers" and vim.trim(named[3]) == 'worker "#1" #{pane_id}',
  "a restart lost the names: " .. table.concat(named, "\n"))
vim.api.nvim_win_set_cursor(0, { 4, 0 })
vim.fn.maparg("o", "n", false, true).callback()
assert(vim.wait(4000, function()
  if vim.b.luanphan_tmux_pane ~= saved[1] then return false end
  local output = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  return output:find("RESULT_PROBE_TEXT", 1, true) and output:find("DETACHED_OUTPUT", 1, true)
    and output:find("資料 Guide and Guide end", 1, true)
end), "reattach lost scrollback or output produced while hidden")
local peer = assert(vim.iter(api.nvim_list_wins()):find(function(win)
  return vim.b[api.nvim_win_get_buf(win)].luanphan_tmux_pane == saved[4]
end))
assert(api.nvim_win_get_config(peer).col < api.nvim_win_get_config(0).col,
  "reattach lost the reordered tmux pane position")
assert(statuses() == "running ✓ ✗", "showing the other window changed the pane statuses to '" .. statuses() .. "'")
vim.system({ "tmux", "-S", vim.g.luanphan_floating_tmux_socket, "send-keys", "-t", saved[4], "C-c" }):wait()
local references = require("luanphan.terminal_references")
local open_url, getmousepos = references.open_url, vim.fn.getmousepos
local clicked
references.open_url = function(url) clicked = url end
for lnum, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
  if vim.trim(line) == "資料 Guide and Guide end" then
    assert(lnum <= api.nvim_buf_line_count(0) - api.nvim_win_get_height(0), "fixture is outside scrollback")
    local column = assert(line:find("Guide end", 1, true))
    vim.fn.getmousepos = function()
      return { winid = api.nvim_get_current_win(), line = lnum, column = column }
    end
    assert(vim.fn.maparg("<D-LeftMouse>", "n", false, true).callback() == "<Ignore>")
    break
  end
end
assert(vim.wait(4000, function() return clicked ~= nil end), "Cmd+click missed a restored terminal hyperlink")
assert(clicked == "https://example.com/second?q=1", "Cmd+click opened the wrong terminal hyperlink")
references.open_url, vim.fn.getmousepos = open_url, getmousepos
local result = vim.system({ "tmux", "-S", vim.g.luanphan_floating_tmux_socket,
  "display-message", "-p", "-t", saved[1], "#{pane_pid}" }, { text = true }):wait()
assert(result.code == 0 and vim.trim(result.stdout) == saved[2], "reattach replaced the shell")

local function tmux(...)
  local args = vim.list_extend({ "tmux", "-S", vim.g.luanphan_floating_tmux_socket }, { ... })
  local reply = vim.system(args, { text = true }):wait()
  assert(reply.code == 0, reply.stderr)
  return vim.trim(reply.stdout)
end
local prompt_pane = tmux("new-window", "-d", "-P", "-F", "#{pane_id}", "python3 " .. vim.fn.shellescape(root .. "/prompt.py"))
assert(vim.wait(4000, function()
  return tmux("capture-pane", "-p", "-t", prompt_pane):find("LIVE_PROMPT", 1, true)
end), "prompt fixture did not produce scrollback")
local function select_window(index, id)
  local bar = vim.iter(pairs(vim.luanphan_window_bars)):find(function(item) return item:on_screen() end)
  assert(vim.wait(4000, function()
    local group, shown = bar:current_page()
    return group and group.pages[index] and (shown == index or bar:go_to_page(index))
  end), "could not switch tmux window")
  assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane == id and vim.bo.buftype == "terminal" end),
    "switch did not focus the requested tmux pane")
end
local function live_view()
  local view = vim.fn.winsaveview()
  local line = api.nvim_buf_get_lines(0, view.topline - 1, view.topline, false)[1] or ""
  return vim.trim(line) == "LIVE_PROMPT"
end
select_window(2, saved[3])
tmux("send-keys", "-l", "-t", saved[1], "seq 1 70; printf 'HIDDEN_%s\\n' OUTPUT")
tmux("send-keys", "-t", saved[1], "Enter")
assert(vim.wait(4000, function()
  return tmux("capture-pane", "-p", "-t", saved[1]):find("HIDDEN_OUTPUT", 1, true)
end), "hidden shell did not produce output")
select_window(1, saved[1])
assert(vim.wait(4000, function()
  local view = vim.fn.winsaveview()
  local visible = api.nvim_buf_get_lines(0, view.topline - 1, vim.fn.line("w$"), false)
  return vim.tbl_contains(visible, "HIDDEN_OUTPUT")
end), "returning to a live shell did not follow hidden output")
select_window(3, prompt_pane)
assert(vim.wait(4000, live_view), "initial prompt did not show the live screen")
vim.defer_fn(function() api.nvim_input("<Esc>") end, 20)
api.nvim_feedkeys("i", "xt!", false)
select_window(2, saved[3])
select_window(3, prompt_pane)
assert(vim.wait(4000, live_view), "returning to the prompt exposed its scrollback as the live screen")

api.nvim_win_set_cursor(0, { 5, 0 })
vim.cmd("normal! zt")
local scrolled = vim.fn.winsaveview()
select_window(2, saved[3])
select_window(3, prompt_pane)
assert(vim.wait(4000, function()
  local restored = vim.fn.winsaveview()
  return restored.topline == scrolled.topline and restored.lnum == scrolled.lnum
end), "returning to a pane lost the user's scrollback view")

local prompt_command = "python3 " .. vim.fn.shellescape(root .. "/prompt.py")
local left = tmux("new-window", "-d", "-P", "-F", "#{pane_id}", prompt_command)
local right = tmux("split-window", "-h", "-P", "-F", "#{pane_id}", "-t", left, prompt_command)
local pid_left = tmux("display-message", "-p", "-t", left, "#{pane_pid}")
local pid_right = tmux("display-message", "-p", "-t", right, "#{pane_pid}")
local function pane_view(id)
  for _, win in ipairs(api.nvim_list_wins()) do
    local buf = api.nvim_win_get_buf(win)
    if vim.b[buf].luanphan_tmux_pane == id then
      local view = api.nvim_win_call(win, vim.fn.winsaveview)
      return { view.topline, view.lnum, view.col, lines = api.nvim_buf_get_lines(buf, 0, -1, false) }
    end
  end
end
for _, id in ipairs({ left, right }) do
  assert(vim.wait(4000, function() return tmux("capture-pane", "-p", "-t", id):find("LIVE_PROMPT", 1, true) end))
end
tmux("select-window", "-t", right)
assert(vim.wait(4000, function()
  for _, id in ipairs({ left, right }) do
    local pane = pane_view(id)
    if not pane or pane[1] <= 1 or vim.trim(pane.lines[pane[1]]) ~= "LIVE_PROMPT" then return false end
  end
  return vim.b.luanphan_tmux_pane == right
end), "split panes did not show their live screen")
assert(tmux("display-message", "-p", "-t", left, "#{window_id}")
  ~= tmux("display-message", "-p", "-t", right, "#{window_id}"), "native split was not migrated")
assert(tmux("display-message", "-p", "-t", left, "#{pane_pid}") == pid_left
  and tmux("display-message", "-p", "-t", right, "#{pane_pid}") == pid_right, "migration replaced a native process")
local before = { pane_view(left), pane_view(right) }
for _, view in ipairs(before) do
  assert(vim.iter(view.lines):any(function(line) return vim.trim(line) == "HISTORY_PROMPT" end),
    "migration lost native pane scrollback")
end
for _ = 1, 3 do
  select_window(2, saved[3])
  select_window(4, right)
  vim.cmd.redraw()
  assert(vim.deep_equal(before, { pane_view(left), pane_view(right) }),
    "switching back exposed the wrong first frame")
  vim.wait(80, function() return false end)
  assert(vim.deep_equal(before, { pane_view(left), pane_view(right) }),
    "switching back shifted a pane's screen or scrollback")
end

local focus_pane = tmux("new-window", "-d", "-P", "-F", "#{pane_id}",
  "python3 " .. vim.fn.shellescape(root .. "/focus.py"))
assert(vim.wait(4000, function()
  return tmux("capture-pane", "-p", "-t", focus_pane):find("FOCUS_PROMPT", 1, true)
end))
tmux("select-window", "-t", focus_pane)
local function visible_output(marker)
  return vim.b.luanphan_tmux_pane == focus_pane
    and table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find(marker, 1, true)
end
assert(vim.wait(4000, function()
  return visible_output("FOCUS_PROMPT") and vim.fn.winsaveview().topline > 1
end), "focus reporting fixture did not show its live prompt")
tmux("send-keys", "-t", focus_pane, "e")
assert(vim.wait(4000, function() return visible_output("FOCUS_ENABLED") end), "focus reporting was not enabled")
local top = vim.fn.winsaveview().topline
local input_top
vim.defer_fn(function()
  input_top = vim.fn.winsaveview().topline
  api.nvim_input("x<Esc>")
end, 150)
api.nvim_feedkeys("i", "xt!", false)
assert(vim.wait(4000, function() return visible_output("USER_INPUT") end), "terminal mode lost typed input")
assert(input_top == top and not visible_output("UNEXPECTED_FOCUS"),
  "entering or leaving terminal mode sent a focus report to tmux")
local bar = vim.iter(pairs(vim.luanphan_window_bars)):find(function(item) return item:on_screen() end)
local group, shown = bar:current_page()
local order = vim.tbl_map(function(page) return page.id end, group.pages)
local session_id = tmux("display-message", "-p", "-t", focus_pane, "#{session_id}")
vim.fn.maparg("<leader>n<lt>", "n", false, true).callback()
table.insert(order, shown - 1, table.remove(order, shown))
assert(select(2, bar:current_page()) == shown - 1, "the tab did not move at once")
assert(vim.deep_equal(vim.json.decode(tmux("show-options", "-v", "-t", session_id, "@luanphan-window-order")), order),
  "tmux did not store the order of the tabs")
panel.hide()
panel.toggle()
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane == focus_pane end))
local ref = vim.uv.fs_realpath(root) .. "/example.txt"
vim.fn.writefile({ "first", "second" }, ref)
local terminal_win = api.nvim_get_current_win()
assert(require("luanphan.terminal_references").open(ref, 2, 3), "tmux could not open the editor tile")
local editor_win, editor_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
assert(editor_win ~= terminal_win and api.nvim_win_is_valid(terminal_win) and api.nvim_buf_get_name(editor_buf) == ref,
  "tmux opened its reference outside the panel")
assert(vim.deep_equal(api.nvim_win_get_cursor(editor_win), { 2, 2 }), "tmux editor tile lost the reference position")
api.nvim_feedkeys(vim.keycode("<C-h>"), "xt", false)
assert(vim.wait(4000, function() return api.nvim_get_current_win() == terminal_win end), "editor could not navigate to tmux")
api.nvim_feedkeys(vim.keycode("<C-l>"), "xt", false)
assert(vim.wait(4000, function() return api.nvim_get_current_win() == editor_win end), "tmux could not navigate to the editor")
api.nvim_set_current_win(terminal_win)
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. "e"), "xt", false)
local editor_sidebar = api.nvim_get_current_win()
local editor_row
for index, line in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
  if vim.trim(line) == "Editor · example.txt" then editor_row = index end
end
assert(editor_row, "tmux sidebar omitted the editor tile")
api.nvim_win_set_cursor(editor_sidebar, { editor_row, 0 })
api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
assert(api.nvim_get_current_win() == editor_win, "tmux sidebar row did not focus the editor tile")
local editor_col = api.nvim_win_get_config(editor_win).col
api.nvim_feedkeys(vim.keycode("<C-S-h>"), "xt", false)
assert(vim.wait(4000, function() return api.nvim_win_get_config(editor_win).col < editor_col end)
  and api.nvim_get_current_win() == editor_win, "moving the tmux editor tile lost its position or focus")
api.nvim_set_current_win(terminal_win)
tmux("select-window", "-t", saved[3])
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane == saved[3] end), "could not switch away from the editor tile")
editor_row = nil
for index, line in ipairs(api.nvim_buf_get_lines(api.nvim_win_get_buf(editor_sidebar), 0, -1, false)) do
  if vim.trim(line) == "Editor · example.txt" then editor_row = index end
end
assert(editor_row, "switching tmux windows hid the editor sidebar row")
api.nvim_set_current_win(editor_sidebar)
api.nvim_win_set_cursor(editor_sidebar, { editor_row, 0 })
api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
assert(vim.wait(4000, function()
  return api.nvim_get_current_buf() == editor_buf and api.nvim_win_get_config(0).relative ~= ""
end), "selecting the inactive tmux editor row did not restore its tile")
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. "o"), "xt", false)
assert(api.nvim_win_get_config(0).relative == "" and api.nvim_get_current_buf() == editor_buf
  and not api.nvim_win_is_valid(terminal_win), "tmux editor tile did not open the same buffer in the main editor")
panel.toggle()
assert(vim.wait(4000, function()
  local anchor = require("luanphan.view_container").group_anchor(api.nvim_get_current_win())
  local win = require("luanphan.view_container.editor").window(anchor)
  return win and api.nvim_win_get_buf(win) == editor_buf
end), "tmux did not restore the editor tile after reopening")
]=])
  end, debug.traceback)
  vim.system({ "tmux", "-S", socket, "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(ok, tostring(err))
end

-- Every tmux session stays loaded: the panel has a connection to each, whatever else uses them.
local function test_tmux_sessions_stay_loaded()
  if vim.fn.executable("tmux") == 0 then return end
  local root = H.short_temp("nvim-tmux-sessions")
  local script, socket = root .. "/test.lua", root .. "/socket"
  write(root .. "/tmux.conf", { "set -g default-shell /bin/sh", "set -g default-command 'exec /bin/sh'" })
  local setup = [=[
local root = ROOT
vim.g.luanphan_floating_tmux_socket = root .. "/socket"
vim.g.luanphan_floating_tmux_config = root .. "/tmux.conf"
vim.g.luanphan_global_settings_path = root .. "/settings.toml"
vim.g.luanphan_recent_paths_file = root .. "/recent.json"
vim.o.columns, vim.o.lines = 160, 48
local api = vim.api
local function tmux(...)
  local result = vim.system({ "tmux", "-S", root .. "/socket", "-f", root .. "/tmux.conf", ... }, { text = true }):wait(2000)
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
local function active() return vim.b.luanphan_tmux_pane end
local function key(keys) api.nvim_feedkeys(vim.keycode((keys:gsub("<leader>", vim.g.mapleader))), "xt", false) end
local function wait(what, predicate) assert(vim.wait(4000, predicate, 20), "timeout waiting for " .. what) end
local function text(buf) return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
local function connections()
  local names = vim.split(tmux("list-clients", "-F", "#{session_name}"), "\n")
  table.sort(names)
  return table.concat(names, " ")
end
local function listed()
  local bar = vim.iter(pairs(vim.luanphan_window_bars)):find(function(item) return item:on_screen() end)
  local groups = {}
  for _, group in ipairs(bar.cached_groups or {}) do
    local ids = vim.tbl_map(function(item) return item.id end, group.items)
    table.sort(ids)
    groups[#groups + 1] = group.title .. ":" .. table.concat(ids, ",")
  end
  return table.concat(groups, " ")
end
local function count(buf, word) return select(2, text(buf):gsub(word, "")) end
]=]
  setup = setup:gsub("ROOT", function() return string.format("%q", root) end)
  local function run_child(body)
    write(script, vim.split(setup .. body, "\n", { plain = true }))
    local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
    assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  end
  local ok, err = xpcall(function()
    run_child([=[
local panes = {}
for index, name in ipairs({ "one", "two", "three" }) do
  panes[index] = tmux("new-session", "-d", "-x", "100", "-y", "40", "-s", name, "-P", "-F", "#{pane_id}")
end
local one, two, three = unpack(panes)
key("<leader>t")
wait("the panel", function() return active() and vim.bo.buftype == "terminal" end)
wait("a connection to each session", function() return connections() == "one three two" end)
wait("the panes of each session", function() return listed() == ("one:%s two:%s three:%s"):format(one, two, three) end)
local function open(number, pane)
  key("<D-" .. number .. ">")
  wait("session " .. number, function() return active() == pane and vim.bo.buftype == "terminal" end)
  return api.nvim_get_current_buf()
end
local buffers = { open(1, one), open(2, two), open(3, three) }
assert(open(1, one) == buffers[1], "coming back to a session loaded its pane again")

-- Another terminal can take a session over. The others stay, and it is connected again when it is opened.
local warned
vim.notify = function(message) warned = message end
tmux("detach-client", "-s", "two")
wait("the lost connection", function() return connections() == "one three" end)
vim.wait(200)
assert(active() == one and connections() == "one three", "losing one session changed the one on screen")
tmux("send-keys", "-t", two, "printf 'MISSED_%s\\n' OUTPUT", "Enter")
wait("output nobody received", function() return tmux("capture-pane", "-p", "-t", two):find("MISSED_OUTPUT", 1, true) end)
assert(open(2, two) == buffers[2], "the session loaded its pane again")
wait("the session to connect again", function() return connections() == "one three two" end)
wait("the missed output", function() return text(buffers[2]):find("MISSED_OUTPUT", 1, true) end)
assert(not warned, "losing a session that is not on screen warned: " .. tostring(warned))

-- A window that moves to another session keeps its pane, which works from there.
local extra = tmux("new-window", "-d", "-t", "three:", "-P", "-F", "#{pane_id}")
tmux("move-window", "-d", "-s", three, "-t", "two:")
wait("the moved window", function() return listed() == ("one:%s two:%s three:%s"):format(one, table.concat({ two, three }, ","), extra) end)
tmux("send-keys", "-t", three, "printf 'MOVED_%s\\n' OUTPUT", "Enter")
key("g2")
wait("the moved pane", function() return active() == three and text(0):find("MOVED_OUTPUT", 1, true) end)

-- A window that is in two sessions is listed once, and its output comes once.
tmux("link-window", "-d", "-s", three, "-t", "one:")
vim.wait(300)
assert(select(2, listed():gsub(vim.pesc(three) .. "%f[%D]", "")) == 1, "a shared window is listed twice: " .. listed())
tmux("send-keys", "-t", three, "printf 'SHARED_%s\\n' OUTPUT", "Enter")
wait("the shared window's output", function() return count(0, "SHARED_OUTPUT") > 0 end)
vim.wait(200)
assert(count(0, "SHARED_OUTPUT") == 1, "the output of a shared window came twice")
tmux("unlink-window", "-t", "one:" .. tmux("display-message", "-p", "-t", three, "#{window_id}"))

-- A session that ends leaves the sidebar, and the rest stays.
tmux("kill-session", "-t", "=three")
wait("the ended session to go", function() return not listed():find("three", 1, true) and connections() == "one two" end)
assert(active() == three, "ending another session moved the focus")
vim.cmd("qa!")
]=])
    run_child([=[
-- The next Neovim opens the session that was on screen last, with the others beside it.
assert(vim.wait(2000, function() return tmux("list-clients") == "" end), "Neovim left connections behind: " .. tmux("list-clients"))
key("<leader>t")
wait("the panel", function() return active() and vim.bo.buftype == "terminal" end)
assert(tmux("display-message", "-p", "-t", active(), "#{session_name}") == "two", "a restart opened another session")
wait("both sessions", function() return connections() == "one two" end)

-- Rapid Cmd+1 / Cmd+2 switching settles cleanly on the last picked session without redundant repaints.
local pty = require("luanphan.view_container.tmux.pane")
local paints = 0
local orig_paint_frame = pty.paint_frame
pty.paint_frame = function(...)
  paints = paints + 1
  return orig_paint_frame(...)
end
for index = 1, 10 do
  key("<D-1>")
  key("<D-2>")
end
key("<D-1>")
wait("session one after rapid Cmd+1/Cmd+2", function()
  return active() and tmux("display-message", "-p", "-t", active(), "#{session_name}") == "one"
end)
vim.wait(300)
assert(tmux("display-message", "-p", "-t", active(), "#{session_name}") == "one", "stale switch moved off session one")
assert(paints <= 3, "rapid Cmd+1/Cmd+2 caused excessive repaints: " .. paints)

-- An unfocused Neovim does not fight another client's tmux window size, and reclaims it on FocusGained.
local pane_id = active()
local win_size = function() return tmux("display-message", "-p", "-t", pane_id, "#{pane_width}x#{pane_height}") end
local settled = function()
  local pane = pty.for_buffer(api.nvim_get_current_buf())
  return pane and not pane.resizing
end
wait("initial pane resize settles", settled)
local own_size = win_size()
api.nvim_exec_autocmds("FocusLost", {})
tmux("resize-window", "-t", pane_id, "-x", "90", "-y", "25")
vim.wait(300)
assert(win_size() == "90x25", "unfocused Neovim fought another client's resize: " .. win_size())
api.nvim_exec_autocmds("FocusGained", {})
wait("FocusGained reclaims own grid size", function() return settled() and win_size() == own_size end)

-- Even while focused, if another client immediately overrides our resize, yield instead of ping-ponging.
paints = 0
tmux("resize-window", "-t", pane_id, "-x", "90", "-y", "25")
wait("first restore after external resize", function() return settled() and win_size() == own_size end)
tmux("resize-window", "-t", pane_id, "-x", "90", "-y", "25")
vim.wait(300)
assert(win_size() == "90x25", "focused Neovim kept ping-ponging against another client's resize: " .. win_size())
assert(paints <= 2, "competing client resize caused repaint storm: " .. paints)
pty.paint_frame = orig_paint_frame
]=])
  end, debug.traceback)
  vim.system({ "tmux", "-S", socket, "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(ok, tostring(err))
end

local function test_tmux_resize_rebuilds_inline_output()
  if vim.fn.executable("tmux") == 0 or vim.fn.executable("python3") == 0 then return end
  local root = H.short_temp("nvim-tmux-resize")
  local script, socket = root .. "/test.lua", root .. "/socket"
  write(root .. "/tmux.conf", { "set -g default-shell /bin/sh", "set -g default-command 'exec /bin/sh'" })
  -- An inline TUI that repaints its bottom rows with relative cursor moves.
  write(root .. "/inline.py", {
    "import os, signal, sys, time",
    "def w(s): sys.stdout.write(s); sys.stdout.flush()",
    "def live():",
    "    cols = os.get_terminal_size(1).columns",
    [[    return "\r\x1b[J" + "-" * cols + "\r\n> prompt\r\n" + "status " * (cols // 8)]],
    "for i in range(40):",
    [[    w(f"history line {i:02d} " + "word " * 26 + "\r\n")]],
    "w(live())",
    [[signal.signal(signal.SIGWINCH, lambda *_: w("\x1b[2A" + live()))]],
    "while True:",
    "    time.sleep(0.2)",
    [[    w("\x1b[2A" + live())]],
  })
  write(script, vim.list_extend({
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_floating_tmux_socket = root .. '/socket'",
    "vim.g.luanphan_floating_tmux_config = root .. '/tmux.conf'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/sessions'",
    "vim.o.columns, vim.o.lines = 160, 48",
  }, vim.split([=[
local api = vim.api
local function trimmed(lines)
  lines = vim.tbl_map(function(line) return (line:gsub("%s+$", "")) end, lines)
  while lines[#lines] == "" do lines[#lines] = nil end
  return lines
end
local function check(label, socket, open)
  local function tmux(...)
    local result = vim.system(vim.list_extend({ "tmux", "-S", socket }, { ... }), { text = true }):wait(2000)
    assert(result.code == 0, result.stderr)
    return result.stdout
  end
  vim.o.columns, vim.o.lines = 160, 48
  open()
  assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane and vim.bo.buftype == "terminal" end), label .. " did not attach")
  local id, buf = vim.b.luanphan_tmux_pane, api.nvim_get_current_buf()
  tmux("send-keys", "-t", id, "exec python3 " .. root .. "/inline.py", "Enter")
  local function matches_tmux()
    local panel = trimmed(api.nvim_buf_get_lines(buf, 0, -1, false))
    return vim.deep_equal(panel, trimmed(vim.split(tmux("capture-pane", "-p", "-t", id, "-S", "-"), "\n")))
  end
  assert(vim.wait(4000, function() return tmux("capture-pane", "-p", "-t", id):find("status", 1, true) and matches_tmux() end, 100),
    label .. " inline output did not reach the panel")
  local function pane_width() return tmux("display-message", "-p", "-t", id, "#{pane_width}") end
  for _, columns in ipairs({ 110, 180, 90 }) do
    local previous = pane_width()
    vim.o.columns = columns
    assert(vim.wait(4000, function() return pane_width() ~= previous end, 50), label .. " did not follow " .. columns .. " columns")
    assert(vim.wait(4000, matches_tmux, 100), label .. " scrollback differs from tmux after resizing to " .. columns .. " columns")
  end
  -- A height change moves rows between screen and scrollback differently in Neovim and tmux.
  local pane = require("luanphan.view_container.tmux.pane").for_buffer(buf)
  local function screen_matches()
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local want = vim.split(tmux("capture-pane", "-p", "-t", id), "\n")
    for row = 1, pane.view_height do
      if (lines[#lines - pane.view_height + row] or ""):gsub("%s+$", "") ~= (want[row] or ""):gsub("%s+$", "") then return false end
    end
    return true
  end
  local function pane_height() return tmux("display-message", "-p", "-t", id, "#{pane_height}") end
  for _, rows in ipairs({ 36, 48, 26, 48 }) do
    local previous = pane_height()
    vim.o.lines = rows
    assert(vim.wait(4000, function() return pane_height() ~= previous end, 50), label .. " did not follow " .. rows .. " lines")
    assert(vim.wait(4000, screen_matches, 100), label .. " screen differs from tmux after resizing to " .. rows .. " lines")
  end
  vim.cmd("stopinsert")
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_is_valid(win) and api.nvim_win_get_config(win).relative ~= "" then api.nvim_win_close(win, true) end
  end
end
check("floating terminal", vim.g.luanphan_floating_tmux_socket, function()
  api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. "t"), "xt", false)
end)
check("agent terminal", vim.env.LUANPHAN_AGENT_TMUX_SOCKET, function()
  require("luanphan.agents.main").new("terminal")
end)
]=], "\n", { plain = true })))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  vim.system({ "tmux", "-S", socket, "kill-server" }):wait()
  vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_tmux_paint_keeps_split_escape_sequence()
  if vim.fn.executable("tmux") == 0 or vim.fn.executable("python3") == 0 then return end
  local root = H.short_temp("nvim-tmux-split")
  local script, socket = root .. "/test.lua", root .. "/socket"
  write(root .. "/tmux.conf", { "set -g default-shell /bin/sh", "set -g default-command 'exec /bin/sh'" })
  -- The pause lets a resize repaint run while tmux still waits for the end of the color sequence.
  write(root .. "/split.py", {
    "import os, time",
    [[os.write(1, b"\x1b[2J\x1b[HBEFORE\r\n\x1b[3")]],
    "time.sleep(1.5)",
    [[os.write(1, b"1mSPLIT_OK\x1b[0m\r\n")]],
    "time.sleep(60)",
  })
  write(script, vim.list_extend({
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_floating_tmux_socket = root .. '/socket'",
    "vim.g.luanphan_floating_tmux_config = root .. '/tmux.conf'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/sessions'",
  }, vim.split([=[
local api = vim.api
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. "t"), "xt", false)
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane and vim.bo.buftype == "terminal" end), "tmux terminal did not attach")
local id, buf = vim.b.luanphan_tmux_pane, api.nvim_get_current_buf()
vim.system({ "tmux", "-S", root .. "/socket", "send-keys", "-t", id, "exec python3 " .. root .. "/split.py", "Enter" }):wait()
local function text() return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
assert(vim.wait(4000, function() return text():find("BEFORE", 1, true) end, 5), "output before the split did not arrive")
-- A width change rebuilds the panel from tmux while the sequence is still open.
vim.o.columns = vim.o.columns - 20
assert(vim.wait(5000, function() return text():find("SPLIT_OK", 1, true) end, 5), "split sequence output did not arrive")
assert(not text():find("1mSPLIT_OK", 1, true), "a repaint broke an escape sequence split across output chunks")
]=], "\n", { plain = true })))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  vim.system({ "tmux", "-S", socket, "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_tmux_split_window_keeps_cursor()
  if vim.fn.executable("tmux") == 0 or vim.fn.executable("python3") == 0 then return end
  local root = H.short_temp("nvim-tmux-splitwin")
  local script = root .. "/test.lua"
  -- An inline prompt that parks the cursor between two full-width rules and redraws relative to it.
  write(root .. "/prompt.py", {
    "import os, sys, time",
    "def w(s): sys.stdout.write(s); sys.stdout.flush()",
    "cols = os.get_terminal_size(1).columns",
    "def frame(tick):",
    [[    return "\x1b[J" + "-" * cols + "\r\n> \r\n" + "-" * cols + f"\r\nstatus {tick}\x1b[2A\r\x1b[2C"]],
    "for i in range(30):",
    [[    w(f"history line {i:02d}\r\n")]],
    "w(frame(0))",
    "tick = 0",
    "while True:",
    "    time.sleep(0.2)",
    "    tick += 1",
    [[    w("\r\x1b[1A" + frame(tick))]],
  })
  write(script, vim.list_extend({
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/sessions'",
    "vim.o.columns, vim.o.lines = 160, 48",
  }, vim.split([=[
local api = vim.api
local function tmux(...)
  local result = vim.system(vim.list_extend({ "tmux", "-S", vim.env.LUANPHAN_AGENT_TMUX_SOCKET }, { ... }), { text = true }):wait(2000)
  assert(result.code == 0, result.stderr)
  return result.stdout
end
local function trimmed(lines)
  lines = vim.tbl_map(function(line) return (line:gsub("%s+$", "")) end, lines)
  while lines[#lines] == "" do lines[#lines] = nil end
  return lines
end
require("luanphan.agents.main").new("terminal")
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane and vim.bo.buftype == "terminal" end), "agent terminal did not attach")
local id, buf = vim.b.luanphan_tmux_pane, api.nvim_get_current_buf()
tmux("send-keys", "-t", id, "exec python3 " .. root .. "/prompt.py", "Enter")
local function matches_tmux()
  return vim.deep_equal(trimmed(api.nvim_buf_get_lines(buf, 0, -1, false)),
    trimmed(vim.split(tmux("capture-pane", "-p", "-t", id, "-S", "-"), "\n")))
end
assert(vim.wait(4000, function() return tmux("capture-pane", "-p", "-t", id):find("status", 1, true) and matches_tmux() end, 50),
  "prompt did not reach the panel")
vim.cmd("stopinsert")
-- Commands like Diffview split the current window, so the terminal briefly shows in narrow windows.
api.nvim_set_current_win(vim.fn.bufwinid(buf))
vim.cmd("tab split")
for _ = 1, 3 do vim.cmd("vsplit") end
vim.cmd("redraw")
vim.wait(300, function() return false end)
vim.cmd("tabclose")
local ok = vim.wait(3000, function() return matches_tmux() end, 50)
vim.wait(600, function() return false end)
-- The prompt redraws every 0.2 s, so one sample can catch the panel a tick behind tmux on a slow
-- machine. A panel that drifted never matches again; one that is in sync matches within a tick or two.
assert(ok and vim.wait(2000, function() return matches_tmux() end, 50),
  "panel drifted from tmux after the terminal was shown in split windows")
]=], "\n", { plain = true })))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_tmux_repaint_recovers_under_output()
  if vim.fn.executable("tmux") == 0 or vim.fn.executable("python3") == 0 then return end
  local root = H.short_temp("nvim-tmux-steady")
  local script = root .. "/test.lua"
  write(root .. "/steady.py", {
    "import sys, time",
    "tick = 0",
    "while True:",
    "    tick += 1",
    [[    sys.stdout.write(f"tick {tick}\r\n"); sys.stdout.flush()]],
    "    time.sleep(0.005)",
  })
  write(script, vim.list_extend({
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/sessions'",
    "vim.o.columns, vim.o.lines = 160, 48",
  }, vim.split([=[
local api = vim.api
local pty = require("luanphan.view_container.tmux.pane")
local function tmux(...)
  local result = vim.system(vim.list_extend({ "tmux", "-S", vim.env.LUANPHAN_AGENT_TMUX_SOCKET }, { ... }), { text = true }):wait(2000)
  assert(result.code == 0, result.stderr)
  return result.stdout
end
require("luanphan.agents.main").new("terminal")
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane and vim.bo.buftype == "terminal" end), "agent terminal did not attach")
local id, buf = vim.b.luanphan_tmux_pane, api.nvim_get_current_buf()
local pane = pty.for_buffer(buf)
tmux("send-keys", "-t", id, "exec python3 " .. root .. "/steady.py", "Enter")
assert(vim.wait(4000, function() return tmux("capture-pane", "-p", "-t", id):find("tick 50", 1, true) end, 50), "output did not start")
local function pane_width() return tmux("display-message", "-p", "-t", id, "#{pane_width}") end
local function resize(columns)
  local previous = pane_width()
  vim.o.columns = columns
  assert(vim.wait(4000, function() return pane_width() ~= previous end, 20), "tmux pane did not follow " .. columns .. " columns")
end
local function last_tick()
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  for index = #lines, 1, -1 do
    local tick = lines[index]:match("^tick (%d+)")
    if tick then return tonumber(tick) end
  end
  return 0
end

-- Output that keeps coming during a capture must not keep the pane capturing forever.
local paints, paint = 0, pty.paint
pty.paint = function(...) paints = paints + 1; return paint(...) end
resize(120)
vim.wait(1500, function() return false end)
pty.paint = paint
assert(paints <= 6, "steady output kept the pane repainting: " .. paints .. " paints in 1.5s")
local before = last_tick()
assert(vim.wait(2000, function() return pane.ready and last_tick() > before + 20 end, 20), "the pane did not go back to live output")

-- A failed capture must not freeze the pane.
local client = pane.client
local request_batch = client.request_batch
client.request_batch = function(self, commands, callback)
  if commands[1][1] == "capture-pane" then
    client.request_batch = request_batch
    local replies = {}
    for index = 1, #commands do replies[index] = { ok = false, lines = {} } end
    return vim.schedule(function() callback(replies) end)
  end
  return request_batch(self, commands, callback)
end
resize(140)
assert(vim.wait(3000, function() return client.request_batch == request_batch end, 20), "no capture ran after the resize")
before = last_tick()
assert(vim.wait(3000, function() return pane.ready and last_tick() > before + 20 end, 20), "a failed capture froze the pane")
]=], "\n", { plain = true })))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_tmux_frame_restores_scroll_region()
  -- tmux keeps an app's scroll region, but a fresh or repainted Neovim terminal starts without it.
  local screen = require("luanphan.view_container.tmux.screen")
  local buf = vim.api.nvim_create_buf(false, true)
  local win = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 0, col = 0, width = 20, height = 6, style = "minimal" })
  local ok, err = pcall(function()
    local term = vim.api.nvim_open_term(buf, {})
    local pane = { view_width = 20, view_height = 6, width = 20, height = 6, painted = true }
    local lines = { "TOP", "region 1", "region 2", "region 3", "BOTTOM 1", "BOTTOM 2" }
    -- cursor at the last region row, rows 1-3 (0-based) form the region
    local flags = { "0", "3", "0", "1", "0", "0", "0", "20", "6", "1", "0", "0", "0", "0", "1", "3" }
    local _, output = screen.frame(pane, lines, flags)
    vim.api.nvim_chan_send(term, output .. "\nNEW")
    local rows
    assert_true(vim.wait(2000, function()
      local lines_now = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      rows = vim.tbl_map(function(line) return vim.trim(line) end, vim.list_slice(lines_now, #lines_now - 5))
      return table.concat(rows, "\n"):find("NEW", 1, true) ~= nil
    end), "scroll region frame output did not render")
    assert_true(vim.deep_equal(rows, { "TOP", "region 2", "region 3", "NEW", "BOTTOM 1", "BOTTOM 2" }),
      "a repaint lost the scroll region: " .. vim.inspect(rows))
  end)
  pcall(vim.api.nvim_win_close, win, true)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  assert_true(ok, tostring(err))
end

-- A program that hides the terminal's cursor and paints one cell in reverse video as its own gets
-- the terminal's real cursor on that cell, in a real Neovim terminal. Finding the cell takes
-- asking the terminal where its cursor is: those answers never reach the program, not even
-- joined to an answer that is the program's (which is how they come after a colour query).
-- A program asks its terminal for the background and text colors: the answer is the
-- colorscheme's own (Normal), once, not Neovim's plain black or white.
local function test_terminal_reports_colorscheme_colors()
  local api = vim.api
  local script = vim.fn.tempname() .. ".py"
  write(script, {
    "import os, sys, tty, termios, select, time",
    "fd = sys.stdin.fileno(); old = termios.tcgetattr(fd); tty.setraw(fd)",
    [[os.write(1, b"\033]11;?\033\\\033]10;?\007")]],
    "got = b''; end = time.time() + 1",
    "while time.time() < end:",
    "    r, _, _ = select.select([fd], [], [], 0.05)",
    "    if r: got += os.read(fd, 200)",
    "termios.tcsetattr(fd, termios.TCSADRAIN, old)",
    "print('ANSWER=' + got.decode().replace('\\x1b', 'ESC').replace('\\x07', 'BEL'))",
  })
  local normal = api.nvim_get_hl(0, { name = "Normal", link = false })
  assert_true(normal.bg and normal.fg, "the colorscheme sets no Normal colors")
  local function hex(color)
    local parts = {}
    for _, shift in ipairs({ 65536, 256, 1 }) do parts[#parts + 1] = ("%02x"):rep(2):format(math.floor(color / shift) % 256, math.floor(color / shift) % 256) end
    return table.concat(parts, "/")
  end
  local expected = "ESC]11;rgb:" .. hex(normal.bg) .. "ESC\\ESC]10;rgb:" .. hex(normal.fg) .. "BEL"
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_call(buf, function() vim.fn.jobstart({ "python3", script }, { term = true }) end)
  local text = ""
  vim.wait(5000, function()
    text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "")
    return text:find("ANSWER=", 1, true) ~= nil
  end, 20)
  local answer = text:match("ANSWER=(%S*)")
  api.nvim_buf_delete(buf, { force = true })
  vim.fn.delete(script)
  assert_true(answer == expected, "the terminal answered " .. vim.inspect(answer) .. ", not " .. expected)
end

local function test_drawn_cursor_follows_painted_cell()
  local drawn = require("luanphan.view_container.drawn_cursor")
  local api = vim.api
  local buf = api.nvim_create_buf(false, true)
  local state, to_program = drawn.new(), {}
  local term = api.nvim_open_term(buf, {
    on_input = function(_, _, _, data)
      data = drawn.take_answers(state, data)
      if data ~= "" then to_program[#to_program + 1] = data end
    end,
  })
  -- Where the terminal's cursor is: asked as a program would, so the answer comes back to it.
  local function cursor()
    vim.wait(60)
    to_program = {}
    api.nvim_chan_send(term, "\27[6n")
    vim.wait(1000, function() return #to_program > 0 end, 5)
    return (table.concat(to_program):gsub("\27", "ESC"))
  end
  -- One screen update: three lines erased going up, written again, the cursor left below them.
  local function update(text, painted)
    return "\27[2K\27[1A\27[2K\27[1A\27[2K\27[1A\27[2K\27[G top\r\n > " .. text .. painted .. " rest\r\n bottom\r\n"
  end
  local cell = "\27[7m \27[27m"
  api.nvim_chan_send(term, "\27[999;1H")
  local rows = tonumber(cursor():match("%[(%d+);"))
  api.nvim_chan_send(term, "\27[H")
  drawn.write(state, term, "intro\r\n\27[?25l\r\n\r\n\r\n" .. update("", "\27[7mP\27[27m"), true)
  assert_true(cursor() == "ESC[3;4R", "the cursor is not on the painted cell: " .. cursor())
  drawn.write(state, term, update("he", cell), true)
  assert_true(cursor() == "ESC[3;6R", "the cursor did not follow the painted cell: " .. cursor())
  drawn.write(state, term, "\27]0;a title\7", true)
  assert_true(cursor() == "ESC[3;6R", "a title moved the cursor: " .. cursor())
  -- A colour query and a device query ahead of the update, as at the start of an attach: the
  -- terminal answers them and the position request in one piece.
  to_program = {}
  drawn.write(state, term, "\27]11;?\27\\\27[c" .. update("hey", "\27[0m\27[7m\27[48;2;47;50;57m \27[0m"), true)
  vim.wait(1000, function() return table.concat(to_program):find("c", 1, true) ~= nil end, 5)
  local passed_on = table.concat(to_program)
  assert_true(passed_on:find("^\27%[%?[%d;]+c$") ~= nil, "the program did not get exactly its own answer: " .. vim.inspect(passed_on))
  assert_true(cursor() == "ESC[3;7R", "the cursor is not on the painted cell after a joined answer: " .. cursor())
  drawn.write(state, term, update("heya", cell), true)
  assert_true(cursor() == "ESC[3;8R", "the cursor did not follow after a joined answer: " .. cursor())
  drawn.write(state, term, update("heya", ""), true)
  assert_true(cursor() == "ESC[5;1R", "an update without a painted cell kept the cursor: " .. cursor())
  drawn.write(state, term, update("heya!", cell), false)
  assert_true(cursor() == "ESC[5;1R", "the cursor moved for a program that was not asked for: " .. cursor())
  vim.wait(100)
  local lines = table.concat(api.nvim_buf_get_lines(buf, 0, 4, false), "|")
  assert_true(lines == "intro| top| > heya!  rest| bottom", "the program's lines are broken: " .. lines)
  -- A menu under the input line: only the lines under the painted cell are erased and written
  -- again, when it opens and when its selection moves. The cursor stays on the cell.
  local function menu(erased, first, more)
    return ("\27[2K\27[1A"):rep(erased) .. "\27[2K\27[G " .. first .. "\r\n /two\r\n /three\r\n" .. (" /more\r\n"):rep(more or 0)
  end
  drawn.write(state, term, update("heya!", cell), true)
  assert_true(cursor() == "ESC[3;9R", "the cursor is not on the painted cell: " .. cursor())
  drawn.write(state, term, menu(1, ">/one"), true)
  assert_true(cursor() == "ESC[3;9R", "a menu opening under the input line took the cursor: " .. cursor())
  drawn.write(state, term, menu(3, " /one"), true)
  assert_true(cursor() == "ESC[3;9R", "a move in the menu under the input line took the cursor: " .. cursor())
  -- A longer menu than the screen has rows for scrolls the screen by two rows, and the painted
  -- cell with it.
  drawn.write(state, term, menu(3, " /one", rows - 5), true)
  assert_true(cursor() == "ESC[1;9R", "the cursor did not follow the painted cell as the screen scrolled: " .. cursor())
  -- The menu closes: everything from the input line down is written again, with no cursor now.
  drawn.write(state, term, ("\27[2K\27[1A"):rep(rows - 1) .. "\27[2K\27[G > heya! rest\r\n bottom\r\n", true)
  assert_true(cursor() == "ESC[3;1R", "an update that erased the painted cell's line kept the cursor: " .. cursor())
  api.nvim_buf_delete(buf, { force = true })

  -- Updates that reach Neovim in two reads, cut anywhere, inside a sequence or a character too:
  -- each one replaces the last, and no line is left behind.
  local erase = ("\27[2K\27[1A"):rep(3) .. "\27[2K\27[G"
  local function spinner(n) return " " .. ("⠋⠙⠹⠸"):sub(3 * n + 1, 3 * n + 3) .. " Running\r\n > a" .. cell .. "\r\n ▀▀▀\r\n bottom" end
  local length = #(erase .. spinner(1))
  for cut = 1, length - 1 do
    local cut_buf = api.nvim_create_buf(false, true)
    local cut_state = drawn.new()
    local cut_term = api.nvim_open_term(cut_buf, { on_input = function(_, _, _, data) drawn.take_answers(cut_state, data) end })
    drawn.write(cut_state, cut_term, "\27[?25lhistory\r\n" .. spinner(0), true)
    for n = 1, 3 do
      local data = erase .. spinner(n)
      drawn.write(cut_state, cut_term, data:sub(1, cut), true)
      drawn.write(cut_state, cut_term, data:sub(cut + 1), true)
    end
    local expected, lines = "history| ⠸ Running| > a | ▀▀▀| bottom", nil
    -- The buffer shows what the terminal has a moment later.
    vim.wait(1000, function()
      lines = vim.tbl_filter(function(line) return line ~= "" end, api.nvim_buf_get_lines(cut_buf, 0, -1, false))
      return table.concat(lines, "|") == expected
    end, 5)
    assert_true(table.concat(lines, "|") == expected,
      "an update read in two pieces, cut after byte " .. cut .. ", left lines behind: " .. vim.inspect(lines))
    api.nvim_buf_delete(cut_buf, { force = true })
  end

  -- A large chunk with no escape byte must not backtrack quadratically.
  local big = ("a"):rep(40000)
  local started = vim.uv.hrtime()
  assert_true(drawn.unfinished_tail(big) == "", "plain chunk reported an unfinished tail")
  local elapsed_ms = (vim.uv.hrtime() - started) / 1e6
  assert_true(elapsed_ms < 200, ("unfinished_tail took too long on a plain chunk: %.1fms"):format(elapsed_ms))
  assert_true(drawn.unfinished_tail(big .. "\27[38;2") == "\27[38;2", "unfinished CSI tail was missed")
  assert_true(drawn.unfinished_tail(big .. "\226\148") == "\226\148", "unfinished UTF-8 tail was missed")
end

local function test_terminal_record_dump()
  if vim.fn.executable("tmux") == 0 then return end
  local root = H.short_temp("nvim-tmux-record")
  local script, socket = root .. "/test.lua", root .. "/socket"
  write(root .. "/tmux.conf", { "set -g default-shell /bin/sh", "set -g default-command 'exec /bin/sh'" })
  write(root .. "/settings.toml", { "[terminal.record]", "enabled = true", "max_mb = 4" })
  write(script, vim.list_extend({
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_floating_tmux_socket = root .. '/socket'",
    "vim.g.luanphan_floating_tmux_config = root .. '/tmux.conf'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/sessions'",
  }, vim.split([=[
local api = vim.api
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. "t"), "xt", false)
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane and vim.bo.buftype == "terminal" end), "tmux terminal did not attach")
local id, buf = vim.b.luanphan_tmux_pane, api.nvim_get_current_buf()
vim.system({ "tmux", "-S", root .. "/socket", "send-keys", "-t", id, "printf 'RECORD_%s\\n' MARK", "Enter" }):wait()
local function text() return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
assert(vim.wait(4000, function() return text():find("RECORD_MARK", 1, true) end, 5), "output did not arrive")
-- A width change repaints the pane from a tmux capture.
vim.o.columns = vim.o.columns - 20
-- Reads the dump back: a header `<ms>\t<pane>\t<kind>\t<bytes>`, then exactly that many bytes.
local function events()
  vim.cmd("silent TerminalRecordDump " .. root .. "/dump.log")
  local data = assert(io.open(root .. "/dump.log", "rb")):read("*a")
  local parsed, index = {}, 1
  while index <= #data do
    local header_end = assert(data:find("\n", index, true), "dump header is not terminated")
    local ms, pane, kind, size = data:sub(index, header_end - 1):match("^([%d.]+)\t(%S+)\t(%a+)\t(%d+)$")
    assert(kind, "bad dump header: " .. data:sub(index, header_end - 1))
    local body = data:sub(header_end + 1, header_end + tonumber(size))
    assert(data:sub(header_end + tonumber(size) + 1, header_end + tonumber(size) + 1) == "\n", "dump body has the wrong length")
    parsed[#parsed + 1] = { pane = pane, kind = kind, body = body }
    index = header_end + tonumber(size) + 2
  end
  return parsed
end
local function has(list, kind, needle)
  return vim.iter(list):any(function(event)
    return event.kind == kind and event.pane == id and (not needle or event.body:find(needle, 1, true) ~= nil)
  end)
end
local dump
assert(vim.wait(5000, function()
  dump = events()
  return has(dump, "paint") and has(dump, "capture", "RECORD_MARK") and has(dump, "out", "RECORD_MARK")
end, 50), "the dump has no repaint of the recorded output")
assert(has(dump, "recv", "RECORD_MARK"), "the dump has no tmux output")
assert(has(dump, "resize") or has(dump, "size"), "the dump has no size change")
]=], "\n", { plain = true })))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  vim.system({ "tmux", "-S", socket, "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_terminal_record_traces_grid_change()
  if vim.fn.executable("tmux") == 0 then return end
  local root = H.short_temp("nvim-tmux-trace")
  local script, socket = root .. "/test.lua", root .. "/socket"
  write(root .. "/tmux.conf", { "set -g default-shell /bin/sh", "set -g default-command 'exec /bin/sh'" })
  write(root .. "/settings.toml", { "[terminal.record]", "enabled = true", "max_mb = 4" })
  write(script, vim.list_extend({
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_floating_tmux_socket = root .. '/socket'",
    "vim.g.luanphan_floating_tmux_config = root .. '/tmux.conf'",
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/sessions'",
  }, vim.split([=[
local api = vim.api
api.nvim_feedkeys(vim.keycode(vim.g.mapleader .. "t"), "xt", false)
assert(vim.wait(4000, function() return vim.b.luanphan_tmux_pane and vim.bo.buftype == "terminal" end), "tmux terminal did not attach")
local id, win, buf = vim.b.luanphan_tmux_pane, api.nvim_get_current_win(), api.nvim_get_current_buf()
-- Scrollback and blank rows at the bottom, like an inline UI below its prompt: a taller screen
-- then pulls a scrollback line onto it.
vim.system({ "tmux", "-S", root .. "/socket", "send-keys", "-t", id, "clear; seq 1 200; printf '\\033[3A\\r\\033[J'; sleep 60", "Enter" }):wait()
assert(vim.wait(5000, function()
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("\n197\n", 1, true) ~= nil
end, 20), "output did not arrive")
vim.wait(200)
-- Remove and restore the bar in one tick, the change that shifts a terminal unnoticed.
local function flip_winbar()
  local bar = vim.wo[win].winbar
  vim.wo[win].winbar = bar == "" and "bar" or ""
  vim.wo[win].winbar = bar
end
flip_winbar()
-- Neovim copies the resized screen into the buffer on its next refresh.
vim.wait(300)
vim.cmd("silent TerminalRecordDump " .. root .. "/dump.log")
local data = assert(io.open(root .. "/dump.log", "rb")):read("*a")
local traces = {}
for line in data:gmatch("\t" .. vim.pesc(id) .. "\ttrace\t%d+\n(nvim_set_option_value[^\n]*)") do
  traces[#traces + 1] = line
end
assert(#traces == 2, "the dump does not trace both winbar changes:\n" .. table.concat(traces, "\n"))
assert(data:find("flip_winbar", 1, true), "the trace does not name the caller")
assert(data:find("\t" .. vim.pesc(id) .. "\ttrace\t%d+\nlines removed [^\n]*last_call=nvim_set_option_value"),
  "the dump does not show the scrollback line the flip pulled onto the screen")
]=], "\n", { plain = true })))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  vim.system({ "tmux", "-S", socket, "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_agent_tab_switch_keeps_terminal_grid()
  if vim.fn.executable("tmux") == 0 then return end
  local root = H.short_temp("nvim-agent-switch")
  local script = root .. "/test.lua"
  write(root .. "/settings.toml", {
    "[agents.layout]", 'bar = "vertical"',
    "[terminal.record]", "enabled = true", "max_mb = 4",
  })
  local setup = {
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_terminal_sessions_dir = root .. '/sessions'",
    "local api, agents = vim.api, require('luanphan.agents.main')",
    "local function tab_row() return (dofile(vim.env.SMOKE_TAB_ROW)(agents.window_bar().bar.page_win)) end",
  }
  local ok, output = true, nil
  local function run(body)
    if not ok then return end
    write(script, vim.list_extend(vim.list_slice(setup), vim.split(body, "\n", { plain = true })))
    output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
    ok = vim.v.shell_error == 0
  end
  run([=[
local tmux_pane = require("luanphan.view_container.tmux.pane")
local function open()
  local page = require("luanphan.view_container.backend_panes").new_page()
  assert(agents.new("terminal", { view_mode = true, page = page }), "could not open an agent shell")
  local buf = api.nvim_get_current_buf()
  assert(vim.wait(5000, function() local pane = tmux_pane.for_buffer(buf); return pane and pane.ready end, 20),
    "agent shell did not attach to tmux")
  return buf
end
local first = open()
local second = open()
-- Size changes Neovim saw for the shells; a tab switch keeps the layout, so it must add none.
local function sizes()
  vim.cmd("silent TerminalRecordDump " .. root .. "/dump.log")
  local data = assert(io.open(root .. "/dump.log", "rb")):read("*a")
  local found = {}
  for pane, size in data:gmatch("\t(%%%d+)\tsize\t%d+\n([^\n]*)") do found[#found + 1] = pane .. " " .. size end
  for pane, line in data:gmatch("\t(%%%d+)\ttrace\t%d+\n([^\n]*)") do found[#found + 1] = pane .. " " .. line end
  return found
end
local before = #sizes()
assert(vim.fn.bufwinid(first) == -1, "the two shells are not in tabs of their own")
local win = api.nvim_get_current_win()
-- Each switch puts the other shell on screen. Its grid must not change on the way in.
for _, buf in ipairs({ first, second, first }) do
  vim.fn.maparg("gt", "n", false, true).callback()
  assert(vim.wait(3000, function() return api.nvim_get_current_buf() == buf end, 20), "agent tab did not switch")
  assert(api.nvim_get_current_win() == win, "a tab switch opened another window")
  vim.wait(200)
end
local after = sizes()
assert(#after == before, "switching agent tabs resized a terminal:\n" .. table.concat(after, "\n", before + 1))
-- The tabs' names and order are kept with the panes, for the next Neovim.
local input = vim.ui.input
vim.ui.input = function(_, callback) callback("logs") end
vim.fn.maparg("<leader>nr", "n", false, true).callback()
vim.ui.input = input
vim.fn.maparg("<leader>n>", "n", false, true).callback()
assert(tab_row():find("^ 1 terminal.*%[2 logs"), "the tab was not renamed and moved: " .. tab_row())
vim.cmd("qa!")
]=])
  run([=[
agents.toggle()
assert(tab_row():find("^ 1 terminal.*%[2 logs"), "a restart lost the tabs: " .. tab_row())
vim.fn.maparg("gt", "n", false, true).callback()
assert(tab_row():find("^%[1 terminal.* 2 logs"), "gt after a restart: " .. tab_row())
]=])
  vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(ok, table.concat(output, "\n"))
end

local function test_terminal_record_limits()
  local recorder = require("luanphan.view_container.tmux.recorder")
  local original = vim.g.luanphan_global_settings_path
  local root = H.short_temp("nvim-record-limit")
  local ok, err = pcall(function()
    vim.g.luanphan_global_settings_path = root .. "/settings.toml"
    write(root .. "/settings.toml", { "[terminal.record]", "enabled = true", "max_mb = 1" })
    recorder.reload()
    local pane, chunk = { id = "%limit" }, string.rep("x", 400 * 1024)
    for _ = 1, 5 do recorder.add(pane, "recv", chunk) end
    local stats = recorder.stats()
    assert_true(stats.bytes <= 1024 * 1024 and stats.events == 2,
      "the recorder kept more than its limit: " .. vim.inspect(stats))
    -- Settings are files with a modification stamp; give the rewrite a new one.
    vim.uv.sleep(10)
    write(root .. "/settings.toml", { "[terminal.record]", "enabled = false", "max_mb = 1" })
    recorder.reload()
    recorder.add(pane, "recv", chunk)
    stats = recorder.stats()
    assert_true(not stats.enabled and stats.events == 0 and stats.bytes == 0,
      "a disabled recorder kept output: " .. vim.inspect(stats))
  end)
  vim.g.luanphan_global_settings_path = original
  recorder.reload()
  vim.fn.delete(root, "rf")
  assert_true(ok, tostring(err))
end

local function test_tmux_frame_keeps_pending_wrap()
  -- After a full row tmux reports the cursor one past the last column: the next character
  -- starts a new row. A repaint that parks the cursor on the last column would overwrite it.
  local screen = require("luanphan.view_container.tmux.screen")
  local buf = vim.api.nvim_create_buf(false, true)
  local win = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 0, col = 0, width = 10, height = 4, style = "minimal" })
  local ok, err = pcall(function()
    local term = vim.api.nvim_open_term(buf, {})
    for _, case in ipairs({ { "\27[44m0123456789\27[0m", "0123456789" }, { "wide 日本", "wide 日本" } }) do
      local pane = { view_width = 10, view_height = 4, width = 10, height = 4 }
      local flags = { "10", "1", "0", "1", "0", "0", "0", "10", "4", "1" }
      local _, output = screen.frame(pane, { "top", case[1], "", "" }, flags)
      vim.api.nvim_chan_send(term, output .. "X")
      local rows
      assert_true(vim.wait(2000, function()
        rows = vim.tbl_map(vim.trim, vim.api.nvim_buf_get_lines(buf, -5, -1, false))
        return rows[2] == case[2] and rows[3] ~= ""
      end), "the character after a full row did not start a new row: " .. vim.inspect(rows))
      assert_true(vim.deep_equal(rows, { "top", case[2], "X", "" }), "a repaint lost the pending wrap: " .. vim.inspect(rows))
    end
  end)
  pcall(vim.api.nvim_win_close, win, true)
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  assert_true(ok, tostring(err))
end

local function test_claude_title_reports_status()
  if vim.fn.executable("tmux") == 0 or vim.fn.executable("python3") == 0 then return end
  local root = H.short_temp("nvim-claude-title")
  local script = root .. "/test.lua"
  -- Claude prefixes its terminal title with a spinner while working and "✳" when it rests.
  write(root .. "/titles.py", {
    "import sys, time",
    "def title(text): sys.stdout.write(f'\x1b]0;{text}\x07'); sys.stdout.flush()",
    "title('✳ Claude Code'); time.sleep(1.2)",
    "for frame in ['◐', '◑', '◐']: title(f'{frame} Fix the parser'); time.sleep(0.4)",
    "title('✳ Fix the parser'); time.sleep(60)",
  })
  write(script, vim.list_extend({
    "local root = " .. string.format("%q", root),
    "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
    "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
    "vim.g.luanphan_claude_sessions_dir = root .. '/sessions'",
  }, vim.split([=[
require("luanphan.agents.plugins.claude.claude").defaults.cmd = { "python3", root .. "/titles.py" }
local buf = require("luanphan.agents.main").new("claude")
local view = require("luanphan.view_container")
local seen = {}
assert(vim.wait(8000, function()
  local status = vim.b[buf].luanphan_view_status
  if status ~= seen[#seen] then seen[#seen + 1] = status end
  return status == "done"
end, 20), "claude title never reported done: " .. table.concat(seen, ","))
assert(vim.tbl_contains(seen, "working"), "claude title never reported working: " .. table.concat(seen, ","))
assert(view.tab_label(buf) == "Fix the parser", "claude title kept its status prefix: " .. view.tab_label(buf))

-- Animated working titles (e.g. rotating spinner or dots) must not emit unchanged statuses repeatedly.
local cursor = require("luanphan.agents.plugins.cursor.cursor")
local claude = require("luanphan.agents.plugins.claude.claude")
for _, case in ipairs({
  {
    provider = cursor,
    working = { "Task - ⏳ Working .··", "Task - ⏳ Working ..·", "Task - ⏳ Working ..." },
    done = "Task - ✅ Ready",
  },
  {
    provider = claude,
    working = { "◐ Task", "◑ Task", "◐ Task" },
    done = "✳ Task",
  },
}) do
  local b = vim.api.nvim_create_buf(false, true)
  local emitted = {}
  local function emit(ev)
    if ev.status then
      emitted[#emitted + 1] = ev.status
      vim.b[b].luanphan_view_status = ev.status
    end
  end
  for _, title in ipairs(case.working) do
    case.provider.decode_event(b, { sequence = "", title = title }, emit)
  end
  assert(#emitted == 1 and emitted[1] == "working", "animated working titles emitted " .. #emitted .. " times")
  -- A same-tick done -> working transition (before vim.b updates) must still emit working.
  local deferred = {}
  case.provider.decode_event(b, { sequence = "", title = case.done }, function(ev)
    if ev.status then deferred[#deferred + 1] = ev.status end
  end)
  case.provider.decode_event(b, { sequence = "", title = case.working[1] }, function(ev)
    if ev.status then deferred[#deferred + 1] = ev.status end
  end)
  assert(table.concat(deferred, ",") == "done,working", "same-tick transition lost status: " .. table.concat(deferred, ","))
  vim.api.nvim_buf_delete(b, { force = true })
end
]=], "\n", { plain = true })))
  local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
  vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
  vim.fn.delete(root, "rf")
  assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
end

local function test_agent_icon_colors()
  if vim.fn.executable("tmux") == 0 then return end
  for _, style in ipairs({ "vertical", "horizontal" }) do
    local root = H.short_temp("nvim-agent-icons")
    local script = root .. "/test.lua"
    write(root .. "/settings.toml", { "[agents.layout]", 'bar = "' .. style .. '"' })
    write(script, vim.list_extend({
      "local root = " .. string.format("%q", root),
      "local style = " .. string.format("%q", style),
      "vim.g.luanphan_global_settings_path = root .. '/settings.toml'",
      "vim.g.luanphan_recent_paths_file = root .. '/recent.json'",
      "vim.g.luanphan_claude_sessions_dir = root .. '/sessions'",
      "vim.g.luanphan_codex_sessions_dir = root .. '/codex-sessions'",
      "vim.g.luanphan_cursor_sessions_dir = root .. '/cursor-sessions'",
      "vim.g.luanphan_grok_sessions_dir = root .. '/grok-sessions'",
      "vim.g.luanphan_terminal_sessions_dir = root .. '/terminal-sessions'",
    }, vim.split([=[
local api = vim.api
local claude = require("luanphan.agents.plugins.claude.claude")
claude.defaults.cmd = { "sleep", "60" }
local agents = require("luanphan.agents.main")
-- The horizontal bar shows one tab per workspace with its active pane's icon, so claude goes last.
assert(agents.new("terminal", { view_mode = true }), "could not open a shell pane")
assert(agents.new("claude"), "could not open a claude pane")
local shell_icon = require("luanphan.view_container.shell").icon
-- The highlight that colors an icon in the window bar: the sidebar's virtual text, or the
-- strongest highlight over the icon's bytes in the tab bar.
local function icon_highlight(icon)
  for _, win in ipairs(api.nvim_list_wins()) do
    local buf = api.nvim_win_get_buf(win)
    if vim.bo[buf].filetype:find("window%-bar$") then
      local found, priority
      for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
        local row, col, details = mark[2], mark[3], mark[4]
        if details.virt_text and details.virt_text[1][1] == icon then return details.virt_text[1][2] end
        if details.hl_group and details.end_col then
          local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
          local start = line:find(icon, 1, true)
          if start and col <= start - 1 and details.end_col >= start - 1 + #icon
            and (not priority or details.priority > priority) then
            found, priority = details.hl_group, details.priority
          end
        end
      end
      if found then return found end
    end
  end
end
local group
assert(vim.wait(5000, function() group = icon_highlight(claude.icon); return group ~= nil end, 20),
  style .. " bar never showed the claude icon")
local function color(name) return api.nvim_get_hl(0, { name = name, link = false }).fg end
assert(color(group) == 0xD97757, style .. " bar draws the claude icon with " .. group)
local shell_group = icon_highlight(shell_icon)
assert(shell_group == nil or color(shell_group) ~= 0xD97757, style .. " bar colored the shell icon like claude")
vim.cmd.colorscheme("default")
assert(color(group) == 0xD97757, "a colorscheme change cleared the claude icon color")
]=], "\n", { plain = true })))
    local output = vim.fn.systemlist(child_nvim_luafile_command(root, script))
    vim.system({ "tmux", "-S", agent_socket(script), "kill-server" }):wait()
    vim.fn.delete(root, "rf")
    assert_true(vim.v.shell_error == 0, table.concat(output, "\n"))
  end
end

local function test_terminal_view_container(repo)
  local old_cwd = vim.fn.getcwd()
  close_toggleterm_terminals()
  local original_shell = vim.o.shell
  local original_env = vim.env.ENV
  local original_settings = vim.g.luanphan_global_settings_path
  local original_sessions = vim.g.luanphan_terminal_sessions_dir
  local panel_settings = temp_root .. "/terminal-panel-settings.toml"
  vim.g.luanphan_global_settings_path = panel_settings
  vim.g.luanphan_terminal_sessions_dir = temp_root .. "/terminal-panel-agent-sessions"
  write(panel_settings, { "[terminal.split]", 'bar = "horizontal"', 'style = "tabs"' })
  vim.o.shell = "/bin/sh"
  vim.env.ENV = nil
  local agent_buf

  local function window_bar()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "window-bar" then return win end
    end
    error("integrated window bar is missing")
  end

  local function window_labels()
    return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(window_bar()), 0, 1, false)[1]
  end

  local ok, err = xpcall(function()
    vim.cmd("cd " .. vim.fn.fnameescape(repo))
    invoke_map("-t")
    wait_until("first terminal tab", function()
      return visible_toggleterm_window_count() == 1
        and vim.b[vim.api.nvim_get_current_buf()].luanphan_toggleterm
        and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
    end, 3000)

    local first_buf = vim.api.nvim_get_current_buf()
    invoke_map("<C-h>")
    assert_true(vim.api.nvim_get_current_buf() ~= first_buf and visible_toggleterm_window_count() == 1,
      "leaving the integrated terminal hid it or failed to focus the editor")
    vim.api.nvim_feedkeys(vim.keycode("<C-l>"), "xt", false)
    wait_until("editor can return to the docked terminal", function()
      return vim.api.nvim_get_current_buf() == first_buf
    end, 3000)
    local first_job = vim.b[first_buf].terminal_job_id
    local first_win = vim.api.nvim_get_current_win()
    local body_frame = vim.api.nvim_win_get_config(first_win)
    local bar_frame = vim.api.nvim_win_get_config(window_bar())
    assert_true(window_labels():find("[Window 1]", 1, true), "first integrated window is missing")
    assert_true(bar_frame.height == 1 and body_frame.row == bar_frame.row + 1,
      "integrated window bar leaves an empty row above its tabs")
    -- A shell's command marks show beside the window's name: a cross when the command failed.
    H.terminal_io.send(first_buf, "printf '\\033]133;C\\007\\033]133;D;2\\007'\r")
    wait_until("a failed command's cross in the integrated window bar", function()
      return window_labels():find("Window 1 ✗", 1, true) ~= nil
    end, 3000)
    H.terminal_io.send(first_buf, "printf '\\033]133;C\\007\\033]133;D;0\\007'\r")
    wait_until("a finished command's checkmark in the integrated window bar", function()
      return window_labels():find("Window 1 ✓", 1, true) ~= nil
    end, 3000)

    H.load_agent_plugins()
    local agents = require("luanphan.agents.main")
    assert_true(agents.new("terminal", { view_mode = true }), "could not open a shell in the agent panel")
    agent_buf = vim.api.nvim_get_current_buf()
    assert_true(agents.hide(), "could not hide the agent panel before testing its toggle")
    vim.api.nvim_set_current_win(first_win)
    invoke_map("<leader>a")
    local agent_win = vim.api.nvim_get_current_win()
    local agent_bar = vim.w[agent_win].luanphan_window_bar
    local terminal_layer = math.max(body_frame.zindex, bar_frame.zindex)
    assert_true(vim.api.nvim_get_current_buf() == agent_buf, "agent toggle did not restore its shell")
    assert_true(vim.api.nvim_win_get_config(agent_win).zindex > terminal_layer
        and agent_bar and vim.api.nvim_win_get_config(agent_bar).zindex > terminal_layer,
      "integrated terminal can draw over the agent panel")
    local floating = require("luanphan.view_container").layout(require("luanphan.global_settings").read().terminal.float)
    assert_true(floating.body.zindex > terminal_layer and (not floating.bar or floating.bar.zindex > terminal_layer),
      "integrated terminal can draw over the floating terminal")
    assert_true(agents.hide(), "could not close the agent overlay")
    vim.api.nvim_buf_delete(agent_buf, { force = true })
    assert_true(vim.api.nvim_win_is_valid(first_win) and vim.fn.jobwait({ first_job }, 0)[1] == -1,
      "toggling agents stopped the integrated terminal")
    vim.api.nvim_set_current_win(first_win)

    invoke_map("<S-Tab>")
    assert_true(vim.api.nvim_get_current_buf() == first_buf, "backward cycling changed a single terminal tab")
    assert_true(
      realpath(vim.b[first_buf].luanphan_terminal_reference_cwd) == realpath(repo),
      "toggle terminal did not attach terminal references"
    )
    vim.fn.chansend(first_job, "i=1; while [ \"$i\" -le 100 ]; do printf 'first-%03d\\n' \"$i\"; i=$((i+1)); done\n")
    wait_until("first terminal scrollback", function()
      return vim.api.nvim_buf_line_count(first_buf) >= 80
    end, 3000)
    vim.cmd("stopinsert")
    vim.api.nvim_win_set_cursor(first_win, { 10, 0 })
    vim.api.nvim_win_call(first_win, function()
      vim.cmd("normal! zt")
    end)
    local first_view = vim.api.nvim_win_call(first_win, vim.fn.winsaveview)

    local new_map = vim.fn.maparg("<leader>fn", "n", false, true)
    assert_true(type(new_map) == "table" and type(new_map.callback) == "function", "terminal view mode is missing new-tab creation")
    new_map.callback()
    wait_until("second terminal tab", function()
      return visible_toggleterm_window_count() == 1
        and vim.b[vim.api.nvim_get_current_buf()].luanphan_toggleterm
        and vim.api.nvim_get_current_buf() ~= first_buf
        and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
    end, 3000)

    local second_buf = vim.api.nvim_get_current_buf()
    local second_job = vim.b[second_buf].terminal_job_id
    local winbar = rendered_winbar()
    assert_true(winbar:find("terminal 1", 1, true) ~= nil, "terminal tab bar omitted the first terminal")
    assert_true(winbar:find("[terminal 2]", 1, true) ~= nil, "terminal tab bar did not select the new terminal")

    vim.fn.chansend(first_job, "printf '\\033]2;Background shell\\007'\n")
    wait_until("background shell title", function()
      return vim.b[first_buf].term_title == "Background shell"
    end, 3000)
    assert_true(rendered_winbar():find("Background shell", 1, true), "hidden shell title was not updated")
    for _, title in ipairs({ "Shell 100% %{1+1}", "Renamed shell" }) do
      vim.fn.chansend(second_job, "printf '\\033]2;%s\\007' " .. vim.fn.shellescape(title) .. "\n")
      wait_until("shell terminal title", function()
        return vim.b[second_buf].term_title == title
      end, 3000)
      assert_true(rendered_winbar():find("[" .. title .. "]", 1, true), "shell tab did not render its title literally")
    end

    vim.fn.chansend(second_job, "i=1; while [ \"$i\" -le 100 ]; do printf 'second-%03d\\n' \"$i\"; i=$((i+1)); done\n")
    wait_until("second terminal scrollback", function()
      return vim.api.nvim_buf_line_count(second_buf) >= 80
    end, 3000)
    vim.cmd("stopinsert")
    local second_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_cursor(second_win, { 20, 0 })
    vim.api.nvim_win_call(second_win, function()
      vim.cmd("normal! zt")
    end)
    local second_view = vim.api.nvim_win_call(second_win, vim.fn.winsaveview)

    invoke_map("-t")
    assert_true(visible_toggleterm_window_count() == 0, "terminal toggle did not hide the container")
    assert_true(vim.fn.jobwait({ first_job, second_job }, 0)[1] == -1, "hiding the terminal container stopped the first shell")
    assert_true(vim.fn.jobwait({ first_job, second_job }, 0)[2] == -1, "hiding the terminal container stopped the second shell")

    invoke_map("-t")
    wait_until("last terminal tab restored", function()
      if vim.api.nvim_get_current_buf() ~= second_buf then
        return false
      end
      local view = vim.api.nvim_win_call(vim.api.nvim_get_current_win(), vim.fn.winsaveview)
      return view.lnum == second_view.lnum
        and view.topline == second_view.topline
        and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
    end, 3000)

    vim.cmd("stopinsert")
    local next_map = vim.fn.maparg("<Tab>", "n", false, true)
    assert_true(rendered_winbar():find("[Renamed shell]", 1, true), "reopening lost the terminal title")
    assert_true(type(next_map) == "table" and type(next_map.callback) == "function", "terminal view mode is missing tab cycling")
    next_map.callback()
    wait_until("first terminal view restored", function()
      if vim.api.nvim_get_current_buf() ~= first_buf then
        return false
      end
      local view = vim.api.nvim_win_call(vim.api.nvim_get_current_win(), vim.fn.winsaveview)
      return view.lnum == first_view.lnum
        and view.topline == first_view.topline
        and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
    end, 3000)
    for _, expected in ipairs({ { second_buf, second_view }, { first_buf, first_view } }) do
      invoke_map("<S-Tab>")
      wait_until("backward terminal view restored", function()
        if vim.api.nvim_get_current_buf() ~= expected[1] then
          return false
        end
        local view = vim.api.nvim_win_call(vim.api.nvim_get_current_win(), vim.fn.winsaveview)
        return view.lnum == expected[2].lnum
          and view.topline == expected[2].topline
          and vim.api.nvim_get_mode().mode:sub(1, 1) ~= "t"
      end, 3000)
    end
    invoke_map("<leader>nw")
    local third_buf = vim.api.nvim_get_current_buf()
    assert_true(window_labels():find("[Window 2]", 1, true), "second integrated window is missing")
    invoke_map("<leader>nt")
    local fourth_buf = vim.api.nvim_get_current_buf()
    assert_true(fourth_buf ~= third_buf and not window_labels():find("Window 3", 1, true),
      "new tab created another integrated window")
    local input, prompt, rename = vim.ui.input
    invoke_map("<leader>e")
    invoke_map("h")
    vim.ui.input = function(opts, callback) prompt, rename = opts, callback end
    invoke_map("e")
    vim.ui.input = input
    assert_true(prompt and prompt.default == "Window 1", "rename prompt did not use the selected horizontal window")
    rename("Example window")
    assert_true(window_labels():find("Example window", 1, true), "integrated window did not show its new name")
    invoke_map("<leader>e")
    assert_true(vim.api.nvim_get_current_buf() == fourth_buf, "rename switched the active terminal window")
    invoke_map("<S-Tab>")
    assert_true(vim.api.nvim_get_current_buf() == first_buf, "outer window lost its selected terminal tab")
    invoke_map("<C-l>")
    assert_true(vim.api.nvim_get_current_buf() == second_buf, "inner tab navigation switched windows")
    invoke_map("<Tab>")
    assert_true(vim.api.nvim_get_current_buf() == fourth_buf, "outer window switch lost the active tab")
    invoke_map("-t")
    write(panel_settings, { "[terminal.split]", 'bar = "vertical"', 'style = "tabs"',
      "[navigation]", "jump_history = true" })
    invoke_map("-t")
    local bar = window_bar()
    assert_true(vim.api.nvim_win_get_config(bar).border ~= nil, "vertical window bar lacks its border")
    invoke_map("<leader>e")
    assert_true(vim.api.nvim_get_current_win() == bar, "could not focus integrated window bar")
    invoke_map("<C-o>")
    assert_true(vim.api.nvim_get_current_win() == bar and vim.fn.bufwinid(second_buf) ~= -1,
      "backward window bar jump did not restore the previous tab and keep focus")
    invoke_map("<C-i>")
    assert_true(vim.api.nvim_get_current_win() == bar and vim.fn.bufwinid(fourth_buf) ~= -1,
      "forward window bar jump did not restore the next tab and keep focus")
    local function has_folded_window()
      return vim.iter(vim.api.nvim_buf_get_lines(0, 0, -1, false)):any(function(line)
        return line:match("^▸ %[%d+%]") ~= nil
      end)
    end
    invoke_map("h")
    assert_true(has_folded_window(), "window bar did not fold")
    invoke_map("l")
    assert_true(not has_folded_window(), "window bar did not unfold")
    invoke_map("<leader>e")
    assert_true(vim.api.nvim_get_current_buf() == fourth_buf, "window bar did not return focus to its active tab")
    invoke_map("-t")
    assert_true(not vim.api.nvim_win_is_valid(bar) and visible_toggleterm_window_count() == 0,
      "closing integrated terminal left part of its panel behind")
  end, debug.traceback)

  if agent_buf and vim.api.nvim_buf_is_valid(agent_buf) then
    vim.api.nvim_buf_delete(agent_buf, { force = true })
  end
  close_toggleterm_terminals()
  vim.g.luanphan_global_settings_path = original_settings
  vim.g.luanphan_terminal_sessions_dir = original_sessions
  vim.o.shell = original_shell
  vim.env.ENV = original_env
  if vim.fn.isdirectory(old_cwd) == 1 then
    pcall(vim.cmd, "cd " .. vim.fn.fnameescape(old_cwd))
  end
  assert_true(ok, tostring(err))
end

local function test_worktree_switch_hides_toggleterm(repo, worktree)
  test_terminal_view_container(repo)
  vim.cmd("cd " .. vim.fn.fnameescape(repo))

  invoke_map("-t")
  wait_until("toggleterm open", function()
    return visible_toggleterm_window_count() > 0
  end, 3000)

  worktree_test_api().switch_to(worktree)
  local expected = realpath(worktree)
  wait_until("worktree cwd", function()
    return realpath(vim.fn.getcwd()) == expected
  end, 10000)
  assert_true(visible_toggleterm_window_count() == 0, "toggleterm window remained visible after worktree switch")
  close_toggleterm_terminals()
end

return {
  test_tmux_floating_terminal = test_tmux_floating_terminal,
  test_tmux_sessions_stay_loaded = test_tmux_sessions_stay_loaded,
  test_tmux_resize_rebuilds_inline_output = test_tmux_resize_rebuilds_inline_output,
  test_tmux_paint_keeps_split_escape_sequence = test_tmux_paint_keeps_split_escape_sequence,
  test_drawn_cursor_follows_painted_cell = test_drawn_cursor_follows_painted_cell,
  test_terminal_reports_colorscheme_colors = test_terminal_reports_colorscheme_colors,
  test_tmux_split_window_keeps_cursor = test_tmux_split_window_keeps_cursor,
  test_tmux_repaint_recovers_under_output = test_tmux_repaint_recovers_under_output,
  test_tmux_frame_restores_scroll_region = test_tmux_frame_restores_scroll_region,
  test_tmux_frame_keeps_pending_wrap = test_tmux_frame_keeps_pending_wrap,
  test_terminal_record_dump = test_terminal_record_dump,
  test_terminal_record_limits = test_terminal_record_limits,
  test_terminal_record_traces_grid_change = test_terminal_record_traces_grid_change,
  test_agent_tab_switch_keeps_terminal_grid = test_agent_tab_switch_keeps_terminal_grid,
  test_claude_title_reports_status = test_claude_title_reports_status,
  test_agent_icon_colors = test_agent_icon_colors,
  test_terminal_view_container = test_terminal_view_container,
  test_worktree_switch_hides_toggleterm = test_worktree_switch_hides_toggleterm,
}
