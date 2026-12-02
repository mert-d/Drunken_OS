--[[
    Drunken OS - App Store (v2.0)

    Browse and install optional apps from the Mainframe.
]]

local SDK = require("lib.sdk")
local updater = require("lib.updater")
local store = {}

local APP_DESCRIPTIONS = {
    ["Drunken Remote"]   = "Control wireless Redstone switches.",
    ["NetRadar"]         = "Scan nearby wireless nodes & GPS.",
    ["System Doctor"]    = "Diagnostics, logs & network health.",
    ["Developer Portal"] = "Build & submit Drunken OS apps."
}

local function fetchStoreListing(context)
    if not rednet.isOpen() then SDK.Net.connect() end

    context.drawWindow("App Store")
    term.setCursorPos(2, 4)
    term.write("Connecting to Store...")
    local server = rednet.lookup("SimpleMail", "mail.server")
    if not server then
        context.showMessage("Error", "Store Offline.")
        return nil
    end

    rednet.send(server, { type = "get_manifest" }, "SimpleMail")
    local _, resp = rednet.receive("SimpleMail", 3)

    if resp and resp.manifest and resp.manifest.store then
        return resp.manifest.store
    end
    context.showMessage("Error", "Invalid Manifest.")
    return nil
end

function store.run(context)
    local listing = fetchStoreListing(context)
    if not listing then return end

    local drawWin = context.drawWindow or SDK.UI.drawWindow
    local showMsg = context.showMessage or SDK.UI.showMessage

    while true do
        local apps = {}
        for name, _ in pairs(listing) do
            table.insert(apps, name)
        end
        table.sort(apps)
        table.insert(apps, "Back")

        local cursor = 1
        local scroll = 1
        while true do
            drawWin("App Store")
            local w, h = term.getSize()
            local isPocket = (w <= 30)
            local t = context.theme or {}
            local maxVisible = math.max(3, h - 7)

            if cursor < scroll then scroll = cursor end
            if cursor >= scroll + maxVisible then scroll = cursor - maxVisible + 1 end

            local y = 3
            for idx = scroll, math.min(#apps, scroll + maxVisible - 1) do
                local appName = apps[idx]
                term.setCursorPos(2, y)
                if appName == "Back" then
                    if idx == cursor then
                        term.setBackgroundColor(t.highlightBg or colors.cyan)
                        term.setTextColor(t.highlightText or colors.black)
                        term.write(" < Back" .. string.rep(" ", math.max(0, w - 9)))
                    else
                        term.setBackgroundColor(t.bg or colors.black)
                        term.setTextColor(t.text or colors.white)
                        term.write(" < Back")
                    end
                    term.setBackgroundColor(t.bg or colors.black)
                else
                    local path = listing[appName]
                    local installed = fs.exists(path)
                    local tagText = isPocket and (installed and "[OK]" or "[GET]") or (installed and "[INSTALLED]" or "[GET]")
                    local maxNameLen = w - #tagText - 4
                    local displayName = (#appName > maxNameLen) and (appName:sub(1, maxNameLen - 2) .. "..") or appName

                    if idx == cursor then
                        term.setBackgroundColor(t.highlightBg or colors.cyan)
                        term.setTextColor(t.highlightText or colors.black)
                        term.write(" " .. displayName .. string.rep(" ", math.max(0, maxNameLen - #displayName + 1)))
                    else
                        term.setBackgroundColor(t.bg or colors.black)
                        term.setTextColor(t.text or colors.white)
                        term.write(" " .. displayName)
                    end

                    term.setBackgroundColor(t.bg or colors.black)
                    term.setCursorPos(w - #tagText, y)
                    term.setTextColor(installed and (t.successText or colors.lime) or (t.accent or colors.yellow))
                    term.write(tagText)
                end
                y = y + 1
            end

            -- Description preview for selected app
            local selName = apps[cursor]
            local desc = APP_DESCRIPTIONS[selName]
            if desc and h >= 12 then
                term.setBackgroundColor(t.bg or colors.black)
                term.setCursorPos(2, h - 3)
                term.setTextColor(t.mutedText or colors.lightGray)
                term.write(desc:sub(1, w - 2))
            end

            term.setBackgroundColor(t.bg or colors.black)
            term.setCursorPos(2, h - 1)
            term.setTextColor(t.mutedText or colors.lightGray)
            term.write("[Enter/Tap] Select  [Q] Back")

            local event, p1, p2, p3 = os.pullEvent()
            if event == "key" then
                local k = p1
                if k == keys.up then cursor = (cursor == 1) and #apps or cursor - 1
                elseif k == keys.down then cursor = (cursor == #apps) and 1 or cursor + 1
                elseif k == keys.enter then break
                elseif k == keys.q or k == keys.tab or k == keys.x then cursor = #apps; break end
            elseif event == "mouse_scroll" then
                if p1 < 0 then
                    cursor = (cursor == 1) and #apps or cursor - 1
                else
                    cursor = (cursor == #apps) and 1 or cursor + 1
                end
            elseif event == "mouse_click" then
                local _, cx, cy = p1, p2, p3
                if cy >= 3 and cy < 3 + maxVisible then
                    local clickedIdx = scroll + (cy - 3)
                    if clickedIdx >= 1 and clickedIdx <= #apps then
                        cursor = clickedIdx
                        break
                    end
                elseif (cy == h - 1 and cx > math.floor(w * 0.65)) or (cy == 1 and cx >= w - 3) then
                    cursor = #apps
                    break
                end
            end
        end

        local choice = apps[cursor]
        if choice == "Back" then break end

        local path = listing[choice]
        local installed = fs.exists(path)
        local actionTitle = installed and "Manage App" or "Install App"
        local actionBtn = installed and "[ Uninstall ]" or "[ Install ]"
        local actionColor = installed and colors.red or colors.lime

        while true do
            local w, h = term.getSize()
            drawWin(actionTitle)
            term.setCursorPos(2, 4)
            term.setTextColor(context.theme.accent or colors.yellow)
            term.write(choice:sub(1, w - 2))

            local desc = APP_DESCRIPTIONS[choice] or "Optional Drunken OS app."
            term.setCursorPos(2, 6)
            term.setTextColor(context.theme.text or colors.white)
            term.write(desc:sub(1, w - 2))

            term.setCursorPos(2, 9)
            term.setTextColor(actionColor)
            term.write(actionBtn)

            term.setCursorPos(2, 11)
            term.setTextColor(context.theme.mutedText or colors.lightGray)
            term.write("[ Cancel (Q) ]")

            local event, p1, p2, p3 = os.pullEvent()
            local confirm = false
            local cancel = false
            if event == "key" then
                if p1 == keys.enter then confirm = true
                elseif p1 == keys.q or p1 == keys.tab then cancel = true end
            elseif event == "mouse_click" then
                local _, cx, cy = p1, p2, p3
                if cy == 9 then confirm = true
                elseif cy == 11 or (cy == 1 and cx >= w - 3) then cancel = true end
            end

            if cancel then break end
            if confirm then
                if installed then
                    updater.uninstall_app(path)
                    showMsg("Removed", "Uninstalled " .. choice)
                else
                    drawWin("Downloading...")
                    local success = updater.install_app(choice, function(msg)
                        term.setCursorPos(2, 6); term.clearLine(); term.write(msg:sub(1, w - 2))
                    end)
                    if success then
                        showMsg("Installed", choice .. " is now in Tools/Sys.")
                    else
                        showMsg("Failed", "Could not download " .. choice)
                    end
                end
                break
            end
        end
    end
end

return store
