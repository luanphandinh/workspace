require("hs.ipc")
hs.autoLaunch(true)

local previousTerminalApp
local function toggleTerminal()
    local app = hs.application.frontmostApplication()
    if app and app:bundleID() == "net.kovidgoyal.kitty" then
        app:hide()
        if previousTerminalApp and previousTerminalApp:isRunning() then
            previousTerminalApp:activate()
        end
        previousTerminalApp = nil
    else
        previousTerminalApp = app
        hs.application.launchOrFocus("kitty")
    end
end
-- The editor runs inside the terminal, so its key shows the terminal too.
hs.hotkey.bind({ "cmd", "shift" }, "j", toggleTerminal)
hs.hotkey.bind({ "cmd", "shift" }, "e", toggleTerminal)

local function defaultBrowserBundleID()
    return hs.urlevent.getDefaultHandler("https") or hs.urlevent.getDefaultHandler("http")
end

hs.hotkey.bind({ "cmd", "shift" }, "x", function()
    local bundleID = defaultBrowserBundleID()
    if not bundleID then return end
    local app = hs.application.frontmostApplication()
    if app and (app:bundleID() or ""):lower() == bundleID:lower() then
        app:hide()
    else
        hs.application.launchOrFocusByBundleID(bundleID)
    end
end)
