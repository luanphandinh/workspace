-- Grok's plan usage: first asks `grok usage --json` (which reports standalone Grok plans), and
-- when the account is team-managed through a shared Cursor session (`~/.grok/auth.json`), queries
-- the Cursor usage dashboard with that session's token just like cursor/usage.lua.
local M = {}
local cursor_usage = require("luanphan.agents.plugins.cursor.usage")

-- Seconds a value stays good when the row comes back on screen. A Grok agent that finishes always asks.
M.keep = 300

local function grok_home()
  return (vim.env.GROK_HOME ~= "" and vim.env.GROK_HOME) or (vim.fn.expand("~") .. "/.grok")
end

local function auth_file()
  return (vim.env.NVIM_GROK_AUTH_FILE ~= "" and vim.env.NVIM_GROK_AUTH_FILE) or (grok_home() .. "/auth.json")
end

local function service()
  return (vim.env.NVIM_GROK_API ~= "" and vim.env.NVIM_GROK_API)
    or (vim.env.NVIM_CURSOR_API ~= "" and vim.env.NVIM_CURSOR_API)
    or "https://cursor.com"
end

local function usage_command()
  if vim.env.NVIM_GROK_USAGE_CMD ~= nil then
    return vim.env.NVIM_GROK_USAGE_CMD ~= "" and vim.env.NVIM_GROK_USAGE_CMD or nil
  end
  return vim.fn.executable("grok") == 1 and "grok" or nil
end

local function cursor_token()
  local ok, lines = pcall(vim.fn.readfile, auth_file())
  local decoded, data = pcall(vim.json.decode, ok and table.concat(lines, "\n") or "")
  local session = decoded and type(data) == "table" and data["cursor::session"]
  return type(session) == "table" and type(session.key) == "string" and session.key or nil
end

-- Whether Grok is signed in through a shared Cursor session.
function M.shares_cursor_account()
  return cursor_token() ~= nil
end

-- Parses an RFC 3339 UTC timestamp ("2026-06-08T00:00:00Z") into epoch seconds.
local function parse_rfc3339(text)
  if type(text) ~= "string" then return nil end
  local y, m, d, H, min, s = text:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)")
  if not y then return nil end
  local local_time = os.time({
    year = tonumber(y), month = tonumber(m), day = tonumber(d),
    hour = tonumber(H), min = tonumber(min), sec = tonumber(s), isdst = false,
  })
  local utc = os.date("!*t", local_time)
  local offset = local_time - os.time({
    year = utc.year, month = utc.month, day = utc.day,
    hour = utc.hour, min = utc.min, sec = utc.sec, isdst = false,
  })
  return local_time + offset
end

local function parse_cli_usage(data)
  if type(data) ~= "table" or data.status ~= "ok" then return nil end
  local payg = type(data.payAsYouGo) == "table" and data.payAsYouGo or nil
  if payg and payg.mode == "limited" then
    local used, limit = tonumber(payg.usedCents), tonumber(payg.limitCents)
    if used and limit and limit > 0 then
      return { quota = { used = used / 100, limit = limit / 100, unit = "$" } }
    end
  end
  local percent = tonumber(data.usedPercent)
  local period = data.period == "weekly" and "weekly" or data.period == "monthly" and "monthly" or nil
  if percent and period then
    return { [period] = { percent = percent, resets_at = parse_rfc3339(data.resetsAt) } }
  end
end

local function read_shared_cursor(done)
  local token = cursor_token()
  if not token then return done(nil) end
  cursor_usage.read_with_token(token, service(), done)
end

-- Calls done({ quota = { used, limit, unit } }) or done({ weekly/monthly = { percent, resets_at } });
-- done(nil) when there is no login or no usage is available.
function M.read(done)
  local cmd = usage_command()
  if not cmd then return read_shared_cursor(done) end
  vim.system({ cmd, "usage", "--json" }, { text = true, timeout = 10000 }, vim.schedule_wrap(function(result)
    if result.code == 0 then
      local ok, data = pcall(vim.json.decode, result.stdout or "", { luanil = { object = true } })
      local parsed = ok and parse_cli_usage(data)
      if parsed then return done(parsed) end
    end
    read_shared_cursor(done)
  end))
end

return M
