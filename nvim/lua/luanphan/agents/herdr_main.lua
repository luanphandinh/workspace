-- Terminal agents panel on herdr (<leader>A), next to the tmux one. See agents/panel.lua.
-- herdr panes run on this machine only, so this panel does not follow remote hosts, and it opens
-- only from its key rather than at startup.
return require("luanphan.agents.panel").create({
  name = "agents_herdr", key = "<leader>A", backend = "luanphan.agents.herdr", suffix = "-herdr",
  noun = "herdr agent", label = "herdr agent", picker_title = "Herdr Agents", restore_at_startup = false,
})
