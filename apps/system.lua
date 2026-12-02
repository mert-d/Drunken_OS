--[[
    Drunken OS - System Applet
    Modularized from drunken_os_apps.lua
]]

local updater = require("lib.updater")
local theme = require("lib.theme")
local system = {}
local appVersion = 2.0 -- Game-only updates, system updates at boot

local function getParent(context)
    return (context and context.parent) or context or {}
end

---
-- Prompts the user to change their global nickname.
function system.changeNickname(context)
    local authId = getParent(context).authServerId or rednet.lookup("auth.secure.v1", "auth.server")
    if not authId then
        context.showMessage("Error", "Auth server unreachable.")
        return
    end
    context.drawWindow("Change Nickname")
    local new_nick = context.readInput("New nickname: ", 4)
    if new_nick and new_nick ~= "" then
        rednet.send(authId, { type = "set_nickname", user = getParent(context).username, new_nickname = new_nick, session_token = getParent(context).session_token }, "auth.secure.v1")
        context.drawWindow("Updating...")
        local _, response = rednet.receive("auth.secure.v1", 15)
        if response and response.success then
            getParent(context).nickname = response.new_nickname
            context.showMessage("Success", "Nickname updated!")
        else
            context.showMessage("Error", (response and (response.reason or "Update failed")) or "Connection timeout.")
        end
    end
end

---
-- Connects to the Arcade Server to check if locally installed arcade games
-- have remote updates available, and auto-downloads them.
-- @param context table: OS app context.
function system.updateAll(context)
    context.drawWindow("Game Updates")
    local y = 4
    local updatesFound = false
    
    -- Only check for Arcade Game Updates (System updates happen at boot)
    term.setCursorPos(2, y); term.write("Checking Arcade Server...")
    local arcadeServer = rednet.lookup("ArcadeGames", "arcade.server")
    if arcadeServer then
        rednet.send(arcadeServer, { type = "get_all_game_versions" }, "ArcadeGames")
        local _, response = rednet.receive("ArcadeGames", 5)
        if response and response.type == "game_versions_response" and response.versions then
            local gamesDir = fs.combine(context.programDir, "games")
            if not fs.exists(gamesDir) then fs.makeDir(gamesDir) end
            
            y = y + 1
            for filename, serverVer in pairs(response.versions) do
                local cleanName = filename:gsub("^games/", "")
                local path = fs.combine(gamesDir, cleanName)
                local localVer = 0
                if fs.exists(path) then
                    local f = fs.open(path, "r")
                    if f then
                        local content = f.readAll(); f.close()
                        local v = content:match("local%s+[gac]%w*Version%s*=%s*([%d%.]+)") or content:match("%-%-%s*[Vv]ersion:%s*([%d%.]+)")
                        localVer = tonumber(v) or 0
                    end
                end
                
                if serverVer > localVer then
                    updatesFound = true
                    term.setCursorPos(2, y); term.clearLine()
                    term.write("Updating: " .. cleanName)
                    y = y + 1
                    rednet.send(arcadeServer, {type = "get_game_update", filename = filename}, "ArcadeGames")
                    local _, update = rednet.receive("ArcadeGames", 5)
                    if update and update.code then
                        local file = fs.open(path, "w")
                        if file then file.write(update.code); file.close() end
                    end
                end
            end
            
            if not updatesFound then
                term.setCursorPos(2, y); term.write("All games are up to date!")
            else
                term.setCursorPos(2, y); term.write("Game updates complete!")
            end
        else
            term.setCursorPos(2, y + 1); term.write("No response from Arcade Server.")
        end
    else
        term.setCursorPos(2, y); term.setTextColor(context.theme.errorText or colors.red); term.write("Arcade Server offline.")
        term.setTextColor(context.theme.text)
    end
    y = y + 2
    term.setCursorPos(2, y); term.setTextColor(context.theme.mutedText or colors.lightGray)
    term.write("OS updates run at boot.")
    term.setTextColor(context.theme.text)

    sleep(2)
end

