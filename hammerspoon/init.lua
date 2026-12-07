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

-- Cmd+Shift+digit shows that tab of the editor's window (its windows merge into native tabs,
-- one per Neovim: this machine's and each remote host's). The keys are bound only while the
-- editor is in front, so other apps keep them. The app has no call to pick a tab and its window
-- does not expose the tab bar, so the tab is picked from the window list that ends the Window
-- menu: the tabs in the order they were opened.
local function isEditor(app)
    return app ~= nil and (app:bundleID() == "com.neovide.neovide" or (app:name() or ""):lower() == "neovide")
end

local function showEditorTab(index)
    local app = hs.application.frontmostApplication()
    if not isEditor(app) then return end
    local bar = hs.axuielement.applicationElement(app):attributeValue("AXMenuBar")
    for _, menu in ipairs(bar and bar:attributeValue("AXChildren") or {}) do
        if menu:attributeValue("AXTitle") == "Window" then
            local list = (menu:attributeValue("AXChildren") or {})[1]
            local items = list and list:attributeValue("AXChildren") or {}
            local first = 1
            for position, item in ipairs(items) do
                if (item:attributeValue("AXTitle") or "") == "" then first = position + 1 end
            end
            local item = items[first + index - 1]
            if item then item:performAction("AXPress") end
            return
        end
    end
end

local editorTabKeys = {}
for index = 1, 9 do
    editorTabKeys[index] = hs.hotkey.new({ "cmd", "shift" }, tostring(index), function() showEditorTab(index) end)
end

local function bindEditorTabKeys(app)
    for _, key in ipairs(editorTabKeys) do
        if isEditor(app) then key:enable() else key:disable() end
    end
end

-- Kept reachable so Lua's garbage collector does not stop it.
editorWatcher = hs.application.watcher.new(function(_, event, app)
    if event == hs.application.watcher.activated then bindEditorTabKeys(app) end
end)
editorWatcher:start()
bindEditorTabKeys(hs.application.frontmostApplication())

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
