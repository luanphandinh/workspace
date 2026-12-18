local M = {
  icon = "\u{f1b2}",
  plugin = "luanphan-cursor-agent",
  programs = { "agent", "cursor-agent" },
  status = { initial = "idle" },
  -- After a restart, opening the panel in a folder brings back every session saved there.
  restore_on_open = true,
  -- It hides the terminal's cursor and paints one cell in reverse video as its own.
  paints_cursor = true,
  defaults = {
    cmd = {
      "sh", "-c", [[export NVIM_CURSOR_AGENT_TTY="$(tty)"; exec cursor-agent --plugin-dir "$0" "$@"]],
      vim.fn.stdpath("config") .. "/lua/luanphan/agents/plugins/cursor",
    },
  },
}

local title_status = {
  ["📤"] = "working", ["📂"] = "loading", ["🔄"] = "working",
  ["⌨️"] = "working", ["🧭"] = "working", ["⏳"] = "working",
  ["📋"] = "working", ["📝"] = "working",
  ["❓"] = "blocked", ["🔐"] = "blocked", ["✅"] = "idle",
}

-- Cursor runs other makers' models: a pane shows the icon of its model's maker, led by Cursor's
-- own. With one of Cursor's own models, its icon stands alone.
-- Each maker's icon has a color: a pane kind's name takes that kind's own icon color.
local anthropic = { icon = "\u{ec82}", color = "claude" }
local openai = { icon = "\u{ec81}", color = "codex" }
-- No font has Gemini's own mark: the four-point star is its shape.
local google = { icon = "\u{f0ae2}", color = "#D96570" }
local xai = { icon = "\u{e61b}" }
local makers = {
  { "claude", anthropic }, { "opus", anthropic }, { "sonnet", anthropic }, { "haiku", anthropic },
  { "gemini", google }, { "grok", xai }, { "gpt", openai }, { "codex", openai },
}

-- Between the two icons: a space. kitty draws an icon over the space after it, across both
-- cells, so Cursor's icon is centered there: about half a cell from the maker's icon.
local gap = " "

function M.item_icon(model)
  model = type(model) == "string" and model:lower() or ""
  for _, maker in ipairs(makers) do
    if model:find(maker[1], 1, true) then return maker[2].icon, M.icon .. gap, maker[2].color end
  end
  return M.icon
end

function M.resume(id)
  return { "--resume", id }
end

function M.display_title(title)
  if type(title) ~= "string" then return title end
  local name, icon = title:match("^(.*) %- (%S+) ")
  local status = title_status[icon]
  if not status then return title end
  return name, status
end

function M.saved_title(bufnr)
  return require("luanphan.view_container").tab_label(bufnr, "cursor")
end

function M.decode_event(bufnr, event, emit)
  local id = event.sequence:match("^\27%]39001;cursor%-session=([%x-]+)$")
  if id then
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(bufnr) then return end
      emit({ thread_id = id })
    end)
    return
  end
  local model = event.sequence:match("^\27%]39001;cursor%-model=([%w%._ %-]+)$")
  if model then
    emit({ model = model })
  elseif event.title then
    local buf = vim.b[bufnr]
    local name, status = M.display_title(event.title)
    local previous = buf.luanphan_view_status
    if status == "idle" and (previous == "working" or previous == "blocked" or previous == "done") then
      status = "done"
    end
    emit({ status = status == "loading" and "idle" or status })
    if buf.luanphan_cursor_title == name then return end
    buf.luanphan_cursor_title = name
    vim.schedule(function() emit({ refresh_title = true, save_title = true }) end)
  end
end

return M