---
-- Instant live theme selector (no reboot required).
function system.selectTheme(context)
    local ok_sound, Sound = pcall(require, "lib.sound")
    if not ok_sound or type(Sound) ~= "table" then
        Sound = { playClick = function() end }
    end

    local options = theme.presetOrder or { "Default", "Ocean", "Matrix", "Red Alert", "Midnight" }
    local selected = 1
    for i, name in ipairs(options) do
        if name == theme.currentName then selected = i; break end
    end

    local function applyTheme(name)
        theme.save(name)
        if context then context.theme = theme end
        if Sound and Sound.playClick then Sound.playClick() end
    end

    while true do
        local w, h = term.getSize()
        context.drawWindow("Themes")

        term.setCursorPos(2, 3)
        term.setTextColor(theme.mutedText or colors.lightGray)
        term.write("Active: " .. (theme.currentName or "Default"))

        local startY = 5
        for i, name in ipairs(options) do
            local preset = theme.presets[name] or {}
            local rowY = startY + i - 1
            -- 2-char color swatch
            term.setCursorPos(2, rowY)
            term.setBackgroundColor(preset.titleBg or colors.gray)
            term.write(" ")
            term.setBackgroundColor(preset.highlightBg or colors.cyan)
            term.write(" ")

            term.setCursorPos(5, rowY)
            local mark = (name == theme.currentName) and "*" or " "
            local label = mark .. " " .. name
            if i == selected then
                term.setBackgroundColor(theme.highlightBg or colors.cyan)
                term.setTextColor(theme.highlightText or colors.black)
            else
                term.setBackgroundColor(theme.bg or colors.black)
                term.setTextColor(theme.text or colors.white)
            end
            term.write(label .. string.rep(" ", math.max(0, w - 6 - #label)))
            term.setBackgroundColor(theme.bg or colors.black)
        end

        term.setCursorPos(2, h - 1)
        term.setTextColor(theme.mutedText or colors.lightGray)
        term.write("[Enter/Tap] Apply [Q] Back")

        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "key" then
            if p1 == keys.up then
                selected = (selected == 1) and #options or selected - 1
                if Sound and Sound.playClick then Sound.playClick() end
            elseif p1 == keys.down then
                selected = (selected == #options) and 1 or selected + 1
                if Sound and Sound.playClick then Sound.playClick() end
            elseif p1 == keys.enter then
                applyTheme(options[selected])
            elseif p1 == keys.q or p1 == keys.tab or p1 == keys.x then
                break
            end
        elseif ev == "mouse_scroll" then
            if p1 < 0 then
                selected = (selected == 1) and #options or selected - 1
            else
                selected = (selected == #options) and 1 or selected + 1
            end
            if Sound and Sound.playClick then Sound.playClick() end
        elseif ev == "mouse_click" then
            local _, cx, cy = p1, p2, p3
            local clickedIdx = cy - startY + 1
            if clickedIdx >= 1 and clickedIdx <= #options then
                selected = clickedIdx
                applyTheme(options[selected])
            elseif (cy == h - 1 and cx > math.floor(w / 2)) or (cy == 1 and cx >= w - 3) then
                break
            end
        end
    end
end

---
-- Displays device, account, network, and GPS diagnostics.
function system.deviceInfo(context)
    local p = getParent(context)
    while true do
        local w, h = term.getSize()
        context.drawWindow("Device Info")
        local netState = (rednet and rednet.isOpen and rednet.isOpen()) and "Online" or "Offline"
        local gpsStr = "Unavailable"
        if p.location and p.location.x then
            gpsStr = string.format("%d, %d, %d", math.floor(p.location.x), math.floor(p.location.y or 0), math.floor(p.location.z or 0))
        end
        local rows = {
            { "User",   tostring(p.username or "Guest") },
            { "Nick",   tostring(p.nickname or "-") },
            { "ID",     "#" .. tostring((os.getComputerID and os.getComputerID()) or 0) },
            { "Theme",  tostring(theme.currentName or "Default") },
            { "Net",    netState },
            { "GPS",    gpsStr },
            { "Screen", string.format("%dx%d", w, h) }
        }
        for i, r in ipairs(rows) do
            if 3 + i > h - 2 then break end
            term.setCursorPos(2, 3 + i - 1)
            term.setTextColor(theme.prompt or colors.cyan)
            term.write(string.format("%-7s ", r[1] .. ":"))
            term.setTextColor(theme.text or colors.white)
            term.write(r[2]:sub(1, math.max(1, w - 11)))
        end
        term.setCursorPos(2, h - 1)
        term.setTextColor(theme.mutedText or colors.lightGray)
        term.write("Tap or press key to back")

        local ev = os.pullEvent()
        if ev == "key" or ev == "mouse_click" then break end
    end
end

---
-- Main routing logic for System utilities menu.
-- @param context table: OS app context.
function system.run(context)
    local options = {"Themes", "Change Nickname", "Game Updates", "Device Info", "Back"}
    local selected = 1
    local ok_sound, Sound = pcall(require, "lib.sound")
    if not ok_sound or type(Sound) ~= "table" then
        Sound = { playClick = function() end }
    end

    local function executeOption(idx)
        if idx == 1 then
            system.selectTheme(context)
        elseif idx == 2 then
            system.changeNickname(context)
        elseif idx == 3 then
            system.updateAll(context)
        elseif idx == 4 then
            system.deviceInfo(context)
        elseif idx == 5 then
            return false
        end
        return true
    end

    while true do
        context.drawWindow("System")
        context.drawMenu(options, selected, 2, 4)

        local w, h = term.getSize()
        term.setCursorPos(2, h - 1)
        term.setTextColor(context.theme and context.theme.mutedText or colors.lightGray)
        term.write("[Enter:Select] [Q:Back]")

        local event, p1, p2, p3 = os.pullEvent()
        if event == "key" then
            local key = p1
            if key == keys.up then
                selected = (selected == 1) and #options or selected - 1
                if Sound and Sound.playClick then Sound.playClick() end
            elseif key == keys.down then
                selected = (selected == #options) and 1 or selected + 1
                if Sound and Sound.playClick then Sound.playClick() end
            elseif key == keys.enter then
                if not executeOption(selected) then break end
            elseif key == keys.tab or key == keys.q or key == keys.x then
                break
            end
        elseif event == "mouse_scroll" then
            local dir = p1
            if dir < 0 then
                selected = (selected == 1) and #options or selected - 1
            else
                selected = (selected == #options) and 1 or selected + 1
            end
            if Sound and Sound.playClick then Sound.playClick() end
        elseif event == "mouse_click" then
            local btn, cx, cy = p1, p2, p3
            local clickedIdx = cy - 4 + 1
            if clickedIdx >= 1 and clickedIdx <= #options then
                selected = clickedIdx
                if Sound and Sound.playClick then Sound.playClick() end
                if not executeOption(clickedIdx) then break end
            elseif cy == h - 1 and cx > math.floor(w / 2) then
                break
            elseif cy == 1 and cx >= w - 3 then
                break
            end
        end
    end
end

return system
