-- User-editable key bindings, kept in a TOML file opened with <leader>sk.
-- Commenting out a key (or setting it to "") disables it. Saving the file rebinds live.
local M = {}

local SECTIONS = {
  {
    name = "view_container_navigation",
    comment = '# Comment out a key (or set it to "") to disable it. Save to apply live.',
    { "cycle_tab", "<Tab>" },
    { "cycle_tab_prev", "<S-Tab>" },
    { "cycle_pane", "<Tab>", commented = true },
    { "cycle_pane_prev", "<S-Tab>", commented = true },
    { "next_tab", "gt" },
    { "prev_tab", "gT" },
    { "next_tab_insert", "<D-S-l>" },
    { "prev_tab_insert", "<D-S-h>" },
    { "focus_pane_left", "<C-h>" },
    { "focus_pane_down", "<C-j>" },
    { "focus_pane_up", "<C-k>" },
    { "focus_pane_right", "<C-l>" },
    { "move_pane_left", "<C-S-h>" },
    { "move_pane_down", "<C-S-j>" },
    { "move_pane_up", "<C-S-k>" },
    { "move_pane_right", "<C-S-l>" },
  },
}

function M.config_path()
  return vim.g.luanphan_keybindings_path
    or (vim.env.NVIM_KEYBINDINGS_FILE ~= "" and vim.env.NVIM_KEYBINDINGS_FILE)
    or (vim.fn.stdpath("data") .. "/keybindings.toml")
end

-- Calls visit(section, key, text, commented, index) for headings and active or commented key lines.
local function each_line(lines, visit)
  local section
  for index, line in ipairs(lines) do
    local trimmed = vim.trim(line)
    local uncommented = vim.trim((line:gsub("#.*$", "")))
    local heading = uncommented:match("^%[([^%]]+)%]$")
    if heading then
      section = heading
      visit(section, nil, nil, false, index)
    elseif section and uncommented ~= "" then
      local key, text = uncommented:match("^([%w_]+)%s*=%s*(.*)$")
      if key then visit(section, key, text, false, index) end
    elseif section and trimmed:sub(1, 1) == "#" then
      local body = vim.trim(trimmed:sub(2))
      local key, text = body:match("^([%w_]+)%s*=%s*(.*)$")
      if key then visit(section, key, text, true, index) end
    end
  end
end

