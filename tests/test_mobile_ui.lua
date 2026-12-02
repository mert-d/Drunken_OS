--[[
    Unit Test: Mobile Phone UI Redesign, Manifest Cleanup, Themes & Utils (v17.0)
]]

package.path = "./?.lua;" .. package.path

local function assert_eq(actual, expected, desc)
    if actual ~= expected then
        error(string.format("FAILED [%s]:\n  Expected: %s\n  Actual:   %s", desc, tostring(expected), tostring(actual)), 2)
    end
    print("  PASS: " .. desc)
end

local function assert_true(cond, desc)
    if not cond then
        error("FAILED [" .. desc .. "]: condition was false", 2)
    end
    print("  PASS: " .. desc)
end

print("=== Running Mobile UI Redesign & Manifest Tests ===")

-- 1. Mock 26x20 Pocket Terminal
local W, H = 26, 20
local buf = {}
local cx, cy = 1, 1
local function clearBuf()
    buf = {}
    for y = 1, H do buf[y] = string.rep(" ", W) end
end
clearBuf()

_G.colors = {
    white = 1, orange = 2, magenta = 4, lightBlue = 8, yellow = 16,
    lime = 32, pink = 64, gray = 128, lightGray = 256, cyan = 512,
    purple = 1024, blue = 2048, brown = 4096, green = 8192,
    red = 16384, black = 32768
}
_G.term = {
    getSize = function() return W, H end,
    isColor = function() return true end,
    setBackgroundColor = function() end,
    setTextColor = function() end,
    getCursorPos = function() return cx, cy end,
    setCursorPos = function(x, y) cx, cy = x, y end,
    clear = clearBuf,
    clearLine = function()
        if cy >= 1 and cy <= H then buf[cy] = string.rep(" ", W) end
    end,
    write = function(s)
        s = tostring(s or "")
        if cy < 1 or cy > H then return end
        local line = buf[cy]
        local pre = line:sub(1, math.max(0, cx - 1))
        local post = line:sub(cx + #s)
        buf[cy] = (pre .. s .. post):sub(1, W)
        cx = cx + #s
    end,
    current = function() return _G.term end
}
_G.os = _G.os or {}
_G.os.time = function() return 12.5 end
_G.textutils = _G.textutils or {
    formatTime = function() return "12:30" end
}

-- 2. Theme Tests (5 presets, high-contrast bars, instant apply)
package.loaded["lib.theme"] = nil
local theme = require("lib.theme")
for _, name in ipairs({ "Default", "Ocean", "Matrix", "Red Alert", "Midnight" }) do
    local p = theme.presets[name]
    assert_true(type(p) == "table", "Preset exists: " .. name)
    assert_true(p.statusBarText ~= p.statusBarBg, "Readable status bar contrast in: " .. name)
    assert_true(theme.save(name), "theme.save succeeds for: " .. name)
    assert_eq(theme.currentName, name, "theme.currentName updated immediately to: " .. name)
end
theme.save("Default")

-- 3. Utils Pocket Chrome & Unread Badge Tests
package.loaded["lib.utils"] = nil
local utils = require("lib.utils")
local ctx = { theme = theme, parent = { unreadCount = 3 } }
utils.drawWindow("Drunken OS", ctx)
assert_true(buf[1]:find("Drunken OS") ~= nil, "Pocket top bar displays title")
assert_true(buf[1]:find("@3") ~= nil, "Pocket top bar displays unread mail badge @3")
assert_true(buf[H]:find("Tap/Arrows") ~= nil, "Pocket footer renders readable navigation hint")

-- Verify hideFooter = true skips row H
clearBuf()
ctx.hideFooter = true
utils.drawWindow("Drunken OS", ctx)
assert_eq(buf[H], string.rep(" ", W), "hideFooter=true leaves row H empty for custom dock")
ctx.hideFooter = false

-- 4. TaskManager.openSwitcher export
package.loaded["lib.task_manager"] = nil
local tm = require("lib.task_manager")
assert_eq(type(tm.openSwitcher), "function", "TaskManager.openSwitcher is exported")

-- 5. Manifest Cleanup & Parity
local f1 = assert(io.open("manifest.lua", "rb")):read("*a")
local f2 = assert(io.open("installer/manifest.lua", "rb")):read("*a")
assert_eq(f1, f2, "manifest.lua and installer/manifest.lua are byte-identical")

package.loaded["manifest"] = nil
local manifest = require("manifest")
local clientFiles = {}
for _, p in ipairs(manifest.packages.client.files) do
    clientFiles[p] = true
    local fh = io.open(p, "rb")
    assert_true(fh ~= nil, "Client file exists on disk: " .. p)
    if fh then fh:close() end
end

-- Removed clutter must not be in client package
for _, removed in ipairs({
    "apps/merchant.lua", "apps/flight_control.lua", "apps/settings.lua",
    "apps/remote.lua", "apps/radar.lua", "apps/doctor.lua",
    "clients/remote_switch.lua", "clients/ILS_Beacon_Tower.lua"
}) do
    assert_true(not clientFiles[removed], "Removed from phone client: " .. removed)
end

-- Core 10 apps must be in client package
for _, core in ipairs({
    "apps/mail.lua", "apps/chat.lua", "apps/bank.lua", "apps/drunken_bites.lua",
    "apps/arcade.lua", "apps/files.lua", "apps/calc.lua", "apps/notes.lua",
    "apps/store.lua", "apps/system.lua"
}) do
    assert_true(clientFiles[core], "Core app present in client: " .. core)
end

-- Store apps must exist and NOT be pre-installed in client
for appName, appPath in pairs(manifest.store) do
    local fh = io.open(appPath, "rb")
    assert_true(fh ~= nil, "Store app exists on disk: " .. appPath)
    if fh then fh:close() end
    assert_true(not clientFiles[appPath], "Store app is optional (not pre-installed): " .. appName)
end

-- 6. Syntax compilation check for all modified Lua files
for _, path in ipairs({
    "clients/Drunken_OS_Client.lua",
    "lib/theme.lua",
    "lib/utils.lua",
    "lib/task_manager.lua",
    "lib/drunken_os_apps.lua",
    "apps/system.lua",
    "apps/settings.lua",
    "apps/store.lua",
    "apps/developer.lua",
    "apps/chat.lua",
    "apps/mail.lua",
    "apps/bank.lua"
}) do
    local chunk, err = loadfile(path)
    assert_true(chunk ~= nil, "Clean Lua compile for " .. path .. ": " .. tostring(err))
end

print(">>> All Mobile UI Redesign & Manifest Tests Passed!")
return true
