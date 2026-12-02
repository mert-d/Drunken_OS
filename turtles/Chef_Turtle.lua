--[[
    Drunken Bites - Crafty Chef Turtle Worker (v2.0)
    Zero-fuel essence & kitchen prep crafter wired to Restaurant Queue Manager.
    Protocol: Drunken_Chef_v1 ("kitchen.crafter")
    Requires: Crafty Turtle (Turtle + Crafting Table upgrade) connected via Wired or Wireless Modem.
]]

local CHEF_PROTOCOL = "Drunken_Chef_v1"

local function openAllModems()
    local opened = {}
    if not (peripheral and peripheral.getNames and rednet) then return opened end
    for _, name in ipairs(peripheral.getNames()) do
        if peripheral.hasType and peripheral.hasType(name, "modem") then
            pcall(rednet.open, name)
            table.insert(opened, name)
        end
    end
    if #opened > 0 then
        pcall(rednet.host, CHEF_PROTOCOL, "kitchen.crafter")
    end
    return opened
end

local function selectBestOutputSlot(preferred)
    local candidates = {}
    if preferred and preferred >= 1 and preferred <= 16 then
        table.insert(candidates, preferred)
    end
    for _, s in ipairs({ 4, 8, 12, 13, 14, 15, 16, 1, 2, 3, 5, 6, 7, 9, 10, 11 }) do
        if s ~= preferred then table.insert(candidates, s) end
    end
    for _, s in ipairs(candidates) do
        if turtle.getItemCount(s) == 0 then
            turtle.select(s)
            return s
        end
    end
    turtle.select(preferred or 4)
    return preferred or 4
end

local function getSlotSnapshot()
    local snap = {}
    if not (turtle and turtle.getItemDetail) then return snap end
    for s = 1, 16 do
        local d = turtle.getItemDetail(s)
        if d and d.name and (d.count or 0) > 0 then
            snap[s] = { name = d.name, count = d.count }
        end
    end
    return snap
end

local totalCrafted = 0
local lastJobText = "Bekleniyor..."
local lastErrText = nil
local serverId = nil
local logs = {}

local function addLog(msg)
    local ts = (os.date and os.date("%H:%M:%S")) or "00:00"
    table.insert(logs, string.format("[%s] %s", ts, tostring(msg)))
    if #logs > 8 then table.remove(logs, 1) end
end