local function default_lines(section, mentioned)
  local lines = {}
  if not next(mentioned) and section.comment then lines[#lines + 1] = section.comment end
  for _, entry in ipairs(section) do
    local key, default = entry[1], entry[2]
    if not mentioned[key] then
      if entry.comment then lines[#lines + 1] = entry.comment end
      local prefix = entry.commented and "# " or ""
      lines[#lines + 1] = prefix .. key .. ' = "' .. default .. '"'
    end
  end
  return lines
end

local function migrate_section_names(lines)
  local has_new = false
  for _, line in ipairs(lines) do
    if vim.trim((line:gsub("#.*$", ""))) == "[view_container_navigation]" then has_new = true break end
  end
  local changed, i = false, 1
  while i <= #lines do
    if vim.trim((lines[i]:gsub("#.*$", ""))) == "[agent_navigation]" then
      changed = true
      if not has_new then
        lines[i] = lines[i]:gsub("%[agent_navigation%]", "[view_container_navigation]", 1)
        has_new = true
        i = i + 1
      else
        table.remove(lines, i)
        while lines[i] and not vim.trim((lines[i]:gsub("#.*$", ""))):match("^%[[^%]]+%]$") do
          table.remove(lines, i)
        end
        if i > 1 and vim.trim(lines[i - 1]) == "" and (not lines[i] or vim.trim(lines[i]) == "") then
          table.remove(lines, i - 1)
          i = i - 1
        end
      end
    else
      i = i + 1
    end
  end
  return changed
end

-- Creates the file when missing, and appends only keys that do not appear (active or commented).
function M.ensure_config(path)
  path = path or M.config_path()
  local exists = vim.fn.filereadable(path) == 1
  local lines = exists and vim.fn.readfile(path) or {}
  local changed = migrate_section_names(lines) or not exists
  local mentioned, last_line = {}, {}
  each_line(lines, function(section, key, _, _, index)
    mentioned[section] = mentioned[section] or {}
    if key then mentioned[section][key] = true end
    last_line[section] = index
  end)

  local added = {}
  for _, section in ipairs(SECTIONS) do
    if mentioned[section.name] then
      added[last_line[section.name]] = default_lines(section, mentioned[section.name])
    end
  end
  local result = {}
  for index, line in ipairs(lines) do
    result[#result + 1] = line
    vim.list_extend(result, added[index] or {})
  end
  for _, section in ipairs(SECTIONS) do
    if not mentioned[section.name] then
      if #result > 0 and result[#result] ~= "" then result[#result + 1] = "" end
      result[#result + 1] = "[" .. section.name .. "]"
      vim.list_extend(result, default_lines(section, {}))
    end
  end

  if changed or #result > #lines then
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    local ok, code = pcall(vim.fn.writefile, result, path)
    if not ok or code ~= 0 then
      vim.notify("Could not write key bindings: " .. tostring(code), vim.log.levels.WARN)
    end
  end
  return path
end

local cache = {}

local function file_stamp(path)
  local stat = vim.uv.fs_stat(path)
  return stat and ("%d.%d:%d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size, stat.ino)
end

local function parse_string(text)
  local value = text:match('^"([^"]*)"$') or text:match("^'([^']*)'$")
  if value and value ~= "" then return value end
end

function M.read(path)
  path = path or M.config_path()
  local cached = cache[path]
  if cached and cached.stamp == file_stamp(path) then return vim.deepcopy(cached.bindings) end
  M.ensure_config(path)

  local bindings, known = {}, {}
  for _, section in ipairs(SECTIONS) do
    local values = {}
    bindings[section.name] = values
    known[section.name] = { values = values }
    for _, entry in ipairs(section) do
      known[section.name][entry[1]] = entry
    end
  end

  local ok, lines = pcall(vim.fn.readfile, path)
  local seen = {}
  each_line(ok and lines or {}, function(section, key, text, commented)
    local entry = key and (known[section] or {})[key]
    if not entry then return end
    seen[section] = seen[section] or {}
    seen[section][key] = true
    if not commented then
      known[section].values[key] = parse_string(text)
    end
  end)

  -- If the file could not be read or written, fall back to defaults for keys not seen at all.
  for _, section in ipairs(SECTIONS) do
    for _, entry in ipairs(section) do
      local key = entry[1]
      if not (seen[section.name] and seen[section.name][key]) and not entry.commented then
        bindings[section.name][key] = entry[2]
      end
    end
  end

  cache[path] = { stamp = file_stamp(path), bindings = bindings }
  return vim.deepcopy(bindings)
end

local listeners = {}
local buffer_binders = {}

-- Registers a callback run whenever keybindings.toml is saved.
function M.on_change(listener)
  listeners[#listeners + 1] = listener
end

-- Applies a keymap set to `buf` and remembers the keys so saving keybindings.toml rebinds them live.
-- `apply(map)` calls `map(mode, lhs, rhs, opts)` for each binding it owns under `tag`.
function M.bind_buffer(buf, tag, apply)
  if not buffer_binders[buf] then
    buffer_binders[buf] = {}
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = buf,
      once = true,
      callback = function() buffer_binders[buf] = nil end,
    })
  end
  local entry = buffer_binders[buf][tag]
  if entry then
    for _, bound in ipairs(entry.keys) do
      pcall(vim.keymap.del, bound[1], bound[2], { buffer = buf })
    end
  end
  local keys = {}
  local function map(mode, lhs, rhs, opts)
    if not lhs or lhs == "" then return end
    vim.keymap.set(mode, lhs, rhs, opts)
    local modes = type(mode) == "table" and mode or { mode }
    for _, m in ipairs(modes) do keys[#keys + 1] = { m, lhs } end
  end
  apply(map)
  buffer_binders[buf][tag] = { keys = keys, apply = apply }
end

function M.reload()
  cache = {}
  for buf, tags in pairs(buffer_binders) do
    if vim.api.nvim_buf_is_valid(buf) then
      for tag, entry in pairs(tags) do
        M.bind_buffer(buf, tag, entry.apply)
      end
    else
      buffer_binders[buf] = nil
    end
  end
  for _, listener in ipairs(listeners) do listener() end
end

local events = vim.api.nvim_create_augroup("LuanphanKeybindings", { clear = true })
vim.api.nvim_create_autocmd("BufWritePost", {
  group = events,
  callback = function(event)
    local path = vim.uv.fs_realpath(M.config_path())
    if path and path == vim.uv.fs_realpath(vim.api.nvim_buf_get_name(event.buf)) then M.reload() end
  end,
})

function M.open_editor()
  require("luanphan.settings_editor").open(M.ensure_config(), {
    title = "Key Bindings",
    filetype = "toml",
  })
end

return M
