-- The terminal title carries the session state: "◐ name"/"◑ name" alternate while working and
-- "✳ name" means idle or waiting for input (">" and "*" when only ASCII is allowed).
local M = {
  icon = "\u{ec82}",
  icon_color = "#D97757",
  plugin = "luanphan-claude-agent",
  programs = { "claude", "claude-code" },
  status = { initial = "idle" },
  -- After a restart, opening the panel in a folder brings back every session saved there.
  restore_on_open = true,
  -- Claude with this folder's session hook: see the launch script.
  defaults = { cmd = { vim.fn.stdpath("config") .. "/lua/luanphan/agents/plugins/claude/launch" } },
  -- How much of the plan is used, for the row above the agents sidebar: see agents/usage.lua.
  usage = require("luanphan.agents.plugins.claude.usage"),
}

function M.resume(id)
  return { "--resume", id }
end

local working = { ["◐"] = true, ["◑"] = true, [">"] = true }
local resting = { ["✳"] = true, ["*"] = true }

function M.display_title(title)
  if type(title) ~= "string" then return title end
  local prefix, name = title:match("^(%S+) (.*)$")
  if working[prefix] then return name, "working" end
  if resting[prefix] then return name, "idle" end
  return title
end

-- The session's name is kept with it: the sidebar lists a saved session by it.
function M.saved_title(bufnr)
  return require("luanphan.view_container").own_label(bufnr, "claude")
end

function M.decode_event(bufnr, event, emit)
  local id = (event.sequence or ""):match("^\27%]39001;claude%-session=([%x-]+)$")
  if id then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(bufnr) then emit({ thread_id = id }) end
    end)
    return
  end
  if not event.title then return end
  local name, status = M.display_title(event.title)
  if not status then return emit({ refresh_title = true }) end
  local buf = vim.b[bufnr]
  -- Coming to rest after work means the turn finished.
  if status == "idle" and (buf.luanphan_view_status == "working" or buf.luanphan_view_status == "done") then status = "done" end
  if status ~= buf.luanphan_view_status or buf.luanphan_claude_emitted_status ~= status then
    buf.luanphan_claude_emitted_status = status
    emit({ status = status })
  end
  -- The prefix animates every second; only a new name needs the bar redrawn.
  if buf.luanphan_claude_title == name then return end
  buf.luanphan_claude_title = name
  emit({ refresh_title = true, save_title = true })
end

return M
