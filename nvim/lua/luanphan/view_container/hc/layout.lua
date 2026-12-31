-- Herdr app layout document synchronization: spaces > tabs > pane trees.
-- Reads the layout document, applies queued edits with conflict retry, and watches for remote updates.
local uv = vim.uv
local backend_panes = require("luanphan.view_container.backend_panes")

local M = {}

local function each_block(node, callback)
  if type(node) ~= "table" then return end
  if node.type == "block" then callback(node) end
  for _, child in ipairs(node.children or {}) do each_block(child, callback) end
end

local function terminal_of(block)
  return vim.tbl_get(block, "content", "terminal")
end

-- Calls visit(tab, space, index) for this core's tabs until it returns true. A space of another
-- machine names that machine's terminals.
local function each_tab(spaces, visit)
  for _, space in ipairs(type(spaces) == "table" and spaces or {}) do
    if type(space) == "table" and not space.machine and type(space.tabs) == "table" then
      for index, tab in ipairs(space.tabs) do
        if type(tab) == "table" and visit(tab, space, index) then return end
      end
    end
  end
end

local function scale(children, factor)
  for _, child in ipairs(children) do
    if vim.tbl_get(child, "size", "weight") then child.size.weight = child.size.weight * factor end
  end
end

-- Adds a terminal to a tab, at an equal share of the room.
local function add_block(tab, address)
  local root = tab.root
  if type(root) ~= "table" or type(root.children) ~= "table" then
    root = { id = tab.id, type = "row", children = { root } }
    tab.root = root
  end
  local children = root.children
  local count, total = #children, 0
  for _, child in ipairs(children) do total = total + (vim.tbl_get(child, "size", "weight") or 0) end
  if total == 0 then
    total = 1
    for _, child in ipairs(children) do child.size = child.size or { weight = 1 / count } end
  end
  scale(children, count / (count + 1))
  children[count + 1] = {
    id = "pd" .. vim.fn.sha256(address .. uv.hrtime()):sub(1, 32), type = "block", content = { terminal = address },
    size = count > 0 and { weight = total / (count + 1) } or nil,
  }
end

-- Takes a terminal out of a tab's tree; the panes beside it share its room.
local function drop_block(node, address)
  local children = type(node.children) == "table" and node.children or {}
  for index = #children, 1, -1 do
    local child = children[index]
    if type(child) == "table" then
      local gone = child.type == "block" and terminal_of(child) == address
      if not gone and drop_block(child, address) then
        if #child.children > 0 then
          if #child.children == 1 then
            child.children[1].size = child.size
            children[index] = child.children[1]
          end
          return true
        end
        gone = true
      end
      if gone then
        table.remove(children, index)
        local left, taken = 0, vim.tbl_get(child, "size", "weight") or 0
        for _, other in ipairs(children) do left = left + (vim.tbl_get(other, "size", "weight") or 0) end
        if left > 0 then scale(children, (left + taken) / left) end
        return true
      end
    end
  end
  return false
end

-- Drops the terminal's pane, its tab when that was the last pane, and its space with the last tab.
local function drop_terminal(spaces, address)
  local tab, space, index
  each_tab(spaces, function(candidate, owner, position)
    each_block(candidate.root, function(block)
      if terminal_of(block) == address then tab, space, index = candidate, owner, position end
    end)
    return tab ~= nil
  end)
  if not tab then return false end
  local empty = tab.root.type == "block"
  if not empty then
    drop_block(tab.root, address)
    empty = #tab.root.children == 0
  end
  if empty then table.remove(space.tabs, index) end
  if #space.tabs == 0 then
    for position, candidate in ipairs(spaces) do
      if candidate == space then table.remove(spaces, position) break end
    end
  end
  return true
end

---@class HcLayoutDeps
---@field state table
---@field app_layout? string
---@field binary string
---@field environment fun(): table
---@field rpc fun(method: string, params: table, callback: fun(reply: table))
---@field rpc_command fun(method: string, params: table): string[], table
---@field rpc_reply fun(result: table): table
---@field on_placed fun(address: string)
---@field has_external fun(): boolean

