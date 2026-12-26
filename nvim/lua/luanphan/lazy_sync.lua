-- What `make nvim-config` runs once the config is copied: a lazy.nvim command. A restore asks
-- every plugin's remote, which takes seconds, so it is skipped when each plugin already is at
-- the commit the lock file names.
local function at_lock()
  local git, lock = require("lazy.manage.git"), require("lazy.manage.lock")
  local any = false
  for _, plugin in pairs(require("lazy.core.config").plugins) do
    if plugin.url then
      local locked, info = lock.get(plugin), plugin._.installed and git.info(plugin.dir)
      if not (locked and info and info.commit == locked.commit) then return false end
      any = true
    end
  end
  return any
end

return function(command)
  if command == "restore" and at_lock() then return print("plugins are at lazy-lock.json") end
  vim.cmd("Lazy! " .. command)
end
