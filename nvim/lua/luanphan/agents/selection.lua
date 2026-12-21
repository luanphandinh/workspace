-- Sends the visual selection to an agent terminal as a file reference.
-- From a terminal there is no file to point at, so the selected text itself is sent.
--
-- Send formats (config.send_mode):
--   - lines_only (default): @relative/path:<start>-<end>
--   - full: the @path:start-end header, then the selected text (truncated by max_send_chars).

local M = {}

M.defaults = {
  max_send_chars = 256 * 1024,
  send_mode = "lines_only",
}

local function exit_visual_to_normal()
  -- Consume Escape before focusing the terminal, where it would interrupt the agent.
  vim.cmd.normal({ args = { vim.keycode("<Esc>") }, bang = true })
end

local function truncate(api, notify, body)
  local max = api.config.max_send_chars
  if #body <= max then return body end
  notify("selection truncated", vim.log.levels.WARN)
  return body:sub(1, max) .. "\n... [truncated after " .. max .. " chars]"
end

local function payload(api, notify, bufnr, lines, line_start, line_end)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    notify("save the buffer to use @path:start-end", vim.log.levels.WARN)
    return nil
  end
  local header = string.format("@%s:%d-%d", vim.fn.fnamemodify(name, ":."), line_start, line_end)
  local config = api.config
  -- No trailing newline: the terminal cursor stays after @path:start-end.
  if config.send_mode == "lines_only" then return header end
  return header .. "\n\n" .. truncate(api, notify, table.concat(lines, "\n")) .. "\n"
end

-- Adds `send_selection(target_bufnr, opts)` to a terminal session API.
function M.attach(api, name)
  local function notify(message, level)
    vim.notify((name or "agent") .. ": " .. message, level or vim.log.levels.INFO)
  end

  function api.send_selection(target_bufnr, opts)
    local bufnr = vim.api.nvim_get_current_buf()
    local terminal = vim.bo[bufnr].buftype == "terminal"
    if vim.bo[bufnr].buftype ~= "" and not terminal then
      notify("not supported in this buffer", vim.log.levels.WARN)
      exit_visual_to_normal()
      return
    end
    -- In Visual mode '< and '> still hold the previous selection; 'v' and '.' are the live one.
    local first, last = vim.fn.line("v"), vim.fn.line(".")
    local lines
    if terminal or api.config.send_mode == "full" then
      -- The live mode: visualmode() is still the previous selection's. Select mode maps to its Visual type.
      local mode = ({ s = "v", S = "V", ["\19"] = "\22" })[vim.fn.mode()] or vim.fn.mode()
      lines = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = mode })
      if not lines or #lines == 0 then
        notify("empty selection")
        exit_visual_to_normal()
        return
      end
    end
    exit_visual_to_normal()
    if terminal then
      api.paste(truncate(api, notify, table.concat(lines, "\n")), target_bufnr, opts)
      return
    end
    local text = payload(api, notify, bufnr, lines, math.min(first, last), math.max(first, last))
    if text then api.paste(text, target_bufnr, opts) end
  end
  return api
end

return M
