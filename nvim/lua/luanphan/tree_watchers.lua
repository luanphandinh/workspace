-- nvim-tree stops one folder watch for each folder of a root it leaves, inside the call that
-- changes the root, and on macOS each stop blocks while the system rebuilds its file-event
-- stream: a root with some fifty folders of real repositories froze a workspace switch for
-- most of a second. Here the watches are taken out of nvim-tree's hands as it lets go of them
-- and stopped one per turn of the event loop, so keys and redraws run in between. They are
-- closed too, which nvim-tree leaves to the garbage collector.
local M = {}

local queue, timer = {}, nil

local function stop_next()
  local handle = table.remove(queue, 1)
  if handle then
    pcall(handle.stop, handle)
    if not handle:is_closing() then pcall(handle.close, handle) end
  end
  if #queue == 0 and timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

function M.setup()
  local Watcher = require("nvim-tree.watcher").Watcher
  if M.wrapped == Watcher then return end
  M.wrapped = Watcher
  local destroy = Watcher.destroy
  Watcher.destroy = function(self)
    local event = self.event
    local handle = type(event) == "table" and event.fs_event
    local listeners = handle and event.listeners
    -- nvim-tree stops a folder's watch when its last listener leaves: this one.
    if type(listeners) == "table" and #listeners == 1 and listeners[1] == self.listener then
      event.fs_event = nil
      queue[#queue + 1] = handle
      if not timer then
        timer = assert(vim.uv.new_timer())
        timer:start(0, 1, stop_next)
      end
    end
    return destroy(self)
  end
end

return M
