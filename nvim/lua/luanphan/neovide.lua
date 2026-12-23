local M = {}

local configured = false

local function configure()
  if configured or not vim.g.neovide then
    return
  end

  configured = true
  vim.g.neovide_scale_factor = 1.0

  local function change_scale(multiplier)
    local scale = vim.g.neovide_scale_factor * multiplier
    vim.g.neovide_scale_factor = math.max(0.5, math.min(3.0, scale))
  end

  local modes = { "n", "i", "v", "t" }
  for _, key in ipairs({ "<D-=>", "<D-+>" }) do
    vim.keymap.set(modes, key, function()
      change_scale(1.1)
    end, { desc = "Zoom in" })
  end
  vim.keymap.set(modes, "<D-->", function()
    change_scale(1 / 1.1)
  end, { desc = "Zoom out" })
  vim.keymap.set(modes, "<D-0>", function()
    vim.g.neovide_scale_factor = 1.0
  end, { desc = "Reset zoom" })

  local function paste_clipboard()
    local ok, text = pcall(vim.fn.getreg, "+")
    vim.api.nvim_paste(ok and text or "", true, -1)
  end

  vim.keymap.set({ "n", "i", "v", "c", "t" }, "<D-v>", paste_clipboard, { silent = true, desc = "Paste" })
end

function M.setup()
  configure()
  local group = vim.api.nvim_create_augroup("LuanphanNeovideLifecycle", { clear = true })
  vim.api.nvim_create_autocmd("UIEnter", { group = group, callback = configure })
end

return M
