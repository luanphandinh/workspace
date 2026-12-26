-- Claude's rate limits, as its status line last got them: bin/claude-code-statusline keeps them in a
-- file. Nothing is asked of the service, and no login is read.
local M = {}

function M.path()
  local state = vim.env.XDG_STATE_HOME
  return ((state and state ~= "") and state or vim.fn.expand("~/.local/state")) .. "/agent-usage/claude.json"
end

local function window(limits, name)
  local percent = type(limits[name]) == "table" and tonumber(limits[name].used_percentage)
  if percent then return { percent = percent, resets_at = tonumber(limits[name].resets_at) } end
end

-- Calls done({ weekly = window, session = window }), each `{ percent, resets_at }` or nil; done(nil)
-- when no limits are kept yet.
function M.read(done)
  local ok, lines = pcall(vim.fn.readfile, M.path())
  local decoded, data = pcall(vim.json.decode, ok and table.concat(lines, "\n") or "")
  local limits = decoded and type(data) == "table" and data.rate_limits
  if type(limits) ~= "table" then return done(nil) end
  done({ weekly = window(limits, "seven_day"), session = window(limits, "five_hour") })
end

return M
