local function command()
  -- A remote host has its own shell; the local 'shell' path may not exist there.
  if require("luanphan.host_container").host() then return { "sh", "-c", 'exec "${SHELL:-sh}" -i' } end
  return { vim.o.shell, "-i" }
end

local M = {
  icon = "\u{f489}",
  command = command,
  shell = true,
  restore_on_open = true,
  defaults = {
    cmd = command,
  },
}

M.new_session_id = require("luanphan.view_container.uuid").new

function M.resume()
  return {}
end

function M.display_title()
  return ""
end

return M
