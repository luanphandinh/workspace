-- What the pane backends (tmux and herdr-core) share about their panes.
local M = {}

-- Neovim sizes a terminal to the smallest window showing it; nil when no window does.
function M.terminal_size(buf)
  local width, height, sole, raw_width, raw_height
  local wins = vim.fn.win_findbuf(buf)
  for _, win in ipairs(wins) do
    local info = vim.fn.getwininfo(win)[1]
    width = math.min(width or math.huge, info.width - info.textoff)
    height = math.min(height or math.huge, info.height)
    if #wins == 1 then sole, raw_width, raw_height = win, info.width, info.height end
  end
  return width, height, sole, raw_width, raw_height
end

-- An id for a new tab, in the form the herdr app gives its own. Later ids sort after earlier ones.
function M.new_page()
  local seconds, micros = vim.uv.gettimeofday()
  return ("tb%012x"):format(seconds * 1000000 + micros)
    .. vim.fn.sha256(vim.uv.hrtime() .. vim.fn.getpid() .. math.random()):sub(1, 18)
end

-- The live panes in state.buffers, oldest buffer first; of one kind or folder when given.
-- The backend clears state.pane_index when a pane comes, goes or moves to another folder.
function M.list(state, kind, cwd)
  local index = state.pane_index
  if not index then
    index = { all = vim.tbl_values(state.buffers), by_cwd = {} }
    table.sort(index.all, function(a, b) return a.bufnr < b.bufnr end)
    for _, pane in ipairs(index.all) do
      local group = index.by_cwd[pane.data.cwd] or {}
      index.by_cwd[pane.data.cwd] = group
      group[#group + 1] = pane
    end
    state.pane_index = index
  end
  return vim.tbl_filter(function(pane)
    return (not kind or pane.data.kind == kind) and vim.api.nvim_buf_is_valid(pane.bufnr)
      and vim.bo[pane.bufnr].buftype == "terminal"
  end, cwd and (index.by_cwd[cwd] or {}) or index.all)
end

return M
