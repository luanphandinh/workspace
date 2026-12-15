local M = {
  icon = "\u{f1b2}",
  plugin = "luanphan-cursor-agent",
  programs = { "agent", "cursor-agent" },
  status = { initial = "idle" },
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

-- Without an id, `--resume` opens Cursor's chat picker.
function M.resume(id)
  return { "--resume", id }
end

M.defaults.args = M.resume()

-- Cursor's chat picker always opens on "All chats"; the right arrow switches it to "This workspace".
function M.on_launch(bufnr, command)
  if command[#command] ~= "--resume" then return end
  local timer, ticks = vim.uv.new_timer(), 0
  timer:start(100, 100, vim.schedule_wrap(function()
    if timer:is_closing() then return end
    ticks = ticks + 1
    local done = ticks > 150 or not vim.api.nvim_buf_is_valid(bufnr)
    if not done then
      for _, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
        if line:find("All chats", 1, true) and line:find("This workspace", 1, true) then
          require("luanphan.view_container.terminal").send(bufnr, "\27[C")
          done = true
          break
        end
      end
    end
    if done then timer:stop(); timer:close() end
  end))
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
