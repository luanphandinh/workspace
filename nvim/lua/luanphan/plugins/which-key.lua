return {
  {
    "folke/which-key.nvim",
    event = "VimEnter",
    config = function()
      vim.o.timeoutlen = 300

      local wk = require("which-key")
      wk.setup({
        win = {
          border = "single",
        },
      })

      local toggle_icons = require("luanphan.toggle_icons")
      wk.add({
        { "<leader>a", desc = "Toggle agents", icon = { icon = " ", color = "blue" } },
        { "<leader>b", desc = "Toggle file tree", icon = { icon = "󰙅 ", color = "green" } },
        { "<leader>c", group = "Code Actions" },
        { "<leader>e", desc = "Focus file tree", icon = { icon = "󰙅 ", color = "green" } },
        { "<leader>f", group = "Files" },
        { "<leader>g", group = "Git" },
        { "<leader>h", group = "Flow / git hunks", icon = { icon = "󰛢 ", color = "azure" } },
        { "<leader>k", group = "Editor" },
        -- A group shows only in a buffer that has keys under it.
        { "<leader>n", group = "New" },
        { "<leader>nt", group = "New tab" },
        { "<leader>r", group = "Run", icon = { icon = " ", color = "green" } },
        { "<leader>s", group = "Settings", icon = { icon = " ", color = "yellow" } },
        { "<leader>sa", group = "Agent" },
        { "<leader>sr", group = "Restart", icon = { icon = " ", color = "cyan" } },
        { "<leader>v", group = "Review notes" },
        { "-", group = "Toggle" },
        { "<leader>w", group = "Workspace", icon = { icon = "󰍹 ", color = "cyan" } },
        { "-1", desc = "Live grep case sensitivity", icon = toggle_icons.live_grep_case_sensitive },
        { "-2", desc = "Live grep regex", icon = toggle_icons.live_grep_regex },
        { "-b", desc = "Line blame", icon = toggle_icons.line_blame, cond = function()
          return toggle_icons.mapping_exists("-b")
        end },
        { "-d", desc = "File diff", icon = toggle_icons.file_diff },
        { "-D", desc = "Word diff", icon = toggle_icons.word_diff, cond = function()
          return toggle_icons.mapping_exists("-D")
        end },
        { "-t", desc = "Terminal", icon = toggle_icons.terminal },
        { "-w", desc = "Word wrap (current window)", icon = toggle_icons.word_wrap },
        { "-W", desc = "Word wrap (all windows)", icon = toggle_icons.word_wrap },
        { "<leader>sl", desc = "Terminal reference links", icon = toggle_icons.terminal_reference_links },
      })

      -- Press ? to show all keymaps
      vim.keymap.set("n", "?", function()
        wk.show({ global = true })
      end, { desc = "Show all keymaps" })
    end,
  },
}
