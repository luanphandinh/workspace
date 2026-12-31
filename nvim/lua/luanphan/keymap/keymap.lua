-- Basic keymaps and options
local remote_tunnel = require("luanphan.remote_tunnel")

vim.g.mapleader = " "
vim.g.maplocalleader = " "
vim.o.termguicolors = true -- enable true color support
vim.o.number = true
vim.o.relativenumber = true
vim.o.swapfile = false
vim.o.undodir = os.getenv("HOME") .. "/.vim/undodir"
vim.o.undofile = true
-- Display options
vim.o.cursorline = true
vim.o.scrolloff = 8
vim.o.signcolumn = "yes" -- always show the signcolumn on the left side
vim.o.synmaxcol = 300    -- avoid regex syntax stalls on long or minified lines
vim.o.wrap = false       -- no soft-wrap by default; toggle with -w or -W
vim.o.linebreak = true   -- when wrap is on, break at word boundaries, not mid-word
require("luanphan.editor_window").remember_defaults()
require("luanphan.editor_window").guard()
vim.o.cmdheight = 1

-- Statusline with LSP progress
local lsp_progress_tokens = {} -- track active progress tokens

local function redraw_statusline()
  pcall(vim.cmd, "redrawstatus")
end

local function clear_lsp_progress_tokens()
  if next(lsp_progress_tokens) == nil then
    return
  end
  lsp_progress_tokens = {}
  redraw_statusline()
end

local lsp_progress_group = vim.api.nvim_create_augroup("LuanphanStatuslineLspProgress", { clear = true })

vim.api.nvim_create_autocmd("LspProgress", {
  group = lsp_progress_group,
  callback = function(ev)
    local data = ev.data
    if not data or not data.params or not data.params.value then return end
    local val = data.params.value
    local client = vim.lsp.get_client_by_id(data.client_id)
    local name = client and client.name or ""
    local token = data.params.token
    local key = name .. ":" .. tostring(token)
    if val.kind == "end" then
      lsp_progress_tokens[key] = nil
    else
      local pct = val.percentage and (val.percentage .. "%") or ""
      local text = string.format("[%s] %s %s %s", name, val.title or "", val.message or "", pct)
      -- A single % starts a statusline item.
      lsp_progress_tokens[key] = text:gsub("%%", "%%%%")
    end
    redraw_statusline()
  end,
})

vim.api.nvim_create_autocmd("User", {
  group = lsp_progress_group,
  pattern = "LuanphanWorktreeSwitchPre",
  callback = clear_lsp_progress_tokens,
})

vim.api.nvim_create_autocmd({ "DirChangedPre", "DirChanged" }, {
  group = lsp_progress_group,
  callback = clear_lsp_progress_tokens,
})

function _G.statusline()
  local bt = vim.bo.buftype
  local tunnel = remote_tunnel.statusline()
  if bt == "nofile" or bt == "prompt" or bt == "terminal" then
    return " %f" .. (tunnel ~= "" and ("%=" .. tunnel .. " ") or "")
  end
  -- show the most recent active progress token
  local progress = ""
  for _, msg in pairs(lsp_progress_tokens) do
    progress = msg
  end
  local parts = {
    " %f",                  -- filename
    "%m",                   -- modified flag
    "%r",                   -- readonly flag
    "  %{&filetype}",       -- filetype
    "%=",                   -- right align
    tunnel ~= "" and (tunnel .. "  ") or "",
    progress ~= "" and (progress .. "  ") or "",
    "%l:%c ",               -- line:col
  }
  return table.concat(parts)
end

vim.o.statusline = "%!v:lua.statusline()"

-- Navigation
vim.keymap.set("n", "n", "nzzzv", { silent = true })
vim.keymap.set("n", "N", "Nzzzv", { silent = true })

vim.keymap.set("n", "<C-d>", "<C-d>zz", { silent = true })
vim.keymap.set("n", "<C-u>", "<C-u>zz", { silent = true })
vim.keymap.set("n", "J", "mzJ`z", { silent = true })
vim.keymap.set("v", "J", ":m '>+1<CR>gv=gv")
vim.keymap.set("v", "K", ":m '<-2<CR>gv=gv")

-- Clipboard / edit operators
vim.keymap.set("n", "<leader>y", "\"+y")
vim.keymap.set("v", "<leader>y", "\"+y")

vim.keymap.set("v", "<leader>d", "\"_d")
vim.keymap.set("x", "<leader>p", "\"_dP")

