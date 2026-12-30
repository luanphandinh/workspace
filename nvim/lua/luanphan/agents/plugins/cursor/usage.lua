-- Cursor's plan usage, asked of its dashboard with the login its CLI saved. Cursor keeps no usage
-- on disk, so this is the one agent that needs the network. The login is read for each request,
-- goes only to that service, and is never kept, logged or put on a command line.
local M = {}
-- Seconds a value stays good when the row comes back on screen. A Cursor agent that finishes always asks.
M.keep = 300
-- The keychain said no: it is not asked again while this Neovim runs.
local refused = false

-- Tests name their own server and login file here.
local function service() return vim.env.NVIM_CURSOR_API or "https://cursor.com" end

-- The login the CLI saved: an item in the keychain on macOS, elsewhere a file with `accessToken`.
local function login(done)
  local file = vim.env.NVIM_CURSOR_LOGIN_FILE
  if not file and vim.fn.has("mac") == 1 then
    if refused then return done(nil) end
    -- Long enough to answer when macOS asks whether the item may be read.
    return vim.system({ "security", "find-generic-password", "-s", "cursor-access-token", "-a", "cursor-user", "-w" },
      { text = true, timeout = 30000 }, vim.schedule_wrap(function(result)
        refused = result.code ~= 0
        done(not refused and vim.trim(result.stdout or "") or nil)
      end))
  end
  file = file or ((vim.env.XDG_CONFIG_HOME or vim.fn.expand("~/.config")) .. "/cursor/auth.json")
  local ok, lines = pcall(vim.fn.readfile, file)
  local decoded, data = pcall(vim.json.decode, ok and table.concat(lines, "\n") or "")
  done(decoded and type(data) == "table" and type(data.accessToken) == "string" and data.accessToken or nil)
end

-- The user a login is for: the last part of its subject. Nil for a login that is not one or has ended.
local function user_of(token)
  local claims = token:match("^[%w_-]+%.([%w_-]+)%.[%w_-]+$")
  if not claims then return end
  claims = claims:gsub("%-", "+"):gsub("_", "/")
  local ok, text = pcall(vim.base64.decode, claims .. ("="):rep(-#claims % 4))
  local decoded, data = pcall(vim.json.decode, ok and text or "")
  if not decoded or type(data) ~= "table" or type(data.sub) ~= "string" then return end
  if type(data.exp) == "number" and data.exp <= os.time() + 60 then return end
  return data.sub:match("([%w._-]+)$")
end

-- The login goes to curl on its input, where no other program can read it. curl takes no options
-- from the person's own config file (--disable, which has to come first): the request has the login.
local function get(base, path, cookie, done)
  local request = table.concat({
    ('url = "%s%s"'):format(base, path),
    ('header = "Cookie: %s"'):format(cookie),
    'header = "Accept: application/json"',
  }, "\n")
  vim.system({ "curl", "--disable", "--silent", "--fail", "--max-time", "10", "--config", "-" },
    { stdin = request, text = true },
    vim.schedule_wrap(function(result)
      local ok, data = pcall(vim.json.decode, result.code == 0 and result.stdout or "", { luanil = { object = true } })
      done(ok and type(data) == "table" and data or nil)
    end))
end

local function amount(part)
  local used, limit = type(part) == "table" and tonumber(part.used), type(part) == "table" and tonumber(part.limit)
  if used and limit and limit > 0 then return used, limit end
end

-- What the plan's meter is: requests on a plan that counts them, else the money of the plan, of the
-- person's own cap or of the team's pool (in cents), else the percentage Cursor gives.
local function usage(summary, requests)
  local counted = type(requests) == "table" and type(requests["gpt-4"]) == "table" and requests["gpt-4"] or {}
  local used, limit = tonumber(counted.numRequestsTotal or counted.numRequests), tonumber(counted.maxRequestUsage)
  if used and limit and limit > 0 then return { quota = { used = used, limit = limit } } end
  local own = type(summary.individualUsage) == "table" and summary.individualUsage or {}
  local team = type(summary.teamUsage) == "table" and summary.teamUsage or {}
  for _, part in ipairs({ own.plan or false, own.overall or false, team.pooled or false }) do
    used, limit = amount(part)
    if used then return { quota = { used = used / 100, limit = limit / 100, unit = "$" } } end
  end
  local percent = type(own.plan) == "table" and tonumber(own.plan.totalPercentUsed)
  return percent and { monthly = { percent = percent } } or nil
end

-- Calls done({ quota = { used, limit, unit } }) or done({ monthly = { percent } }) using `token`
-- against `base`; done(nil) when the token is invalid/expired or the service does not answer.
function M.read_with_token(token, base, done)
  if vim.fn.executable("curl") ~= 1 then return done(nil) end
  local user = type(token) == "string" and user_of(token)
  if not user then return done(nil) end
  local cookie = ("WorkosCursorSessionToken=%s%%3A%%3A%s"):format(user, token)
  get(base or service(), "/api/usage-summary", cookie, function(summary)
    if not summary then return done(nil) end
    get(base or service(), "/api/usage?user=" .. user, cookie, function(requests) done(usage(summary, requests)) end)
  end)
end

-- Calls done({ quota = { used, limit, unit } }) or done({ monthly = { percent } }); done(nil) when
-- there is no login or the service does not answer.
function M.read(done)
  if vim.fn.executable("curl") ~= 1 then return done(nil) end
  login(function(token) M.read_with_token(token, service(), done) end)
end

return M
