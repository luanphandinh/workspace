local M = {}
local view_container = require("luanphan.view_container")
local terminal_pane = require("luanphan.view_container.terminal")
local pane_order = require("luanphan.view_container.pane_order")
local pane_state = require("luanphan.view_container.pane_state")

function M.create(profile)
  local backend, nx = profile.backend, profile.notify
  local config = vim.deepcopy(profile.defaults)
  local augroup_name = profile.augroup
  local container = profile.container

  local function win_for_buf(bufnr)
    return vim.fn.win_findbuf(bufnr)[1]
  end

  local function show(buf, win)
    local cwd = profile.cwd(buf) or container:context()
    profile.on_show(buf, cwd)
    if container.opts.snapshot then pane_state.defer({ bufnr = buf }, container.opts.snapshot) end
    container:present_tile(cwd, { id = buf, bufnr = buf }, win)
  end

  local function resume_terminal_view(win, buf, opts)
    profile.mark_used(buf)
    pcall(show, buf, win)
    local shown = vim.fn.bufwinid(buf)
    if shown ~= -1 then win = shown end
    terminal_pane.focus_input(win, buf, opts and opts.view_mode)
  end

  local function quit_action(buf)
    local cwd = profile.cwd(buf)
    if not cwd then return end
    local next_tab = container:replacement(cwd, buf)
    return function() container:focus_replacement(next_tab) end
  end

  local function notify_close(buf)
    local cwd = profile.cwd(buf)
    local ok, cleanup = pcall(profile.on_close, buf, cwd)
    if ok then container:remove_tab(buf, cwd, cleanup) end
  end

  local function register_terminal(buf, cwd, launched)
    terminal_pane.configure_buffer(buf)
    container:bind_title(buf)
    if profile.on_register then profile.on_register(buf, launched) end
    if launched and container.opts.snapshot then pane_state.save({ bufnr = buf }, container.opts.snapshot) end
    container:invalidate_sidebar()
    terminal_pane.set_reference_cwd(buf, cwd)
    local group = vim.api.nvim_create_augroup(augroup_name .. "_Window_" .. buf, { clear = true })
    vim.api.nvim_create_autocmd("BufWipeout", {
      group = group, buffer = buf, once = true,
      callback = function() vim.schedule(function() pcall(vim.api.nvim_del_augroup_by_id, group) end) end,
    })
    terminal_pane.bind_process(buf, group, backend, notify_close, quit_action)
    container:bind_terminal(buf, cwd)
    if not profile.shell then
      vim.keymap.set("t", "<C-l>", "<Nop>", { buffer = buf, silent = true, nowait = true })
    end
  end

  local function start_terminal(buf, cwd, opts)
    local win = win_for_buf(buf)
    local geometry = not win and container.opts.layout().body
    local width = win and vim.api.nvim_win_get_width(win) or geometry.width
    local height = win and vim.api.nvim_win_get_height(win) or geometry.height
    local data = profile.metadata(buf, cwd, opts)
    local cmd = config.cmd
    if type(cmd) == "function" then cmd = cmd() end
    local command = type(cmd) == "table" and vim.deepcopy(cmd) or { cmd }
    vim.list_extend(command, (opts and opts.args) or config.args or {})
    local position = opts and pane_order.get(opts.saved_pane or opts)
    pane_order.set(buf, position)
    -- A pane that does not have its name in its border has a row for it.
    if not container.opts.paged then height = math.max(1, height - 1) end
    local ok, err = backend.launch(buf, command, data, width, height, position)
    if not ok then
      nx("could not launch the terminal: " .. (err or "attach failed"), vim.log.levels.ERROR)
      vim.api.nvim_buf_delete(buf, { force = true })
      return false
    end
    register_terminal(buf, cwd, true)
    return true
  end

  local function mount_terminal(buf, opts, fit_first, fit_new)
    view_container.show_panel(profile.panel)
    local function open(initial)
      local layout = container.opts.layout()
      local win = container:open_float(layout, initial, true, profile.shell and "terminal" or "agent")
      container:layout_sidebar(win, layout)
      return win
    end
    return terminal_pane.mount(buf, opts and opts.reuse_win, open, function(win) container:reserve(win) end,
      container.opts.highlights, fit_first, fit_new)
  end

  local function open_terminal(opts, on_start)
    local buf = vim.api.nvim_create_buf(false, true)
    local win = mount_terminal(buf, container:reuse(nil, opts))
    local cwd = container:context()
    if not start_terminal(buf, cwd, opts) then return end
    if on_start then on_start(buf) end
    resume_terminal_view(win, buf, opts)
    return buf
  end

  local function show_terminal(bufnr, opts)
    container:select_tab(profile.cwd(bufnr) or container:context(), { id = bufnr, bufnr = bufnr })
    -- The layout that `show` runs resizes a reused window before the terminal enters it.
    local fit = not container.opts.relayout
    -- A new window is the whole panel's size until the layout runs; only a terminal that will be
    -- one of several tiles gets another size from it.
    local tiled = fit and container.opts.layout().display_style == "tile" and #container:tabs(container:context()) > 1
    local win = mount_terminal(bufnr, opts, fit, tiled)
    profile.mark_used(bufnr)
    pcall(show, bufnr, win)
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= bufnr then
      local shown = vim.fn.bufwinid(bufnr)
      if shown ~= -1 then
        win = shown
      elseif vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_set_buf(win, bufnr)
      end
    end
    terminal_pane.focus_input(win, bufnr, opts and opts.view_mode)
  end

  local API = { config = config }

  function API.new(opts, keep_order)
    return container:open_tile(container:context(), function(place)
      return open_terminal(opts, place and function(buf)
        container:save_pane_order(place({ bufnr = buf }))
      end)
    end, keep_order)
  end

  function API.start_hidden(cwd, opts)
    local buf = vim.api.nvim_create_buf(false, true)
    return start_terminal(buf, cwd, opts) and buf
  end

  function API.adopt(record, saved_pane)
    local data = record.data
    local buf = vim.api.nvim_create_buf(false, true)
    pane_order.set(buf, record.pane_order or (saved_pane and pane_order.get(saved_pane)))
    profile.on_adopt(buf, data)
    if not backend.adopt(buf, record) then
      vim.api.nvim_buf_delete(buf, { force = true })
      return
    end
    register_terminal(buf, data.cwd)
    return buf
  end

  function API.focus(bufnr, opts, reopen)
    local cur = bufnr or profile.current()
    if not cur or not backend.running(cur) then
      nx("no terminal — use " .. profile.hint_open .. " to open", vim.log.levels.INFO)
      return false
    end
    if not container:visible_window(profile.cwd(cur), cur) then
      if reopen then container:hide() else opts = container:reuse(cur, opts) end
    end
    local win = win_for_buf(cur)
    if not win then
      show_terminal(cur, opts)
      return true
    end
    terminal_pane.configure_window(win, container.opts.highlights)
    vim.api.nvim_set_current_win(win)
    resume_terminal_view(win, cur, opts)
    return true
  end

  function API.paste(payload, target, opts, on_done)
    local pinned = target
    local function finish(ok)
      if on_done then on_done(ok) end
      return ok
    end
    local function deliver(attempt)
      local buf = pinned
      if not terminal_pane.running(buf) then
        if attempt == 3 then
          nx("terminal not ready", vim.log.levels.ERROR)
          return finish(false)
        end
        vim.defer_fn(function() deliver(attempt + 1) end, 200)
        return nil
      end
      if not win_for_buf(buf) then API.focus(buf, opts) end
      if not terminal_pane.send(buf, "\27[200~" .. payload .. "\27[201~") then
        nx("could not send to the terminal", vim.log.levels.ERROR)
        return finish(false)
      end
      local win = win_for_buf(buf)
      if win then
        vim.api.nvim_set_current_win(win)
        vim.cmd.startinsert()
      end
      return finish(true)
    end
    if not pinned then
      local cur = profile.current()
      if terminal_pane.running(cur) then pinned = cur end
    end
    if pinned and terminal_pane.running(pinned) then return deliver(1) end
    if pinned then
      -- Explicit target was provided: never redirect to a different terminal.
      vim.defer_fn(function() deliver(1) end, 200)
      return nil
    end
    pinned = open_terminal(opts)
    if not pinned then return finish(false) end
    vim.defer_fn(function() deliver(1) end, 200)
    return nil
  end

  function API.setup()
    -- Rebind surviving panes after a config reload.
    for _, pane in ipairs(container:panes(nil, profile.name)) do
      register_terminal(pane.bufnr, pane.data.cwd)
    end
    local cur = profile.current()
    local win = cur and win_for_buf(cur)
    if win then
      view_container.show_panel(profile.panel)
      container:use_anchor(view_container.group_anchor(win))
      terminal_pane.configure_window(win, container.opts.highlights)
      pcall(show, cur, win)
    end
  end

  return API
end

return M
