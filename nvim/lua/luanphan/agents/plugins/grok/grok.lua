-- Grok reports its own status via OSC 7501 (picked up directly by herdr-core and by
-- pane_status.from_osc on tmux). Session IDs for new panes come from the launch script.
local M = {
  icon = "\u{e61b}",
  icon_color = "fg",
  plugin = "luanphan-grok-agent",
  programs = { "grok" },
  status = { initial = "idle" },
  -- After a restart, opening the panel in a folder brings back every session saved there.
  restore_on_open = true,
  -- Grok with a generated session id for new panes: see the launch script.
  defaults = { cmd = { vim.fn.stdpath("config") .. "/lua/luanphan/agents/plugins/grok/launch" } },
}

function M.resume(id)
  return { "--resume", id }
end

function M.display_title(title)
  return title
end

-- The session's name is kept with it: the sidebar lists a saved session by it.
function M.saved_title(bufnr)
  return require("luanphan.view_container").own_label(bufnr, "grok")
end

function M.decode_event(bufnr, event, emit)
  local id = (event.sequence or ""):match("^\27%]39001;grok%-session=([%x-]+)$")
  if id then
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(bufnr) then emit({ thread_id = id }) end
    end)
    return
  end
  if not event.title then return end
  local buf = vim.b[bufnr]
  if buf.luanphan_grok_title == event.title then return end
  buf.luanphan_grok_title = event.title
  emit({ refresh_title = true, save_title = true })
end

return M
