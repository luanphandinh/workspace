-- Opening an image file shows the image in its window, through Neovim's `vim.ui.img` (0.13, the
-- kitty graphics protocol). Other formats are turned into PNG first with what the machine has.
-- `:ImagePreview` shows the current file as an image (an SVG opens as text otherwise).
local M = {}
local api = vim.api

-- kitty draws an image over every cell under it, floating windows too. So an image is taken down
-- while a float covers its window, and put back when the float goes.
local images = {} -- buffer -> { data, width, height (pixels), name }
local shown = {} -- window -> { id, key }

-- A terminal cell is about twice as tall as it is wide; images keep their shape with this.
local cell_ratio = 2

local raster = { "*.png", "*.jpg", "*.jpeg", "*.gif", "*.webp", "*.bmp", "*.tiff" }

function M.png_size(data)
  if not data or data:sub(1, 8) ~= "\137PNG\r\n\26\n" or data:sub(13, 16) ~= "IHDR" then return nil end
  local function u32(at)
    local a, b, c, d = data:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

-- The largest size in cells, within `cols` x `rows`, that keeps the image's shape, and the offsets
-- that center it there.
function M.fit(width, height, cols, rows)
  local w, h = cols, math.floor(cols * height / width / cell_ratio + 0.5)
  if h > rows then
    h = rows
    w = math.floor(rows * width * cell_ratio / height + 0.5)
  end
  w, h = math.max(1, math.min(w, cols)), math.max(1, math.min(h, rows))
  return w, h, math.floor((cols - w) / 2), math.floor((rows - h) / 2)
end

-- The terminal can show images: kitty, with Neovim drawing to it directly (tmux would need a
-- passthrough the kitty protocol does not survive well).
-- TERM tells where Neovim draws: inside tmux it is tmux-* or screen-*. TMUX alone is not proof:
-- a kitty started from a tmux shell passes it on to everything it runs.
function M.terminal_supported()
  if #api.nvim_list_uis() == 0 then return false end
  return vim.env.TERM == "xterm-kitty"
end

-- Bigger pictures are shrunk to this many pixels on their longest side: a phone photo as PNG is
-- several MB to send through the terminal, more than a window can show.
M.max_pixels = 1600

local function converted(path)
  local out = vim.fn.tempname() .. ".png"
  local tools = {
    { "sips", { "sips", "-Z", tostring(M.max_pixels), "-s", "format", "png", path, "--out", out } },
    { "magick", { "magick", path .. "[0]", "-resize", ("%dx%d>"):format(M.max_pixels, M.max_pixels), "png:" .. out } },
    { "rsvg-convert", { "rsvg-convert", "-o", out, path } },
  }
  for _, tool in ipairs(tools) do
    if vim.fn.executable(tool[1]) == 1 then
      local result = vim.system(tool[2], { text = true }):wait(10000)
      if result.code == 0 and vim.uv.fs_stat(out) then
        local data = vim.fn.readblob(out)
        os.remove(out)
        return data
      end
    end
  end
  return nil, "no tool turned it into a PNG (sips, magick or rsvg-convert)"
end

function M.load(path)
  local data = vim.fn.readblob(path)
  local width, height = M.png_size(data)
  if not width or math.max(width, height) > M.max_pixels then
    local err
    data, err = converted(path)
    if not data then return nil, err end
  end
  width, height = M.png_size(data)
  if not width or width == 0 or height == 0 then return nil, "not an image" end
  return { data = data, width = width, height = height, name = vim.fs.basename(path) }
end

local function float_rect(win)
  local config = api.nvim_win_get_config(win)
  if config.relative == "" or config.hide then return nil end
  local pos = vim.fn.win_screenpos(win)
  local border = config.border and config.border ~= "none" and #config.border > 0 and 1 or 0
  return pos[1] - border, pos[2] - border, api.nvim_win_get_height(win) + 2 * border,
    api.nvim_win_get_width(win) + 2 * border
end

