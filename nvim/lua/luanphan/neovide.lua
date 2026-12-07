local M = {}

local configured = false

local function callback_upvalue(callback, target)
  if type(callback) ~= "function" then
    return nil
  end
  local info = debug.getinfo(callback, "u")
  for index = 1, info and info.nups or 0 do
    local name, value = debug.getupvalue(callback, index)
    if name == target then
      return value
    end
  end
  return nil
end

local function is_neovide_option_autocmd(autocmd)
  local option = callback_upvalue(autocmd.callback, "option_setting")
  local rpcnotify = callback_upvalue(autocmd.callback, "rpcnotify")
  if option ~= autocmd.pattern or type(rpcnotify) ~= "function" then
    return false
  end
  local ok, dumped = pcall(string.dump, rpcnotify)
  return ok and dumped:find("neovide_channel_id", 1, true) ~= nil
end

local function clear_neovide_option_autocmds()
  for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = "OptionSet" })) do
    if is_neovide_option_autocmd(autocmd) then
      pcall(vim.api.nvim_del_autocmd, autocmd.id)
    end
  end
end

local function ui_channel(args)
  local data = args and args.data or nil
  return tonumber(data and data.chan or vim.v.event.chan)
end

local function on_ui_leave(args)
  local channel = ui_channel(args)
  if not channel or channel ~= tonumber(vim.g.neovide_channel_id) then
    return
  end
  clear_neovide_option_autocmds()
  vim.g.neovide_channel_id = nil
  vim.g.neovide = false
  if type(vim.g.clipboard) == "table" and vim.g.clipboard.name == "neovide" then
    vim.g.clipboard = nil
    require("luanphan.ssh_clipboard").setup()
    -- The provider caches callbacks independently of g:clipboard.
    vim.g.loaded_clipboard_provider = nil
    vim.cmd.runtime("autoload/provider/clipboard.vim")
  end
end

local function configure()
  if configured or not vim.g.neovide then
    return
  end

  configured = true
  -- A host's Neovim shown as a Neovide tab (luanphan.remote_window): Neovide takes it for a
  -- Neovim of its own machine and leaves the clipboard to it, but the clipboard to use is the
  -- one where Neovide runs. These are the calls Neovide registers for a remote Neovim.
  if vim.env.LUANPHAN_REMOTE_WINDOW == "1" and vim.g.neovide_channel_id
    and not (type(vim.g.clipboard) == "table" and vim.g.clipboard.name == "neovide") then
    local function copy(register)
      return function(lines) vim.rpcrequest(vim.g.neovide_channel_id, "neovide.set_clipboard", lines, register) end
    end
    local function paste(register)
      return function() return vim.rpcrequest(vim.g.neovide_channel_id, "neovide.get_clipboard", register) end
    end
    vim.g.clipboard = {
      name = "neovide",
      copy = { ["+"] = copy("+"), ["*"] = copy("*") },
      paste = { ["+"] = paste("+"), ["*"] = paste("*") },
      cache_enabled = false,
    }
    vim.g.loaded_clipboard_provider = nil
    vim.cmd.runtime("autoload/provider/clipboard.vim")
  end
  -- Closing that tab ends this Neovim, as Neovide does for a Neovim of its own machine; here it
  -- asks first when something is unsaved.
  if vim.env.LUANPHAN_REMOTE_WINDOW == "1" and vim.g.neovide_confirm_quit == nil then vim.g.neovide_confirm_quit = true end
  -- The name on the Neovide tab: the host for a host's Neovim, "local" for this machine's.
  vim.o.title = true
  vim.o.titlestring = vim.env.LUANPHAN_REMOTE_WINDOW == "1" and (vim.env.LUANPHAN_REMOTE_HOST or vim.uv.os_gethostname()) or "local"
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

  for index = 1, 9 do
    vim.keymap.set({ "n", "t" }, "<D-" .. index .. ">", function()
      require("luanphan.view_container.window_bar").focus_window(index)
    end, { silent = true, desc = "Focus window " .. index })
  end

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
  vim.api.nvim_create_autocmd("UILeave", { group = group, callback = on_ui_leave })
end

return M
