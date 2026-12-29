local M = {
  icon = "\u{f1b2}",
  plugin = "luanphan-cursor-agent",
  programs = { "agent", "cursor-agent" },
  status = { initial = "idle" },
  -- After a restart, opening the panel in a folder brings back every session saved there.
  restore_on_open = true,
  -- It hides the terminal's cursor and paints one cell in reverse video as its own.
  paints_cursor = true,
  defaults = {
    cmd = {
      "sh", "-c", [[export NVIM_CURSOR_AGENT_TTY="$(tty)"; exec cursor-agent --plugin-dir "$0" "$@"]],
      vim.fn.stdpath("config") .. "/lua/luanphan/agents/plugins/cursor",
    },
  },
  -- How much of the plan is used, for the row above the agents sidebar: see agents/usage.lua.
  usage = require("luanphan.agents.plugins.cursor.usage"),
}

local title_status = {
  ["📤"] = "working", ["📂"] = "loading", ["🔄"] = "working",
  ["⌨️"] = "working", ["🧭"] = "working", ["⏳"] = "working",
  ["📋"] = "working", ["📝"] = "working",
  ["❓"] = "blocked", ["🔐"] = "blocked", ["✅"] = "idle",
}

-- Cursor runs other makers' models: a pane shows the icon of its model's maker, led by Cursor's
-- own. With one of Cursor's own models, its icon stands alone.
-- Each maker's icon has a color: a pane kind's name takes that kind's own icon color.
local anthropic = { icon = "\u{ec82}", color = "claude" }
local openai = { icon = "\u{ec81}", color = "codex" }
-- No font has Gemini's own mark: the four-point star is its shape.
local google = { icon = "\u{f0ae2}", color = "#D96570" }
local xai = { icon = "\u{e61b}" }
local makers = {
  { "claude", anthropic }, { "opus", anthropic }, { "sonnet", anthropic }, { "haiku", anthropic },
  { "gemini", google }, { "grok", xai }, { "gpt", openai }, { "codex", openai },
}

-- Between the two icons: a space. kitty draws an icon over the space after it, across both
-- cells, so Cursor's icon is centered there: about half a cell from the maker's icon.
local gap = " "

function M.item_icon(model)
  model = type(model) == "string" and model:lower() or ""
  for _, maker in ipairs(makers) do
    if model:find(maker[1], 1, true) then return maker[2].icon, M.icon .. gap, maker[2].color end
  end
  return M.icon
end

-- Prints the path of the file on the clipboard, or writes the clipboard's picture to argv 0 and
-- prints that path. Fails when the clipboard holds neither. Not AppleScript: its `the clipboard`
-- first converts a picture to every format it knows, seconds of CPU for a big one.
local clipboard_path = [[
ObjC.import("AppKit")
function run(argv) {
  const board = $.NSPasteboard.generalPasteboard
  const url = board.stringForType("public.file-url")
  if (!url.isNil()) return $.NSURL.URLWithString(url).path.js
  let png = board.dataForType("public.png")
  if (png.isNil()) {
    const tiff = board.dataForType("public.tiff")
    if (tiff.isNil()) throw new Error("no picture on the clipboard")
    png = $.NSBitmapImageRep.imageRepWithData(tiff).representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}))
  }
  if (!png.writeToFileAtomically(argv[0], true)) throw new Error("could not write " + argv[0])
  return argv[0]
}]]

-- Ctrl+V with a picture on the clipboard. cursor-agent 2026.12 on macOS saves the picture, then
-- fails on its own helper's answer and pastes nothing, but it does take a pasted path as an image:
-- so the path is pasted here. With no picture there, Cursor gets the key. Not needed any more once
-- Ctrl+V works in a cursor-agent started outside Neovim.
function M.bind(bufnr)
  if vim.fn.has("mac") == 0 or require("luanphan.remote_tunnel").enabled() then return end
  local pasting = false
  vim.keymap.set("t", "<C-v>", function()
    -- A held key repeats: one paste at a time.
    if pasting then return end
    pasting = true
    -- Cursor's own folder for these, which the system empties by itself.
    local dir = vim.fs.joinpath(vim.uv.os_tmpdir(), "cursor-agent-clipboard")
    vim.fn.mkdir(dir, "p")
    local file = ("%s/clip-%d.png"):format(dir, vim.uv.hrtime())
    local command = { "osascript", "-l", "JavaScript", "-e", clipboard_path, file }
    vim.system(command, { text = true, timeout = 5000 }, vim.schedule_wrap(function(result)
      pasting = false
      local path = result.code == 0 and vim.trim(result.stdout) or ""
      -- Escaped as a terminal does for a file dropped on it.
      local keys = path ~= "" and "\27[200~" .. path:gsub("[%s'\"()&\\]", "\\%0") .. " \27[201~" or "\22"
      require("luanphan.view_container.terminal").send(bufnr, keys)
    end))
  end, { buffer = bufnr, silent = true, desc = "Paste the clipboard's image" })
end

function M.resume(id)
  return { "--resume", id }
end

function M.display_title(title)
  if type(title) ~= "string" then return title end
  local name, icon = title:match("^(.*) %- (%S+) ")
  local status = title_status[icon]
  if not status then return title end
  return name, status
end

function M.saved_title(bufnr)
  return require("luanphan.view_container").own_label(bufnr, "cursor")
end

function M.decode_event(bufnr, event, emit)
  local id = event.sequence:match("^\27%]39001;cursor%-session=([%x-]+)$")
  if id then
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(bufnr) then return end
      emit({ thread_id = id })
    end)
    return
  end
  local model = event.sequence:match("^\27%]39001;cursor%-model=([%w%._ %-]+)$")
  if model then
    emit({ model = model })
  elseif event.title then
    local buf = vim.b[bufnr]
    local name, status = M.display_title(event.title)
    local previous = buf.luanphan_view_status
    if status == "idle" and (previous == "working" or previous == "blocked" or previous == "done") then
      status = "done"
    end
    local next_status = status == "loading" and "idle" or status
    -- The title animates several times a second while working; only emit when the status changes.
    if next_status and (next_status ~= previous or buf.luanphan_cursor_emitted_status ~= next_status) then
      buf.luanphan_cursor_emitted_status = next_status
      emit({ status = next_status })
    end
    if buf.luanphan_cursor_title == name then return end
    buf.luanphan_cursor_title = name
    vim.schedule(function() emit({ refresh_title = true, save_title = true }) end)
  end
end

return M
