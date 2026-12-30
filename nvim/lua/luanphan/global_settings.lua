local M = {}

local function one_of(...)
  local allowed = { ... }
  return function(value) return vim.tbl_contains(allowed, value) end
end
local function percent(value) return value >= 1 and value <= 100 end
local function more_than_half(value) return value > 50 and value < 100 end
local function count(value) return value >= 1 and value % 1 == 0 end
local function scrollback_count(value) return value >= 1 and value <= 100000 and value % 1 == 0 end
local function positive(value) return value > 0 end
local function non_negative(value) return value >= 0 end
local function non_negative_int(value) return value >= 0 and value % 1 == 0 end

local display_style = one_of("tabs", "tile")
local direction = one_of("vertical", "horizontal")
local TILE_SHIFT_COMMENT =
  "# <leader>> gives the tiles on the left this percentage of the width, <leader>< the ones on the right."
local SINGLE_PANE_RATIO_COMMENT =
  "# When a tab has one pane on a wide screen, cap its width to this multiple of its height and center it (0 disables)."
local SINGLE_PANE_MIN_SPLIT_COMMENT =
  "# On split from a centered pane, keep its width when at least this many columns remain for the new pane (0 always splits 50/50)."
local PRIORITIZE_COMMENT =
  "# An agent that starts working or finishes moves its workspace to the top; one that finishes is highlighted until you go back to it."
local USAGE_COMMENT = "# Above the agents sidebar: how much of this agent's plan is used."
local USAGE_SHOW_COMMENT = '# "used" or "left": 15% used is 85% left.'
local used_or_left = one_of("used", "left")

-- The section of an agent whose plan has a limit for the week and one for the session.
local function usage_windows(name)
  return {
    name = name,
    { "enabled", true, comment = USAGE_COMMENT },
    { "weekly", true, comment = "# The week's limit appears in gray after the session's." },
    { "session", true },
    { "show", "used", used_or_left, comment = USAGE_SHOW_COMMENT },
  }
end

-- Every section and setting, in the order they are written: { key, default, check of a value }.
-- Dotted names map to nested TOML tables. A value of another type or failing `check` is ignored.
local SECTIONS = {
  {
    name = "navigation",
    { "max_recent_folders", 5, count },
    { "jump_history", false,
      comment = "# <C-o> and <C-i> go back and forth between the workspaces and tabs you used; the sidebar numbers them." },
  },
  {
    name = "git.diff",
    { "ignore_repositories", {} },
  },
  {
    name = "agents",
    { "backend", "herdr", one_of("herdr", "tmux"),
      comment = '# Agent terminals: "herdr" (herdr-core) or "tmux". Applies after a restart.' },
    { "prioritize_tasks", true, comment = PRIORITIZE_COMMENT },
    { "scrollback", 3000, scrollback_count,
      comment = "# Scrollback lines kept per terminal pane (1..100000; lower uses less RAM and attaches faster)." },
    { "idle_detach_minutes", 5, non_negative,
      comment = "# Detach hidden agent panes after this many minutes off-screen to save RAM and CPU (0 disables)." },
  },
  {
    name = "agents.layout",
    { "bar", "vertical", direction },
    { "total_width", 90, percent, comment = "# Percentage of the editor width." },
    { "sidebar_width", 31, percent,
      comment = "# Percentages of the total float width. Unused width becomes the gap." },
    { "pane_width", 69, percent },
    { "tile_shift", 70, more_than_half, comment = TILE_SHIFT_COMMENT },
  },
  {
    name = "agents.pane.agent",
    { "width_ratio", 2.5, non_negative, comment = SINGLE_PANE_RATIO_COMMENT },
    { "min_split_width", 50, non_negative_int, comment = SINGLE_PANE_MIN_SPLIT_COMMENT },
  },
  {
    name = "agents.pane.terminal",
    { "width_ratio", 2.5, non_negative, comment = SINGLE_PANE_RATIO_COMMENT },
    { "min_split_width", 0, non_negative_int, comment = SINGLE_PANE_MIN_SPLIT_COMMENT },
  },
  usage_windows("agents.usage.codex"),
  usage_windows("agents.usage.claude"),
  {
    name = "agents.usage.cursor",
    { "enabled", true, comment = USAGE_COMMENT },
    { "detail", true, comment = "# The month's amounts in gray after the percentage: $120/$500, or 120/500 requests." },
    { "show", "used", used_or_left, comment = USAGE_SHOW_COMMENT },
  },
  {
    name = "agents.usage.grok",
    { "enabled", false,
      comment = "# Off by default when sharing Cursor's account; enable to show Grok's own usage (or disable [agents.usage.cursor])." },
    { "detail", true, comment = "# The month's amounts in gray after the percentage: $120/$500, or 120/500 requests." },
    { "show", "used", used_or_left, comment = USAGE_SHOW_COMMENT },
  },
  {
    name = "terminal.float",
    { "backend", "tmux", one_of("tmux", "shell") },
  },
  {
    name = "terminal.float.layout",
    { "bar", "vertical", direction },
    { "total_width", 100, percent },
    { "sidebar_width", 25, percent },
    { "pane_width", 75, percent },
    { "tile_shift", 70, more_than_half, comment = TILE_SHIFT_COMMENT },
  },
  {
    name = "terminal.split",
    { "style", "tabs", display_style, comment = '# Display style: "tabs" or "tile".' },
    { "bar", "horizontal", direction },
  },
  {
    name = "terminal.record",
    { "enabled", false,
      comment = "# Keep recent tmux terminal output in memory; :TerminalRecordDump writes it to a file." },
    { "max_mb", 64, positive },
  },
}

