--[[
    Drunken OS - Mobile Client (v17.0 - Modern Mobile UI)
    by MuhendizBey
]]

--==============================================================================
-- Environment & Path Setup
--==============================================================================

local programDir = (shell and shell.getRunningProgram and fs.getDir(shell.getRunningProgram())) or ""
-- Construct a clean, predictable package search path
-- We use full module names (e.g. require("lib.sha1_hmac")), so we only need ?.lua
local paths = {
    "?.lua",
    "?/init.lua",
    (programDir ~= "" and fs.combine(programDir, "?.lua") or nil),
    (programDir ~= "" and fs.combine(programDir, "?/init.lua") or nil)
}
package.path = table.concat(paths, ";") .. ";" .. package.path
if package and not _G.package then _G.package = package end
local crypto = require("lib.sha1_hmac")
local ok_dns, dns = pcall(require, "lib.dns")
if ok_dns and dns and dns.patchRednet then
    dns.patchRednet()
end

--==============================================================================
-- Configuration & State
--==============================================================================

local currentVersion = 17.0
local programName = "Drunken_OS_Client" -- Correct program name for updates
local SESSION_FILE = ".session"
local REQUIRED_LIBS = {
    { name = "sha1_hmac" },
    { name = "updater" },
    { name = "drunken_os_apps" },
    { name = "app_loader" },
    { name = "theme" },
    { name = "utils" },
    { name = "p2p_socket" },
    { name = "dns" },
    { name = "crypto_packet" },
    { name = "transfer" },
    { name = "rpc" },
    { name = "task_manager" }
}

local REQUIRED_APPS = {
    "mail", "bank", "files", "chat", "arcade", "system", "drunken_bites", "calc", "notes", "store"
}

--==============================================================================
-- UI & Theme Helpers
--==============================================================================

local sdk = require("lib.sdk")
local theme = require("lib.theme")
local utils = require("lib.utils")
local taskManager = require("lib.task_manager")
local wordWrap = utils.wordWrap
local printCentered = utils.printCentered
local colorToBlit = theme.colorToBlit

-- Global OS State: Stores session info, server IDs, and user data.
local state = {
    mailServerId = nil,   -- Rednet ID of the Mainframe
    chatServerId = nil,   -- Rednet ID of the Chat Server
    adminServerId = nil,  -- Rednet ID for admin operations
    appLoader = nil,      -- Dynamic app loader
    username = nil,       -- Logged in username
    nickname = nil,       -- User's display name
    isAdmin = false,      -- Boolean administrative flag
    apps = nil,           -- Reference to the loaded apps library
    crypto = nil,         -- Reference to the sha1_hmac library
    unreadCount = 0,      -- Persistent unread mail count
    location = nil        -- Latest GPS coordinates {x, y, z}
}

local context = {} -- Shared context for modular apps

-- wordWrap moved to lib.utils

---
-- Clears the terminal and resets the cursor to the top-left corner.
local function clear()
    term.clear()
    term.setCursorPos(1,1)
end

---
-- Draws a standard OS window frame with a centered title bar.
-- This creates a consistent look and feel across all applications.
-- @param title The text to display in the top title bar.
local function drawWindow(title)
    local ctx = context
    if not ctx or not ctx.theme then
        ctx = { theme = theme, parent = state }
    else
        ctx.theme = theme
        ctx.parent = state
    end
    utils.drawWindow(title, ctx)
end

-- printCentered moved to lib.utils

---
-- Displays a standard message dialog to the user, pausing execution until acknowledged.
-- @param title The title text of the message box.
-- @param message The main content text to display.
local function showMessage(title, message)
    -- Route through lib/sdk.lua
    sdk.UI.showMessage(title, message)
end

