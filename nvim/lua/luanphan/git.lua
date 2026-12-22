local M = {}

local function command(folder, args)
  return vim.list_extend({ "git", "-C", folder }, args)
end

-- Runs git and waits for it. Returns its output lines, nil when it fails.
function M.lines(folder, args)
  local output = vim.fn.systemlist(command(folder, args))
  return vim.v.shell_error == 0 and output or nil
end

-- The first output line, nil when git fails or prints nothing.
function M.first(folder, args)
  local value = vim.trim((M.lines(folder, args) or {})[1] or "")
  return value ~= "" and value or nil
end

-- The top folder of the checkout that holds `folder`.
function M.root(folder)
  return M.first(folder, { "rev-parse", "--show-toplevel" })
end

-- Runs git without waiting for it: a blocking call freezes the editor for every repository of a
-- workspace in turn. `done(result)` runs on the main loop; result.lines is nil when git fails.
function M.start(folder, args, done)
  local finish = vim.schedule_wrap(function(result)
    result.lines = result.code == 0 and vim.split(result.stdout or "", "\n", { trimempty = true }) or nil
    done(result)
  end)
  if not pcall(vim.system, command(folder, args), { text = true }, finish) then finish({ code = -1 }) end
end

return M
