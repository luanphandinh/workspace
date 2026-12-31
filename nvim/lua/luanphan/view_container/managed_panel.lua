-- Live panes survive UI restarts. Saved records can also reopen a pane after its server exits.
--
-- Providers describe one kind of pane: command, resume args, title parsing, and an optional
-- `decode_event(bufnr, event, emit)` for terminal requests. The panel owns everything else:
-- sessions, status, titles, the window bar data, keymaps, and the remembered default kind.
local window = require("luanphan.view_container.window")
local views = require("luanphan.view_container")
local terminal_session = require("luanphan.view_container.terminal_session")
local terminal = require("luanphan.view_container.terminal")
local pane_status = require("luanphan.view_container.pane_status")
local pane_state = require("luanphan.view_container.pane_state")
local new_page = require("luanphan.view_container.backend_panes").new_page
local M = {}

local function icon_highlight(kind)
  return "LuanphanViewIcon" .. kind:gsub("^%l", string.upper)
end

function M.create(owner, opts)
  local backend, providers = opts.backend, opts.providers
  -- A provider's `icon_color` keeps its icon in that color in the sidebar and the tab bar, on any
  -- row or tab highlight. A colorscheme change clears the groups, so they are defined again.
  -- Colors that a provider names for an item's icon (`item_icon`), by highlight group.
  local item_colors = {}
  local function define_icon_highlights()
    for kind, provider in pairs(providers) do
      if provider.icon_color then vim.api.nvim_set_hl(0, icon_highlight(kind), { fg = provider.icon_color }) end
    end
    for group, color in pairs(item_colors) do vim.api.nvim_set_hl(0, group, { fg = color }) end
  end
  -- An item's icon color: a pane kind's name stands for that kind's icon color.
  local function item_highlight(color)
    if providers[color] then return providers[color].icon_color and icon_highlight(color) or nil end
    if type(color) ~= "string" or not color:match("^#%x%x%x%x%x%x$") then return nil end
    local group = "LuanphanViewIcon" .. color:sub(2):upper()
    if not item_colors[group] then
      item_colors[group] = color
      vim.api.nvim_set_hl(0, group, { fg = color })
    end
    return group
  end
  define_icon_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("LuanphanManagedPanelIcons", { clear = true }),
    callback = define_icon_highlights,
  })
  local sessions = require("luanphan.view_container.session_store").create({
    valid_id = require("luanphan.view_container.uuid").is_valid, directory = opts.session_dir,
  })
  local panel, apis, restored = { sessions = sessions }, {}, {}
  -- Owners may override the default kind lookup; it is read on every use.
  opts.default_kind = opts.default_kind or function() return panel.default_kind() end

  local function is_shell(kind)
    return providers[kind] ~= nil and providers[kind].shell == true
  end

  -- The highlight of a kind's icon, for a kind that has a color of its own.
  function panel.icon_highlight(kind)
    return providers[kind].icon_color and icon_highlight(kind) or nil
  end

  function panel.display_title(kind, title)
    local provider = providers[kind]
    if provider and provider.display_title then return provider.display_title(title) end
    return title
  end

  local function pane_title(buf, title)
    local vars = vim.b[buf]
    -- A shell pane is named after the command it runs, as tmux names its windows.
    if vars.luanphan_view_command and is_shell(vars.luanphan_view_kind) then return vars.luanphan_view_command end
    title = panel.display_title(vars.luanphan_view_kind, title)
    if type(title) ~= "string" or title == "" or title == vim.api.nvim_buf_get_name(buf) then
      return vars.luanphan_view_saved_label
    end
    return title
  end

  -- Kinds a user can pick as the default: every provider except plain shells.
  local function default_choices()
    local choices = {}
    for _, kind in ipairs(opts.kinds) do
      if not providers[kind].shell then
        choices[#choices + 1] = { id = kind, label = kind, display = kind, ordinal = kind }
      end
    end
    return choices
  end

  local function choosable(kind)
    return providers[kind] ~= nil and not providers[kind].shell
  end

  function panel.default_kind()
    local ok, lines = pcall(vim.fn.readfile, opts.default_kind_file(), "", 1)
    local kind = ok and vim.trim(lines[1] or "") or ""
    return choosable(kind) and kind or default_choices()[1].id
  end

  function panel.set_default_kind(kind)
    if not choosable(kind) then return false end
    local path = opts.default_kind_file()
    local ok = pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":h"), "p")
    local uv = vim.uv
    local fd = ok and uv.fs_open(path, "w", 420)
    local wrote = fd and uv.fs_write(fd, kind .. "\n", -1) ~= nil
    if fd then uv.fs_close(fd) end
    if not wrote then
      vim.notify("Could not save the default " .. opts.noun, vim.log.levels.ERROR)
      return false
    end
    vim.notify("Default " .. opts.noun .. ": " .. kind)
    return true
  end

  function panel.pick_default_kind()
    local current = panel.default_kind()
    local choices = default_choices()
    for _, choice in ipairs(choices) do
      if choice.id == current then choice.display = choice.label .. " (current)" end
    end
    views.select(opts.default_title or ("Default " .. opts.noun), choices, function(choice) panel.set_default_kind(choice.id) end,
      opts.view.picker_opts)
  end

  local function new_keys()
    local keys = {
      { "<leader>na", function() owner.new(opts.default_kind()) end, "New default " .. opts.noun },
      { "<leader>nA", function() owner.container:pick() end, "Select " .. opts.noun },
    }
    keys[#keys + 1] = { "<leader>nta", function() owner.new(opts.default_kind(), { page = new_page() }) end,
      "New tab with the default " .. opts.noun }
    keys[#keys + 1] = { "<leader>ntA", function()
      owner.container:pick(nil, function(choice) return owner.new(choice.id, { page = new_page() }) end)
    end, "New tab with selected " .. opts.noun }
    local shell = vim.iter(opts.kinds):find(function(kind) return providers[kind].shell end)
    if shell then
      table.insert(keys, 1, { "<leader>np", function() owner.new(shell) end, "New terminal pane" })
      keys[#keys + 1] = { "<leader>ntp", function() owner.new(shell, { page = new_page() }) end, "New tab with a terminal" }
    end
    return keys
  end

  -- The tab a pane is in, kept on its buffer. Panes that were in no tab yet share one.
  local function page_of(buf) return vim.b[buf].luanphan_view_page or "" end

  -- The tabs these panes are in, in the backend's order; one it does not list yet is the newest.
  local function pages_of(bufs)
    local pages, seen = {}, {}
    for _, buf in ipairs(bufs) do
      local id = page_of(buf)
      if not seen[id] then
        seen[id] = true
        local info = backend.page_info(id) or {}
        pages[#pages + 1] = { id = id, title = info.name, position = info.position or math.huge }
      end
    end
    table.sort(pages, function(a, b)
      if a.position ~= b.position then return a.position < b.position end
      return a.id < b.id
    end)
    return pages
  end

  local function bind_actions(bufnr, sidebar)
    if sidebar and opts.toggle then vim.keymap.set("n", opts.hint_open, opts.toggle, { buffer = bufnr }) end
    local provider = not sidebar and providers[vim.b[bufnr].luanphan_view_kind]
    if provider and provider.bind then provider.bind(bufnr) end
  end

  local container = views.create(vim.tbl_extend("force", {
    title = function(buf, title) return pane_title(buf, title) end,
    choices = default_choices,
    new_keys = new_keys,
    bind_actions = bind_actions,
    context = vim.fn.getcwd,
    paged = true,
    panes = {
      page = page_of, pages = pages_of,
      backend = backend, kinds = opts.kinds,
      kind = function(buf) return vim.b[buf].luanphan_view_kind end,
      is_shell = is_shell,
      last_used = function(buf) return tonumber(vim.b[buf].luanphan_view_last_used) or 0 end,
    },
    snapshot = sessions.snapshot,
    activate = function(tab, options) return owner.open(tab.kind, tab.bufnr, options) end,
    create = function(choice) return owner.new(choice.id) end,
  }, opts.view))

  function panel.remember(buf)
    local vars = vim.b[buf]
    local label = views.own_label(buf, vars.luanphan_view_kind)
    -- The name of a command running in a shell pane is not the pane's own label.
    if vars.luanphan_view_command and is_shell(vars.luanphan_view_kind) then
      label = (vars.luanphan_view_saved_label or "") ~= "" and vars.luanphan_view_saved_label or vars.luanphan_view_kind
    end
    backend.update(buf, {
      thread_id = vars.luanphan_view_thread_id, status = vars.luanphan_view_status,
      used = vars.luanphan_view_last_used, used_at = vars.luanphan_view_used_at,
      title = vars.term_title, label = label, name = vars.luanphan_view_name,
      model = vars.luanphan_view_model,
    })
  end

  local function adopt(buf, data)
    local vars = vim.b[buf]
    vars.luanphan_view_thread_id = data.thread_id
    -- A shell's command that was running when the pane was saved may have ended unseen since.
    local stale = data.status == "working" and providers[data.kind] and providers[data.kind].shell
    vars.luanphan_view_status = not stale and data.status or nil
    vars.luanphan_view_last_used = data.used
    vars.luanphan_view_used_at = data.used_at
    vars.luanphan_view_saved_label, vars.luanphan_view_name = data.label, data.name
    vars.luanphan_view_model = data.model
    vars.luanphan_view_page = data.page
  end

  function panel.visible()
    local win = container:content_window()
    if not win then return end
    local buf = vim.api.nvim_win_get_buf(win)
    local kind = container.opts.panes.kind(buf)
    if providers[kind] then return { kind = kind, bufnr = buf } end
  end

  local function restore_ui(flag)
    if vim.g[flag] or vim.v.vim_did_enter == 0 or #vim.api.nvim_list_uis() == 0 then return end
    vim.g[flag] = true
    panel.reopen(true)
  end

  -- Applies what a terminal request said about its pane. Runs outside the TermRequest callback.
  local function apply_event(bufnr, kind, event)
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].luanphan_view_kind ~= kind then return end
    local status_changed = event.status and pane_status.update(bufnr, event.status)
    -- A pane that starts working or finishes moves its workspace to the top of the window bar,
    -- so the latest event wins: B starts (B, A), A starts (A, B), B finishes (B, A).
    -- One that finishes also stays marked (green) until it is entered. Expected: one that
    -- finishes in focus is marked too, and stays marked until you leave it and come back; the
    -- mark says "something finished", not "unseen". Any other status ends the mark.
    local prioritize = status_changed and opts.prioritize_agent_task and opts.prioritize_agent_task()
    local raise = prioritize and (event.status == "working" or event.status == "done")
    if status_changed then vim.b[bufnr].luanphan_view_finished = (prioritize and event.status == "done") or nil end
    if status_changed and opts.on_status then opts.on_status(bufnr, kind, event.status) end
    -- The model a pane runs, for a provider that shows it (`item_icon`).
    local changed_model = event.model ~= nil and vim.b[bufnr].luanphan_view_model ~= event.model
    if changed_model then vim.b[bufnr].luanphan_view_model = event.model end
    local changed_id = sessions.update(bufnr, event)
    if status_changed or changed_model or changed_id or event.save_title or event.refresh_title then
      panel.remember(bufnr)
    end
    local bar = container.opts.bar()
    if raise then
      if event.refresh_title then bar:update_title(bufnr, views.tab_label(bufnr)) end
      bar:raise(bufnr, changed_id or changed_model)
    elseif changed_id or changed_model then
      bar:refresh(true)
    else
      if event.refresh_title then bar:update_title(bufnr, views.tab_label(bufnr)) end
      if status_changed then bar:status_changed() end
    end
  end

  -- TODO(nvim-terminal-engine): session ids (OSC 39001), statuses and titles arrive through
  -- TermRequest, read from libvterm. The next Neovim version finds these with libghostty-vt's
  -- parser: recheck that every sequence still arrives, once and whole.
  local function term_request(args)
    local bufnr, sequence = args.buf, args.data and args.data.sequence
    -- Panels share providers; each one handles only its own backend's panes.
    if not backend.running(bufnr) then return end
    local kind = vim.b[bufnr].luanphan_view_kind
    local provider = providers[kind]
    if not provider or not sequence then return end
    -- A shell's word on its command. It is kept beside the pane's status, which a program
    -- running in the shell may hold for a while: see backend.on_status below.
    local command = pane_status.from_shell(sequence)
    if command then
      return vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(bufnr) then return end
        vim.b[bufnr].luanphan_view_command_status = command
        if backend.reports_status and backend.reports_status(bufnr) then return end
        apply_event(bufnr, vim.b[bufnr].luanphan_view_kind, { status = command })
      end)
    end
    local decode = provider.status and provider.status.decode or pane_status.from_osc
    local status = decode(sequence)
    local title = terminal.request_title(sequence)
    -- A backend that reports the pane's status itself is the only source of it: what the
    -- decoders read from the output is then used for titles and session ids only.
    local reported = backend.reports_status ~= nil and backend.reports_status(bufnr)
    -- Decoders may call emit from inside the terminal callback; the work always runs later.
    local function emit(event)
      if reported then
        event.status = nil
        if next(event) == nil then return end
      end
      vim.schedule(function() apply_event(bufnr, kind, event) end)
    end
    if status then emit({ status = status }) end
    if provider.decode_event then
      provider.decode_event(bufnr, { sequence = sequence, title = title, status = status }, emit)
    elseif title then
      emit({ refresh_title = true })
    end
  end

  if backend.shows_commands then
    backend.shows_commands(is_shell)
  end

  if backend.paints_cursor then
    backend.paints_cursor(function(kind) return providers[kind] ~= nil and providers[kind].paints_cursor == true end)
  end

  if backend.on_status then
    backend.on_status(function(bufnr, status)
      if not vim.api.nvim_buf_is_valid(bufnr) then return end
      -- The program that held the status ended. When the shell has said since how its command
      -- went, the pane shows that; a command still running leaves the pane without a status.
      local command = vim.b[bufnr].luanphan_view_command_status
      if status == "clear" and (command == "done" or command == "error") then status = command end
      apply_event(bufnr, vim.b[bufnr].luanphan_view_kind, { status = status, refresh_title = true })
    end)
  end

  local function watch(group)
    vim.api.nvim_create_autocmd({ "VimEnter", "UIEnter" }, {
      group = group, callback = function() vim.schedule(function() restore_ui(opts.startup_flag) end) end,
    })
    vim.api.nvim_create_autocmd("TermRequest", { group = group, callback = term_request })
    vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
      group = group,
      callback = function()
        local buf = vim.api.nvim_get_current_buf()
        if not vim.b[buf].luanphan_view_finished then return end
        -- Opening a workspace's tiles passes through each pane's window before focusing the
        -- picked one: only a pane still focused afterwards was looked at.
        vim.schedule(function()
          if vim.api.nvim_get_current_buf() ~= buf or not vim.b[buf].luanphan_view_finished then return end
          vim.b[buf].luanphan_view_finished = nil
          container.opts.bar():status_changed()
        end)
      end,
    })
    window.track_directory(group, function(cwd)
      local pane = panel.visible()
      if pane and container:current_context() == cwd then return pane end
    end, function() container:hide() end, function(cwd, pane)
      if panel.visible() then return end
      local buf = backend.running(pane.bufnr) and pane.bufnr or container:recent_pane(cwd, pane.kind)
      if buf then owner.open(pane.kind, buf) end
    end)
  end

  local function resume_options(saved)
    local provider = providers[saved.kind]
    return {
      args = provider.resume(saved.thread_id), thread_id = saved.thread_id, saved_pane = saved, page = saved.page,
      label = not provider.shell and saved.label or nil,
    }
  end

  local function metadata(kind, buf, cwd, options)
    local id = options and options.thread_id
    local generate = providers[kind].new_session_id
    if not id and generate then id = generate() end
    local label = options and options.label
    local vars = vim.b[buf]
    vars.luanphan_view_thread_id, vars.luanphan_view_saved_label = id, label
    -- A resumed thread runs the model it ran last, and the program says nothing of it until the
    -- next prompt: the saved session has the model its hooks last reported.
    if options and options.saved_pane then
      if options.saved_pane.model then vars.luanphan_view_model = options.saved_pane.model end
      vars.luanphan_view_used_at = options.saved_pane.last_used
    end
    vars.luanphan_view_name = options and options.saved_pane and options.saved_pane.name
    vars.luanphan_view_page = options and options.page or container:page(cwd) or new_page()
    return { cwd = cwd, workspace = opts.workspace(cwd), kind = kind, thread_id = id, label = label or kind,
      page = vars.luanphan_view_page, name = vars.luanphan_view_name }
  end

  function panel.provider(kind)
    if not apis[kind] then
      local provider = providers[kind]
      local initial = provider.status and provider.status.initial
      local api = terminal_session.create(vim.tbl_extend("force", provider, {
        name = kind, panel = owner, backend = backend, container = container, hint_open = opts.hint_open,
        defaults = vim.tbl_deep_extend("force", { args = {} }, opts.defaults or {}, provider.defaults or {}),
        augroup = opts.group .. "_" .. kind,
        notify = function(message, level) vim.notify(kind .. ": " .. message, level or vim.log.levels.INFO) end,
        on_register = function(buf)
          if initial and not pane_status.current(buf) then pane_status.update(buf, initial) end
        end,
        current = function() return container:recent_pane(container:context(), kind, true) end,
        cwd = function(buf) return vim.b[buf].luanphan_view_cwd end,
        on_show = panel.show, mark_used = panel.mark_used, on_close = panel.close,
        metadata = function(buf, cwd, options) return metadata(kind, buf, cwd, options) end,
        on_adopt = adopt,
      }))
      if opts.extend_api then opts.extend_api(api, kind) end
      apis[kind] = api
      local ok, err = xpcall(api.setup, debug.traceback)
      if not ok then
        apis[kind] = nil
        error(err, 0)
      end
    end
    return apis[kind]
  end

  local function next_use()
    local sequence = (tonumber(vim.g.luanphan_view_use_sequence) or 0) + 1
    vim.g.luanphan_view_use_sequence = sequence
    return sequence
  end

  function panel.show(buf, cwd)
    backend.focus(buf)
    local seconds, micros = vim.uv.gettimeofday()
    vim.b[buf].luanphan_view_used_at = seconds + micros / 1000000
    panel.remember(buf)
    if restored[cwd] then return end
    restored[cwd] = true
    local path = require("luanphan.paths").real(cwd) or cwd
    for _, kind in ipairs(container.opts.panes.kinds) do
      if providers[kind].restore_on_open then
        local live = {}
        for _, pane in ipairs(container:panes(cwd, kind)) do
          local id = vim.b[pane.bufnr].luanphan_view_thread_id
          if id then live[id] = true end
        end
        local saved = sessions.list(kind)
        table.sort(saved, function(a, b)
          if a.last_used ~= b.last_used then return a.last_used < b.last_used end
          return a.thread_id < b.thread_id
        end)
        for _, record in ipairs(saved) do
          if record.path == path and not live[record.thread_id] then
            panel.provider(kind).start_hidden(cwd, resume_options(record))
          end
        end
      end
    end
  end

  function panel.mark_used(buf)
    vim.b[buf].luanphan_view_last_used = next_use()
  end

  function panel.close(buf, cwd)
    if vim.b[buf].luanphan_view_backend_lost then
      restored[cwd] = nil
    elseif type(vim.v.exiting) ~= "number" then
      local kind, id = vim.b[buf].luanphan_view_kind, vim.b[buf].luanphan_view_thread_id
      if sessions.supported(kind) and id then return function() sessions.forget_buffer(buf, kind, id) end end
    end
  end

  local function accepts(record)
    return providers[record.data.kind] and vim.fn.isdirectory(record.data.cwd) == 1
  end

  local function adopt_running(running)
    local saved = {}
    for _, record in ipairs(sessions.list()) do saved[sessions.key(record)] = record end
    for _, record in ipairs(running) do
      local data = record.data
      record.saved = data.thread_id and saved[sessions.key(data)]
      data.used_at = math.max(data.used_at or 0, record.saved and record.saved.last_used or 0)
    end
    table.sort(running, function(a, b)
      if a.data.used_at ~= b.data.used_at then return a.data.used_at < b.data.used_at end
      return (a.data.used or 0) < (b.data.used or 0)
    end)
    for _, record in ipairs(running) do
      local data, saved_pane = record.data, record.saved
      record.saved = nil
      if data.used_at > 0 or (data.used or 0) > 0 then data.used = next_use() end
      local buf = panel.provider(data.kind).adopt(record, saved_pane)
      if buf then
        local kind = data.kind
        vim.b[buf].luanphan_view_saved_label = saved_pane and saved_pane.label or panel.display_title(kind, data.label)
      end
    end
  end

  local function redraw()
    if container:is_open() then container:refresh() else container:invalidate_sidebar() end
  end

  function owner.restore_running()
    local running, done = {}, false
    backend.restore(function(record)
      if not accepts(record) then return end
      if done then
        adopt_running({ record })
        redraw()
      else
        running[#running + 1] = record
      end
    end)
    done = true
    if #running > 0 then adopt_running(running) end
  end

  -- Tabs were renamed or moved, or panes changed tabs, here or in another program.
  backend.on_pages(function()
    for _, pane in ipairs(container:panes()) do
      if pane.data.page and pane.data.page ~= page_of(pane.bufnr) then
        vim.b[pane.bufnr].luanphan_view_page = pane.data.page
        pane_state.defer({ bufnr = pane.bufnr }, sessions.snapshot)
      end
    end
    redraw()
  end)

  -- Terminals started outside Neovim (the herdr app) join the panel as they appear. Their kind is
  -- the provider whose `programs` names the running program, or a plain shell.
  if backend.on_external then
    local by_program = {}
    for kind, provider in pairs(providers) do
      for _, name in ipairs(provider.programs or {}) do by_program[name] = kind end
    end
    local shell = vim.iter(opts.kinds):find(function(kind) return providers[kind].shell end)
    backend.on_external({
      -- With `agents_only`, nil for a program that is not an agent (instead of the shell kind).
      kind = function(names, agents_only)
        for _, name in ipairs(names) do
          if by_program[name] and not (agents_only and providers[by_program[name]].shell) then return by_program[name] end
        end
        if not agents_only then return shell end
      end,
      describe = function(cwd, kind)
        return { cwd = cwd, workspace = opts.workspace(cwd), kind = kind, label = kind }
      end,
      added = function(record)
        if not accepts(record) then return end
        adopt_running({ record })
        redraw()
      end,
      changed = function(buf)
        local kind = vim.b[buf].luanphan_view_kind
        vim.b[buf].luanphan_view_saved_label = panel.display_title(kind, kind)
        panel.remember(buf)
        redraw()
      end,
    })
  end

  function owner.new(kind, options)
    owner.restore_running()
    if not providers[kind] then return false end
    return panel.provider(kind).new(options, options and (options.thread_id or options.page) ~= nil)
  end

  function owner.focus(kind, buf, options)
    owner.restore_running()
    if not providers[kind] then return false end
    return panel.provider(kind).focus(buf or container:recent_pane(container:context(), kind), options, true)
  end

  function owner.open(kind, buf, options)
    owner.restore_running()
    if not providers[kind] then return false end
    buf = buf or container:recent_pane(container:context(), kind)
    local api = panel.provider(kind)
    if buf then return api.focus(buf, options) end
    return api.new(options, options and options.thread_id ~= nil)
  end

  function owner.resume(saved, options)
    if not sessions.supported(saved.kind) or not sessions.valid_id(saved.thread_id) then return false end
    owner.restore_running()
    local kind = saved.kind
    for _, pane in ipairs(container:panes(saved.path, kind)) do
      if vim.b[pane.bufnr].luanphan_view_thread_id == saved.thread_id then
        return owner.open(kind, pane.bufnr, options)
      end
    end
    return owner.new(kind, vim.tbl_extend("force", options or {}, resume_options(saved)))
  end

  function panel.reopen(startup)
    owner.restore_running()
    if startup and panel.visible() then return end
    local cwd = container:context()
    local options = startup and { view_mode = true } or nil
    local buf = container:recent_pane(cwd)
    if buf then return owner.open(container.opts.panes.kind(buf), buf, options) end
    local saved = sessions.latest(cwd)
    if saved then return owner.resume(saved, options) end
    if not startup then return owner.open(opts.default_kind()) end
  end

  function panel.plugin_specs(keys)
    local specs = {}
    local function init() watch(vim.api.nvim_create_augroup(opts.startup_group, { clear = true })) end
    for _, kind in ipairs(opts.kinds) do
      local plugin = providers[kind].plugin
      if plugin then
        local primary = #specs == 0
        specs[#specs + 1] = {
          plugin, virtual = true, keys = primary and keys or {}, init = primary and init or nil,
          config = function() panel.provider(kind) end,
        }
      end
    end
    return specs
  end

  function owner.hide(except)
    if except and container:visible_window(container:current_context(), except) then return false end
    return container:hide()
  end

  -- Live and saved panes, each tagged with the workspace it is grouped under.
  function panel.instances(include_saved)
    owner.restore_running()
    local instances, workspaces = sessions.instances(include_saved), {}
    for _, instance in ipairs(instances) do
      local cwd = instance.path
      if workspaces[cwd] == nil then workspaces[cwd] = opts.workspace(cwd) end
      instance.workspace = workspaces[cwd]
    end
    return instances
  end

  -- A window bar listing every pane by workspace, with status glyphs and saved-session dismissal.
  function panel.create_bar(bar_opts)
    local bar
    bar = container:create_bar(vim.tbl_extend("force", {
      group_id = function(buf)
        local cwd = vim.api.nvim_buf_is_valid(buf) and vim.b[buf].luanphan_view_cwd
        return type(cwd) == "string" and cwd ~= "" and opts.workspace(cwd) or nil
      end,
      groups = function()
        return views.workspace_groups(panel.instances(true), function(instance)
          local provider = providers[instance.kind]
          local model = instance.model
          if instance.bufnr then model = vim.b[instance.bufnr].luanphan_view_model end
          -- A provider that runs other makers' models shows the maker's icon, led by its own.
          local icon, lead_icon, icon_hl = provider.icon, nil, nil
          if provider.icon_color then icon_hl = icon_highlight(instance.kind) end
          if provider.item_icon then
            local color
            icon, lead_icon, color = provider.item_icon(model)
            icon_hl = item_highlight(color)
          end
          return {
            id = sessions.key(instance), sort_id = instance.thread_id, bufnr = instance.bufnr,
            page = instance.bufnr and page_of(instance.bufnr) or instance.page,
            label = instance.name or instance.label, thread = instance, icon = icon, lead_icon = lead_icon,
            icon_hl = icon_hl,
            pane_order = instance.pane_order,
          }
        end)
      end,
      reorder = function(_, items)
        container:reorder_panes(vim.tbl_map(function(item) return item.thread end, items))
      end,
      pages = function(group)
        local live = vim.tbl_filter(function(item) return item.bufnr ~= nil end, group.items)
        return pages_of(vim.tbl_map(function(item) return item.bufnr end, live))
      end,
      rename_page = function(page, name) backend.rename_page(page.id, name) end,
      rename_pane = function(item, name)
        if not item.bufnr then return vim.notify("Open this session to rename it", vim.log.levels.INFO) end
        vim.b[item.bufnr].luanphan_view_name = name
        panel.remember(item.bufnr)
        pane_state.save({ bufnr = item.bufnr }, sessions.snapshot)
        bar:refresh(true)
        vim.cmd("redrawstatus!")
      end,
      reorder_pages = function(pages)
        backend.order_pages(vim.tbl_map(function(page) return page.id end, pages))
      end,
      status = function(item, frame) return pane_status.glyph(item.bufnr, frame) end,
      finished = function(item) return item.bufnr and vim.b[item.bufnr].luanphan_view_finished == true end,
      -- Each workspace heading shows what its repositories changed: "+120 −30".
      group_note = function(group, changed) return require("luanphan.workspace_changes").note(group.id, changed) end,
      dismiss = function(item)
        local session = item and item.thread
        if session and session.thread_id and not session.bufnr then
          sessions.forget(session.kind, session.thread_id)
          bar:refresh(true)
        end
      end,
    }, bar_opts))
    return bar
  end

  owner.container = container
  sessions.setup(providers, opts.kinds, container)
  container:watch(vim.api.nvim_create_augroup(opts.group, { clear = true }))
  return panel
end

return M