---
-- Renders a multi-item vertical menu on screen, highlighting the selected item.
-- @param options A table of string labels for the menu items.
-- @param selected The index of the currently selected option.
-- @param startX The initial X coordinate to draw the menu list.
-- @param startY The initial Y coordinate to start the menu list.
local function drawMenu(options, selected, startX, startY)
    local w, h = term.getSize()
    
    -- Access colorToBlit from loaded theme
    local blitMap = colorToBlit or (theme and theme.colorToBlit) or {}
    local fg_hex = blitMap[theme.text] or "0"
    local bg_hex = blitMap[theme.bg] or "f"
    local hfg_hex = blitMap[theme.highlightText] or "f"
    local hbg_hex = blitMap[theme.highlightBg] or "3"

    for i, opt in ipairs(options) do
        term.setCursorPos(startX, startY + i - 1)
        local line = " " .. opt .. string.rep(" ", w - startX - #opt - 1) .. " "
        if i == selected then
            term.blit(line, string.rep(hfg_hex, #line), string.rep(hbg_hex, #line))
        else
            term.blit(line, string.rep(fg_hex, #line), string.rep(bg_hex, #line))
        end
    end
end

---
-- Prompts the user for text input at a specific Y coordinate.
-- @param prompt The prompt text displayed before the cursor.
-- @param y The Y coordinate to draw the prompt on.
-- @param isPassword Boolean determining whether typed characters should be masked with '*'.
-- @return The string inputted by the user.
local function readInput(prompt, y, isPassword)
    term.setCursorPos(2, y)
    term.setTextColor(theme.prompt)
    term.write(prompt)
    term.setTextColor(theme.text)
    term.setCursorBlink(true)
    local input = read(isPassword and "*" or nil)
    term.setCursorBlink(false)
    return input
end

local function getSafeSize()
    return term.getSize()
end

local function drawText(text, x, y, color)
    term.setCursorPos(x or 1, y or 1)
    if color then term.setTextColor(color) end
    term.write(text or "")
end

--==============================================================================
-- Networking & Initialization
--==============================================================================

---
-- Discovers necessary services (Mail, Chat) on the Rednet network.
-- @return {boolean} Success status.
-- @return {string|nil} Error message if servers were not found.
local function findServers()
    -- Look for the Mainframe using the 'SimpleMail' protocol
    state.mailServerId = rednet.lookup("SimpleMail", "mail.server")
    -- Look for the Chat service
    state.chatServerId = rednet.lookup("SimpleChat", "chat.server")
    -- Look for Auth service
    state.authServerId = rednet.lookup("auth.secure.v1", "auth.server")
    
    state.adminServerId = state.mailServerId -- Unified mainframe admin
    
    if not state.mailServerId then
        return false, "Mainframe (mail.server) not found."
    elseif not state.authServerId then
        return false, "Auth Server (auth.server) not found."
    end
    return true
end

state.crypto = crypto

-- Context is fully populated inside main() after libraries are loaded.
-- Declared here at module scope so functions like drawWindow can reference it.
context = {}

--==============================================================================
-- Installation & Update Functions
--==============================================================================

---
-- Ensures all required libraries are installed and up to date.
-- Bootstraps the 'updater' library if missing, then uses it to sync
-- sha1_hmac and drunken_os_apps.
-- @return {boolean} Success status.
local function installDependencies()
    local needsReboot = false
    
    -- Bootstrap Stage: The OS cannot run without the library updater.
    local updaterPath = fs.combine(programDir, "lib/updater.lua")
    if not fs.exists(updaterPath) then
        print("Bootstrap: Downloading updater...")
        local server = rednet.lookup("SimpleMail", "mail.server")
        if server then
            -- Fetch raw library code from the unified distribution system
            rednet.send(server, { type = "get_lib_code", lib = "updater" }, "SimpleMail")
            local _, resp = rednet.receive("SimpleMail", 15)
            if resp and resp.success and resp.code then
                if not fs.isDir(fs.combine(programDir, "lib")) then fs.makeDir(fs.combine(programDir, "lib")) end
                local f = fs.open(updaterPath, "w")
                f.write(resp.code)
                f.close()
                print("Updater installed.")
            end
        end
    end

    -- Load the updater to manage remaining dependencies
    package.loaded["lib.updater"] = nil
    local ok_upd, updaterOrError = pcall(require, "lib.updater")
    if not ok_upd then
        print("Error: Could not load updater library: " .. tostring(updaterOrError))
        return false
    end
    local updater = updaterOrError
    
    -- Sync EVERYTHING via Manifest
    print("Checking Manifest...")
    local success = updater.install_package("client", function(msg) print("- " .. msg) end)
    
    if success then
        -- Clear package.loaded cache so updated libraries take effect immediately
        local libs = {"lib.sha1_hmac", "lib.drunken_os_apps", "lib.app_loader", "lib.theme", "lib.utils", "lib.p2p_socket", "lib.sdk"}
        for _, lib in ipairs(libs) do package.loaded[lib] = nil end
        
        -- Reset local references so they are re-required in main()
        crypto, apps, state.appLoader, theme, utils = nil, nil, nil, nil, nil
        
        print("System integrity verified. Hot-reloaded libraries.")
        return true
    else
        print("Manifest sync failed. Running in offline/cached mode.")
        sleep(1)
    end
    
    return true
end

---
-- Checks the Mainframe server to see if a newer version of the Drunken_OS_Client exists.
-- If an update is available, it silently downloads it, overwrites the current program, and reboots.
-- @return {boolean} True if an update was triggered (which calls os.reboot), false otherwise.
local function autoUpdateCheck()
    rednet.send(state.mailServerId, { type = "get_version", program = programName }, "SimpleMail")
    local _, response = rednet.receive("SimpleMail", 3)
    if response and response.version and response.version > currentVersion then
        term.clear(); term.setCursorPos(1, 1)
        print("New version available: " .. response.version)
        print("Downloading update...")
        rednet.send(state.mailServerId, { type = "get_update", program = programName }, "SimpleMail")
        local _, update = rednet.receive("SimpleMail", 5)
        if update and update.code then
            local path = (shell and shell.getRunningProgram and shell.getRunningProgram()) or "Drunken_OS_Client.lua"
            local parentDir = fs.getDir(path)
            if parentDir and parentDir ~= "" and not fs.exists(parentDir) then
                fs.makeDir(parentDir)
            end
            local file = fs.open(path, "w")
            if file then
                file.write(update.code)
                file.close()
                print("Update complete. Rebooting...")
                sleep(2)
                os.reboot()
                return true
            else
                print("Update failed: could not write to file.")
                sleep(2)
            end
        else
            print("Update failed.")
            sleep(2)
        end
    end
    return false
end

---
-- Synchronizes the local library of games with the server's master list.
-- Checks local file versions and downloads newer versions from the Mainframe if necessary.
local function updateGames()
    drawWindow("Game Updater")
    local y = 4
    term.setCursorPos(2, y); term.write("Fetching game list from server...")
    y = y + 1

    local gamesDir = fs.combine(programDir, "games")
    if not fs.exists(gamesDir) then
        term.setCursorPos(2, y); term.write("- Creating games directory...")
        y = y + 1
        fs.makeDir(gamesDir)
    end
    
    rednet.send(state.mailServerId, { type = "get_all_game_versions" }, "SimpleMail")
    local _, response = rednet.receive("SimpleMail", 10)

    if not response or not response.versions then
        term.setCursorPos(2, y); term.write("- Could not fetch server game versions.")
        sleep(2)
        return
    end

    for filename, serverVersion in pairs(response.versions) do
        local localPath = fs.combine(gamesDir, filename)
        term.setCursorPos(2, y)
        term.clearLine()
        term.write("- Checking " .. filename .. "...")
        
        local localVersion = 0
        if fs.exists(localPath) then
            local file = fs.open(localPath, "r")
            if file then
                local content = file.readAll()
                file.close()
                -- Use same version parsing patterns as the server
                local v = content:match("local%s+[gac]%w*Version%s*=%s*([%d%.]+)")
                       or content:match("local%s+appVersion%s*=%s*([%d%.]+)")
                       or content:match("%(v([%d%.]+)%)")
                       or content:match("%-%-%s*[Vv]ersion:%s*([%d%.]+)")
                localVersion = tonumber(v) or 0
            end
        end
        
        if serverVersion > localVersion then
            term.setCursorPos(4, y + 1); term.write("-> New version found! Downloading...")
            -- Use get_file which the Mainframe already handles (get_game_update doesn't exist)
            rednet.send(state.mailServerId, {type = "get_file", path = "games/" .. filename}, "SimpleMail")
            local _, update = rednet.receive("SimpleMail", 10)
            
            if update and update.success and update.code then
                local file = fs.open(localPath, "w")
                if file then
                    file.write(update.code)
                    file.close()
                    term.setCursorPos(4, y + 2); term.write("-> Update successful!")
                else
                    term.setCursorPos(4, y + 2); term.write("-> Error: Could not save file.")
                end
            else
                term.setCursorPos(4, y + 2); term.write("-> Error: Download failed.")
            end
            y = y + 3
        else
            y = y + 1
        end
    end
    term.setCursorPos(2, y + 1); term.write("Update check complete.")
    sleep(1.5)
end

--==============================================================================
-- Login & Main Menu Logic
--==============================================================================

---
-- Attempts to download and execute the Admin Console tool from the server.
-- @param context The shared UI state context, passed into the tool.
local function runAdminConsole(context)
    if not state.isAdmin or not state.adminServerId then return end
    
    local consolePath = "Admin_Console.lua"
    if not fs.exists(consolePath) then
        drawWindow("Downloading Admin Tools...")
        rednet.send(state.mailServerId, { type = "get_admin_tool", user = state.username }, "SimpleMail")
        local _, response = rednet.receive("SimpleMail", 5)
        
        if response and response.type == "admin_tool_response" and response.code then
            local f = fs.open(consolePath, "w")
            f.write(response.code)
            f.close()
        else
            context.showMessage("Error", "Could not download Admin Console.")
            return
        end
    end
    
    context.clear()
    local run_shell = context.shell or shell
    if run_shell and run_shell.run then
        run_shell.run(consolePath, state.username, state.adminServerId)
    else
        context.showMessage("Error", "Shell API unavailable.")
    end
end

--==============================================================================
-- Program Entry Point
--==============================================================================

local currentApp = nil
local running = true
local favorites = {} -- Loaded from disk

local TABS = {
    { id = "home",   label = "Home",   title = "Favorites" },
    { id = "social", label = "Social", title = "Social & Pay" },
    { id = "tools",  label = "Tools",  title = "Tools & Games" },
    { id = "sys",    label = "Sys",    title = "System & Store" }
}

local DEFAULT_HOME_APPS = { "mail", "chat", "bank", "arcade", "drunken_bites", "files" }

local HIDDEN_APPS = {
    settings = true,
    merchant = true,
    flight_control = true,
    vending_turtle = true,
    autotune = true,
    blackbox = true,
    engineering_deck = true,
    tactical_table = true,
    storage_bridge = true
}

local APP_META = {
    mail          = { name = "Mail",   glyph = " @ ", color = colors.lightBlue, fg = colors.black, cat = "social" },
    chat          = { name = "Chat",   glyph = " # ", color = colors.cyan,      fg = colors.black, cat = "social" },
    bank          = { name = "Bank",   glyph = " $ ", color = colors.lime,      fg = colors.black, cat = "social" },
    drunken_bites = { name = "Bites",  glyph = " * ", color = colors.orange,    fg = colors.black, cat = "social" },
    arcade        = { name = "Arcade", glyph = " > ", color = colors.purple,    fg = colors.white, cat = "tools"  },
    files         = { name = "Files",  glyph = " = ", color = colors.yellow,    fg = colors.black, cat = "tools"  },
    calc          = { name = "Calc",   glyph = " + ", color = colors.lightGray, fg = colors.black, cat = "tools"  },
    notes         = { name = "Notes",  glyph = " ~ ", color = colors.brown,     fg = colors.white, cat = "tools"  },
    remote        = { name = "Remote", glyph = " ^ ", color = colors.red,       fg = colors.white, cat = "tools"  },
    radar         = { name = "Radar",  glyph = " o ", color = colors.green,     fg = colors.white, cat = "tools"  },
    developer     = { name = "Dev",    glyph = "</>", color = colors.magenta,   fg = colors.white, cat = "tools"  },
    store         = { name = "Store",  glyph = " S ", color = colors.blue,      fg = colors.white, cat = "sys"    },
    system        = { name = "System", glyph = "[*]", color = colors.gray,      fg = colors.white, cat = "sys"    },
    doctor        = { name = "Doctor", glyph = " ! ", color = colors.pink,      fg = colors.black, cat = "sys"    }
}

-- Load/Save Favorites
local function loadFavorites()
    favorites = {}
    if fs.exists(".favorites") then
        local f = fs.open(".favorites", "r")
        local data = f and textutils.unserialize(f.readAll())
        if f then f.close() end
        if type(data) == "table" then
            for k, v in pairs(data) do
                if v then favorites[tostring(k):lower()] = true end
            end
        end
    end
end

local function saveFavorites()
    local f = fs.open(".favorites", "w")
    if f then
        f.write(textutils.serialize(favorites))
        f.close()
    end
end

-- Global Notification Toast Dispatcher (Routes to lib/task_manager)
local function notify(title, message, color, duration, targetApp)
    if taskManager and taskManager.notify then
        taskManager.notify(title, message, color, duration, targetApp)
    end
end

local function hasAnyFavorites()
    for _, v in pairs(favorites) do
        if v then return true end
    end
    return false
end

local function toggleFavorite(appName)
    local key = tostring(appName):lower()
    -- Seed defaults before first custom edit so pinning adds instead of wiping defaults
    if not fs.exists(".favorites") and not hasAnyFavorites() then
        for _, d in ipairs(DEFAULT_HOME_APPS) do
            if fs.exists("apps/" .. d .. ".lua") then
                favorites[d] = true
            end
        end
    end
    if favorites[key] then
        favorites[key] = nil
    else
        favorites[key] = true
    end
    saveFavorites()
end

local function buildAppEntry(key, path)
    local meta = APP_META[key]
    local display
    if meta and meta.name then
        display = meta.name
    else
        display = key:gsub("(%a)([%w_']*)", function(first, rest)
            return first:upper() .. rest:lower():gsub("_", " ")
        end)
        if #display > 7 then display = display:sub(1, 7) end
    end
    return {
        appName = key,
        path = path,
        name = display,
        glyph = (meta and meta.glyph) or " * ",
        color = (meta and meta.color) or colors.cyan,
        fg = (meta and meta.fg) or colors.black,
        cat = (meta and meta.cat) or "tools"
    }
end

local function getTabApps(tabId)
    local installed = {}
    local installedMap = {}
    if fs.exists("apps") and fs.isDir("apps") then
        local files = fs.list("apps")
        table.sort(files)
        for _, file in ipairs(files) do
            if not fs.isDir("apps/" .. file) and file:match("%.lua$") then
                local rawName = file:gsub("%.lua$", "")
                local key = rawName:lower()
                if not key:find("turtle") and not HIDDEN_APPS[key] then
                    local entry = buildAppEntry(key, "apps/" .. file)
                    table.insert(installed, entry)
                    installedMap[key] = entry
                end
            end
        end
    end

    local result = {}
    if tabId == "home" then
        if fs.exists(".favorites") or hasAnyFavorites() then
            for _, entry in ipairs(installed) do
                if favorites[entry.appName] then
                    table.insert(result, entry)
                end
            end
        else
            for _, d in ipairs(DEFAULT_HOME_APPS) do
                if installedMap[d] then
                    table.insert(result, installedMap[d])
                end
            end
        end
    else
        for _, entry in ipairs(installed) do
            if entry.cat == tabId then
                table.insert(result, entry)
            end
        end
    end
    return result
end

local function showPowerModal()
    local w, h = term.getSize()
    local boxW = math.min(22, w - 2)
    local boxH = 8
    local startX = math.floor((w - boxW) / 2) + 1
    local startY = math.floor((h - boxH) / 2) + 1
    local opts = { "Logout", "Reboot", "Shutdown", "Cancel" }
    local sel = 1

    while true do
        for row = 0, boxH - 1 do
            term.setCursorPos(startX, startY + row)
            term.setBackgroundColor(theme.windowBg or colors.gray)
            term.write(string.rep(" ", boxW))
        end
        term.setCursorPos(startX + 1, startY + 1)
        term.setTextColor(theme.accent or colors.yellow)
        term.write("Power Options")

        for i, opt in ipairs(opts) do
            term.setCursorPos(startX + 1, startY + 2 + i)
            if i == sel then
                term.setBackgroundColor(theme.highlightBg or colors.cyan)
                term.setTextColor(theme.highlightText or colors.black)
            else
                term.setBackgroundColor(theme.windowBg or colors.gray)
                term.setTextColor(theme.text or colors.white)
            end
            local line = " " .. opt .. string.rep(" ", math.max(0, boxW - #opt - 3))
            term.write(line)
        end
        term.setBackgroundColor(theme.bg or colors.black)

        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "key" then
            if p1 == keys.up then sel = (sel == 1) and #opts or sel - 1
            elseif p1 == keys.down then sel = (sel == #opts) and 1 or sel + 1
            elseif p1 == keys.q or p1 == keys.tab then return "cancel"
            elseif p1 == keys.enter then return opts[sel]:lower()
            end
        elseif ev == "mouse_scroll" then
            if p1 < 0 then sel = (sel == 1) and #opts or sel - 1
            else sel = (sel == #opts) and 1 or sel + 1 end
        elseif ev == "mouse_click" then
            local cy = p3 - startY - 2
            if p2 >= startX and p2 <= startX + boxW - 1 and cy >= 1 and cy <= #opts then
                return opts[cy]:lower()
            elseif p2 < startX or p2 > startX + boxW - 1 or p3 < startY or p3 > startY + boxH - 1 then
                return "cancel"
            end
        end
    end
end

---
-- Core OS shell navigation loop.
-- Renders tabbed colored app grid (3x2 Pocket / 4x2 Desktop) and bottom action dock.
local function mainMenu()
    loadFavorites()

    local activeTab = 1
    local page = 1
    local selected = 1
    local pinMode = false

    local function launchApp(app)
        if not app then return false end
        context.hideFooter = false
        local existingIndex = nil
        for i, t in ipairs(taskManager.getTasks()) do
            if t.appName == app.appName then
                existingIndex = i
                break
            end
        end
        if existingIndex then
            taskManager.switchTask(existingIndex)
        else
            local newTask = taskManager.createTask(app.name, function(ctx)
                state.appLoader.run(app.appName, ctx)
            end, context)
            newTask.appName = app.appName
        end
        os.pullEvent("task_resume")
        return true
    end

    while true do
        local w, h = term.getSize()
        local isPocket = (w <= 30)
        local cols = isPocket and 3 or 4
        local rows = 2
        local perPage = cols * rows
        local cardW = isPocket and 7 or 9
        local gapX = isPocket and 1 or 2
        local gridTotalW = cols * cardW + (cols - 1) * gapX
        local gridStartX = math.max(2, math.floor((w - gridTotalW) / 2) + 1)
        local gridStartY = isPocket and 5 or 5
        local rowPitch = isPocket and 6 or 6

        local tab = TABS[activeTab]
        local tabApps = getTabApps(tab.id)
        local totalPages = math.max(1, math.ceil(#tabApps / perPage))
        if page > totalPages then page = totalPages end
        if page < 1 then page = 1 end

        local startIdx = (page - 1) * perPage + 1
        local endIdx = math.min(#tabApps, startIdx + perPage - 1)
        local pageCount = math.max(0, endIdx - startIdx + 1)
        if selected > pageCount then selected = math.max(1, pageCount) end
        if selected < 1 then selected = 1 end

        -- Draw Window Top Bar without default footer (custom dock on row h)
        context.hideFooter = true
        context.drawWindow("Drunken OS")
        context.hideFooter = false

        -- Row 2: Category Tab Bar
        term.setCursorPos(1, 2)
        term.setBackgroundColor(theme.windowBg or colors.gray)
        term.clearLine()
        local tabHits = {}
        local tx = 2
        for i, tInfo in ipairs(TABS) do
            local txt = " " .. tInfo.label .. " "
            if i == activeTab then
                term.setBackgroundColor(theme.highlightBg or colors.cyan)
                term.setTextColor(theme.highlightText or colors.black)
            else
                term.setBackgroundColor(theme.windowBg or colors.gray)
                term.setTextColor(theme.text or colors.white)
            end
            term.setCursorPos(tx, 2)
            term.write(txt)
            tabHits[i] = { x1 = tx, x2 = tx + #txt - 1 }
            tx = tx + #txt + (isPocket and 0 or 1)
        end

        -- Row 3: Subheader / Greeting / Pager
        term.setBackgroundColor(theme.bg or colors.black)
        term.setCursorPos(2, 3)
        if pinMode then
            term.setTextColor(theme.accent or colors.yellow)
            term.write("PIN MODE: Tap app")
        elseif tab.id == "home" then
            term.setTextColor(theme.mutedText or colors.lightGray)
            local uname = state.nickname or state.username or "User"
            local greet = "Hi, " .. uname
            if #greet > w - 10 then greet = greet:sub(1, w - 10) end
            term.write(greet)
        else
            term.setTextColor(theme.mutedText or colors.lightGray)
            term.write(tab.title .. " (" .. #tabApps .. ")")
        end

        local prevHit, nextHit = nil, nil
        if totalPages > 1 then
            local pager = "< " .. page .. "/" .. totalPages .. " >"
            local px = w - #pager
            term.setCursorPos(px, 3)
            term.setTextColor(theme.prompt or colors.cyan)
            term.write(pager)
            prevHit = { x1 = px, x2 = px + 1, y = 3 }
            nextHit = { x1 = px + #pager - 2, x2 = px + #pager - 1, y = 3 }
        end

        -- Grid Cards
        local cardHits = {}
        if pageCount == 0 then
            term.setTextColor(theme.mutedText or colors.lightGray)
            local msg1 = (tab.id == "home") and "No pinned apps" or "No apps installed"
            local msg2 = (tab.id == "home") and "Use [Pin] in Social/Tools" or "Check App Store"
            term.setCursorPos(math.floor((w - #msg1) / 2) + 1, 9)
            term.write(msg1)
            term.setCursorPos(math.floor((w - #msg2) / 2) + 1, 11)
            term.write(msg2)
        else
            for slot = 1, pageCount do
                local app = tabApps[startIdx + slot - 1]
                local cIdx = (slot - 1) % cols
                local rIdx = math.floor((slot - 1) / cols)
                local cx = gridStartX + cIdx * (cardW + gapX)
                local cy = gridStartY + rIdx * rowPitch
                local tileW = 5
                local tileX = cx + math.floor((cardW - tileW) / 2)
                local isSel = (slot == selected)

                -- 5x3 Icon Tile
                for dy = 0, 2 do
                    term.setCursorPos(tileX, cy + dy)
                    term.setBackgroundColor(app.color)
                    term.setTextColor(app.fg)
                    if dy == 1 then
                        local padL = math.floor((tileW - #app.glyph) / 2)
                        local padR = tileW - padL - #app.glyph
                        term.write(string.rep(" ", padL) .. app.glyph .. string.rep(" ", padR))
                    else
                        term.write(string.rep(" ", tileW))
                    end
                end

                -- Mail unread badge or Pin indicator on top-right corner of tile
                if app.appName == "mail" and state.unreadCount and state.unreadCount > 0 then
                    local b = tostring(math.min(9, state.unreadCount))
                    term.setCursorPos(tileX + tileW - 1, cy)
                    term.setBackgroundColor(colors.red)
                    term.setTextColor(colors.white)
                    term.write(b)
                elseif (pinMode or tab.id ~= "home") and favorites[app.appName] then
                    term.setCursorPos(tileX + tileW - 1, cy)
                    term.setBackgroundColor(app.color)
                    term.setTextColor(colors.yellow)
                    term.write("*")
                end

                -- Label Row
                local lbl = app.name:sub(1, cardW)
                local lx = cx + math.floor((cardW - #lbl) / 2)
                term.setCursorPos(cx, cy + 3)
                term.setBackgroundColor(theme.bg or colors.black)
                term.write(string.rep(" ", cardW))
                term.setCursorPos(lx, cy + 3)
                if isSel then
                    term.setBackgroundColor(theme.highlightBg or colors.cyan)
                    term.setTextColor(theme.highlightText or colors.black)
                else
                    term.setBackgroundColor(theme.bg or colors.black)
                    term.setTextColor(theme.text or colors.white)
                end
                term.write(lbl)
                term.setBackgroundColor(theme.bg or colors.black)

                cardHits[slot] = { x1 = cx, x2 = cx + cardW - 1, y1 = cy, y2 = cy + 3, app = app }
            end
        end

        -- Bottom Interactive Dock (Row h)
        local taskCount = #taskManager.getTasks()
        local tasksLbl = (taskCount > 1) and ("[Tasks:" .. taskCount .. "]") or "[Tasks]"
        local pinLbl = "[Pin]"
        local pwrLbl = "[Power]"

        term.setCursorPos(1, h)
        term.setBackgroundColor(theme.statusBarBg or theme.titleBg or colors.gray)
        term.clearLine()

        local tasksX = 2
        local pwrX = w - #pwrLbl
        local pinX = math.floor((tasksX + #tasksLbl + pwrX) / 2 - #pinLbl / 2)

        term.setCursorPos(tasksX, h)
        term.setTextColor(theme.statusBarText or colors.white)
        term.write(tasksLbl)

        term.setCursorPos(pinX, h)
        if pinMode then
            term.setBackgroundColor(theme.accent or colors.yellow)
            term.setTextColor(colors.black)
        else
            term.setBackgroundColor(theme.statusBarBg or theme.titleBg or colors.gray)
            term.setTextColor(theme.statusBarText or colors.white)
        end
        term.write(pinLbl)

        term.setBackgroundColor(theme.statusBarBg or theme.titleBg or colors.gray)
        term.setCursorPos(pwrX, h)
        term.setTextColor(theme.accent or colors.yellow)
        term.write(pwrLbl)
        term.setBackgroundColor(theme.bg or colors.black)

        local event, p1, p2, p3 = os.pullEvent()
        if event == "key" then
            local key = p1
            if key == keys.tab then
                activeTab = (activeTab % #TABS) + 1
                page = 1; selected = 1
            elseif key == keys.one then activeTab = 1; page = 1; selected = 1
            elseif key == keys.two then activeTab = 2; page = 1; selected = 1
            elseif key == keys.three then activeTab = 3; page = 1; selected = 1
            elseif key == keys.four then activeTab = 4; page = 1; selected = 1
            elseif key == keys.left then
                if pageCount > 0 and selected > 1 then
                    selected = selected - 1
                elseif page > 1 then
                    page = page - 1; selected = perPage
                else
                    activeTab = (activeTab == 1) and #TABS or activeTab - 1
                    page = 1; selected = 1
                end
            elseif key == keys.right then
                if pageCount > 0 and selected < pageCount then
                    selected = selected + 1
                elseif page < totalPages then
                    page = page + 1; selected = 1
                else
                    activeTab = (activeTab % #TABS) + 1
                    page = 1; selected = 1
                end
            elseif key == keys.up then
                if pageCount > 0 then
                    selected = (selected - cols >= 1) and (selected - cols) or selected
                end
            elseif key == keys.down then
                if pageCount > 0 then
                    selected = (selected + cols <= pageCount) and (selected + cols) or selected
                end
            elseif key == keys.enter and pageCount > 0 then
                local chosen = tabApps[startIdx + selected - 1]
                if pinMode then
                    toggleFavorite(chosen.appName)
                else
                    launchApp(chosen)
                end
            elseif key == keys.f and pageCount > 0 then
                local chosen = tabApps[startIdx + selected - 1]
                toggleFavorite(chosen.appName)
            elseif key == keys.p then
                pinMode = not pinMode
            elseif key == keys.q then
                local act = showPowerModal()
                if act == "reboot" then os.reboot()
                elseif act == "shutdown" then os.shutdown()
                elseif act == "logout" then
                    if fs.exists(SESSION_FILE) then fs.delete(SESSION_FILE) end
                    state.username = nil
                    state.nickname = nil
                    state.session_token = nil
                    state.isAdmin = false
                    state.loggedOut = true
                    local tList = taskManager.getTasks()
                    for i = #tList, 1, -1 do
                        if not tList[i].isSystem then taskManager.closeTask(i) end
                    end
                    return
                end
            end
        elseif event == "mouse_scroll" then
            if totalPages > 1 then
                if p1 < 0 then
                    page = (page == 1) and totalPages or page - 1
                else
                    page = (page == totalPages) and 1 or page + 1
                end
                selected = 1
            end
        elseif event == "mouse_click" then
            local _, cx, cy = p1, p2, p3
            if cy == 2 then
                for i, hit in ipairs(tabHits) do
                    if cx >= hit.x1 and cx <= hit.x2 then
                        activeTab = i; page = 1; selected = 1
                        break
                    end
                end
            elseif cy == 3 and totalPages > 1 then
                if prevHit and cx >= prevHit.x1 and cx <= prevHit.x2 then
                    page = (page == 1) and totalPages or page - 1; selected = 1
                elseif nextHit and cx >= nextHit.x1 and cx <= nextHit.x2 then
                    page = (page == totalPages) and 1 or page + 1; selected = 1
                end
            elseif cy == h then
                if cx >= tasksX and cx < tasksX + #tasksLbl then
                    if taskManager.openSwitcher then taskManager.openSwitcher() end
                elseif cx >= pinX and cx < pinX + #pinLbl then
                    pinMode = not pinMode
                elseif cx >= pwrX then
                    local act = showPowerModal()
                    if act == "reboot" then os.reboot()
                    elseif act == "shutdown" then os.shutdown()
                    elseif act == "logout" then
                        if fs.exists(SESSION_FILE) then fs.delete(SESSION_FILE) end
                        state.username = nil
                        state.nickname = nil
                        state.session_token = nil
                        state.isAdmin = false
                        state.loggedOut = true
                        local tList = taskManager.getTasks()
                        for i = #tList, 1, -1 do
                            if not tList[i].isSystem then taskManager.closeTask(i) end
                        end
                        return
                    end
                end
            else
                for slot, hit in ipairs(cardHits) do
                    if cx >= hit.x1 and cx <= hit.x2 and cy >= hit.y1 and cy <= hit.y2 then
                        selected = slot
                        if pinMode then
                            toggleFavorite(hit.app.appName)
                        else
                            launchApp(hit.app)
                        end
                        break
                    end
                end
            end
        end
    end
end

-- GPS Heartbeat: Polls for location every 60 seconds and reports to the Mainframe.
-- Falls back silently if GPS is unavailable (no satellites / no modem).
local function gpsHeartbeat()
    while true do
        sleep(60)
        if state.username and state.mailServerId then
            local x, y, z = gps.locate(2) -- 2 second timeout
            if x then
                state.location = { x = x, y = y, z = z }
                rednet.send(state.mailServerId, {
                    type = "report_location",
                    user = state.username,
                    x = x, y = y, z = z
                }, "SimpleMail")
            end
        end
    end
end

---
-- Background Periodic Sync Thread.
-- Periodically synchronizes pending game scores & requests unread mail counts.
-- Network packets and live notification alerts are handled centrally by TaskManager.
local function backgroundListener()
    while true do
        sleep(15)
        pcall(function()
            if package and package.loaded and package.loaded["lib.score_cache"] == false then
                package.loaded["lib.score_cache"] = nil
            end
            local scoreCache = require("lib.score_cache")
            if scoreCache and scoreCache.syncPending then
                scoreCache.syncPending()
            end
        end)
        if state.mailServerId and state.username then
            rednet.send(state.mailServerId, { 
                type = "get_unread_count", 
                user = state.username, 
                session_token = state.session_token 
            }, "SimpleMail")
        end
    end
end

local function showSplashScreen()
    term.clear(); term.setCursorPos(1,1)
    term.setTextColor(colors.orange)
    local w,h = getSafeSize()
    local art = {
        "         . .        ",
        "       .. . *.      ",
        "- -_ _-__-0oOo      ",
        " _-_ -__ -||||)     ",
        "    ______||||______",
        "~~~~~~~~~~`\"\"'~   "
    }
    local title = "Drunken Beard OS"
    local startY = math.floor(h / 2) - math.floor(#art / 2) - 2
    for i, line in ipairs(art) do
        term.setCursorPos(math.floor(w / 2 - #line / 2), startY + i)
        term.write(line)
    end
    term.setCursorPos(math.floor(w / 2 - #title / 2), startY + #art + 2)
    term.write(title)
    sleep(1.5)
end


local function main()
    -- Safe Boot: Check for updates BEFORE any UI code runs
    peripheral.find("modem", rednet.open)
    local connected, reason = findServers()
    
    -- Check for updates.
    if connected then
         if autoUpdateCheck() then return end
    end

    showSplashScreen()
    while true do
        peripheral.find("modem", rednet.open)
        connected, reason = findServers()
        if not connected then
            local tempShowMessage = function(title, msg) term.clear(); term.setCursorPos(1,1); print(title.."\n"..msg); sleep(3) end
            tempShowMessage("Connection Error", reason or "Could not find servers. Retrying...")
            sleep(5)
        else
            -- Check again in loop, but strictly dependencies
            if not installDependencies() then
                rednet.close(peripheral.getName(peripheral.find("modem")))
                return 
            end

            -- Load libraries after ensuring they exist
            if not crypto then crypto = require("lib.sha1_hmac") end
            if not apps then apps = require("lib.drunken_os_apps") end
            if not state.appLoader then state.appLoader = require("lib.app_loader") end

            state.crypto = crypto
            state.apps = apps
            
            -- Load shared libraries now that we know they exist
            if not theme then theme = require("lib.theme") end
            if not utils then utils = require("lib.utils") end
            colorToBlit = theme.colorToBlit
            wordWrap = utils.wordWrap
            printCentered = utils.printCentered

            -- Populate the shared context
            context.parent = state
            context.programDir = programDir
            context.theme = theme
            context.shell = shell
            context.clear = clear
            context.drawWindow = drawWindow
            context.drawMenu = drawMenu
            context.printCentered = printCentered
            context.showMessage = showMessage
            context.readInput = readInput
            context.getSafeSize = getSafeSize
            context.wordWrap = wordWrap
            context.taskManager = taskManager
            context.notify = notify
            context.appLoader = state.appLoader
            context.drawText = drawText
            context.utils = utils
            context.crypto = state.crypto

            state.username = nil
            state.isAdmin = false
            -- Pass 'context' so the library has access to UI functions
            if not state.apps.loginOrRegister(context) then 
                term.clear(); term.setCursorPos(1,1); print("Goodbye!"); break
            end
            
            -- Persist Session for SDK/Apps
            local f = fs.open(".session", "w")
            f.write(textutils.serialize({ username = state.username, session_token = state.session_token }))
            f.close()
            
            rednet.send(state.mailServerId, {type = "get_motd"}, "SimpleMail")
            local _, motd_response = rednet.receive("SimpleMail", 3)
            if motd_response and motd_response.motd and motd_response.motd ~= "" then
                context.showMessage("Message of the Day", motd_response.motd)
            end
            
            -- Multi-Tasking Supervisor with Desktop as Task #1
            local function taskSupervisor()
                taskManager.init(context)
                taskManager.setUsername(state.username)
                local desktopTask = taskManager.createTask("Drunken Desktop", mainMenu, context, true)
                desktopTask.appName = "desktop"
                taskManager.run()
            end

            parallel.waitForAny(taskSupervisor, gpsHeartbeat, backgroundListener)
            
            peripheral.find("modem", rednet.close)
            if state.loggedOut then
                state.loggedOut = false
            elseif not state.username then
                clear(); print("Goodbye!"); break
            end
        end -- else
    end -- while true
end -- main()


main()
