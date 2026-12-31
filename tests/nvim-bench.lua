-- Isolated Neovim performance benchmark covering:
--   1. Agents panel toggle (<leader>a) with 15 herdr-core panes (quiet + under FSEvents churn)
--   2. Workspace switching (Cmd+1 / Cmd+2 with nvim-tree closed & open, plus direct switch_to)
--   3. Git diff (<leader>gd) on a 25-file dirty repository (cold + warm)
--   4. Jump & navigate around (<C-o>/<C-i>, <C-d>/<C-u>, split/buffer switches) under active
--      FSEvents & .git/ churn, plus active uv.fs_event watcher counts.
--
-- Always run through `make nvim-bench` / `tests/run-nvim-bench.sh` so herdr-core, state, and
-- agent usage sources are completely isolated from live sessions.

local api, uv = vim.api, vim.uv

assert(vim.env.NVIM_BENCH_ISOLATED == "1", "refusing to run unisolated; use `make nvim-bench`")
local root = assert(vim.env.BENCH_ROOT ~= "" and vim.env.BENCH_ROOT, "BENCH_ROOT must be set")
assert(vim.env.XDG_STATE_HOME and vim.env.XDG_STATE_HOME:find(root, 1, true) == 1,
  "XDG_STATE_HOME must be isolated under BENCH_ROOT")
assert(vim.env.LUANPHAN_AGENT_HC_SESSION and vim.env.LUANPHAN_AGENT_HC_SESSION ~= "",
  "LUANPHAN_AGENT_HC_SESSION must be isolated")

local hc = assert(vim.env.HC_BIN ~= "" and vim.env.HC_BIN, "HC_BIN must be set")
local out_path = assert(vim.env.NVIM_BENCH_OUT ~= "" and vim.env.NVIM_BENCH_OUT, "NVIM_BENCH_OUT must be set")
local churn_flag = root .. "/churn.on"

for _, kind in ipairs({ "codex", "cursor", "claude", "grok", "terminal" }) do
  vim.g["luanphan_" .. kind .. "_sessions_dir"] = vim.env.XDG_STATE_HOME .. "/sess-" .. kind
end
vim.g.luanphan_recent_paths_file = vim.env.XDG_STATE_HOME .. "/recent-paths.json"
vim.g.luanphan_default_agent_file = vim.env.XDG_STATE_HOME .. "/default-agent"
vim.o.columns, vim.o.lines = 200, 55

-- Keep raw handles for fixture setup so setup never pollutes scenario counters.
local raw_vim_system = vim.system
local raw_fn_system = vim.fn.system
local raw_fn_systemlist = vim.fn.systemlist
local raw_jobstart = vim.fn.jobstart
local raw_popen = io.popen

local counts = { sync_spawns = 0, async_spawns = 0 }
local counting = false

vim.fn.system = function(...)
  if counting then counts.sync_spawns = counts.sync_spawns + 1 end
  return raw_fn_system(...)
end
vim.fn.systemlist = function(...)
  if counting then counts.sync_spawns = counts.sync_spawns + 1 end
  return raw_fn_systemlist(...)
end
vim.fn.jobstart = function(...)
  if counting then counts.async_spawns = counts.async_spawns + 1 end
  return raw_jobstart(...)
end
io.popen = function(...)
  if counting then counts.sync_spawns = counts.sync_spawns + 1 end
  return raw_popen(...)
end
vim.system = function(cmd, opts, on_exit)
  local active = counting
  local obj = raw_vim_system(cmd, opts, on_exit)
  if active then counts.async_spawns = counts.async_spawns + 1 end
  if type(obj) == "table" and type(obj.wait) == "function" then
    local orig_wait = obj.wait
    obj.wait = function(self, ...)
      if counting then
        counts.sync_spawns = counts.sync_spawns + 1
        if active and counts.async_spawns > 0 then counts.async_spawns = counts.async_spawns - 1 end
      end
      return orig_wait(self, ...)
    end
  end
  return obj
end

local function active_fs_event_watchers()
  local n = 0
  uv.walk(function(handle)
    if uv.handle_get_type(handle) == "fs_event" and uv.is_active(handle) then
      n = n + 1
    end
  end)
  return n
end

local function set_churn(enabled)
  if enabled then
    local fd = uv.fs_open(churn_flag, "w", 420)
    if fd then uv.fs_close(fd) end
    vim.wait(60, function() return false end, 10)
  else
    uv.fs_unlink(churn_flag)
    vim.wait(40, function() return false end, 10)
  end
end

