-- Adds and removes the repositories of a workspace with the `mkws` command.
local current_folder = require("luanphan.worktree.cwd")
local paths = require("luanphan.paths")
local repositories = require("luanphan.repositories")

local M = {}

local function fail(message, code, done)
  vim.notify(message, vim.log.levels.ERROR)
  if done then done({ code = code, stderr = message }) end
end

local function reload_tree(root)
  local ok, api = pcall(require, "nvim-tree.api")
  if not ok then return end
  if root then pcall(api.tree.change_root, root) end
  pcall(api.tree.reload)
end

-- `problem()` tells what is wrong after an exit code of 0, nil when nothing is.
local function run(args, repository, workspace, problem, finish)
  vim.system(vim.list_extend({ "mkws" }, args), { cwd = workspace, text = true }, vim.schedule_wrap(function(result)
    local wrong = result.code == 0 and problem()
    if wrong then
      result.code = 1
      result.stderr = vim.trim((result.stderr or "") .. "\n" .. wrong)
    end
    if result.code ~= 0 then
      local output = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or "")):gsub("\27%[[%d;]*m", "")
      vim.notify(("mkws %s failed for %s"):format(args[1], repository.name)
        .. (output ~= "" and ":\n" .. output or ""), vim.log.levels.ERROR)
    end
    finish(result)
  end))
end

function M.add(repository, workspace, on_complete)
  if vim.fn.executable("mkws") ~= 1 then return fail("mkws is not available on PATH", 127, on_complete) end

  vim.notify("Adding " .. repository.name .. " to workspace...")
  local target = workspace .. "/" .. repository.name
  run({ "--add", repository.path }, repository, workspace, function()
    return not repositories.exists(target) and "mkws completed without creating " .. target or nil
  end, function(result)
    if result.code == 0 then
      reload_tree()
      vim.notify("Added " .. repository.name .. " to workspace")
    end
    if on_complete then on_complete(result) end
  end)
end

function M.remove(repository, workspace, on_complete)
  if vim.fn.executable("mkws") ~= 1 then return fail("mkws is not available on PATH", 127, on_complete) end

  local function buffers()
    return vim.tbl_filter(function(buf)
      return paths.is_within(vim.api.nvim_buf_get_name(buf), repository.path)
    end, vim.api.nvim_list_bufs())
  end
  if vim.iter(buffers()):any(function(buf) return vim.bo[buf].modified end) then
    return fail("Save or discard modified buffers before removing " .. repository.name, 1, on_complete)
  end

  local previous = current_folder()
  local inside = paths.is_within(previous, repository.path)
  if inside then vim.cmd("cd " .. vim.fn.fnameescape(workspace)) end

  vim.notify("Removing " .. repository.name .. " from workspace...")
  run({ "remove", repository.name }, repository, workspace, function()
    return paths.is_directory(repository.path) and "mkws completed without removing " .. repository.path or nil
  end, function(result)
    if result.code == 0 then
      for _, client in ipairs(vim.lsp.get_clients()) do
        local root = client.config and client.config.root_dir
        if type(root) == "string" and paths.is_within(root, repository.path) then client:stop() end
      end
      for _, buf in ipairs(buffers()) do pcall(vim.api.nvim_buf_delete, buf, { force = false }) end
      reload_tree(inside and workspace or nil)
      vim.notify("Removed " .. repository.name .. " from workspace")
    elseif inside and paths.is_directory(previous) then
      pcall(vim.cmd, "cd " .. vim.fn.fnameescape(previous))
    end
    if on_complete then on_complete(result) end
  end)
end

return M
