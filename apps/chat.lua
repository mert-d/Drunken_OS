--[[
    Drunken OS - Chat Applet (v1.2)
    Modularized from drunken_os_apps.lua
]]

local chat = {}
local appVersion = 1.2

local function getParent(context)
    return (context and context.parent) or context or {}
end

---
-- Main application entry point for the universal Chat room.
-- Starts parallel threads for typing input and receiving network messages.
-- @param context table: The OS app context.
function chat.run(context)
    local chatServerId = getParent(context).chatServerId or rednet.lookup("SimpleChat", "chat.server")
    if not chatServerId then
        context.showMessage("Error", "Chat server not found.")
        return
    end
    getParent(context).chatServerId = chatServerId

    context.drawWindow("General Chat")
    term.setCursorPos(2, 4)
    term.write("Fetching history...")
    local mailServerId = getParent(context).mailServerId or rednet.lookup("SimpleMail", "mail.server")
    local history = {}
    if mailServerId then
        rednet.send(mailServerId, {type = "get_chat_history"}, "SimpleMail")
        local _, response = rednet.receive("SimpleMail", 3)
        if response and response.history then history = response.history end
    end
    local input = ""
    local lastMessage = ""
    local scrollOffset = 0

    local function drawInputAndActions()
        local w, h = context.getSafeSize()
        local inputWidth = w - 4
        term.setBackgroundColor(context.theme.windowBg or colors.gray)
        term.setCursorPos(1, h - 2)
        term.write(string.rep(" ", w))
        term.setCursorPos(2, h - 2)
        term.setTextColor(context.theme.prompt or colors.cyan)
        term.write("> ")
        term.setTextColor(context.theme.text or colors.white)
        local textToDraw = #input > inputWidth and "..." .. string.sub(input, -(inputWidth - 3)) or input
        term.write(textToDraw)

        term.setBackgroundColor(context.theme.bg or colors.black)
        term.setCursorPos(1, h - 1)
        term.clearLine()
        term.setCursorPos(2, h - 1)
        term.setTextColor(context.theme.successText or colors.lime)
        term.write("[Send]")
        local backLbl = "[Back]"
        term.setCursorPos(w - #backLbl, h - 1)
        term.setTextColor(context.theme.mutedText or colors.lightGray)
        term.write(backLbl)
        term.setTextColor(context.theme.text or colors.white)
    end

    local function redrawAll()
        context.drawWindow("General Chat")
        local w, h = context.getSafeSize()
        local allLines = {}
        for _, msg in ipairs(history) do
            local wrapped = context.wordWrap(msg, w - 2)
            for _, wl in ipairs(wrapped) do
                table.insert(allLines, wl)
            end
        end

        local viewH = math.max(1, h - 4)
        local maxScroll = math.max(0, #allLines - viewH)
        if scrollOffset > maxScroll then scrollOffset = maxScroll end
        if scrollOffset < 0 then scrollOffset = 0 end

        local endIdx = #allLines - scrollOffset
        local line_y = h - 3
        for idx = endIdx, 1, -1 do
            if line_y < 2 then break end
            term.setCursorPos(2, line_y)
            term.setBackgroundColor(context.theme.bg or colors.black)
            term.setTextColor(context.theme.text or colors.white)
            term.write(allLines[idx])
            line_y = line_y - 1
        end
        drawInputAndActions()
    end

    local function sendMessage()
        if input == "" then return end
        local messageToSend = { from = getParent(context).username, text = input }
        rednet.send(getParent(context).chatServerId, messageToSend, "SimpleChat")
        local senderName = getParent(context).nickname or getParent(context).username or "Me"
        lastMessage = string.format("[%s]: %s", senderName, messageToSend.text)
        table.insert(history, lastMessage)
        if #history > 100 then
            table.remove(history, 1)
        end
        input = ""
        scrollOffset = 0
        redrawAll()
    end

    local function networkListener()
        while true do
            local _, message = rednet.receive("SimpleChat")
            if message and message.from and message.text then
                local formattedMessage = string.format("[%s]: %s", message.from, message.text)
                if formattedMessage ~= lastMessage and message.senderId ~= os.getComputerID() then
                    table.insert(history, formattedMessage)
                    if #history > 100 then
                        table.remove(history, 1)
                    end
                    redrawAll()
                end
            end
        end
    end

    local function keyboardListener()
        while true do
            local event, p1, p2, p3 = os.pullEvent()
            local w, h = context.getSafeSize()
            if event == "key" then
                if p1 == keys.tab then
                    break
                elseif p1 == keys.up then
                    scrollOffset = scrollOffset + 1
                    redrawAll()
                elseif p1 == keys.down then
                    scrollOffset = math.max(0, scrollOffset - 1)
                    redrawAll()
                elseif p1 == keys.backspace then
                    if #input > 0 then
                        input = string.sub(input, 1, -2)
                        drawInputAndActions()
                    end
                elseif p1 == keys.enter then
                    sendMessage()
                end
            elseif event == "char" then
                input = input .. p1
                drawInputAndActions()
            elseif event == "mouse_scroll" then
                if p1 < 0 then
                    scrollOffset = scrollOffset + 1
                else
                    scrollOffset = math.max(0, scrollOffset - 1)
                end
                redrawAll()
            elseif event == "mouse_click" then
                local _, cx, cy = p1, p2, p3
                if cy == 1 and cx >= w - 3 then
                    break
                elseif cy == h - 1 then
                    if cx <= 8 then
                        sendMessage()
                    elseif cx >= w - 7 then
                        break
                    end
                end
            elseif event == "terminate" then
                break
            end
        end
    end

    redrawAll()
    parallel.waitForAny(keyboardListener, networkListener)
end

return chat
