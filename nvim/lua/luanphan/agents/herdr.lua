-- herdr backend for the second agents panel (<leader>A). Its own herdr session keeps these panes
-- apart from the user's other herdr sessions.
return require("luanphan.view_container.herdr.managed").create({
  session = vim.g.luanphan_agent_herdr_session or vim.env.LUANPHAN_AGENT_HERDR_SESSION or "luanphan-agents",
  binary = vim.g.luanphan_herdr_binary,
  state_key = "luanphan_agent_herdr",
  augroup = "LuanphanAgentHerdr",
})
