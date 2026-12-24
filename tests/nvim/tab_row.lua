-- A panel's row of tabs, read off the screen for checks: " 1 first  [2 second]" for two tabs with the
-- second one selected, which the panel shows by color. Child Neovims load this file from $SMOKE_TAB_ROW.
return function(win)
  local api = vim.api
  local buf = api.nvim_win_get_buf(win)
  local text = api.nvim_buf_get_lines(buf, 0, 1, false)[1]
  local tabs, selected = {}, {}
  for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    if mark[4].hl_group == "TabLineSel" then selected[mark[3] + 1] = true end
  end
  for from, name in text:gmatch("() %[([^%[%]]*)%]") do
    local label = #tabs + 1 .. " " .. name
    tabs[#tabs + 1] = selected[from] and "[" .. label .. "]" or " " .. label .. " "
  end
  return table.concat(tabs), text
end
