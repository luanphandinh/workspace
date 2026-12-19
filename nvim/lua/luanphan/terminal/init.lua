local M = {}

local function integrated()
  if vim.luanphan_integrated_terminal then return vim.luanphan_integrated_terminal end
  vim.luanphan_integrated_terminal = require("luanphan.view_container.shell_panel").create({
    settings = "terminal_split",
    augroup = "LuanphanIntegratedTerminal",
    docked = true,
    -- A terminal buffer running `opts.cmd` (through the shell) or the shell itself, in `opts.dir`.
    spawn = function(cwd, opts)
      opts = opts or {}
      local buf = vim.api.nvim_create_buf(false, false)
      vim.api.nvim_buf_call(buf, function()
        vim.fn.jobstart(opts.cmd or vim.o.shell, { term = true, cwd = opts.dir or cwd })
      end)
      vim.bo[buf].bufhidden = "hide"
      vim.b[buf].luanphan_persist_term = true
      vim.b[buf].luanphan_toggleterm = true
      vim.b[buf].luanphan_toggleterm_cwd = cwd
      require("luanphan.view_container.terminal").set_reference_cwd(buf, opts.dir or cwd)
      return { bufnr = buf, label = opts.label or "terminal" }
    end,
  })
  return vim.luanphan_integrated_terminal
end

local function setup_terminal_autocmds()
  vim.api.nvim_create_autocmd("TermOpen", {
    pattern = "term://*",
    group = vim.api.nvim_create_augroup("LuanphanTerminal", { clear = true }),
    callback = function(ev)
      vim.keymap.set("t", "<esc>", [[<c-\><c-n>]], { buffer = ev.buf })
      vim.defer_fn(function()
        if vim.api.nvim_get_current_buf() == ev.buf
            and vim.bo[ev.buf].buftype == "terminal"
            and not vim.b[ev.buf].luanphan_persist_term
            and not vim.b[ev.buf].luanphan_toggleterm then
          vim.cmd("startinsert")
        end
      end, 10)
    end,
  })
end

function M.run_command(command, cwd, label)
  return integrated().new_tab({ cmd = command, dir = cwd, label = label })
end

function M.toggle()
  require("luanphan.view_container").toggle_panel(integrated())
end

M.spec = {
  {
    "luanphan-floating-terminal",
    virtual = true,
    init = setup_terminal_autocmds,
    keys = {
      { "<leader>t", function() require("luanphan.view_container.floating").toggle() end, desc = "Floating terminal" },
    },
  },
}

return M
