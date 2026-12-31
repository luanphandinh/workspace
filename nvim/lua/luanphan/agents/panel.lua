-- Terminal agents panel factory. The panel is the same on every backend (tmux or herdr-core);
-- agents/main.lua picks one.
-- The managed panel does the work; this file lists the agent providers and the agent-only
-- behavior: sending a selection to an agent and the workspace sidebar.
local P = {}
local view_container = require("luanphan.view_container")
local selection = require("luanphan.agents.selection")
local usage = require("luanphan.agents.usage")

local agent_order = { "codex", "cursor", "claude", "grok", "terminal" }
local panels = {}

-- Every agents panel, in creation order. A workspace switch hides all of them.
function P.all()
  return vim.list_slice(panels)
end

-- opts: name (overlay name), key, backend (module name), noun, label (key descriptions),
-- extra_keys.
function P.create(opts)
  local M = {}
  local agent_key = opts.key
  -- The workspaces sidebar, once M.window_bar() has made it.
  local window_bar

  local providers = {}
  for _, name in ipairs(agent_order) do
    providers[name] = name == "terminal" and require("luanphan.view_container.shell")
      or require("luanphan.agents.plugins." .. name .. "." .. name)
  end

  local function is_agent(name)
    return providers[name] ~= nil and not providers[name].shell
  end

  local shell_kind = vim.iter(agent_order):find(function(name) return providers[name].shell end)

  function M.toggle()
    require("luanphan.recent_paths").touch(vim.fn.getcwd())
    return view_container.toggle_overlay(opts.name)
  end

  function M.open_terminal()
    if not shell_kind then return false end
    require("luanphan.recent_paths").touch(vim.fn.getcwd())
    return view_container.show_overlay(opts.name, function()
      M.restore_running()
      local cwd = M.container:context()
      local options
      if not M.container:recent_pane(cwd) then
        local saved = M.sessions.latest(cwd)
        if saved and saved.page and saved.page ~= "" then options = { page = saved.page } end
      end
      return M.new(shell_kind, options)
    end)
  end

  M.panel = require("luanphan.view_container.managed_panel").create(M, {
    backend = require(opts.backend),
    providers = providers, kinds = agent_order, noun = opts.noun, default_title = "Default Agent",
    session_dir = function(kind)
      return vim.g["luanphan_" .. kind .. "_sessions_dir"]
        or vim.fn.stdpath("state") .. "/workspace-" .. kind .. "-sessions"
    end,
    default_kind_file = function()
      return vim.g.luanphan_default_agent_file or (vim.fn.stdpath("data") .. "/default-agent")
    end,
    default_kind = function() return M.default_agent() end,
    defaults = selection.defaults,
    extend_api = selection.attach,
    hint_open = agent_key, toggle = M.toggle,
    prioritize_agent_task = function()
      return require("luanphan.global_settings").current().agents.prioritize_tasks
    end,
    -- An agent that finishes a turn has used more of its plan.
    on_status = function(buf, kind, status)
      if status ~= "done" then return end
      local shown = window_bar ~= nil and window_bar.bar:header_shown()
      local context = { thread_id = vim.b[buf].luanphan_view_thread_id }
      usage.refresh(kind, providers[kind], context, shown)
      if kind == "grok" and providers.grok and providers.grok.usage
        and providers.grok.usage.shares_cursor_account and providers.grok.usage.shares_cursor_account()
        and providers.cursor then
        usage.refresh("cursor", providers.cursor, context, shown)
      end
    end,
    workspace = function(cwd) return require("luanphan.plugins.worktree").agent_workspace(cwd) end,
    group = "LuanphanAgentPanel", startup_group = "LuanphanAgentStartup",
    startup_flag = "luanphan_agent_startup_restored",
    view = {
      layout = function()
        return view_container.layout(require("luanphan.global_settings").current().agents,
          { border = "single", zindex = 45, min_height = 12, tabs = true })
      end,
      bar = function() return M.window_bar().bar end,
      highlights = "NormalFloat:Normal,EndOfBuffer:,WinBar:Normal,WinBarNC:Normal,"
        .. "TabLineSel:Title,TabLine:LineNr,TabLineFill:Normal",
      editor = { key = function(cwd) return "agent:" .. cwd .. ":" .. (M.container:page(cwd) or "") end },
      picker_title = "Terminal Agents",
      picker_opts = { layout_strategy = "center", layout_config = { width = 0.3, height = 0.25 } },
      empty_message = "no terminal agents registered",
      cycle_desc = "Next agent session",
    },
  })

  view_container.register_overlay(opts.name, {
    visible = function() return M.panel.visible() ~= nil end,
    show = function() return M.panel.reopen() end,
    hide = function() return M.hide() end,
  })

  M.sessions = M.panel.sessions
  M.instances = M.panel.instances
  M.default_agent = M.panel.default_kind
  M.set_default_agent = M.panel.set_default_kind
  M.pick_default_agent = M.panel.pick_default_kind

  -- The agent to send to: the one named, else the one in view, else the last used here.
  local function send_target(name)
    local cwd, target = M.container:context(), nil
    if name then
      if not is_agent(name) then return nil end
      target = M.container:recent_pane(cwd, name)
    else
      local visible = M.panel.visible()
      target = visible and is_agent(visible.kind) and visible.bufnr or M.container:recent_pane(cwd, nil, false, is_agent)
      name = target and vim.b[target].luanphan_view_kind or M.default_agent()
    end
    return M.panel.provider(name), target
  end

  -- The running agent last used in `cwd`, as a window bar session.
  function M.recent_agent(cwd)
    local buf = M.container:recent_pane(require("luanphan.paths").real(cwd) or cwd, nil, false, is_agent)
    return buf and vim.iter(M.instances(false)):find(function(instance) return instance.bufnr == buf end)
  end

  -- Whether focus is in this panel's float: one of its panes or its window bar.
  function M.has_focus()
    local anchor = M.container:anchor()
    return anchor ~= nil and require("luanphan.view_container.window").group_anchor(vim.api.nvim_get_current_win()) == anchor
  end

  function M.send_selection(name)
    local provider, target = send_target(name)
    if not provider then return false end
    provider.send_selection(target)
    return true
  end

  -- Pastes `text` into the agent's prompt without pressing Enter, so it can be read first.
  function M.send_text(text, name, on_done)
    local provider, target = send_target(name)
    if not provider then
      if on_done then on_done(false) end
      return false
    end
    return provider.paste(text, target, nil, on_done)
  end

  -- Workspaces sidebar: the panel supplies the rows; selecting one goes through the workspace switcher.
  function M.window_bar()
    if window_bar then return window_bar end
    window_bar = {}
    function window_bar.select_session(session, select_opts)
      if not session then return false end
      local activate = require("luanphan.plugins.worktree").activate_agent
      return M.container:with_panel_windows(function(windows) return activate(session, windows, select_opts, M) end)
    end
    window_bar.bar = M.panel.create_bar({
      filetype = "agent-window-bar",
      -- Above the sidebar: how much of each agent's plan is used. With every agent turned off in
      -- its settings, what the sidebar lists.
      header = function(width, appeared)
        local chunks = usage.chunks(agent_order, providers, M.panel.icon_highlight, width, appeared)
        return #chunks > 0 and chunks or { { "Workspaces" } }
      end,
      activate = function(item, view_mode)
        return window_bar.select_session(item.thread, view_mode and { view_mode = true } or nil)
      end,
    })
    usage.on_change(function() window_bar.bar:render_header() end)
    return window_bar
  end

  local keys = {
    { agent_key, M.toggle, mode = "n", desc = "Toggle " .. opts.label .. "s" },
    { agent_key, function() M.send_selection() end, mode = { "x", "s" }, desc = "Send to active " .. opts.label },
  }
  if shell_kind then
    keys[#keys + 1] = { "<leader>np", M.open_terminal, mode = "n", desc = "New terminal pane" }
  end
  for _, extra in ipairs(opts.extra_keys and opts.extra_keys(M) or {}) do keys[#keys + 1] = extra end
  M.spec = M.panel.plugin_specs(keys)

  panels[#panels + 1] = M
  return M
end

return P
