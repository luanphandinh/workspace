local setup_done = false
local fold_manual_line_threshold = 10000
local parser_available = {}

local function has_parser(lang)
  if lang == "" then
    return false
  end
  local available = parser_available[lang]
  if available == nil then
    local ok, loaded = pcall(vim.treesitter.language.add, lang)
    available = ok and loaded ~= false
    parser_available[lang] = available
  end
  return available
end

local function prepend_nix_parser_runtime()
  local profile = vim.env.NIX_PROFILE
  if profile == nil or profile == "" then
    profile = vim.env.HOME .. "/.nix-profile"
  end

  if vim.fn.isdirectory(profile .. "/parser") == 1 then
    vim.opt.runtimepath:prepend(profile)
  end
end

-- Folds are set once per window and buffer, so a fold method picked by hand is kept.
local function configure_folds(buf, use_treesitter)
  local configured = vim.w.luanphan_treesitter_folds_configured
  if type(configured) ~= "table" then configured = {} end
  if vim.api.nvim_get_current_buf() ~= buf or vim.wo.diff or configured[buf] == true then
    return
  end
  configured[buf] = true
  vim.w.luanphan_treesitter_folds_configured = configured

  if use_treesitter and vim.api.nvim_buf_line_count(buf) <= fold_manual_line_threshold then
    vim.opt_local.foldmethod = "expr"
    vim.opt_local.foldexpr = "v:lua.vim.treesitter.foldexpr()"
    vim.opt_local.foldtext = ""
    vim.opt_local.foldlevel = 99
  else
    vim.opt_local.foldmethod = "manual"
    vim.opt_local.foldexpr = ""
  end
end

local function start_native_treesitter(ev)
  local ft = vim.bo[ev.buf].filetype
  if ft == "" then
    return
  end

  local lang = vim.treesitter.language.get_lang(ft) or ft

  local highlighted = false
  if vim.treesitter.highlighter.active[ev.buf] ~= nil then
    highlighted = true
  elseif has_parser(lang) then
    highlighted = pcall(vim.treesitter.start, ev.buf, lang)
  end
  configure_folds(ev.buf, highlighted)
end

local function setup()
  if setup_done then
    return
  end
  setup_done = true

  prepend_nix_parser_runtime()

  vim.treesitter.language.register("bash", { "bash", "sh" })

  vim.api.nvim_create_autocmd({ "FileType", "BufEnter", "BufWinEnter" }, {
    group = vim.api.nvim_create_augroup("luanphan_native_treesitter", { clear = true }),
    callback = start_native_treesitter,
  })

  vim.api.nvim_create_autocmd("BufReadPost", {
    group = vim.api.nvim_create_augroup("luanphan_native_treesitter_large_buffers", { clear = true }),
    callback = function(ev)
      if vim.api.nvim_buf_line_count(ev.buf) > fold_manual_line_threshold then
        configure_folds(ev.buf, false)
      end
    end,
  })

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      start_native_treesitter({ buf = buf })
    end
  end
end

return {
  setup = setup,
}
