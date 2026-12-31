local M = {}

---Get the Go test / example function name under (or above) the cursor.
---@return string fname The test function name (e.g. "TestFoo") or '' if none.
function M.get_test_name()
  -- Search **backwards**, accept match at cursor, don't move cursor, no wrap.
  local lnum = vim.fn.search([[func \(Test\|Example\)]], 'bcnW')
  if lnum == 0 then
    return ''
  end

  -- Grab the declaration line.
  local decl = vim.fn.getline(lnum)

  -- Extract the identifier after `func` and before `(`
  -- e.g. "func TestFoo(t *testing.T)"  ->  "TestFoo"
  local name = decl:match('%s*func%s+([%w_]+)%s*%(') or ''

  return name
end

---@return string
local function go_bin()
  local path = vim.fn.exepath("go")
  if path == "" then path = vim.fn.exepath("/usr/local/go/bin/go") end
  return path ~= "" and path or "go"
end

---Resolve the current buffer's Go import path and package directory.
---@return string|nil import_path
---@return string|nil package_dir
function M.get_current_import_path()
  local file_dir = vim.fn.expand("%:p:h")
  if file_dir == "" then return nil end
  local result = vim.system({ go_bin(), "list", "-f", "{{.ImportPath}}", "." }, { cwd = file_dir, text = true }):wait(10000)
  if result.code ~= 0 then return nil end
  local output = vim.trim(result.stdout or "")
  if output == "" then return nil end
  return vim.split(output, "\n", { plain = true })[1], file_dir
end

local function resolve_import_path_async(file_dir, callback)
  if file_dir == "" then return callback(nil) end
  vim.system({ go_bin(), "list", "-f", "{{.ImportPath}}", "." }, { cwd = file_dir, text = true, timeout = 10000 },
    vim.schedule_wrap(function(result)
      if result.code ~= 0 then return callback(nil) end
      local output = vim.trim(result.stdout or "")
      if output == "" then return callback(nil) end
      callback(vim.split(output, "\n", { plain = true })[1], file_dir)
    end))
end

local function quote_arg(arg)
  return arg:find("[^%w%-%._/=]", 1) and vim.fn.shellescape(arg) or arg
end

---Run `go test` on the current package in a persistent workspace terminal tab.
---@param arguments string[] arguments passed to `go test` (`"%s"` and `"%s/..."` expand to the import path)
local function run_go_tests(arguments)
  local file_dir = vim.fn.expand("%:p:h")
  resolve_import_path_async(file_dir, function(import_path, package_dir)
    if not import_path then
      vim.notify("Could not resolve import path (is `go list` valid here?)", vim.log.levels.ERROR)
      return
    end

    local parts = { vim.fn.shellescape(go_bin()), "test" }
    for _, arg in ipairs(arguments) do
      local value = arg == "%s" and import_path or arg == "%s/..." and (import_path .. "/...") or arg
      parts[#parts + 1] = quote_arg(value)
    end
    local command = table.concat(parts, " ")
    local full = string.format("printf '%%s\\n\\n' %s && %s", vim.fn.shellescape("$ " .. command), command)
    require("luanphan.terminal").run_command(full, package_dir, "Go test")
  end)
end

---Run the Go test / example function name under (or above) the cursor.
function M.run_go_test_at_cursor()
  local test_name = M.get_test_name()
  if test_name == "" then
    vim.notify("No test function found near cursor", vim.log.levels.WARN)
    return
  end
  run_go_tests({ "-timeout", "30s", "-run", "^" .. test_name .. "$", "%s", "-count=1", "-v" })
end

---Run all tests in the current package.
function M.run_go_test_file()
  run_go_tests({ "-timeout", "30s", "%s", "-count=1", "-v" })
end

---Run all tests in the current package and its subpackages.
function M.run_go_test_package()
  run_go_tests({ "-timeout", "60s", "%s/...", "-count=1", "-v" })
end

return M
