-- Terminal agents panel on tmux (<leader>a). See agents/panel.lua.
return require("luanphan.agents.panel").create({
  name = "agents", key = "<leader>a", backend = "luanphan.agents.tmux",
  noun = "terminal agent", label = "agent", hosts = true,
  extra_keys = function(M) return { { "<leader>sad", M.pick_default_agent, desc = "Default agent" } } end,
})
