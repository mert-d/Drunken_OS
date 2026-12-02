--[[
    Drunken OS - Mail Applet
    Modularized from drunken_os_apps.lua
]]

local mail = {}
local appVersion = 1.2

local function getParent(context)
    return (context and context.parent) or context or {}
end

local function receiveMailResponse(expectedPredicate, timeout)
    timeout = timeout or 6.0
    local timer = os.startTimer(timeout)
    while true do
        local event, p1, p2, p3 = os.pullEvent()
        if event == "rednet_message" and p3 == "SimpleMail" then
            local msg = p2
            if type(msg) == "table" and (not expectedPredicate or expectedPredicate(msg)) then
                return msg
            end
        elseif event == "timer" and p1 == timer then
            return nil
        end
    end
end

---
-- Displays the UI to read a given mail message structure.
-- Provides options to download attachments if present.
-- @param context table: OS app context.
function mail.readMail(context)
    local mailData = context.mail_to_read
    local w, h = context.getSafeSize()
    local bodyLines = context.wordWrap(mailData.body or "", w - 3)
    local scroll = 1

    local function saveAttachment(y)
        local saveName = mailData.attachment.name
        if fs.exists(saveName) then
            if context.readInput("Overwrite? (y/n): ", y):lower() ~= "y" then
                context.showMessage("Cancelled", "Save operation cancelled.")
                return
            end
        end
        local file = fs.open(saveName, "w")
        if file then
            file.write(mailData.attachment.content)
            file.close()
            context.showMessage("Success", "Saved '" .. saveName .. "'")
        else
            context.showMessage("Error", "Could not save file.")
        end
    end

    while true do
        context.drawWindow("Read Mail")
        local y = 3
        local fromStr = "From: " .. (mailData.from_nickname or "Unknown")
        local toStr   = "To:   " .. (mailData.to or "Unknown")
        local subjStr = "Subj: " .. (mailData.subject or "(No Subject)")
        term.setCursorPos(2, y);     term.write(fromStr:sub(1, w - 2))
        term.setCursorPos(2, y + 1); term.write(toStr:sub(1, w - 2))
        term.setCursorPos(2, y + 2); term.write(subjStr:sub(1, w - 2))
        term.setCursorPos(2, y + 3); term.write(string.rep("-", w - 2))
        y = y + 4

        local reserveBottom = mailData.attachment and 4 or 2
        local bodyDisplayHeight = math.max(1, h - y - reserveBottom)
        for i = 1, bodyDisplayHeight do
            local lineIndex = scroll + i - 1
            if lineIndex <= #bodyLines then
                term.setCursorPos(2, y + i - 1)
                term.write(bodyLines[lineIndex])
            end
        end

        if mailData.attachment then
            local attY = h - 3
            term.setCursorPos(2, attY); term.write(string.rep("-", w - 2))
            term.setCursorPos(2, attY + 1)
            term.write(("File: " .. mailData.attachment.name):sub(1, w - 2))
            term.setCursorPos(2, h - 1)
            term.setTextColor(context.theme.successText or colors.lime)
            term.write("[Save(Y)]")
            term.setCursorPos(w - 7, h - 1)
            term.setTextColor(context.theme.mutedText or colors.lightGray)
            term.write("[Back]")
        else
            term.setTextColor(context.theme.mutedText or colors.lightGray)
            term.setCursorPos(2, h - 1)
            term.write("[Q/Tap] Back")
        end
        term.setTextColor(context.theme.text or colors.white)

        local event, p1, p2, p3 = os.pullEvent()
        if event == "key" then
            local key = p1
            if key == keys.up then
                scroll = math.max(1, scroll - 1)
            elseif key == keys.down then
                scroll = math.min(math.max(1, #bodyLines - bodyDisplayHeight + 1), scroll + 1)
            elseif key == keys.tab or key == keys.q then
                break
            elseif mailData.attachment and key == keys.y then
                saveAttachment(h - 1)
                break
            elseif mailData.attachment and key == keys.n then
                context.showMessage("Cancelled", "Save operation cancelled.")
                break
            end
        elseif event == "mouse_scroll" then
            if p1 < 0 then
                scroll = math.max(1, scroll - 1)
            else
                scroll = math.min(math.max(1, #bodyLines - bodyDisplayHeight + 1), scroll + 1)
            end
        elseif event == "mouse_click" then
            local _, cx, cy = p1, p2, p3
            if cy == 1 and cx >= w - 3 then
                break
            elseif mailData.attachment and cy == h - 1 then
                if cx <= 10 then
                    saveAttachment(h - 1)
                end
                break
            elseif not mailData.attachment and cy >= h - 1 then
                break
            end
        end
    end
end

---
-- Connects to the mainframe to download the user's current inbox data.
-- Displays it in an interactive scrolled list.
-- @param context table: OS app context.
function mail.viewInbox(context)
    getParent(context).unreadCount = 0
    context.drawWindow("Inbox")
    term.setCursorPos(2, 4)
    term.write("Fetching mail...")
    rednet.send(getParent(context).mailServerId, { type = "fetch", user = getParent(context).username, session_token = getParent(context).session_token }, "SimpleMail")
    local response = receiveMailResponse(function(m)
        return (m.mail ~= nil and type(m.mail) == "table") or m.reason ~= nil or m.status ~= nil or m.original_type == "fetch"
    end, 8.0)
    
    if not response or not response.mail then
        context.showMessage("Offline", (response and (response.reason or response.status or "Mail data missing")) or "Mail server is unreachable.\n(Chunk may be unloaded).")
        return
    end
    
    local inbox = response.mail
    if #inbox == 0 then
        context.showMessage("Inbox", "Your inbox is empty.")
        return
    end
    
    table.sort(inbox, function(a, b) return (a.timestamp or 0) > (b.timestamp or 0) end)
    local selected = 1
    local scroll = 1
    
    while true do
        context.drawWindow("Inbox")
        local w, h = context.getSafeSize()
        local isPocket = (w <= 30)
        local listStartY = 3
        local listHeight = math.max(1, h - 5)

        for i = scroll, math.min(scroll + listHeight - 1, #inbox) do
            local m = inbox[i]
            local line
            if isPocket then
                local tag = m.attachment and "*" or " "
                local fromShort = (m.from_nickname or "?"):sub(1, 7)
                line = string.format("%s%-7s %s", tag, fromShort, m.subject or "")
            else
                line = string.format("From: %-14s Subj: %s", (m.from_nickname or "?"):sub(1, 14), m.subject or "")
                if m.attachment then line = line .. " [FILE]" end
            end
            local rowY = listStartY + (i - scroll)
            term.setCursorPos(2, rowY)
            if i == selected then
                term.setBackgroundColor(context.theme.highlightBg)
                term.setTextColor(context.theme.highlightText)
            else
                term.setBackgroundColor(context.theme.bg or colors.black)
                term.setTextColor(context.theme.text)
            end
            local trimmed = string.sub(line, 1, w - 2)
            term.write(trimmed .. string.rep(" ", math.max(0, (w - 2) - #trimmed)))
        end

        term.setBackgroundColor(context.theme.bg or colors.black)
        term.setCursorPos(2, h - 1)
        if isPocket then
            term.setTextColor(context.theme.prompt or colors.cyan)
            term.write("[Read]")
            term.setCursorPos(10, h - 1)
            term.setTextColor(context.theme.errorText or colors.red)
            term.write("[Del]")
            term.setCursorPos(w - 6, h - 1)
            term.setTextColor(context.theme.mutedText or colors.lightGray)
            term.write("[Back]")
        else
            term.setTextColor(context.theme.prompt or colors.cyan)
            term.write("[Enter] Read  [D] Delete  [Q] Back")
        end

        local event, p1, p2, p3 = os.pullEvent()
        if event == "key" then
            local key = p1
            if key == keys.up then
                selected = math.max(1, selected - 1)
                if selected < scroll then scroll = selected end
            elseif key == keys.down then
                selected = math.min(#inbox, selected + 1)
                if selected >= scroll + listHeight then scroll = selected - listHeight + 1 end
            elseif key == keys.enter then
                context.mail_to_read = inbox[selected]
                mail.readMail(context)
            elseif key == keys.delete or key == keys.d then
                rednet.send(getParent(context).mailServerId, {type = "delete", user = getParent(context).username, session_token = getParent(context).session_token, id = inbox[selected].id}, "SimpleMail")
                table.remove(inbox, selected)
                if #inbox == 0 then break end
                selected = math.max(1, math.min(selected, #inbox))
                if scroll > math.max(1, #inbox - listHeight + 1) then scroll = math.max(1, #inbox - listHeight + 1) end
            elseif key == keys.tab or key == keys.q then
                break
            end
        elseif event == "mouse_scroll" then
            local dir = p1
            if dir < 0 then
                selected = math.max(1, selected - 1)
                if selected < scroll then scroll = selected end
            else
                selected = math.min(#inbox, selected + 1)
                if selected >= scroll + listHeight then scroll = selected - listHeight + 1 end
            end
        elseif event == "mouse_click" then
            local btn, cx, cy = p1, p2, p3
            if cy >= listStartY and cy < listStartY + listHeight then
                local clickedIdx = scroll + (cy - listStartY)
                if clickedIdx >= 1 and clickedIdx <= #inbox then
                    if selected == clickedIdx then
                        context.mail_to_read = inbox[selected]
                        mail.readMail(context)
                    else
                        selected = clickedIdx
                    end
                end
            elseif cy == h - 1 then
                if isPocket then
                    if cx <= 8 then
                        context.mail_to_read = inbox[selected]
                        mail.readMail(context)
                    elseif cx >= 9 and cx <= 16 then
                        rednet.send(getParent(context).mailServerId, {type = "delete", user = getParent(context).username, session_token = getParent(context).session_token, id = inbox[selected].id}, "SimpleMail")
                        table.remove(inbox, selected)
                        if #inbox == 0 then break end
                        selected = math.max(1, math.min(selected, #inbox))
                    elseif cx >= w - 7 then
                        break
                    end
                elseif cx > math.floor(w * 0.6) then
                    break
                end
            elseif cy == 1 and cx >= w - 3 then
                break
            end
        end
    end
end

---
-- Triggers a text editor interface, compiles the result, and sends the message.
-- @param context table: OS app context.
-- @param to string: The recipient address.
-- @param subject string: The mail theme.
-- @param attachment table|nil: An optional file to embed within the mail.
function mail.composeAndSend(context, to, subject, attachment)
    context.drawWindow("Compose Mail")
    local w, h = context.getSafeSize()
    term.setCursorPos(2, h - 1)
    term.setTextColor(context.theme.mutedText or colors.lightGray)
    term.write(w <= 30 and "Empty line = Send" or "ENTER on empty line to send")
    term.setTextColor(context.theme.text or colors.white)
    term.setCursorPos(2, 4)
    term.write("Enter message:")
    
    local bodyLines = {}
    local y = 6
    while y < h - 2 do
        term.setCursorPos(2, y)
        term.setCursorBlink(true)
        local line = read()
        term.setCursorBlink(false)
        if line == "" then break end
        table.insert(bodyLines, line)
        y = y + 1
    end
    
    local body = table.concat(bodyLines, "\n")
    local mailObj = {
        from = getParent(context).username,
        from_nickname = getParent(context).nickname,
        to = to,
        subject = subject,
        body = body,
        timestamp = os.time(),
        attachment = attachment
    }
    rednet.send(getParent(context).mailServerId, { type = "send", mail = mailObj, session_token = getParent(context).session_token, user = getParent(context).username }, "SimpleMail")
    context.drawWindow("Sending...")
    local confirm = receiveMailResponse(function(m)
        return m.status ~= nil or m.reason ~= nil or m.error ~= nil or m.success ~= nil or m.original_type == "send"
    end, 10.0)
    local msg = (confirm and (confirm.status or confirm.reason or confirm.error or (confirm.success and "Sent!") or "Unknown response")) or "No response from server."
    context.showMessage("Server Response", msg)
end

function mail.sendMail(context)
    context.drawWindow("Compose Mail")
    local to = context.readInput("To: ", 4)
    if not to or to == "" then return end
    rednet.send(getParent(context).mailServerId, { type = "user_exists", user = to }, "SimpleMail")
    local response = receiveMailResponse(function(m)
        return m.exists ~= nil or m.reason ~= nil or m.original_type == "user_exists"
    end, 6.0)
    if not response or not response.exists then
        context.showMessage("Offline", (response and (response.reason or "Recipient '"..to.."' not found.")) or "Mail server offline or chunk unloaded.")
        return
    end
    local subject = context.readInput("Subject: ", 6)
    mail.composeAndSend(context, to, subject or "(No Subject)", nil)
end

function mail.manageLists(context)
    local options = {"View All Lists", "Create a List", "Join a List", "Back"}
    local selected = 1

    local function executeListOption(idx)
        if idx == 1 then
            context.drawWindow("All Lists")
            term.setCursorPos(2, 4); term.write("Fetching lists...")
            rednet.send(getParent(context).mailServerId, { type = "get_lists", user = getParent(context).username, session_token = getParent(context).session_token }, "SimpleMail")
            local response = receiveMailResponse(function(m)
                return m.lists ~= nil or m.reason ~= nil or m.original_type == "get_lists"
            end, 6.0)
            if response and response.lists then
                context.drawWindow("All Lists")
                local listTable = {}
                for name, members in pairs(response.lists) do
                    table.insert(listTable, {name = name, members = #members})
                end
                if #listTable == 0 then
                    context.showMessage("All Lists", "There are no mailing lists.")
                else
                    local y = 4
                    for _, listData in ipairs(listTable) do
                        term.setCursorPos(2, y)
                        term.write(string.format("@%s (%d members)", listData.name, listData.members))
                        y = y + 1
                    end
                    term.setCursorPos(2, y + 1)
                    term.setTextColor(context.theme.prompt)
                    term.write("Press any key or tap to continue...")
                    os.pullEvent()
                end
            else
                context.showMessage("Error", (response and (response.reason or "Could not fetch lists.")) or "Could not fetch lists (timed out).")
            end
        elseif idx == 2 then
            context.drawWindow("Create List")
            local name = context.readInput("New list name: @", 4)
            if name and name ~= "" then
                rednet.send(getParent(context).mailServerId, { type = "create_list", name = name, creator = getParent(context).username, user = getParent(context).username, session_token = getParent(context).session_token }, "SimpleMail")
                local r = receiveMailResponse(function(m)
                    return m.status ~= nil or m.reason ~= nil or m.success ~= nil or m.original_type == "create_list"
                end, 6.0)
                local msg = (r and (r.status or r.reason or (r.success and "List created.") or "Unknown response")) or "No response from server."
                context.showMessage("Server Response", msg)
            end
        elseif idx == 3 then
            context.drawWindow("Join List")
            local name = context.readInput("List to join: @", 4)
            if name and name ~= "" then
                rednet.send(getParent(context).mailServerId, { type = "join_list", name = name, user = getParent(context).username, session_token = getParent(context).session_token }, "SimpleMail")
                local r = receiveMailResponse(function(m)
                    return m.status ~= nil or m.reason ~= nil or m.success ~= nil or m.original_type == "join_list"
                end, 6.0)
                local msg = (r and (r.status or r.reason or (r.success and "Joined list.") or "Unknown response")) or "No response from server."
                context.showMessage("Server Response", msg)
            end
        elseif idx == 4 then
            return false
        end
        return true
    end

    while true do
        context.drawWindow("Mailing Lists")
        context.drawMenu(options, selected, 2, 4)

        local w, h = term.getSize()
        term.setCursorPos(2, h - 1)
        term.setTextColor(context.theme and context.theme.mutedText or colors.gray)
        term.write("[Enter:Select] [Q:Back]")

        local event, p1, p2, p3 = os.pullEvent()
        if event == "key" then
            local key = p1
            if key == keys.up then
                selected = (selected == 1) and #options or selected - 1
            elseif key == keys.down then
                selected = (selected == #options) and 1 or selected + 1
            elseif key == keys.enter then
                if not executeListOption(selected) then break end
            elseif key == keys.tab or key == keys.q then
                break
            end
        elseif event == "mouse_scroll" then
            local dir = p1
            if dir < 0 then
                selected = (selected == 1) and #options or selected - 1
            else
                selected = (selected == #options) and 1 or selected + 1
            end
        elseif event == "mouse_click" then
            local btn, cx, cy = p1, p2, p3
            local clickedIdx = cy - 4 + 1
            if clickedIdx >= 1 and clickedIdx <= #options then
                selected = clickedIdx
                if not executeListOption(clickedIdx) then break end
            elseif (cy == h - 1 and cx > math.floor(w / 2)) or (cy == 1 and cx >= w - 3) then
                break
            end
        end
    end
end

---
-- Main application point for the Mail applet.
-- Contains top level routing to inbox, sending, and list management.
-- @param context table: OS app context.
function mail.run(context)
    local options = {"View Inbox", "Send Mail", "Mailing Lists", "Back"}
    local selected = 1

    local function executeMailOption(idx)
        if idx == 1 then
            mail.viewInbox(context)
        elseif idx == 2 then
            mail.sendMail(context)
        elseif idx == 3 then
            mail.manageLists(context)
        elseif idx == 4 then
            return false
        end
        return true
    end

    while true do
        context.drawWindow("Mail Menu")
        context.drawMenu(options, selected, 2, 4)

        local w, h = term.getSize()
        term.setCursorPos(2, h - 1)
        term.setTextColor(context.theme and context.theme.mutedText or colors.gray)
        term.write("[Enter:Select] [Q:Back]")

        local event, p1, p2, p3 = os.pullEvent()
        if event == "key" then
            local key = p1
            if key == keys.up then
                selected = (selected == 1) and #options or selected - 1
            elseif key == keys.down then
                selected = (selected == #options) and 1 or selected + 1
            elseif key == keys.enter then
                if not executeMailOption(selected) then break end
            elseif key == keys.tab or key == keys.q then
                break
            end
        elseif event == "mouse_scroll" then
            local dir = p1
            if dir < 0 then
                selected = (selected == 1) and #options or selected - 1
            else
                selected = (selected == #options) and 1 or selected + 1
            end
        elseif event == "mouse_click" then
            local btn, cx, cy = p1, p2, p3
            local clickedIdx = cy - 4 + 1
            if clickedIdx >= 1 and clickedIdx <= #options then
                selected = clickedIdx
                if not executeMailOption(clickedIdx) then break end
            elseif (cy == h - 1 and cx > math.floor(w / 2)) or (cy == 1 and cx >= w - 3) then
                break
            end
        end
    end
end

return mail