-- Window / terminal navigation
vim.keymap.set("n", "-t", function() require("luanphan.terminal").toggle() end, { desc = "Terminal" })
-- On a file tile of a panel: the file moves to the editor. Anywhere else on a panel: the editor.
-- In the editor: back to the panel, with the file in its editor tile.
vim.keymap.set("n", "<leader>o", function()
  if require("luanphan.view_container.editor").open_in_main() then return end
  local views = require("luanphan.view_container")
  if vim.api.nvim_win_get_config(0).relative ~= "" then return views.focus_editor() end
  views.back_from_editor()
end, { desc = "Swap the file between the editor and the panel's editor tile" })
local bound_editor_tile_keys = {}
local function clear_editor_tile_keys()
  for _, key in ipairs(bound_editor_tile_keys) do
    pcall(vim.keymap.del, "n", key)
  end
  bound_editor_tile_keys = {}
end
local function map_editor_tile_key(key, action, value, fallback, tracked)
  if not key or key == "" then return end
  vim.keymap.set("n", key, function()
    local editor = package.loaded["luanphan.view_container.editor"]
    if editor and editor.handle_key(action, value) then return "<Ignore>" end
    return fallback or key
  end, { expr = true, silent = true })
  if tracked then bound_editor_tile_keys[#bound_editor_tile_keys + 1] = key end
end
local function apply_view_container_navigation_keys()
  clear_editor_tile_keys()
  local nav = require("luanphan.keybindings").read().view_container_navigation
  for _, direction in ipairs({ "h", "j", "k", "l" }) do
    vim.keymap.set("n", "<C-" .. direction .. ">", "<C-w>" .. direction, { silent = true })
  end
  for direction, name in pairs({ h = "left", j = "down", k = "up", l = "right" }) do
    local focus_key = nav["focus_pane_" .. name]
    if focus_key then
      local ctrl_dir = focus_key:match("^<C%-([hjkl])>$")
      map_editor_tile_key(focus_key, "navigate", direction, ctrl_dir and ("<C-w>" .. ctrl_dir) or nil, true)
    end
    map_editor_tile_key(nav["move_pane_" .. name], "move", direction, nil, true)
  end
  for _, field in ipairs({ "cycle_tab", "next_tab", "next_tab_insert" }) do
    map_editor_tile_key(nav[field], "cycle", 1, nil, true)
  end
  for _, field in ipairs({ "cycle_tab_prev", "prev_tab", "prev_tab_insert" }) do
    map_editor_tile_key(nav[field], "cycle", -1, nil, true)
  end
  map_editor_tile_key(nav.cycle_pane, "tile", 1, nil, true)
  map_editor_tile_key(nav.cycle_pane_prev, "tile", -1, nil, true)
end
apply_view_container_navigation_keys()
require("luanphan.keybindings").on_change(apply_view_container_navigation_keys)
-- Cmd+digit: sent by Neovide, and by a terminal that reports the Cmd key (kitty).
for index = 1, 9 do
  vim.keymap.set({ "n", "t" }, "<D-" .. index .. ">", function()
    require("luanphan.view_container.window_bar").focus_window(index)
  end, { silent = true, desc = "Focus window " .. index })
end
for index = 1, 9 do map_editor_tile_key("g" .. index, "tab", index) end
-- Neovim sends a <C-i> that has no mapping of its own to the <Tab> mapping: on an editor tile it
-- would go to the next tab instead of jumping forward.
vim.keymap.set("n", "<C-i>", "<C-i>", { desc = "Jump forward" })

vim.keymap.set("n", "<leader>sk", function()
  require("luanphan.keybindings").open_editor()
end, { desc = "Key bindings" })

-- |CTRL-W_o| like |:only| but keep nvim-tree / NERDTree sidebar if open
local only_keep_tree = require("luanphan.win_only_tree").only_keep_tree
vim.keymap.set("n", "<C-w>o", only_keep_tree, { desc = "Close other windows (keep NvimTree + current)" })
vim.keymap.set("n", "<C-w><C-o>", only_keep_tree, { desc = "Close other windows (keep NvimTree + current)" })

-- Terminal mode: escape terminal and switch windows
vim.keymap.set("t", "<C-h>", "<C-\\><C-n><C-w>h", { desc = "Exit terminal and go left" })
vim.keymap.set("t", "<C-l>", "<C-l>", { desc = "Send clear screen to terminal" })
-- Keep <C-j>/<C-k> available to terminal programs for newline and line editing.
vim.keymap.set("t", "<Esc>", "<C-\\><C-n>", { desc = "Exit terminal mode" })
vim.keymap.set("t", "<C-]>", function()
  require("luanphan.view_container.terminal").send(vim.api.nvim_get_current_buf(), "\x1b")
end, { desc = "Send Esc to terminal process" })

-- Search
vim.keymap.set("n", "-1", function()
  require("luanphan.telescope_grep_opts").toggle_case_sensitive()
end, { desc = "Live grep case sensitivity" })
vim.keymap.set("n", "-2", function()
  require("luanphan.telescope_grep_opts").toggle_regex()
end, { desc = "Live grep regex" })
vim.keymap.set("n", "<leader>sl", function()
  require("luanphan.terminal_references").toggle()
end, { desc = "Terminal reference links" })

vim.keymap.set("n", "<leader>gr", function()
  require("luanphan.git_remote").open_current_file()
end, { desc = "Open current file on git remote" })

-- Diagnostics
vim.keymap.set("n", "<leader>d", function()
  vim.diagnostic.open_float(nil, { focus = false })
end, { desc = "Show diagnostic at line" })

-- Buffers
vim.keymap.set("n", "<leader>kw", function()
  require("luanphan.buffer_only").close_other_file_buffers()
end, { desc = "Close other files (keep active buffer, tree, terminals, AI)" })
vim.keymap.set("n", "<leader>kW", function()
  require("luanphan.buffer_only").close_other_file_buffers({ force = true })
end, { desc = "Close other files (!) discard unsaved in closed buffers" })

-- Config
-- Full reload: luafile init (not :source — that is for Vimscript; init.lua needs :luafile).
-- Some plugins cache state after setup; restart Neovim if maps stay wrong.
vim.keymap.set("n", "<leader>src", function()
  for k in pairs(package.loaded) do
    if k:match("^luanphan") then
      package.loaded[k] = nil
    end
  end

  local init = vim.fn.expand("$MYVIMRC")
  if init == "" then
    vim.notify("$MYVIMRC is empty", vim.log.levels.ERROR)
    return
  end

  if init:lower():match("%.lua$") then
    vim.cmd("luafile " .. vim.fn.fnameescape(init))
  else
    vim.cmd("source " .. vim.fn.fnameescape(init))
  end

  print("Config reloaded!")
end, { desc = "Config" })

-- LSP
vim.keymap.set("n", "<leader>srl", "<cmd>lsp restart<cr>", { desc = "LSP" })

-- Go test keymaps (only in Go files)
vim.api.nvim_create_autocmd("FileType", {
  group = vim.api.nvim_create_augroup("LuanphanGoTestKeymaps", { clear = true }),
  pattern = "go",
  callback = function()
    local go = require("luanphan.plugins.go")
    vim.keymap.set("n", "<leader>gtc", go.run_go_test_at_cursor, { buffer = true, desc = "Run Go test at cursor" })
    vim.keymap.set("n", "<leader>gtf", go.run_go_test_file, { buffer = true, desc = "Run Go test file" })
    vim.keymap.set("n", "<leader>gtp", go.run_go_test_package, { buffer = true, desc = "Run Go test package" })
  end,
})

-- Files
local function new_buffer()
  local current_win = vim.api.nvim_get_current_win()
  local current_buf = vim.api.nvim_win_get_buf(current_win)
  if vim.bo[current_buf].filetype ~= "NvimTree" then
    vim.cmd("enew")
    return
  end

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if win ~= current_win and vim.bo[buf].buftype == "" and vim.bo[buf].filetype ~= "NvimTree" then
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, false))
      return
    end
  end

  require("luanphan.editor_window").open("rightbelow vnew")
