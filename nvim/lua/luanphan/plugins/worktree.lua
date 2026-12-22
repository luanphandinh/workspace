-- Switching between folders, repositories and workspaces (<leader>w); see luanphan/worktree/.
local api

local function setup()
  if api then return api end
  local buffers = require("luanphan.worktree.buffers")
  local discovery = require("luanphan.worktree.discovery")
  local mkws = require("luanphan.worktree.mkws")
  local pickers = require("luanphan.worktree.pickers")
  local switch = require("luanphan.worktree.switch")
  buffers.setup()

  for name, command in pairs({
    WorktreeSwitch = { pickers.pick_worktree, "Switch nvim instance to another git worktree" },
    FolderSwitch = { function() pickers.pick_folder() end, "Browse folders and switch the current workspace" },
    ProjectSwitch = { pickers.pick_workspace_project, "Pick a local workspace and switch to its root" },
    RepositorySwitch = {
      pickers.pick_project, "Switch nvim instance to an adjacent workspace or root git repository",
    },
    RepositoryAdd = { pickers.pick_add_repository, "Add a source repository to the current workspace" },
    RepositoryRemove = { pickers.pick_remove_repository, "Remove a repository from the current workspace" },
  }) do
    vim.api.nvim_create_user_command(name, command[1], { desc = command[2] })
  end

  api = vim.tbl_extend("error", {}, pickers, switch, discovery, {
    add_repository = mkws.add,
    remove_repository = mkws.remove,
    refire_filetype_all = buffers.refire_filetype,
    snapshot = buffers.snapshot,
    store_key = buffers.store_key,
  })
  _G._luanphan_wt_test = api
  return api
end

local function picker(method)
  return function() setup()[method]() end
end

local spec = {
  "luanphan-worktree",
  virtual = true,
  -- Keeps the last folder known, for when the current one gets deleted.
  init = function()
    local remember = require("luanphan.worktree.cwd")
    remember()
    vim.api.nvim_create_autocmd({ "VimEnter", "DirChanged" }, {
      group = vim.api.nvim_create_augroup("LuanphanWorktreeLastCwd", { clear = true }),
      callback = function() remember() end,
    })
  end,
  cmd = {
    "WorktreeSwitch",
    "FolderSwitch",
    "ProjectSwitch",
    "RepositorySwitch",
    "RepositoryAdd",
    "RepositoryRemove",
  },
  keys = {
    { "<leader>wf", picker("pick_folder"), desc = "Pick workspace folder" },
    { "<leader>wa", picker("pick_add_repository"), desc = "Add repository" },
    { "<leader>wd", picker("pick_remove_repository"), desc = "Remove repository" },
    { "<leader>wr", picker("pick_project"), desc = "Pick repository" },
    { "<leader>wp", picker("pick_workspace_project"), desc = "Pick workspace" },
  },
  config = setup,
  -- The folder agents are grouped under: the workspace, else the checkout.
  agent_workspace = function(cwd)
    local discovery = require("luanphan.worktree.discovery")
    return discovery.workspace_root(cwd) or discovery.checkout_folder(cwd) or cwd
  end,
  activate_agent = function(...) return setup().activate_agent(...) end,
}

-- Share the same setup between Lazy's spec import and sidebar calls.
package.loaded["luanphan.plugins.worktree"] = spec
return spec
