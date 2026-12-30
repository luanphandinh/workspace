-- Claude's rate limits, as its status line last got them: bin/claude-code-statusline keeps them in a
-- file. Nothing is asked of the service, and no login is read.
local M = {}
local uv = vim.uv or vim.loop

function M.path()
  local state = vim.env.XDG_STATE_HOME
  return ((state and state ~= "") and state or vim.fn.expand("~/.local/state")) .. "/agent-usage/claude.json"
end

local function window(limits, name)
  local percent = type(limits[name]) == "table" and tonumber(limits[name].used_percentage)
  if percent then return { percent = percent, resets_at = tonumber(limits[name].resets_at) } end
end

-- Calls done({ weekly = window, session = window }), each `{ percent, resets_at }` or nil; done(nil)
-- when no limits are kept yet. Reads asynchronously via libuv so slow fs opens never block the UI.
function M.read(done)
  local path = M.path()
  uv.fs_open(path, "r", 438, function(open_err, fd)
    if open_err or not fd then return vim.schedule(function() done(nil) end) end
    uv.fs_fstat(fd, function(stat_err, stat)
      if stat_err or not stat or stat.size <= 0 then
        uv.fs_close(fd, function() end)
        return vim.schedule(function() done(nil) end)
      end
      uv.fs_read(fd, stat.size, 0, function(read_err, content)
        uv.fs_close(fd, function() end)
        vim.schedule(function()
          if read_err or not content or content == "" then return done(nil) end
          local decoded, data = pcall(vim.json.decode, content)
          local limits = decoded and type(data) == "table" and data.rate_limits
          if type(limits) ~= "table" then return done(nil) end
          done({ weekly = window(limits, "seven_day"), session = window(limits, "five_hour") })
        end)
      end)
    end)
  end)
end

return M