end

-- On a panel (agents, terminal): the new buffer opens in its editor tile.
vim.keymap.set("n", "<leader>nb", function()
  if require("luanphan.view_container.editor").open_new() then return end
  new_buffer()
end, { desc = "New buffer" })

local function toggle_file_diff()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_get_option_value("diff", { win = win }) then
      vim.cmd("windo diffoff")
      return
    end
  end

  vim.cmd("windo diffthis")
end

vim.keymap.set("n", "-d", toggle_file_diff, { desc = "File diff" })

local function open_csvlens_preview(file)
  if vim.fn.executable("csvlens") ~= 1 then
    vim.notify("csvlens is not installed", vim.log.levels.WARN)
    return
  end

  local width = math.max(80, math.floor(vim.o.columns * 0.9))
  local height = math.max(20, math.floor(vim.o.lines * 0.85))
  width = math.min(width, vim.o.columns)
  height = math.min(height, vim.o.lines - 2)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.b[buf].luanphan_csvlens_preview = true

  local win
  win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = "single",
    title = " csvlens ",
    title_pos = "center",
  })

  local function close()
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  vim.keymap.set("n", "q", close, { buffer = buf, silent = true })
  vim.keymap.set("t", "<C-q>", [[<C-\><C-n>:close<cr>]], { buffer = buf, silent = true })
  vim.keymap.set("t", "<Esc><Esc>", [[<C-\><C-n>]], { buffer = buf, silent = true })
  vim.keymap.set("t", "<C-h>", "<C-h>", { buffer = buf, silent = true })
  vim.keymap.set("t", "<C-l>", "<C-l>", { buffer = buf, silent = true })
  vim.fn.termopen({ "csvlens", file }, {
    on_exit = function()
      vim.schedule(close)
    end,
  })
  vim.schedule(function()
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_set_current_win(win)
      vim.cmd("normal! i")
    end
  end)