local function percentile(sorted, p)
  if #sorted == 0 then return 0 end
  local idx = math.max(1, math.min(#sorted, math.ceil(#sorted * p)))
  return sorted[idx]
end

local function round2(v)
  return math.floor(v * 100 + 0.5) / 100
end

local function summarize(samples, sync_spawns, async_spawns, extra)
  local sorted = vim.list_extend({}, samples)
  table.sort(sorted)
  local res = {
    runs = #sorted,
    min_ms = round2(sorted[1] or 0),
    p50_ms = round2(percentile(sorted, 0.50)),
    p95_ms = round2(percentile(sorted, 0.95)),
    max_ms = round2(sorted[#sorted] or 0),
    sync_spawns = sync_spawns,
    async_spawns = async_spawns,
  }
  if extra then
    for k, v in pairs(extra) do res[k] = v end
  end
  return res
end

local function measure(runs, fn, between)
  local samples = {}
  counts.sync_spawns, counts.async_spawns = 0, 0
  for i = 1, runs do
    counting = true
    local t0 = uv.hrtime()
    fn(i)
    local dt = (uv.hrtime() - t0) / 1e6
    counting = false
    samples[#samples + 1] = dt
    if between then between(i) end
  end
  return summarize(samples, counts.sync_spawns, counts.async_spawns)
end

-- Build isolated fixtures: 30 recent folders + 3 git workspaces (ws-1 & ws-2 with 5 Lua files,
-- ws-3 with 25 dirty files for git diff) + 15 background herdr-core agent panes.
local hc_env = {
  HC_SESSION = vim.env.LUANPHAN_AGENT_HC_SESSION,
  XDG_STATE_HOME = vim.env.XDG_STATE_HOME,
}

local recents = {}
for i = 1, 30 do
  local d = root .. "/recent-" .. i
  vim.fn.mkdir(d, "p")
  recents[i] = d
end
local rf = assert(io.open(vim.g.luanphan_recent_paths_file, "w"))
rf:write(vim.json.encode(recents) .. "\n")
rf:close()

local function init_git_repo(dir)
  vim.fn.mkdir(dir, "p")
  raw_vim_system({ "git", "init", "-q", "-b", "main" }, { cwd = dir }):wait()
  raw_vim_system({ "git", "config", "user.email", "bench@example.com" }, { cwd = dir }):wait()
  raw_vim_system({ "git", "config", "user.name", "Bench" }, { cwd = dir }):wait()
end

local dirs = {}
for w = 1, 2 do
  local d = root .. "/ws-" .. w
  init_git_repo(d)
  for f = 1, 5 do
    local fh = assert(io.open(d .. "/mod_" .. f .. ".lua", "w"))
    for ln = 1, 300 do
      fh:write(string.format("local v_%d = %d -- example workspace %d file %d\n", ln, ln, w, f))
    end
    fh:close()
  end
  raw_vim_system({ "git", "add", "." }, { cwd = d }):wait()
  raw_vim_system({ "git", "commit", "-q", "-m", "init" }, { cwd = d }):wait()
  dirs[w] = d
end

-- Workspace 3: 25 dirty files (modified + untracked) for realistic <leader>gd benchmarking.
local diff_dir = root .. "/ws-diff"
init_git_repo(diff_dir)
for f = 1, 20 do
  local fh = assert(io.open(diff_dir .. "/file_" .. f .. ".lua", "w"))
  for ln = 1, 80 do
    fh:write(string.format("local line_%d = %d\n", ln, ln))
  end
  fh:close()
end
raw_vim_system({ "git", "add", "." }, { cwd = diff_dir }):wait()
raw_vim_system({ "git", "commit", "-q", "-m", "base" }, { cwd = diff_dir }):wait()
for f = 1, 20 do
  local fh = assert(io.open(diff_dir .. "/file_" .. f .. ".lua", "a"))
  fh:write("local modified = true\n")
  fh:close()
end
for f = 1, 5 do
  local fh = assert(io.open(diff_dir .. "/new_" .. f .. ".lua", "w"))
  fh:write("local untracked = true\n")
  fh:close()
end
dirs[3] = diff_dir

-- Spawn 15 herdr-core agent panes (5 per workspace).
for w = 1, 3 do
  local d = dirs[w]
  for p = 1, 5 do
    local meta = vim.json.encode({
      cwd = d,
      workspace = d,
      kind = "terminal",
      label = string.format("agent-%d-%d", w, p),
      page = "p" .. p,
    })
    local launch = raw_vim_system({
      hc, "run", "--bg", "--json", "--rm", "--no-parent", "--no-notify",
      "--cwd", d,
      "--label", "luanphan-panel=agents",
      "--label", "luanphan=" .. meta,
      "--", "/bin/sh", "-c", "sleep 120",
    }, { env = hc_env, text = true }):wait()
    assert(launch.code == 0, "herdr-core run failed: " .. tostring(launch.stderr or launch.stdout))
  end
end

local switch = require("luanphan.worktree.switch")
local agents = require("luanphan.agents.main")
local wb = require("luanphan.view_container.window_bar")

-- Build realistic open files + jumplists in ws-1 and ws-2.
local function seed_workspace(dir)
  vim.cmd("clearjumps")
  for f = 1, 5 do
    vim.cmd.edit(dir .. "/mod_" .. f .. ".lua")
    pcall(api.nvim_win_set_cursor, 0, { f * 30, 0 })
  end
end

vim.cmd.cd(dirs[1])
seed_workspace(dirs[1])
switch.switch_to(dirs[2], "worktree")
seed_workspace(dirs[2])
switch.switch_to(dirs[1], "worktree")

local results = {
  scenarios = {},
  watchers = {},
}

-- ============================================================================
-- 1. Agents panel toggle (<leader>a) with 15 herdr-core panes (quiet + churn)
-- ============================================================================
agents.toggle() -- warm initial adoption & layout
vim.cmd("redraw")
vim.wait(150, function() return false end, 10)
agents.toggle() -- hide
vim.cmd("redraw")
vim.wait(50, function() return false end, 10)

local show_samples, hide_samples = {}, {}
local show_sync, show_async, hide_sync, hide_async = 0, 0, 0, 0
for _ = 1, 8 do
  counts.sync_spawns, counts.async_spawns = 0, 0
  counting = true
  local t0 = uv.hrtime()
  agents.toggle()
  vim.cmd("redraw")
  show_samples[#show_samples + 1] = (uv.hrtime() - t0) / 1e6
  counting = false
  show_sync = show_sync + counts.sync_spawns
  show_async = show_async + counts.async_spawns

  counts.sync_spawns, counts.async_spawns = 0, 0
  counting = true
  local t1 = uv.hrtime()
  agents.toggle()
  vim.cmd("redraw")
  hide_samples[#hide_samples + 1] = (uv.hrtime() - t1) / 1e6
  counting = false
  hide_sync = hide_sync + counts.sync_spawns
  hide_async = hide_async + counts.async_spawns
end
results.scenarios.agents_show_15 = summarize(show_samples, show_sync, show_async)
results.scenarios.agents_hide_15 = summarize(hide_samples, hide_sync, hide_async)

-- Same <leader>a show under active FSEvents + .git/ background churn.
set_churn(true)
local churn_show = {}
local churn_sync, churn_async = 0, 0
for _ = 1, 6 do
  counts.sync_spawns, counts.async_spawns = 0, 0
  counting = true
  local t0 = uv.hrtime()
  agents.toggle()
  vim.cmd("redraw")
  churn_show[#churn_show + 1] = (uv.hrtime() - t0) / 1e6
  counting = false
  churn_sync = churn_sync + counts.sync_spawns
  churn_async = churn_async + counts.async_spawns
  agents.toggle()
  vim.cmd("redraw")
end
set_churn(false)
results.scenarios.agents_show_15_churn = summarize(churn_show, churn_sync, churn_async)

-- ============================================================================
-- 2. Workspace switching: Cmd+1 / Cmd+2 (tree closed & open) + direct switch_to
-- ============================================================================
agents.toggle()
vim.cmd("redraw")
vim.wait(100, function() return false end, 10)
-- Warm one switch each way so both target panes are attached.
wb.focus_window(2); vim.cmd("redraw"); vim.wait(100, function() return false end, 10)
wb.focus_window(1); vim.cmd("redraw"); vim.wait(100, function() return false end, 10)

results.scenarios.workspace_cmd12_closed = measure(8, function(i)
  wb.focus_window((i % 2 == 1) and 2 or 1)
  vim.cmd("redraw")
end, function()
  vim.wait(90, function() return false end, 10)
end)

-- Now with nvim-tree open behind the agents panel.
agents.toggle()
require("luanphan.dependency_tree").toggle(require("nvim-tree.api"))
results.watchers.after_tree_open = active_fs_event_watchers()
agents.toggle()
vim.wait(90, function() return false end, 10)

results.scenarios.workspace_cmd12_tree_open = measure(6, function(i)
  wb.focus_window((i % 2 == 1) and 2 or 1)
  vim.cmd("redraw")
end, function()
  vim.wait(90, function() return false end, 10)
end)

-- Direct synchronous switch_to (picker path) with nvim-tree open.
agents.toggle()
vim.wait(50, function() return false end, 10)
results.scenarios.workspace_direct_switch = measure(6, function(i)
  switch.switch_to((i % 2 == 1) and dirs[2] or dirs[1], "worktree")
  vim.cmd("redraw")
end)

-- Close nvim-tree before git diff + navigation tests.
pcall(function()
  local tree_api = require("nvim-tree.api")
  if tree_api.tree.is_visible() then tree_api.tree.close() end
end)

-- ============================================================================
-- 3. Git diff (<leader>gd) on 25-file dirty repo (cold + warm)
-- ============================================================================
switch.switch_to(diff_dir, "worktree")
vim.cmd.edit(diff_dir .. "/file_1.lua")
vim.wait(100, function() return false end, 10)

local function open_git_diff()
  local map = vim.fn.maparg("<leader>gd", "n", false, true)
  if type(map) == "table" and type(map.callback) == "function" then
    map.callback()
  else
    api.nvim_feedkeys(vim.keycode("<leader>gd"), "xm", false)
  end
  vim.cmd("redraw")
end

local function close_git_diff()
  pcall(vim.cmd, "DiffviewClose")
  vim.cmd("redraw")
end

results.scenarios.git_diff_cold = measure(1, open_git_diff, function()
  vim.wait(80, function() return false end, 10)
  close_git_diff()
end)

results.scenarios.git_diff_warm = measure(5, open_git_diff, function()
  vim.wait(40, function() return false end, 10)
  close_git_diff()
end)

-- ============================================================================
-- 4. Jump & navigate around under active FSEvents + .git/ churn
-- ============================================================================
switch.switch_to(dirs[1], "worktree")
pcall(function() require("lazy").load({ plugins = { "gitsigns.nvim" } }) end)
vim.wait(150, function() return false end, 10)

set_churn(true)
-- Wait briefly so any active fs_event watchers would receive churn events and spawn git.
vim.wait(150, function() return false end, 10)
results.watchers.during_nav_churn = active_fs_event_watchers()

-- First-time <C-o> jumps into restored jumplist files (exercises lazy FileType/Treesitter init).
results.scenarios.nav_jumps_cold_churn = measure(4, function()
  api.nvim_feedkeys(vim.keycode("<C-o>"), "nx", false)
  vim.cmd("redraw")
end)

-- Warm <C-i> / <C-o> jumps across already-initialized files under active FSEvents churn.
results.scenarios.nav_jumps_warm_churn = measure(8, function(i)
  local key = (i <= 4) and "<C-i>" or "<C-o>"
  api.nvim_feedkeys(vim.keycode(key), "nx", false)
  vim.cmd("redraw")
end)

-- Scroll (<C-d> / <C-u>) and switch between splits / buffers (BufEnter + WinEnter).
vim.cmd("vsplit " .. vim.fn.fnameescape(dirs[1] .. "/mod_2.lua"))
local wins = api.nvim_tabpage_list_wins(0)
results.scenarios.nav_scroll_and_wins_churn = measure(10, function(i)
  api.nvim_set_current_win(wins[(i % #wins) + 1])
  api.nvim_feedkeys(vim.keycode((i % 2 == 1) and "<C-d>" or "<C-u>"), "nx", false)
  vim.cmd("redraw")
end)
set_churn(false)

-- ============================================================================
-- 5. Saved sessions (250) & hidden bar:raise() workspace priority
-- ============================================================================
local pane_state = require("luanphan.view_container.pane_state")
local saved_dir = vim.g.luanphan_codex_sessions_dir
vim.fn.mkdir(saved_dir, "p")
for i = 1, 250 do
  local id = string.format("00000000-0000-4000-8000-%012d", i)
  local ws_dir = dirs[(i % 2) + 1]
  local fd = assert(uv.fs_open(saved_dir .. "/" .. id .. ".json", "w", 384))
  uv.fs_write(fd, vim.json.encode({
    thread_id = id,
    path = ws_dir,
    agent_label = "codex",
    last_used = 1700000000 + i,
  }) .. "\n", -1)
  uv.fs_close(fd)
end
vim.wait(30, function() return false end, 10)
local accept_uuid = function(id) return id:match("^[0-9a-f%-]+$") ~= nil end
pane_state.list(saved_dir, accept_uuid) -- warm cache

results.scenarios.pane_state_list_250 = measure(21, function()
  pane_state.list(saved_dir, accept_uuid)
end)

local live_by_ws = {}
for _, item in ipairs(agents.instances(false)) do
  if item.bufnr and not live_by_ws[item.path] then live_by_ws[item.path] = item.bufnr end
end
local raise_bufs = { live_by_ws[dirs[1]], live_by_ws[dirs[2]] }
local agent_bar = agents.window_bar().bar
if agent_bar:visible() then agents.toggle(); vim.cmd("redraw") end
if raise_bufs[1] and raise_bufs[2] then
  results.scenarios.agents_raise_hidden_250 = measure(15, function(i)
    agent_bar:raise(raise_bufs[(i % 2) + 1])
  end)
end

-- Cleanly stop local terminal channels before exit.
local term_io = require("luanphan.view_container.terminal")
for _, item in ipairs(agents.instances(false)) do
  pcall(term_io.stop, item.bufnr)
end

local out_fh = assert(io.open(out_path, "w"))
out_fh:write(vim.json.encode(results) .. "\n")
out_fh:close()
vim.cmd("qa!")
