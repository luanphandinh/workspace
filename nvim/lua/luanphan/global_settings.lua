local M = {}

local function one_of(...)
  local allowed = { ... }
  return function(value) return vim.tbl_contains(allowed, value) end
end
local function percent(value) return value >= 1 and value <= 100 end
local function more_than_half(value) return value > 50 and value < 100 end
local function count(value) return value >= 1 and value % 1 == 0 end
local function positive(value) return value > 0 end
local function non_negative(value) return value >= 0 end
local function non_negative_int(value) return value >= 0 and value % 1 == 0 end

local display_style = one_of("tabs", "tile")
local direction = one_of("vertical", "horizontal")
local TILE_SHIFT_COMMENT =
  "# <leader>> gives the tiles on the left this percentage of the width, <leader>< the ones on the right."
local AGENT_SINGLE_PANE_RATIO_COMMENT =
  "# When a tab has one agent pane on a wide screen, cap its width to this multiple of its height and center it (0 disables)."
local AGENT_SINGLE_PANE_MIN_SPLIT_COMMENT =
  "# On split from a centered agent pane, keep its width when at least this many columns remain for the new pane (0 always splits 50/50)."
local TERMINAL_SINGLE_PANE_RATIO_COMMENT =
  "# When a tab has one terminal pane on a wide screen, cap its width to this multiple of its height and center it (0 disables)."
local TERMINAL_SINGLE_PANE_MIN_SPLIT_COMMENT =
  "# On split from a centered terminal pane, keep its width when at least this many columns remain for the new pane (0 always splits 50/50)."
local PRIORITIZE_COMMENT =
  "# An agent that starts working or finishes moves its workspace to the top; one that finishes is highlighted until you go back to it."
local OLD_PRIORITIZE_KEY = "prioritize_finished_task"
local USAGE_COMMENT = "# Above the agents sidebar: how much of this agent's plan is used."
local USAGE_SHOW_COMMENT = '# "used" or "left": 15% used is 85% left.'
local used_or_left = one_of("used", "left")

-- The section of an agent whose plan has a limit for the week and one for the session.
local function usage_windows(name)
  return {
    name = name,
    { "enable", true, comment = USAGE_COMMENT },
    { "weekly", true, comment = "# The week's limit appears in gray after the session's." },
    { "session", true },
    { "show", "used", used_or_left, comment = USAGE_SHOW_COMMENT },
  }
end

-- Every section and setting, in the order they are written: { key, default, check of a value }.
-- A value of another type than the default, or one that fails the check, is ignored.
local SECTIONS = {
  { name = "recent_folder", { "max_cache_entry", 5, count } },
  { name = "diff-repo-ignore", { "repositories", {} } },
  {
    name = "view_container",
    { "jump_history", false,
      comment = "# <C-o> and <C-i> go back and forth between the workspaces and tabs you used; the sidebar numbers them." },
  },
  {
    name = "agent_float",
    { "window_bar_style", "vertical", direction },
    { "tile_shift_percent", 70, more_than_half, comment = TILE_SHIFT_COMMENT },
    { "backend", "herdr", one_of("herdr", "tmux"),
      comment = '# Agent terminals: "herdr" (herdr-core) or "tmux". Applies after a restart.' },
    { "prioritize_agent_task", true, comment = PRIORITIZE_COMMENT },
    { "total_width_percent", 90, percent, comment = "# Percentage of the editor width." },
    { "sidebar_width_percent", 31, percent,
      comment = "# Percentages of the total float width. Unused width becomes the gap." },
    { "terminal_width_percent", 69, percent },
    { "agent_single_pane_width_ratio", 2.5, non_negative, comment = AGENT_SINGLE_PANE_RATIO_COMMENT },
    { "agent_single_pane_min_split_width", 50, non_negative_int, comment = AGENT_SINGLE_PANE_MIN_SPLIT_COMMENT },
    { "terminal_single_pane_width_ratio", 2.5, non_negative, comment = TERMINAL_SINGLE_PANE_RATIO_COMMENT },
    { "terminal_single_pane_min_split_width", 0, non_negative_int, comment = TERMINAL_SINGLE_PANE_MIN_SPLIT_COMMENT },
  },
  usage_windows("codex_usage"),
  usage_windows("claude_usage"),
  {
    name = "cursor_usage",
    { "enable", true, comment = USAGE_COMMENT },
    { "detail", true, comment = "# The month's amounts in gray after the percentage: $120/$500, or 120/500 requests." },
    { "show", "used", used_or_left, comment = USAGE_SHOW_COMMENT },
  },
  {
    name = "terminal_record",
    { "enabled", true,
      comment = "# Keep recent tmux terminal output in memory; :TerminalRecordDump writes it to a file." },
    { "max_mb", 64, positive },
  },
  {
    name = "floating_terminal",
    { "window_bar_style", "vertical", direction },
    { "backend", "tmux", one_of("tmux", "shell") },
    { "tile_shift_percent", 70, more_than_half, comment = TILE_SHIFT_COMMENT },
    { "total_width_percent", 100, percent },
    { "sidebar_width_percent", 25, percent },
    { "terminal_width_percent", 75, percent },
  },
  {
    name = "terminal_split",
    { "display_style", "tabs", display_style, comment = '# Display style: "tabs" or "tile".' },
    { "window_bar_style", "horizontal", direction },
  },
}