end

local function preview_file()
  local file = vim.fn.expand("%:p")
  if file == "" then
    vim.notify("No file to preview", vim.log.levels.WARN)
    return
  end

  local ft = vim.bo.filetype
  local ext = vim.fn.fnamemodify(file, ":e"):lower()
  if ft == "markdown" or ft == "rmd" or ext == "md" or ext == "markdown" or ext == "rmd" then
    local bufnr = vim.api.nvim_get_current_buf()
    if vim.b[bufnr].MarkdownPreviewToggleBool == 1 then
      vim.b[bufnr].MarkdownPreviewToggleBool = 0
      vim.g.mkdp_clients_active = 0
      pcall(vim.api.nvim_buf_call, bufnr, function()
        pcall(vim.fn["mkdp#autocmd#clear_buf"])
      end)

      local function find_preview_channel()
        for _, channel in ipairs(vim.api.nvim_list_chans()) do
          if channel.mode == "rpc" and channel.stream == "job" then
            for _, arg in ipairs(channel.argv or {}) do
              if tostring(arg):find("markdown-preview.nvim", 1, true) then
                return channel.id
              end
            end
          end
        end
      end

      local function stop_preview_job(attempt)
        local channel = find_preview_channel()
        if not channel or channel <= 0 then
          if attempt < 10 then
            vim.defer_fn(function()
              stop_preview_job(attempt + 1)
            end, 20)
          end
          return
        end

        pcall(vim.rpcnotify, channel, "close_all_pages")
        vim.schedule(function()
          pcall(vim.fn.jobstop, channel)
        end)
      end

      stop_preview_job(1)
      return
    end

    local ok, err = pcall(vim.cmd, "MarkdownPreview")
    if not ok then
      vim.notify("Markdown preview failed: " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    vim.b[bufnr].MarkdownPreviewToggleBool = 1
    return
  end

  if ft == "csv" or ext == "csv" then
    open_csvlens_preview(file)
    return
  end

  vim.notify("No preview configured for " .. (ft ~= "" and ft or ext), vim.log.levels.WARN)
end

vim.keymap.set("n", "<leader>fp", preview_file, { desc = "Preview file" })

vim.keymap.set("n", "<leader>fs", function()
  if vim.bo.filetype == "image" then
    vim.notify("An image is not written from Neovim", vim.log.levels.WARN)
    return
  end
  if vim.fn.bufname() == "" then
    -- New buffer without name - prompt for filename
    local filename = vim.fn.input("Save as: ")
    if filename ~= "" then
      vim.cmd("noautocmd write " .. vim.fn.fnameescape(filename))
    end
  else
    vim.cmd("noautocmd write")
  end
end, { desc = "Save current file" })

vim.keymap.set("n", "<leader>fS", "<cmd>wa<cr>", { desc = "Save all files" })

-- Force-reload the current buffer from disk. `:edit!` re-reads the file and
-- discards any unsaved in-buffer changes — useful when an external tool
-- (formatter, codegen, git checkout) has rewritten the file on disk.
vim.keymap.set("n", "<leader>fL", "<cmd>edit!<cr>", { desc = "Reload from disk" })

-- UI
vim.keymap.set("n", "-w", function()
  local enabled = not vim.wo.wrap
  vim.wo.wrap = enabled
  vim.notify("wrap: " .. (enabled and "on" or "off") .. " (current window)", vim.log.levels.INFO)
end, { desc = "Word wrap (current window)" })

vim.keymap.set("n", "-W", function()
  local enabled = not vim.wo.wrap
  vim.o.wrap = enabled
  require("luanphan.editor_window").set_default("wrap", enabled)

  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      vim.wo[win].wrap = enabled
    end
  end

  vim.notify("wrap: " .. (enabled and "on" or "off") .. " (all windows)", vim.log.levels.INFO)
end, { desc = "Word wrap (all windows)" })
