-- herdr-core (`hc`) backend of the agents panel (<leader>a), so the same terminals also
-- show in the herdr app. Without a configured session it uses hc's default one, as the app does.
return require("luanphan.view_container.hc.managed").create({
  panel = "agents",
  app_layout = "herdr-app",
  session = vim.g.luanphan_agent_hc_session or vim.env.LUANPHAN_AGENT_HC_SESSION,
  binary = vim.g.luanphan_hc_binary or vim.env.LUANPHAN_HC_BINARY or (vim.fn.executable("herdr-core") == 1 and "herdr-core")
    or vim.fn.expand("~/.local/bin/herdr-core"),
  -- A custom ssh command also carries herdr-core to a remote host.
  machine_via = function(host)
    local ssh = vim.g.luanphan_ssh_command
    return ssh and (vim.fn.shellescape(ssh) .. " " .. vim.fn.shellescape(host) .. " --") or nil
  end,
  machine_session = vim.g.luanphan_agent_hc_machine_session or vim.env.LUANPHAN_AGENT_HC_MACHINE_SESSION,
  state_key = "luanphan_agent_hc",
  augroup = "LuanphanAgentHc",
})