local function covered(win, row, col, height, width)
  local own = api.nvim_win_get_config(win).zindex or 0
  for _, other in ipairs(api.nvim_tabpage_list_wins(0)) do
    if other ~= win then
      local r, c, h, w = float_rect(other)
      if r and (api.nvim_win_get_config(other).zindex or 50) >= own
        and r < row + height and row < r + h and c < col + width and col < c + w then
        return true
      end
    end
  end
  return false
end

-- Where each image window's picture goes now, below its caption line.
local function placements()
  local wanted = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local image = images[api.nvim_win_get_buf(win)]
    if image and image.data then
      local pos = vim.fn.win_screenpos(win)
      local cols, rows = api.nvim_win_get_width(win), api.nvim_win_get_height(win) - 1
      if cols >= 2 and rows >= 1 and not covered(win, pos[1], pos[2], rows + 1, cols) then
        local w, h, dx, dy = M.fit(image.width, image.height, cols, rows)
        wanted[win] = { image = image, opts = { row = pos[1] + 1 + dy, col = pos[2] + dx, width = w, height = h } }
      end
    end
  end
  return wanted
end

local function hide(win)
  local entry = shown[win]
  if entry then
    pcall(vim.ui.img.del, entry.id)
    shown[win] = nil
  end
end

function M.refresh()
  local wanted = M.terminal_supported() and placements() or {}
  for win in pairs(shown) do
    if not wanted[win] then hide(win) end
  end
  for win, place in pairs(wanted) do
    local key = place.image.name .. vim.inspect(place.opts)
    local entry = shown[win]
    if entry and entry.image == place.image then
      if entry.key ~= key then
        vim.ui.img.set(entry.id, place.opts)
        entry.key = key
      end
    else
      hide(win)
      local ok, id = pcall(vim.ui.img.set, place.image.data, place.opts)
      if ok then shown[win] = { id = id, key = key, image = place.image } end
    end
  end
end

local pending = false
local function schedule_refresh()
  -- No image open and none on screen: window events cost nothing.
  if pending or (next(images) == nil and next(shown) == nil) then return end
  pending = true
  vim.schedule(function()
    pending = false
    M.refresh()
  end)
end

local buffer_group = api.nvim_create_augroup("LuanphanImageBuffers", { clear = true })

local function caption(image)
  return ("%s · %d×%d px"):format(image.name, image.width, image.height)
end

-- Fills `buf` with the image at `path`: a caption line, and the picture drawn in its window.
function M.show(buf, path)
  local image, err = M.load(path)
  images[buf] = image or {}
  local text = image and caption(image) or ("%s: %s"):format(vim.fs.basename(path), err)
  if image and not M.terminal_supported() then text = text .. " · shown in kitty only" end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, { text })
  -- A file buffer like any other (buftype ""), so buffer lists, closing and folder switches treat
  -- it as one. Writing is refused: it would put the caption over the image.
  vim.bo[buf].modifiable, vim.bo[buf].modified = false, false
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "image"
  api.nvim_clear_autocmds({ group = buffer_group, buffer = buf })
  api.nvim_create_autocmd("BufWriteCmd", {
    group = buffer_group, buffer = buf,
    callback = function() vim.notify("An image is not written from Neovim", vim.log.levels.WARN) end,
  })
  api.nvim_create_autocmd("BufUnload", {
    group = buffer_group, buffer = buf, callback = function() images[buf] = nil; schedule_refresh() end,
  })
  schedule_refresh()
end

function M.setup()
  local group = api.nvim_create_augroup("LuanphanImageView", { clear = true })
  api.nvim_create_autocmd("BufReadCmd", {
    group = group, pattern = raster,
    callback = function(event) M.show(event.buf, api.nvim_buf_get_name(event.buf)) end,
  })
  api.nvim_create_autocmd(
    { "BufWinEnter", "BufWinLeave", "WinClosed", "WinNew", "WinResized", "WinScrolled", "VimResized", "TabEnter",
      "TabLeave", "WinEnter", "BufHidden" },
    { group = group, callback = schedule_refresh }
  )
  api.nvim_create_user_command("ImagePreview", function()
    local path = api.nvim_buf_get_name(0)
    vim.cmd("vsplit")
    local buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, buf)
    M.show(buf, path)
  end, { desc = "Show the current file as an image" })
end

return M