local function drawScreen(modems)
    if not term then return end
    local w, h = term.getSize()
    term.setBackgroundColor(colors.black)
    term.clear()

    term.setBackgroundColor(colors.blue)
    term.setTextColor(colors.white)
    term.setCursorPos(1, 1)
    term.write(string.rep(" ", w))
    term.setCursorPos(2, 1)
    term.write(string.format("DRUNKEN CHEF TURTLE #%d", os.getComputerID and os.getComputerID() or 0))

    term.setBackgroundColor(colors.black)
    term.setCursorPos(2, 3)
    term.setTextColor(turtle and turtle.craft and colors.lime or colors.red)
    term.write("Crafty Mod : " .. ((turtle and turtle.craft) and "OK (Hazir)" or "EKSIK!"))

    term.setCursorPos(2, 4)
    term.setTextColor(colors.white)
    term.write("Modem      : " .. (#modems > 0 and table.concat(modems, ",") or "YOK!"))

    term.setCursorPos(2, 5)
    term.write("Mutfak PC  : " .. (serverId and ("#" .. tostring(serverId)) or "Araniyor..."))

    term.setCursorPos(2, 6)
    term.setTextColor(colors.yellow)
    term.write(string.format("Uretilen   : %d | Son: %s", totalCrafted, tostring(lastJobText):sub(1, w - 22)))

    if lastErrText then
        term.setCursorPos(2, 8)
        term.setTextColor(colors.red)
        term.write(("Hata: " .. tostring(lastErrText)):sub(1, w - 2))
    end

    term.setCursorPos(2, 9)
    term.setTextColor(colors.cyan)
    term.write("KAYITLAR:")
    term.setTextColor(colors.lightGray)
    for i, ln in ipairs(logs) do
        if 9 + i < h then
            term.setCursorPos(2, 9 + i)
            term.write(ln:sub(1, w - 2))
        end
    end

    term.setBackgroundColor(colors.gray)
    term.setTextColor(colors.white)
    term.setCursorPos(1, h)
    term.write(string.rep(" ", w))
    term.setCursorPos(2, h)
    term.write("[H]:Baglan [Q]:Cikis")
    term.setBackgroundColor(colors.black)
end

local function sendHello()
    if not rednet then return end
    pcall(rednet.broadcast, {
        type      = "chef_hello",
        turtle_id = os.getComputerID and os.getComputerID() or 0,
        label     = os.getComputerLabel and os.getComputerLabel() or nil
    }, CHEF_PROTOCOL)
end

local function main()
    if not turtle or not turtle.craft then
        printError("HATA: Bu yazilim Crafty Turtle (Crafting Table takili) gerektirir!")
        return
    end

    local modems = openAllModems()
    if #modems == 0 then
        addLog("HATA: Modem bulunamadi!")
    else
        addLog("Modemler acildi: " .. table.concat(modems, ", "))
        sendHello()
    end

    drawScreen(modems)
    local helloTimer = os.startTimer(15)

    while true do
        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "timer" and p1 == helloTimer then
            sendHello()
            helloTimer = os.startTimer(15)

        elseif ev == "rednet_message" then
            local sender, msg, proto = p1, p2, p3
            if proto == CHEF_PROTOCOL and type(msg) == "table" then
                if msg.type == "craft_now" then
                    serverId = sender
                    local outSlot = selectBestOutputSlot(tonumber(msg.output_slot) or 4)
                    local okCraft, craftErr = turtle.craft()
                    if okCraft then
                        totalCrafted = totalCrafted + 1
                        lastErrText = nil
                        lastJobText = tostring(msg.result or "Craft"):gsub("^[%w_]+:", "")
                        addLog("Craft OK: " .. lastJobText)
                    else
                        lastErrText = tostring(craftErr or "Gecersiz dizilim")
                        addLog("Craft HATA: " .. lastErrText)
                    end
                    pcall(rednet.send, sender, {
                        type        = "craft_done",
                        job_id      = msg.job_id,
                        ok          = (okCraft == true),
                        reason      = craftErr,
                        output_slot = outSlot,
                        slots       = getSlotSnapshot(),
                        turtle_id   = os.getComputerID and os.getComputerID() or 0
                    }, CHEF_PROTOCOL)
                    drawScreen(modems)
                elseif msg.type == "ping" then
                    serverId = sender
                    pcall(rednet.send, sender, {
                        type      = "pong",
                        turtle_id = os.getComputerID and os.getComputerID() or 0,
                        crafty    = true
                    }, CHEF_PROTOCOL)
                    drawScreen(modems)
                end
            end

        elseif ev == "key" then
            if p1 == keys.h then
                sendHello()
                addLog("Merhaba yayini gonderildi")
                drawScreen(modems)
            elseif p1 == keys.q then
                pcall(rednet.unhost, CHEF_PROTOCOL)
                term.setBackgroundColor(colors.black)
                term.setTextColor(colors.white)
                term.clear()
                term.setCursorPos(1, 1)
                print("Crafty Chef Turtle durduruldu.")
                return
            end

        elseif ev == "peripheral" or ev == "peripheral_detach" then
            modems = openAllModems()
            sendHello()
            drawScreen(modems)
        end
    end
end

while true do
    local ok, err = pcall(main)
    if ok then break end
    printError("Chef Turtle Hatasi: " .. tostring(err))
    sleep(5)
    if os.reboot then os.reboot() else break end
end
