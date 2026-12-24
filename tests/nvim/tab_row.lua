-- A panel's row of tabs, read off the screen for checks: " 1 first  [2 second]" for two tabs with the
-- second one selected, which the panel shows by color. Also returns the row as it is on screen, and
-- each tab's text there with the byte it starts at.
-- Child Neovims load this file from $SMOKE_TAB_ROW.
return function(win)
  local api = vim.api
  local buf = api.nvim_win_get_buf(win)
  local text = api.nvim_buf_get_lines(buf, 0, 1, false)[1]
  local tabs, blocks = {}, {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    local color = mark[4].hl_group
    if color == "Title" or color == "LuanphanInactiveTile" then
      local block = text:sub(mark[3] + 1, mark[4].end_col)
      blocks[#blocks + 1] = { mark[3], block }
      local label = #blocks .. " " .. vim.trim(block)
      tabs[#tabs + 1] = color == "Title" and "[" .. label .. "]" or " " .. label .. " "
    end
  end
  return table.concat(tabs), text, blocks
end
