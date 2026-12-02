--[[
    Drunken OS - Core Application Library (v2.0 - Modular)
    by Gemini Gem & MuhendizBey

    Purpose:
    This library contains the core Login and Authentication logic for Drunken OS.
    Most application logic has been moved to the /apps/ directory.
]]

local apps = {}
apps._VERSION = 2.0

local function getParent(context)
    return context.parent
end

local function completeAuthentication(context, user)
    context.drawWindow("Authentication Required")
    local w, h = context.getSafeSize()
    local message = "A verification code has been sent to you in-game (Chat / 2FA). Please enter the 6-digit code below to finalize your login/registration."
    local lines = context.wordWrap(message, w - 4)
    for i, line in ipairs(lines) do
        term.setCursorPos(3, 4 + i - 1)
        term.write(line)
    end
    
    local token_raw = context.readInput("Auth Token: ", 4 + #lines + 2, false)
    if not token_raw or token_raw == "" then
        context.showMessage("Cancelled", "Authentication cancelled.")
        return false
    end

    local token_clean = token_raw:gsub("%s+", "")
    context.drawWindow("Verifying Token...")
    rednet.send(getParent(context).authServerId, { type = "submit_auth_token", user = user, token = token_clean }, "auth.secure.v1")
    local _, response = rednet.receive("auth.secure.v1", 10)

    if response and response.success then
        getParent(context).username = user
        getParent(context).nickname = response.nickname
        getParent(context).unreadCount = response.unreadCount or 0
        getParent(context).isAdmin = response.isAdmin or false
        getParent(context).session_token = response.session_token
        if response.session_token then
            local sessionPath = fs.combine(context.programDir, ".session")
            local file = fs.open(sessionPath, "w")
            if file then file.write(textutils.serialize({ username = user, session_token = response.session_token })); file.close() end
        end
        context.showMessage("Success", "Authentication successful!")
        return true
    else
        context.showMessage("Authentication Failed", (response and response.reason) or "No response.")
        return false
    end
end

function apps.loginOrRegister(context)
    local options = {"Login", "Register", "Exit"}
    local selected = 1
    while not getParent(context).username do
        local w, h = context.getSafeSize()
        context.drawWindow("Welcome")
        term.setCursorPos(2, 3)
        term.setTextColor(context.theme.mutedText or colors.lightGray)
        term.write("Drunken OS Mobile")
        context.drawMenu(options, selected, 2, 5)
        term.setCursorPos(2, h - 1)
        term.setTextColor(context.theme.mutedText or colors.lightGray)
        term.write("Tap or Enter to select")

        local event, p1, p2, p3 = os.pullEvent()
        local activate = false
        if event == "key" then
            if p1 == keys.up then selected = (selected == 1) and #options or selected - 1
            elseif p1 == keys.down then selected = (selected == #options) and 1 or selected + 1
            elseif p1 == keys.enter then activate = true end
        elseif event == "mouse_scroll" then
            if p1 < 0 then selected = (selected == 1) and #options or selected - 1
            else selected = (selected == #options) and 1 or selected + 1 end
        elseif event == "mouse_click" then
            local clickedIdx = p3 - 5 + 1
            if clickedIdx >= 1 and clickedIdx <= #options then
                selected = clickedIdx
                activate = true
            end
        end

        if activate then
            if selected == 1 then
                context.drawWindow("Login")
                local user = context.readInput("Username: ", 5, false)
                if user and user ~= "" then
                    local pass = context.readInput("Password: ", 7, true)
                    if pass and pass ~= "" then
                        local session_token = nil
                        local sessionPath = fs.combine(context.programDir, ".session")
                        if fs.exists(sessionPath) then
                            local file = fs.open(sessionPath, "r")
                            if file then 
                                local content = file.readAll()
                                file.close() 
                                local data = textutils.unserialize(content)
                                if type(data) == "table" then
                                    session_token = data.session_token
                                else
                                    session_token = content -- Legacy fallback
                                end
                            end
                        end
                        rednet.send(getParent(context).authServerId, { type = "login", user = user, pass = pass, session_token = session_token }, "auth.secure.v1")
                        local _, response = rednet.receive("auth.secure.v1", 15)
                        if response and response.success then
                            if response.needs_auth then
                                if not completeAuthentication(context, user) then getParent(context).username = nil end
                            else
                                getParent(context).username = user
                                getParent(context).nickname = response.nickname
                                getParent(context).unreadCount = response.unreadCount or 0
                                getParent(context).isAdmin = response.isAdmin or false
                                getParent(context).session_token = response.session_token
                            end
                        else
                            context.showMessage("Login Failed", (response and response.reason) or "No response.")
                        end
                    end
                end
            elseif selected == 2 then
                context.drawWindow("Register")
                local user = context.readInput("Username: ", 5, false)
                if user and user ~= "" then
                    local nick = context.readInput("Nickname: ", 7, false)
                    if nick and nick ~= "" then
                        local pass = context.readInput("Password: ", 9, true)
                        if pass and pass ~= "" then
                            rednet.send(getParent(context).authServerId, { type = "register", user = user, pass = pass, nickname = nick }, "auth.secure.v1")
                            local _, response = rednet.receive("auth.secure.v1", 15)
                            if response and response.success and response.needs_auth then
                                if not completeAuthentication(context, user) then getParent(context).username = nil end
                            else
                                context.showMessage("Registration Failed", (response and response.reason) or "No response.")
                            end
                        end
                    end
                end
            elseif selected == 3 then return false end
        end
    end
    return true
end

function apps.showHelpScreen(context)
    context.drawWindow("Help")
    term.setCursorPos(2, 3); term.write("Use UP/DOWN and ENTER to navigate.")
    term.setCursorPos(2, 5); term.write("Q or TAB to go back.")
    term.setTextColor(context.theme.prompt); term.setCursorPos(2, 7); term.write("Press any key to return...")
    os.pullEvent("key")
end

--==============================================================================
-- Backwards Compatibility Bridge (Legacy -> Modular)
--==============================================================================

setmetatable(apps, {
    __index = function(t, key)
        -- Map of legacy functions to modular applets and entry points
        local legacyMapping = {
            viewInbox       = {"mail", "viewInbox"},
            sendMail        = {"mail", "sendMail"},
            mailMenu        = {"mail", "run"},
            manageLists     = {"mail", "manageLists"},
            bankApp         = {"bank", "run"},
            onlinePayment   = {"bank", "pay"},
            startChat       = {"chat", "run"},
            enterArcade     = {"arcade", "run"},
            systemMenu      = {"system", "run"},
            fileCommander   = {"files", "run"},
            drunkenBites    = {"drunken_bites", "run"},
            merchantCashier = {"merchant", "cashier"},
            merchantPOS     = {"merchant", "pos"},
            remoteApp       = {"remote", "run"},
            remote          = {"remote", "run"},
            netRadar        = {"radar", "run"},
            radar           = {"radar", "run"},
            flightControl   = {"flight_control", "run"},
            flight_control  = {"flight_control", "run"}
        }

        local map = legacyMapping[key]
        if map then
            return function(context)
                -- Try to load the dynamic app loader
                local ok, loader = pcall(require, "lib.app_loader")
                if not ok then
                    -- Crucial: If loader is missing, we are likely mid-update
                    context.showMessage("Migration", "Updating system core...")
                    -- Wait a moment for other libraries to finish syncing if possible
                    return false
                end
                
                -- Execute the modular applet
                return loader.run(map[1], context, map[2])
            end
        end
        return nil
    end
})

apps.registered = {
    {
        id = "flight_control",
        name = "Avionics FCS",
        path = "apps/flight_control.lua",
        icon = "A",
        category = "utility",
        description = "Create: Avionics Ucak ve Zeplin Ucus Bilgisayari"
    }
}

return apps