function M.config_path()
  return vim.g.luanphan_global_settings_path
    or (vim.env.NVIM_GLOBAL_SETTINGS_FILE ~= "" and vim.env.NVIM_GLOBAL_SETTINGS_FILE)
    or (vim.fn.stdpath("data") .. "/settings.toml")
end

-- Calls visit(section, key, text, index) for every line that is not empty or a comment. A heading
-- has neither key nor text; a line inside a list has only text.
local function each_line(lines, visit)
  local section
  for index, line in ipairs(lines) do
    local value = vim.trim((line:gsub("#.*$", "")))
    local heading = value:match("^%[([^%]]+)%]$")
    if heading then
      section = heading
      visit(section, nil, nil, index)
    elseif section and value ~= "" then
      local key, text = value:match("^([%w_]+)%s*=%s*(.*)$")
      visit(section, key, text or value, index)
    end
  end
end

-- The lines that write the settings of a section, but not those in `present`.
local function default_lines(section, present)
  local lines = {}
  for _, setting in ipairs(section) do
    local key, default = setting[1], setting[2]
    if not present[key] then
      if setting.comment then lines[#lines + 1] = setting.comment end
      local text = type(default) == "table" and "[]" or type(default) == "string" and '"' .. default .. '"'
        or tostring(default)
      lines[#lines + 1] = key .. " = " .. text
    end
  end
  return lines
end

-- Writes the file when it is missing, and adds the sections and settings it does not have yet.
function M.ensure_config(path)
  path = path or M.config_path()
  local exists = vim.fn.filereadable(path) == 1
  local lines = exists and vim.fn.readfile(path) or {}

  local present, last_line = {}, {}
  each_line(lines, function(section, key, _, index)
    present[section] = present[section] or {}
    if key then present[section][key] = true end
    last_line[section] = index
  end)

  local added = {}
  for _, section in ipairs(SECTIONS) do
    if present[section.name] then added[last_line[section.name]] = default_lines(section, present[section.name]) end
  end
  local result = {}
  for index, line in ipairs(lines) do
    result[#result + 1] = line
    vim.list_extend(result, added[index] or {})
  end
  for _, section in ipairs(SECTIONS) do
    if not present[section.name] then
      if #result > 0 and result[#result] ~= "" then result[#result + 1] = "" end
      result[#result + 1] = "[" .. section.name .. "]"
      vim.list_extend(result, default_lines(section, {}))
    end
  end

  if not exists or #result > #lines then
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local ok, code = pcall(vim.fn.writefile, result, path)
    if not ok or code ~= 0 then
      vim.notify("Could not write global settings: " .. tostring(code), vim.log.levels.WARN)
    end
  end
  return path
end

-- Layout code reads settings on every relayout, so parse the file only when it changes.
local cache = {}

local function file_stamp(path)
  local stat = vim.uv.fs_stat(path)
  return stat and ("%d.%d:%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size, stat.ino)
end

local function parse(text)
  if text == "true" or text == "false" then return text == "true" end
  return text:match('^"([^"]*)"$') or text:match("^'([^']*)'$") or tonumber(text)
end

local function nest(root, name)
  local node = root
  for part in name:gmatch("[^%.]+") do
    node[part] = node[part] or {}
    node = node[part]
  end
  return node
end

-- Read-only view of the cached settings table (no deepcopy). Callers must not mutate it.
function M.current(path)
  path = path or M.config_path()
  local cached = cache[path]
  if cached and cached.stamp == file_stamp(path) then return cached.settings end
  M.ensure_config(path)

  local settings, known = {}, {}
  for _, section in ipairs(SECTIONS) do
    local values = nest(settings, section.name)
    known[section.name] = { values = values }
    for _, setting in ipairs(section) do
      values[setting[1]] = vim.deepcopy(setting[2])
      known[section.name][setting[1]] = setting
    end
  end

  local ok, lines = pcall(vim.fn.readfile, path)
  local list
  each_line(ok and lines or {}, function(section, key, text)
    local setting = key and (known[section] or {})[key]
    if not text or key then list = nil end
    if setting and type(setting[2]) == "table" and vim.startswith(text, "[") then
      list = known[section].values[key]
    elseif setting then
      local value, check = parse(text), setting[3]
      if type(value) == type(setting[2]) and (not check or check(value)) then known[section].values[key] = value end
    end
    if list then
      for _, item in text:gmatch("([\"'])([^\"']+)%1") do list[#list + 1] = item end
      if text:find("%]") then list = nil end
    end
  end)

  cache[path] = { stamp = file_stamp(path), settings = settings }
  return settings
end

function M.read(path)
  return vim.deepcopy(M.current(path))
end

function M.section(name, path)
  local node = M.read(path)
  for part in name:gmatch("[^%.]+") do
    if type(node) ~= "table" then return nil end
    node = node[part]
  end
  return node
end

function M.max_recent_folders(path)
  return M.current(path).navigation.max_recent_folders
end

function M.diff_repo_ignores(path)
  return vim.deepcopy(M.current(path).git.diff.ignore_repositories)
end

function M.open_editor()
  require("luanphan.settings_editor").open(M.ensure_config(), {
    title = "Global Settings",
    filetype = "toml",
  })
end

return M
