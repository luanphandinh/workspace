-- Terminal agents panel (<leader>a). See agents/panel.lua. Its backend comes from
-- [agent_float] backend in the global settings, read at startup: "herdr" (herdr-core, the default)
-- or "tmux". LUANPHAN_AGENT_BACKEND overrides it.
local backend = vim.env.LUANPHAN_AGENT_BACKEND
if backend ~= "herdr" and backend ~= "tmux" then
  backend = require("luanphan.global_settings").read().agent_float.backend
end

return require("luanphan.agents.panel").create({
  name = "agents", key = "<leader>a", backend = "luanphan.agents." .. backend,
  noun = "terminal agent", label = "agent", hosts = true,
  extra_keys = function(M) return { { "<leader>sad", M.pick_default_agent, desc = "Default agent" } } end,
})
