-- Shared model-maker sub-icons for agents that can run multiple model families (Cursor, Grok).
-- Each maker's icon has a color: a pane kind's name takes that kind's own icon color.
local M = {}

local anthropic = { id = "anthropic", icon = "\u{ec82}", color = "claude" }
local openai = { id = "openai", icon = "\u{ec81}", color = "codex" }
-- No font has Gemini's own mark: the four-point star is its shape.
local google = { id = "google", icon = "\u{f0ae2}", color = "#D96570" }
-- Material Design circular orbit/swirl (md-atom_variant).
local xai = { id = "xai", icon = "\u{f0e7b}", color = "grok" }

local makers = {
  { "claude", anthropic }, { "opus", anthropic }, { "sonnet", anthropic }, { "haiku", anthropic },
  { "gemini", google }, { "grok", xai }, { "gpt", openai }, { "codex", openai },
}

-- Between the two icons: a space. kitty draws an icon over the space after it, across both
-- cells, so the host's icon is centered there: about half a cell from the maker's icon.
local gap = " "

local function maker_of(model)
  model = type(model) == "string" and model:lower() or ""
  for _, maker in ipairs(makers) do
    if model:find(maker[1], 1, true) then return maker[2] end
  end
  if model:find("^o[134]$") or model:find("^o[134]%-") then return openai end
end

-- Returns an `item_icon(model)` function for an agent with `host_icon`. When the model belongs to
-- `own_maker` (or matches no known maker), `host_icon` stands alone; otherwise the maker's icon is
-- shown, led by `host_icon`.
function M.for_host(host_icon, own_maker)
  return function(model)
    local maker = maker_of(model)
    if maker and maker.id ~= own_maker then return maker.icon, host_icon .. gap, maker.color end
    return host_icon
  end
end

return M
