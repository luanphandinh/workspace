require("hs.ipc")
hs.autoLaunch(true)

local previousTerminalApp
hs.hotkey.bind({ "cmd", "shift" }, "j", function()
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
end)

hs.hotkey.bind({ "cmd", "shift" }, "e", function()
    local app = hs.application.frontmostApplication()
    -- Command-line launches of the editor have no bundle ID.
    if app and (app:bundleID() == "com.neovide.neovide" or app:name():lower() == "neovide") then
        app:hide()
    else
        hs.application.launchOrFocus(os.getenv("HOME") .. "/.nix-profile/Applications/Neovide.app")
    end
end)

-- Cmd+Shift+digit shows that tab of the editor's window, counted left to right on its tab bar
-- (its windows merge into native tabs, one per Neovim: this machine's and each remote host's).
-- The keys are taken only while the editor is in front, so other apps keep them. The app has no
-- call to pick a tab, so the tab's button on the bar is pressed.
local function isEditor(app)
    return app ~= nil and (app:bundleID() == "com.neovide.neovide" or (app:name() or ""):lower() == "neovide")
end

local function showEditorTab(index)
    local app = hs.application.frontmostApplication()
    if not isEditor(app) then return end
    local window = hs.axuielement.applicationElement(app):attributeValue("AXFocusedWindow")
    for _, child in ipairs(window and window:attributeValue("AXChildren") or {}) do
        if child:attributeValue("AXRole") == "AXTabGroup" then
            local tabs = {}
            for _, tab in ipairs(child:attributeValue("AXChildren") or {}) do
                if tab:attributeValue("AXRole") == "AXRadioButton" then tabs[#tabs + 1] = tab end
            end
            table.sort(tabs, function(a, b) return a:attributeValue("AXPosition").x < b:attributeValue("AXPosition").x end)
            if tabs[index] then tabs[index]:performAction("AXPress") end
            return
        end
    end
end

-- A key tap, not hotkeys turned on and off as the front app changes: a hotkey whose turning on
-- fails once stays dead until the next reload. Kept reachable so Lua's garbage collector does
-- not stop it.
local editorTabOfKey = {}
for index = 1, 9 do
    editorTabOfKey[hs.keycodes.map[tostring(index)]] = index
end

editorTabTap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, function(event)
    local index = editorTabOfKey[event:getKeyCode()]
    if not index or not event:getFlags():containExactly({ "cmd", "shift" }) then return false end
    if not isEditor(hs.application.frontmostApplication()) then return false end
    -- After the tap returns: the system turns off a tap that answers slowly.
    hs.timer.doAfter(0, function() showEditorTab(index) end)
    return true
end)
editorTabTap:start()

local browserBundleID = "com.ardia.browser"
hs.hotkey.bind({ "cmd", "shift" }, "x", function()
    local app = hs.application.frontmostApplication()
    if app and app:bundleID() == browserBundleID then
        app:hide()
    else
        hs.application.launchOrFocusByBundleID(browserBundleID)
    end
end)

local sessionPath = os.getenv("HOME") .. "/Library/Application Support/" .. browserBundleID .. "/session.json"
local types = hs.eventtap.event.types
local buttonProperty = hs.eventtap.event.properties.mouseEventButtonNumber
-- The profile pager reads positive horizontal scroll as Back.
local directions = { [3] = 1, [4] = -1 }
local swallowed = {}

local function overSidebar(event)
    local app = hs.application.frontmostApplication()
    if not app or app:bundleID() ~= browserBundleID then return false end
    local window = app:focusedWindow()
    if not window then return false end

    local frame, point = window:frame(), event:location()
    if point.x < frame.x or point.x > frame.x + frame.w
        or point.y < frame.y or point.y > frame.y + frame.h then return false end

    -- Session state is an internal format; pass clicks through if it cannot be read.
    local ok, session = pcall(hs.json.read, sessionPath)
    if not ok or type(session) ~= "table" or type(session.windows) ~= "table" then return false end
    local focused
    for _, candidate in ipairs(session.windows) do
        if candidate.id == session.focusedWindowId then focused = candidate; break end
    end
    if not focused or not focused.sidebarOpen or (focused.tabLayout or "sidebar") ~= "sidebar" then return false end

    local settings = session.settings or {}
    local width = (tonumber(settings.sidebarWidth) or 190) + 8
    if focused.kind ~= "small" and settings.sidebarSide == "right" then return point.x >= frame.x + frame.w - width end
    return point.x <= frame.x + width
end

-- Keep the tap reachable so Lua's garbage collector does not stop it.
sidebarButtons = hs.eventtap.new({ types.otherMouseDown, types.otherMouseUp }, function(event)
    local button = event:getProperty(buttonProperty)
    if not directions[button] then return false end
    if event:getType() == types.otherMouseUp then
        if swallowed[button] then
            swallowed[button] = nil
            return true
        end
        return false
    end
    if not overSidebar(event) then return false end
    swallowed[button] = true
    -- The profile pager ignores horizontal scroll amounts of one or less.
    local scroll = hs.eventtap.event.newScrollEvent({ directions[button] * 2, 0 }, {}, "line")
    scroll:location(event:location())
    return true, { scroll }
end)

hs.accessibilityStateCallback = function()
    if hs.accessibilityState() then
        sidebarButtons:start()
    else
        sidebarButtons:stop()
        swallowed = {}
    end
end
hs.accessibilityStateCallback()
