-- Terminal agents panel factory. The panel is the same on every backend (tmux or herdr-core);
-- agents/main.lua picks one.
-- The managed panel does the work; this file lists the agent providers and the agent-only
-- behavior: sending a selection to an agent and the workspace sidebar.
local P = {}
local view_container = require("luanphan.view_container")
local selection = require("luanphan.agents.selection")

local agent_order = { "codex", "cursor", "claude", "terminal" }
local panels = {}

-- Every agents panel, in creation order. A workspace switch hides all of them.
function P.all()
  return vim.list_slice(panels)
end

-- opts: name (overlay name), key, backend (module name), noun, label (key descriptions), suffix
-- (keeps plugin names, augroups and saved-session folders apart; "" for the first panel),
-- extra_keys, restore_at_startup.
function P.create(opts)
  local M = {}
  local suffix = opts.suffix or ""
  local agent_key = opts.key

  local providers = {}
  for _, name in ipairs(agent_order) do
    local provider = name == "terminal" and require("luanphan.view_container.shell")
      or require("luanphan.agents.plugins." .. name .. "." .. name)
    -- Own plugin names, so lazy.nvim keeps each panel's specs apart.
    if suffix ~= "" and provider.plugin then
      provider = vim.tbl_extend("force", provider, { plugin = provider.plugin .. suffix })
    end
    providers[name] = provider
  end

  local function is_agent(name)
    return providers[name] ~= nil and not providers[name].shell
  end

  function M.toggle()
    require("luanphan.recent_paths").touch(vim.fn.getcwd())
    return view_container.toggle_overlay(opts.name)
  end

  local startup_flag = "luanphan_agent" .. suffix:gsub("%-", "_") .. "_startup_restored"
  if opts.restore_at_startup == false then vim.g[startup_flag] = true end
  local group = "LuanphanAgent" .. suffix:gsub("%-(%l)", string.upper)

  M.panel = require("luanphan.view_container.managed_panel").create(M, {
    backend = require(opts.backend),
    providers = providers, kinds = agent_order, noun = opts.noun, default_title = "Default Agent",
    session_dir = function(kind)
      if suffix == "" and vim.g["luanphan_" .. kind .. "_sessions_dir"] then return vim.g["luanphan_" .. kind .. "_sessions_dir"] end
      return vim.fn.stdpath("state") .. "/workspace" .. suffix .. "-" .. kind .. "-sessions"
    end,
    default_kind_file = function()
      return vim.g.luanphan_default_agent_file or (vim.fn.stdpath("data") .. "/default-agent")
    end,
    default_kind = function() return M.default_agent() end,
    defaults = selection.defaults,
    extend_api = selection.attach,
    hint_open = agent_key, toggle = M.toggle,
    prioritize_finished = function()
      return require("luanphan.global_settings").read().agent_float.prioritize_finished_task
    end,
    workspace = function(cwd) return require("luanphan.plugins.worktree").agent_workspace(cwd) end,
    group = group .. "Panel", startup_group = group .. "Startup", startup_flag = startup_flag,
    view = {
      layout = function()
        return view_container.layout(require("luanphan.global_settings").read().agent_float,
          { border = "single", zindex = 45, min_height = 12 })
      end,
      bar = function() return M.window_bar().bar end,
      highlights = "NormalFloat:Normal,EndOfBuffer:,WinBar:Normal,WinBarNC:Normal,"
        .. "TabLineSel:Title,TabLine:LineNr,TabLineFill:Normal",
      editor = { key = function(cwd) return "agent" .. suffix .. ":" .. cwd end },
      picker_title = opts.picker_title or "Terminal Agents",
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
    local buf = M.container:recent_pane(vim.uv.fs_realpath(cwd) or cwd, nil, false, is_agent)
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
  function M.send_text(text, name)
    local provider, target = send_target(name)
    if not provider then return false end
    provider.paste(text, target)
    return true
  end

  -- Workspaces sidebar: the panel supplies the rows; selecting one goes through the workspace switcher.
  local window_bar
  function M.window_bar()
    if window_bar then return window_bar end
    window_bar = {}
    function window_bar.select_session(session, select_opts)
      if not session then return false end
      local activate = require("luanphan.plugins.worktree").activate_agent
      return M.container:with_panel_windows(function(windows) return activate(session, windows, select_opts, M) end)
    end
    window_bar.bar = M.panel.create_bar({
      title = "Workspaces",
      filetype = "agent-window-bar",
      activate = function(item, view_mode)
        return window_bar.select_session(item.thread, view_mode and { view_mode = true } or nil)
      end,
    })
    return window_bar
  end

  local keys = {
    { agent_key, M.toggle, mode = "n", desc = "Toggle " .. opts.label .. "s" },
    { agent_key, function() M.send_selection() end, mode = { "x", "s" }, desc = "Send to active " .. opts.label },
  }
  for _, extra in ipairs(opts.extra_keys and opts.extra_keys(M) or {}) do keys[#keys + 1] = extra end
  M.spec = M.panel.plugin_specs(keys)

  panels[#panels + 1] = M
  return M
end

return P