-- Renames an old key in `target_section`, keeping its value and updating its comment. Dropped
-- instead when the new key is already there: a Neovim still running old code adds the old key back.
local function migrate_key(lines, target_section, old_key, new_key, comment_prefix, new_comment)
  local section, has_new, old = nil, false, {}
  for index, line in ipairs(lines) do
    local value = vim.trim(line:gsub("#.*$", ""))
    if value:match("^%[") then
      section = value
    elseif section == target_section then
      has_new = has_new or value:match("^" .. new_key .. "%s*=") ~= nil
      if value:match("^" .. old_key .. "%s*=") then old[#old + 1] = index end
    end
  end
  for n = #old, 1, -1 do
    local index = old[n]
    local drop = has_new or n > 1
    if drop then
      table.remove(lines, index)
    else
      lines[index] = lines[index]:gsub(old_key, new_key, 1)
    end
    if index > 1 and comment_prefix and lines[index - 1]:match(comment_prefix) then
      if drop then table.remove(lines, index - 1) else lines[index - 1] = new_comment end
    end
  end
  return #old > 0
end

local function migrate_keys(lines)
  local changed = migrate_key(lines, "[agent_float]", OLD_PRIORITIZE_KEY, "prioritize_agent_task",
    "^# An agent that finishes", PRIORITIZE_COMMENT)
  changed = migrate_key(lines, "[agent_float]", "single_pane_width_ratio", "agent_single_pane_width_ratio",
    "^# When a tab has one pane on a wide screen", AGENT_SINGLE_PANE_RATIO_COMMENT) or changed
  changed = migrate_key(lines, "[agent_float]", "single_pane_min_split_width", "agent_single_pane_min_split_width",
    "^# On split, keep a centered single pane's width", AGENT_SINGLE_PANE_MIN_SPLIT_COMMENT) or changed
  return changed
end

-- [display_usage] had a line for each agent. It became a section for each, [<agent>_usage], where
-- that line is `enable`: the sections take its place, with its values. An agent that has its
-- section already keeps that one: a Neovim still running the old code adds the old section back.
local function split_usage(lines)
  local index, present = nil, {}
  for at, line in ipairs(lines) do
    local heading = vim.trim(line):match("^%[([^%]]+)%]$")
    if heading == "display_usage" then index = index or at elseif heading then present[heading] = true end
  end
  if not index then return false end
  table.remove(lines, index)
  local sections = {}
  -- The old section's lines: up to the next empty one or heading.
  while lines[index] and vim.trim(lines[index]) ~= "" and not lines[index]:match("^%s*%[") do
    local agent, value = table.remove(lines, index):gsub("#.*$", ""):match("^%s*(%l+)%s*=%s*(%l+)%s*$")
    local section = agent and agent .. "_usage"
    local known = section and vim.iter(SECTIONS):any(function(known) return known.name == section end)
    if known and not present[section] and (value == "true" or value == "false") then
      if #sections > 0 then sections[#sections + 1] = "" end
      vim.list_extend(sections, { "[" .. section .. "]", "enable = " .. value })
    end
  end
  if #sections == 0 then
    -- The empty line that set the old section apart goes with it.
    local empty = lines[index] and index or index - 1
    if lines[empty] and vim.trim(lines[empty]) == "" then table.remove(lines, empty) end
  end
  for offset, line in ipairs(sections) do table.insert(lines, index + offset - 1, line) end
  return true
end

function M.config_path()
  return vim.g.luanphan_global_settings_path
    or (vim.env.NVIM_GLOBAL_SETTINGS_FILE ~= "" and vim.env.NVIM_GLOBAL_SETTINGS_FILE)
    or (vim.fn.stdpath("data") .. "/global-settings.toml")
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
  local changed = migrate_keys(lines) or not exists
  while split_usage(lines) do changed = true end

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

  if changed or #result > #lines then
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

-- The settings by section, with a dash in its name as an underscore.
function M.read(path)
  path = path or M.config_path()
  local cached = cache[path]
  if cached and cached.stamp == file_stamp(path) then return vim.deepcopy(cached.settings) end
  M.ensure_config(path)

  local settings, known = {}, {}
  for _, section in ipairs(SECTIONS) do
    local values = {}
    settings[section.name:gsub("-", "_")] = values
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
  return vim.deepcopy(settings)
end

function M.max_recent_folders(path)
  return M.read(path).recent_folder.max_cache_entry
end

function M.diff_repo_ignores(path)
  return M.read(path).diff_repo_ignore.repositories
end

function M.open_editor()
  require("luanphan.settings_editor").open(M.ensure_config(), {
    title = "Global Settings",
    filetype = "toml",
  })
end

return M
