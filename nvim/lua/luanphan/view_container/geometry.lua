-- Float geometry for panels: the body window, the window bar beside or above it, the row of tabs
-- on top of the body, and the sidebar's header beside that row.
local M = {}
local SINGLE_PANE_MIN_WIDTH = 100

-- On a wide screen, center a single pane inside the body at `height * ratio` (never below the
-- readable floor) instead of stretching text all the way across the monitor.
function M.single_pane(body, ratio)
  if not ratio or ratio <= 0 then return body, false end
  local inset = body.border == "none" and 0 or 2
  local outer_w, outer_h = body.width + inset, body.height + inset
  local target = math.max(SINGLE_PANE_MIN_WIDTH, math.floor(outer_h * ratio))
  if outer_w <= target then return body, false end
  return vim.tbl_extend("force", {}, body, {
    col = body.col + math.floor((outer_w - target) / 2),
    width = target - inset,
  }), true
end

-- When a wide body splits from a centered single pane, keep the first pane's width so it slides
-- left without resizing/redrawing, provided the leftover room fits a usable split pane.
function M.single_pane_split_width(body, ratio, min_split_width)
  if not min_split_width or min_split_width <= 0 then return nil end
  local single, padded = M.single_pane(body, ratio)
  if not padded then return nil end
  local inset = body.border == "none" and 0 or 2
  local outer_w, single_w = body.width + inset, single.width + inset
  if outer_w - single_w < min_split_width then return nil end
  return single_w
end

function M.divide(frame, style, vertical_width)
  local border = frame.border == "none" and 0 or 2
  local body = vim.tbl_extend("force", {}, frame)
  local bar = vim.tbl_extend("force", {}, frame, { border = "none" })
  if style == "horizontal" then
    if frame.height < 3 then return body end
    bar.width, bar.height = body.width + border, 1
    body.row, body.height = body.row + bar.height, body.height - bar.height
  else
    if frame.width < 4 or frame.height < 4 then return body end
    bar.border = "single"
    bar.width = math.max(1, vertical_width - 2)
    bar.height = math.max(2, body.height + border - 2)
    body.col, body.width = body.col + bar.width + 2, body.width - bar.width - 2
  end
  return body, bar
end

function M.float_geometry(frame, layout)
  local border = frame.border == "none" and 0 or 2
  local available = frame.width + border
  local total = math.max(3, math.floor(available * layout.total_width_percent / 100))
  local centered = vim.tbl_extend("force", {}, frame, {
    col = frame.col + math.floor((available - total) / 2),
    width = total - border,
  })
  if layout.window_bar_style == "horizontal" then return M.divide(centered, "horizontal") end
  if layout.window_bar_style ~= "vertical" or total < 6 then return centered end

  local terminal = math.min(total - 3, math.max(3, math.floor(total * layout.terminal_width_percent / 100)))
  -- An even width, so that two tiles side by side are equally wide; the spare column goes to the sidebar.
  if terminal % 2 == 1 and terminal > 3 then terminal = terminal - 1 end
  local remaining = total - terminal
  local sidebar = remaining
  if layout.terminal_width_percent + layout.sidebar_width_percent < 100 - 1e-9 then
    sidebar = math.min(remaining, math.max(3, math.floor(total * layout.sidebar_width_percent / 100)))
  end
  local body, bar = M.divide(centered, "vertical", sidebar)
  if bar then
    body.col = centered.col + total - terminal
    body.width = terminal - border
  end
  return body, bar
end

-- Takes the top row of the body for the tabs. It is there for a single tab too: a row that comes and
-- goes would resize every pane.
local function tab_row(body)
  if body.height < 4 then return end
  local row = vim.tbl_extend("force", {}, body, {
    border = "none", height = 1, width = body.width + (body.border == "none" and 0 or 2),
  })
  body.row, body.height = body.row + 1, body.height - 1
  return row
end

-- Takes the top row of a sidebar for its header, as the row of tabs is taken from the body: the
-- sidebar then starts level with the panes.
local function header_row(bar)
  local row = vim.tbl_extend("force", {}, bar, { border = "none", height = 1, width = bar.width + 2 })
  bar.row, bar.height = bar.row + 1, bar.height - 1
  return row
end

-- opts.tabs: the panel shows one tab of a workspace at a time, listed in a row above its panes.
function M.layout(settings, opts)
  opts = opts or {}
  -- Only the terminal split has this setting; every other panel shows its panes as tiles.
  local display_style = settings.display_style or "tile"
  local border = opts.border or (display_style == "tile" and "single" or "none")
  local inset = border == "none" and 0 or 2
  local frame = {
    relative = "editor", row = 0, col = 0, width = vim.o.columns - inset,
    height = math.max(opts.min_height or 4, vim.o.lines - vim.o.cmdheight) - inset,
    -- Docked panels are part of the editor layout, so floating panels always draw over them.
    border = border, zindex = opts.zindex or (opts.docked and 30 or 40),
  }
  local body, bar
  if opts.docked then
    if opts.win and vim.api.nvim_win_is_valid(opts.win) then
      frame.row, frame.col = unpack(vim.api.nvim_win_get_position(opts.win))
      frame.width = vim.api.nvim_win_get_width(opts.win)
      frame.height = vim.api.nvim_win_get_height(opts.win)
    end
    local sidebar = math.min(42, math.max(3, math.floor(frame.width * 0.3)))
    body, bar = M.divide(frame, settings.window_bar_style, sidebar)
  else
    body, bar = M.float_geometry(frame, settings)
  end
  local tabs = opts.tabs and bar and tab_row(body) or nil
  return { body = body, bar = bar, tabs = tabs,
    header = tabs and settings.window_bar_style == "vertical" and header_row(bar) or nil,
    display_style = display_style, bar_style = settings.window_bar_style,
    -- The terminal split shows tabs by default and has no setting of its own for this.
    tile_shift_percent = settings.tile_shift_percent or 70,
    single_pane = {
      agent = {
        width_ratio = settings.agent_single_pane_width_ratio,
        min_split_width = settings.agent_single_pane_min_split_width,
      },
      terminal = {
        width_ratio = settings.terminal_single_pane_width_ratio,
        min_split_width = settings.terminal_single_pane_min_split_width,
      },
    } }
end

return M
