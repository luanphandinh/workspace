-- The current folder; once that is deleted, the last one known.
local KEY = "luanphan_workspace_last_cwd"

return function()
  local ok, cwd = pcall(vim.fn.getcwd)
  if ok and cwd ~= "" then
    cwd = cwd:gsub("/$", "")
    vim.g[KEY] = cwd
    return cwd
  end
  return vim.g[KEY] or ""
end