---Creates the layout document controller for a managed herdr-core panel.
---@param deps HcLayoutDeps
function M.create(deps)
  local state = deps.state
  local app_layout = deps.app_layout
  -- `placed` has the tab of each terminal, `pages` each tab's name and place in its space.
  local placed, pages, layout_read, page_listener = {}, {}, false, nil
  local edits, editing, edited = {}, false, 0

  local layout = {}
  local read_app_layout

  -- Takes in the layout, and tells the panel when it moved one of its panes or changed their tabs.
  local function apply_layout(doc)
    local old = pages
    placed, pages, layout_read = {}, {}, true
    each_tab(type(doc) == "table" and doc.spaces, function(tab, _, index)
      if type(tab.id) ~= "string" then return end
      pages[tab.id] = { name = type(tab.name) == "string" and tab.name or "", position = index }
      each_block(tab.root, function(block)
        local address = terminal_of(block)
        if type(address) == "string" then placed[address] = tab.id end
      end)
    end)
    local changed = false
    for _, pane in pairs(state.buffers) do
      local page = placed[pane.address]
      if page and page ~= pane.data.page then pane.data.page, changed = page, true end
      if page and not vim.deep_equal(old[page], pages[page]) then changed = true end
    end
    if changed and page_listener then page_listener() end
    for address in pairs(placed) do deps.on_placed(address) end
  end

  -- Changes to the document are made one after the other, in the background. Each one is applied to
  -- the document as it is then, and again when another program wrote it in between.
  local function run_edits(attempt)
    deps.rpc("doc.get", { name = app_layout }, function(reply)
      local current, count = reply.result, #edits
      local doc = current and type(current.value) == "table" and current.value or {}
      doc.spaces = type(doc.spaces) == "table" and doc.spaces or {}
      local function finish(written)
        edits, edited = vim.list_slice(edits, count + 1), edited + 1
        if #edits > 0 then return run_edits(1) end
        editing = false
        if written and not state.leaving then apply_layout(doc) else read_app_layout() end
      end
      if not current then return finish(false) end
      local changed = false
      for index = 1, count do changed = edits[index](doc.spaces) or changed end
      if not changed then return finish(true) end
      deps.rpc("doc.set", { name = app_layout, value = doc, version = current.version }, function(answer)
        if vim.tbl_get(answer, "error", "data", "kind") == "conflict" and attempt < 8 then return run_edits(attempt + 1) end
        finish(answer.error == nil and answer.result ~= nil)
      end)
    end)
  end

  -- change(spaces) edits the layout in place and returns true when it changed.
  local function edit_layout(change)
    if not app_layout then return end
    edits[#edits + 1] = change
    if editing then return end
    editing = true
    run_edits(1)
  end

  -- Reads the app's layout. A read that a change made here overtook is dropped: that change ends
  -- with the newer layout.
  read_app_layout = function()
    if state.leaving or editing then return end
    local before = edited
    deps.rpc("doc.get", { name = app_layout }, function(reply)
      if reply.result and not state.leaving and not editing and edited == before then apply_layout(reply.result.value) end
    end)
  end

  -- Puts a pane's terminal in its tab, which is made in the space of its workspace when the layout
  -- has no such tab. One that the app placed itself stays there, unless Neovim just started it.
  function layout.place(address, data, started)
    local folder, page = data.workspace or data.cwd, data.page
    placed[address] = page
    edit_layout(function(spaces)
      if type(folder) ~= "string" then return false end
      local target, present
      each_tab(spaces, function(tab)
        if tab.id == page then target = tab end
        each_block(tab.root, function(block) present = present or terminal_of(block) == address end)
      end)
      if present and not started then return false end
      if present then
        drop_terminal(spaces, address)
        target = nil
        each_tab(spaces, function(tab) if tab.id == page then target = tab return true end end)
      end
      if not target then
        local space = vim.iter(spaces):find(function(item) return item.folder == folder and not item.machine end)
        if not space then
          space = { id = "sp" .. vim.fn.sha256(folder .. uv.hrtime()):sub(1, 32), name = "", folder = folder, tabs = {} }
          spaces[#spaces + 1] = space
        end
        space.tabs = type(space.tabs) == "table" and space.tabs or {}
        target = { id = page, name = "", root = { id = page, type = "row", children = {} } }
        space.tabs[#space.tabs + 1] = target
      end
      add_block(target, address)
      return true
    end)
  end

  function layout.hide(address)
    placed[address] = nil
    edit_layout(function(spaces) return drop_terminal(spaces, address) end)
  end

  function layout.placed_page(address)
    return placed[address]
  end

  -- Gives an adopted terminal its tab: the app's, or else the one it was last in, or one of its own.
  function layout.settle_page(record)
    local page = placed[record.address]
    if page then
      record.data.page = page
    else
      record.data.page = record.data.page or backend_panes.new_page()
      layout.place(record.address, record.data)
    end
    return record
  end

  -- The first panes are laid out by tab, so they wait for the layout, once.
  function layout.read_first()
    if layout_read or not app_layout then return end
    layout_read = true
    local command, options = deps.rpc_command("doc.get", { name = app_layout })
    local ok, job = pcall(vim.system, command, options)
    local reply = ok and deps.rpc_reply(job:wait(5000)) or {}
    if reply.result then apply_layout(reply.result.value) end
  end

  -- The layout stream's first line, and each change after it, mean the layout is read again.
  function layout.watch(delay)
    if not app_layout or state.layout_job or state.leaving then return end
    local heard, pending_read = false, false
    local ok, job = pcall(vim.fn.jobstart, { deps.binary, "events", "--json", "--doc", app_layout }, {
      clear_env = true, env = deps.environment(),
      on_stdout = function(_, data)
        if table.concat(data) == "" then return end
        heard = true
        if pending_read then return end
        pending_read = true
        vim.defer_fn(function()
          pending_read = false
          read_app_layout()
        end, 100)
      end,
      on_exit = function(job)
        if state.layout_job ~= job then return end
        state.layout_job = nil
        local wait = heard and 1000 or math.min((delay or 1000) * 2, 30000)
        vim.defer_fn(function()
          if deps.has_external() then layout.watch(wait) end
        end, wait)
      end,
    })
    if ok and job > 0 then state.layout_job = job end
  end

  function layout.is_editing()
    return editing
  end

  -- callback() runs when a pane is in another tab, or a tab got another name or place.
  function layout.on_pages(callback)
    page_listener = callback
  end

  function layout.page_info(id)
    return pages[id]
  end

  function layout.rename_page(id, name)
    edit_layout(function(spaces)
      local found
      each_tab(spaces, function(tab)
        if tab.id == id then tab.name, found = name, true end
        return found
      end)
      return found
    end)
  end

  -- Puts these tabs of one space in this order; its other tabs keep their places.
  function layout.order_pages(ids)
    edit_layout(function(spaces)
      local by_id, places, owner = {}, {}, nil
      each_tab(spaces, function(tab, space, index)
        if vim.tbl_contains(ids, tab.id) and (not owner or owner == space) then
          by_id[tab.id], places[#places + 1], owner = tab, index, space
        end
      end)
      local next_place = 1
      for _, id in ipairs(ids) do
        if by_id[id] then owner.tabs[places[next_place]], next_place = by_id[id], next_place + 1 end
      end
      return next_place > 2
    end)
  end

  return layout
end

return M
