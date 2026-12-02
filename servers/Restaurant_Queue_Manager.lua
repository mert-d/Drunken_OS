--[[
    Drunken OS - Restaurant Queue Manager & Automated Kitchen Server (v2.0)
    by MuhendizBey

    Dual-Flow Automated Culinary Server powered by KitchenCore:
    1) Customer Orders (Drunken Bites App / Touch Monitor Kiosk):
       - Optional Drunken Bank payment (or Free Mode) + automatic refund on stockout
       - Pulls ready stock or raw ingredients via AdvancedPeripherals ME Bridge
       - Resolves recursive sub-recipes (Cutting Board + Cooking Pot + Smoker)
       - Delivers finished meals to Customer Pickup Barrel & notifies client
    2) Spontaneous AE2 Autocraft Orders:
       - Watches Input Barrel/Buffer for Pattern Provider ingredients
       - Drives Cooking Pot (Top+Side), Cutting Board (+Knife Deployer), and Smoker
       - Pushes finished items straight back to AE2 Pattern Provider / ME Bridge
]]

local programDir = (shell and shell.getRunningProgram and fs.getDir(shell.getRunningProgram())) or ""
package.path = "/?.lua;/lib/?.lua;/lib/?/init.lua;"
    .. (programDir ~= "" and (fs.combine(programDir, "?.lua") .. ";" .. fs.combine(programDir, "lib/?.lua") .. ";") or "")
    .. package.path

local KitchenCore = require("lib.kitchen_core")
local KitchenIPC  = require("lib.kitchen_ipc")
local okTheme, sharedTheme = pcall(require, "lib.theme")

--==============================================================================
-- Constants & Protocol Names
--==============================================================================

local RESTAURANT_PROTOCOL = "Drunken_Restaurant_v1"
local BANK_PROTOCOL       = "DB_Bank"
local ALERT_PROTOCOL      = "Drunken_Restaurant_Alert"
local LOG_FILE            = "logs/restaurant.log"

local safeColor = (okTheme and sharedTheme and sharedTheme.safeColor) or function(_, fallback) return fallback end
local theme = {
    bg        = safeColor("black", colors.black),
    text      = safeColor("white", colors.white),
    headerBg  = safeColor("blue", colors.blue),
    headerTxt = safeColor("white", colors.white),
    barBg     = safeColor("gray", colors.gray),
    barTxt    = safeColor("white", colors.white),
    accent    = safeColor("yellow", colors.yellow),
    ok        = safeColor("lime", colors.lime),
    warn      = safeColor("orange", colors.orange),
    err       = safeColor("red", colors.red),
    muted     = safeColor("lightGray", colors.lightGray),
    selBg     = safeColor("cyan", colors.cyan),
    selTxt    = safeColor("black", colors.black),
}

--==============================================================================
-- Runtime State
--==============================================================================

local kitchen = nil
local bankServerId = nil
local rednetOpen = false
local hostingRestaurant = false
local remoteManagerId = nil
local remoteManagerLastSeen = 0
local nextOrderSeq = 1
local activeOrders = {}   -- { [orderId] = { id, customer, client_id, total, paid, state, createdAt } }
local orderHistory = {}   -- Ordered list of recent order IDs for display

local viewMode = "MAIN"   -- "MAIN" | "MENU" | "SETTINGS"
local menuSel = 1
local menuScroll = 0
local menuFilter = ""
local settingsSel = 1
local settingsScroll = 0
local cachedDisc = nil

local kioskPage = 1
local kioskHitMap = {}    -- { { y = row, action = "order"|"prev"|"next", recipeKey = ... } }
local screenBuf = nil
local lastScreenSig = nil
local lastKioskSig = nil
local lastKitchenMonSig = nil
local kitchenMonBuf = nil
local kitchenMonNameCache = nil
local kitchenMonScaleCache = nil
local kioskMonBuf = nil
local kioskMonNameCache = nil
local kioskMonScaleCache = nil
local kioskNotice = nil
local kioskNoticeErr = false
local kioskNoticeUntil = 0

local logLines = {}
local logBuffer = {}
local LOG_MAX = 60

--==============================================================================
-- Logging & Helpers
--==============================================================================

local function padRight(s, len)
    s = tostring(s or "")
    if #s >= len then return s:sub(1, len) end
    return s .. string.rep(" ", len - #s)
end

local function shortPeriph(name)
    if type(name) ~= "string" or name == "" then return "(Secilmedi)" end
    return name:gsub("^farmersdelight:", "fd:"):gsub("^minecraft:", "mc:"):gsub("^create:", "cr:"):gsub("^ae2:", "ae2:"):gsub("^extendedae:", "eae:")
end

local function flushLogs()
    if #logBuffer == 0 or not (fs and fs.open) then return end
    if fs.exists and fs.makeDir and not fs.exists("logs") then pcall(fs.makeDir, "logs") end
    local ok, f = pcall(fs.open, LOG_FILE, "a")
    if ok and f then
        for _, ln in ipairs(logBuffer) do pcall(f.writeLine, ln) end
        pcall(f.close)
    end
    logBuffer = {}
end

local function logActivity(msg, isErr)
    local stamp = (os.date and os.date("%H:%M:%S")) or "00:00:00"
    local line = string.format("[%s] %s%s", stamp, isErr and "HATA: " or "", tostring(msg))
    table.insert(logLines, line)
    if #logLines > LOG_MAX then table.remove(logLines, 1) end
    table.insert(logBuffer, line)
    if isErr then flushLogs() end
end

local function isDelegatedToManager()
    local mode = (kitchen and kitchen.cfg and kitchen.cfg.operationMode) or "auto"
    if mode == "kitchen_only" then return true end
    if mode == "standalone" then return false end
    return remoteManagerId ~= nil
end

local function syncRestaurantHosting()
    if not (rednetOpen and rednet) then return end
    pcall(rednet.host, KitchenIPC.PROTOCOL, KitchenIPC.HOST_KITCHEN)
    local delegated = isDelegatedToManager()
    if delegated and hostingRestaurant then
        pcall(rednet.unhost, RESTAURANT_PROTOCOL)
        hostingRestaurant = false
        lastKioskSig = nil
        if type(remoteManagerId) == "number" then
            pcall(rednet.send, remoteManagerId, { type = "kitchen_unhosted" }, KitchenIPC.PROTOCOL)
        end
    elseif (not delegated) and (not hostingRestaurant) then
        local okHost = pcall(rednet.host, RESTAURANT_PROTOCOL, "restaurant.server")
        hostingRestaurant = (okHost == true)
        lastKioskSig = nil
    end
end

local function pushSnapshotToManager(targetId)
    if not (rednetOpen and rednet and kitchen) then return end
    local tid = targetId or remoteManagerId or (kitchen.cfg and kitchen.cfg.managerId)
    if type(tid) ~= "number" then return end
    pcall(rednet.send, tid, {
        type     = "menu_snapshot",
        snapshot = KitchenIPC.buildMenuSnapshot(kitchen),
    }, KitchenIPC.PROTOCOL)
end

local function openBestModem()
    if not (peripheral and rednet) then return false, nil end
    local opened = {}
    local primary = nil
    if peripheral.getNames then
        for _, name in ipairs(peripheral.getNames()) do
            if peripheral.hasType and peripheral.hasType(name, "modem") then
                pcall(rednet.open, name)
                table.insert(opened, name)
                local okW, isW = pcall(peripheral.call, name, "isWireless")
                if okW and isW then primary = name end
            end
        end
    end
    if #opened == 0 and peripheral.find then
        local m = peripheral.find("modem")
        if m and peripheral.getName then
            local mName = peripheral.getName(m)
            pcall(rednet.open, mName)
            table.insert(opened, mName)
        end
    end
    if #opened > 0 then
        rednetOpen = true
        pcall(rednet.host, KitchenIPC.PROTOCOL, KitchenIPC.HOST_KITCHEN)
        if not remoteManagerId and (kitchen and kitchen.cfg and kitchen.cfg.operationMode) ~= "standalone" then
            local foundMgr = rednet.lookup(KitchenIPC.PROTOCOL, KitchenIPC.HOST_MANAGER)
            if type(foundMgr) == "number" then
                remoteManagerId = foundMgr
            end
        end
        syncRestaurantHosting()
        return true, primary or table.concat(opened, ",")
    end
    return false, nil
end

local function generateOrderId()
    local ep = (os.epoch and os.epoch("utc") or 0) % 10000
    local id = string.format("ORD-%03d-%04d", nextOrderSeq, ep)
    nextOrderSeq = nextOrderSeq + 1
    return id
end

--==============================================================================
-- Bank Integration & Alerts
--==============================================================================

local function chargeCustomer(order)
    if not rednetOpen then return false, "Rednet kapali." end
    if not bankServerId then
        bankServerId = rednet.lookup(BANK_PROTOCOL, "bank.server")
    end
    if not bankServerId then
        return false, "Banka sunucusuna ulasilamiyor."
    end
    rednet.send(bankServerId, {
        type             = "restaurant_charge",
        customer         = order.customer,
        restaurant_owner = kitchen.cfg.ownerUsername or "admin",
        amount           = order.total,
        order_id         = order.id,
        session_token    = order.session_token,
    }, BANK_PROTOCOL)

    local _, resp = rednet.receive(BANK_PROTOCOL, 8)
    if resp and resp.success then
        return true, nil
    end
    return false, (resp and resp.reason) or "Banka yanit vermedi."
end

local function refundCustomer(order, reason)
    if not rednetOpen or not order.paid or (order.total or 0) <= 0 then return false end
    if not bankServerId then
        bankServerId = rednet.lookup(BANK_PROTOCOL, "bank.server")
    end
    if not bankServerId then
        logActivity("Iade basarisiz (Banka yok): " .. tostring(order.id), true)
        return false
    end
    rednet.send(bankServerId, {
        type             = "restaurant_refund",
        customer         = order.customer,
        restaurant_owner = kitchen.cfg.ownerUsername or "admin",
        amount           = order.total,
        order_id         = order.id,
        reason           = reason or "Iptal",
    }, BANK_PROTOCOL)
    local _, resp = rednet.receive(BANK_PROTOCOL, 8)
    if resp and resp.success then
        order.paid = false
        logActivity(string.format("Iade yapildi ($%d -> %s)", order.total, order.customer))
        return true
    end
    return false
end

local function sendAlert(orderId, customer, msg)
    if not rednetOpen then return end
    pcall(rednet.broadcast, {
        type       = "restaurant_alert",
        restaurant = kitchen.cfg.restaurantName,
        order_id   = orderId,
        customer   = customer,
        message    = msg,
        timestamp  = os.epoch and os.epoch("utc") or 0,
    }, ALERT_PROTOCOL)
end

--==============================================================================
-- Order Callbacks & Protocol Handlers
--==============================================================================

local function notifyOrderDelivered(orderId)
    local recOrd = activeOrders[orderId]
    if not recOrd then return end
    recOrd.state = "DELIVERED"
    logActivity(string.format("Teslim edildi: %s (%s)", orderId, recOrd.customer))
    if rednetOpen and (recOrd.remoteManagerId or remoteManagerId) then
        local mgrId = recOrd.remoteManagerId or remoteManagerId
        pcall(rednet.send, mgrId, {
            type     = "order_delivered",
            order_id = orderId,
        }, KitchenIPC.PROTOCOL)
    end
    if rednetOpen and recOrd.client_id then
        pcall(rednet.send, recOrd.client_id, {
            type     = "order_status",
            order_id = orderId,
            status   = "delivered",
            message  = "Afiyet olsun! Siparisiniz Teslimat Ficisinda hazir!",
        }, RESTAURANT_PROTOCOL)
    end
end

local handlers = {}

function handlers.get_menu(senderId)
    local nowClk = os.clock and os.clock() or 0
    if not kitchen.availabilityKnown or (nowClk - (kitchen.availabilityAt or -999)) > 5 then
        pcall(kitchen.refreshAvailability, kitchen, false)
    end
    local menu = kitchen:getMenuItems({ onlyAvailable = true })
    if kitchen.cfg.freeMode then
        for _, entry in ipairs(menu) do
            if entry.type == "item" then entry.price = 0 end
        end
    end
    rednet.send(senderId, {
        type            = "menu_response",
        restaurant_name = kitchen.cfg.restaurantName or "Drunken Bites",
        menu            = menu,
        tables          = 0, -- 0 = Single Customer Pickup Barrel mode
        free_mode       = kitchen.cfg.freeMode == true,
    }, RESTAURANT_PROTOCOL)
end

local function formatOrderSummary(items)
    local parts = {}
    for _, line in ipairs(items or {}) do
        local rec = kitchen and kitchen.recipes and kitchen.recipes[line.id]
        local nm = (rec and rec.name) or tostring(line.id or "?")
        local q = math.max(1, math.floor(tonumber(line.qty) or 1))
        table.insert(parts, string.format("%dx %s", q, nm))
    end
    return table.concat(parts, ", ")
end

function handlers.place_order(senderId, message)
    if type(message.items) ~= "table" or #message.items == 0 then
        local reason = "Sepet bos."
        logActivity("Siparis red (#" .. tostring(senderId) .. "): " .. reason, true)
        rednet.send(senderId, { type = "order_rejected", reason = reason }, RESTAURANT_PROTOCOL)
        return
    end

    local total = 0
    for _, line in ipairs(message.items) do
        local rec = kitchen.recipes[line.id]
        if not rec or not rec.onMenu then
            local reason = "Menude yok: " .. tostring(line.id)
            logActivity("Siparis red (#" .. tostring(senderId) .. "): " .. reason, true)
            rednet.send(senderId, { type = "order_rejected", reason = reason }, RESTAURANT_PROTOCOL)
            return
        end
        if kitchen.cfg.hideUnavailable ~= false and not kitchen:isRecipeAvailable(line.id) then
            local reason = "Su an hazirlanamiyor: " .. tostring(rec.name)
            logActivity("Siparis red (#" .. tostring(senderId) .. "): " .. reason, true)
            rednet.send(senderId, { type = "order_rejected", reason = reason }, RESTAURANT_PROTOCOL)
            return
        end
        local qty = math.max(1, math.floor(tonumber(line.qty) or 1))
        if not kitchen.cfg.freeMode then
            total = total + (rec.price * qty)
        end
    end

    local customer = tostring(message.user or "Misafir")
    if total > 0 and (not message.user or not message.session_token) then
        local reason = "Banka odemesi icin oturum gerekli."
        logActivity("Siparis red (#" .. tostring(senderId) .. "): " .. reason, true)
        rednet.send(senderId, { type = "order_rejected", reason = reason }, RESTAURANT_PROTOCOL)
        return
    end

    local orderId = generateOrderId()
    local ordRecord = {
        id            = orderId,
        customer      = customer,
        session_token = message.session_token,
        client_id     = senderId,
        items         = message.items,
        summary       = formatOrderSummary(message.items),
        total         = total,
        paid          = false,
        state         = "PENDING",
        createdAt     = os.epoch and os.epoch("utc") or 0,
    }

    if total > 0 then
        rednet.send(senderId, {
            type     = "order_status",
            order_id = orderId,
            status   = "processing_payment",
            total    = total,
        }, RESTAURANT_PROTOCOL)

        local payOk, payErr = chargeCustomer(ordRecord)
        if not payOk then
            logActivity(string.format("Odeme reddedildi (%s): %s", customer, tostring(payErr)), true)
            rednet.send(senderId, {
                type     = "order_rejected",
                order_id = orderId,
                reason   = payErr or "Odeme basarisiz.",
            }, RESTAURANT_PROTOCOL)
            return
        end
        ordRecord.paid = true
    end

    local okEnq, enqRes = kitchen:enqueueCustomerOrder({
        id       = orderId,
        customer = customer,
        items    = message.items,
    })

    if not okEnq then
        local reason = tostring(enqRes or "Mutfak hatasi")
        logActivity(string.format("Siparis iptal (%s): %s", orderId, reason), true)
        if ordRecord.paid then
            refundCustomer(ordRecord, reason)
        end
        sendAlert(orderId, customer, reason)
        rednet.send(senderId, {
            type     = "order_rejected",
            order_id = orderId,
            reason   = reason,
        }, RESTAURANT_PROTOCOL)
        return
    end

    ordRecord.state = enqRes.state or "COOKING"
    activeOrders[orderId] = ordRecord
    table.insert(orderHistory, 1, orderId)
    while #orderHistory > 12 do table.remove(orderHistory) end

    logActivity(string.format("Siparis alindi: %s (%s, $%d)", orderId, customer, total))
    rednet.send(senderId, {
        type     = "order_accepted",
        order_id = orderId,
        total    = total,
        status   = "paid",
    }, RESTAURANT_PROTOCOL)

    if ordRecord.state == "DELIVERED" then
        notifyOrderDelivered(orderId)
    end
end

function handlers.ping(senderId)
    rednet.send(senderId, { type = "pong", server_name = kitchen.cfg.restaurantName }, RESTAURANT_PROTOCOL)
end

--==============================================================================
-- Kitchen <-> Restaurant Manager IPC Handlers
--==============================================================================

local ipcHandlers = {}

function ipcHandlers.manager_hello(senderId)
    local prev = remoteManagerId
    remoteManagerId = senderId
    remoteManagerLastSeen = os.clock and os.clock() or 0
    if kitchen and kitchen.cfg and kitchen.cfg.managerId ~= senderId then
        kitchen.cfg.managerId = senderId
        kitchen:saveConfig()
    end
    syncRestaurantHosting()
    if prev ~= senderId then
        logActivity("Restaurant Manager baglandi (#" .. tostring(senderId) .. ")")
    end
    pushSnapshotToManager(senderId)
end

function ipcHandlers.request_snapshot(senderId)
    remoteManagerLastSeen = os.clock and os.clock() or 0
    if not remoteManagerId then
        remoteManagerId = senderId
        syncRestaurantHosting()
    end
    pushSnapshotToManager(senderId)
end

function ipcHandlers.manager_ping(senderId)
    remoteManagerLastSeen = os.clock and os.clock() or 0
    rednet.send(senderId, { type = "kitchen_pong" }, KitchenIPC.PROTOCOL)
end

function ipcHandlers.update_menu_item(senderId, message)
    local rec = message.id and kitchen and kitchen.recipes and kitchen.recipes[message.id]
    if rec then
        if message.onMenu ~= nil then rec.onMenu = (message.onMenu == true) end
        if message.price ~= nil then rec.price = math.max(0, tonumber(message.price) or rec.price or 0) end
        kitchen:saveRecipes()
        logActivity(string.format("Menu guncellendi (#%s): %s", tostring(senderId), tostring(rec.name or rec.key)))
    end
    pushSnapshotToManager(senderId)
end

function ipcHandlers.dispatch_order(senderId, message)
    remoteManagerId = senderId
    remoteManagerLastSeen = os.clock and os.clock() or 0
    syncRestaurantHosting()

    local orderId = tostring(message.order_id or generateOrderId())
    local customer = tostring(message.customer or "Misafir")
    local items = message.items

    local okEnq, enqRes = kitchen:enqueueCustomerOrder({
        id       = orderId,
        customer = customer,
        items    = items,
    })

    if not okEnq then
        local reason = tostring(enqRes or "Mutfak hatasi")
        logActivity(string.format("IPC siparis red (%s): %s", orderId, reason), true)
        rednet.send(senderId, {
            type     = "order_ack",
            order_id = orderId,
            accepted = false,
            reason   = reason,
        }, KitchenIPC.PROTOCOL)
        return
    end

    local state = (type(enqRes) == "table" and enqRes.state) or "COOKING"
    activeOrders[orderId] = {
        id              = orderId,
        customer        = customer,
        remoteManagerId = senderId,
        items           = items,
        summary         = formatOrderSummary(items),
        total           = tonumber(message.total) or 0,
        paid            = message.paid == true,
        state           = state,
        createdAt       = os.epoch and os.epoch("utc") or 0,
    }
    table.insert(orderHistory, 1, orderId)
    while #orderHistory > 12 do table.remove(orderHistory) end

    logActivity(string.format("Siparis alindi [Mgr#%d]: %s (%s)", senderId, orderId, customer))
    rednet.send(senderId, {
        type     = "order_ack",
        order_id = orderId,
        accepted = true,
        state    = state,
    }, KitchenIPC.PROTOCOL)

    if state == "DELIVERED" then
        notifyOrderDelivered(orderId)
    end
end

--==============================================================================
-- External Dual Monitors (Kitchen KDS Monitor & Customer Kiosk Monitor)
--==============================================================================

local function getKitchenMonitorName()
    local name = kitchen.cfg.kitchenMonitor
    if type(name) == "string" and name ~= "" and peripheral.isPresent(name) then
        local scale = tonumber(kitchen.cfg.kitchenMonScale) or 1.0
        if name ~= kitchenMonNameCache or scale ~= kitchenMonScaleCache then
            kitchenMonNameCache = name
            kitchenMonScaleCache = scale
            kitchenMonBuf = nil
            pcall(peripheral.call, name, "setTextScale", scale)
        end
        return name
    end
    return nil
end

local function getCustomerMonitorName()
    if isDelegatedToManager() then
        return nil
    end
    local name = kitchen.cfg.customerMonitor
    if not (type(name) == "string" and name ~= "" and peripheral.isPresent(name)) then
        -- Single-monitor backwards compatibility: auto-pick only if neither monitor is explicitly assigned
        local kName = kitchen.cfg.kitchenMonitor
        if type(kName) == "string" and kName ~= "" and peripheral.isPresent(kName) then
            return nil
        end
        local disc = cachedDisc or kitchen:discoverPeripherals()
        name = disc.monitors[1]
    end
    if type(name) == "string" and name ~= "" and peripheral.isPresent(name) then
        local scale = tonumber(kitchen.cfg.customerMonScale) or 0.5
        if name ~= kioskMonNameCache or scale ~= kioskMonScaleCache then
            kioskMonNameCache = name
            kioskMonScaleCache = scale
            kioskMonBuf = nil
            pcall(peripheral.call, name, "setTextScale", scale)
        end
        return name
    end
    return nil
end

local function prepareMonitorTarget(mon, monName, mw, mh, isKitchen)
    if window and window.create then
        local buf = isKitchen and kitchenMonBuf or kioskMonBuf
        local bw, bh = buf and buf.getSize and buf.getSize()
        if not buf or bw ~= mw or bh ~= mh then
            buf = window.create(mon, 1, 1, mw, mh, false)
            if isKitchen then kitchenMonBuf = buf else kioskMonBuf = buf end
        end
        buf.setVisible(false)
        return buf, true
    end
    return mon, false
end

local function drawCustomerMonitor(force)
    local monName = getCustomerMonitorName()
    if not monName then return end
    local mon = peripheral.wrap(monName)
    if not mon then return end

    local mw, mh = mon.getSize()
    local items = {}
    for _, e in ipairs(kitchen:getMenuItems({ onlyAvailable = true })) do
        if e.type == "item" then table.insert(items, e) end
    end

    local nowClk = os.clock and os.clock() or 0
    local activeNotice = (kioskNotice and nowClk < kioskNoticeUntil) and ((kioskNoticeErr and "E:" or "OK:") .. kioskNotice) or ""

    local orderStates = {}
    for i = 1, math.min(5, #orderHistory) do
        local o = activeOrders[orderHistory[i]]
        if o then table.insert(orderStates, o.id .. ":" .. tostring(o.state)) end
    end
    local kioskSig = table.concat({
        monName, tostring(mw), tostring(mh), tostring(kioskPage),
        tostring(kitchen.cfg.freeMode), tostring(kitchen.cfg.restaurantName),
        tostring(kitchen.cfg.customerMonScale or 0.5),
        tostring(kitchen.cfg.hideUnavailable ~= false),
        tostring(kitchen.availabilityAt or 0),
        tostring(#items), table.concat(orderStates, ","), activeNotice
    }, "|")
    if not force and kioskSig == lastKioskSig then
        return
    end
    lastKioskSig = kioskSig

    local target, isBuf = prepareMonitorTarget(mon, monName, mw, mh, false)
    target.setBackgroundColor(colors.black)
    target.setTextColor(colors.white)
    target.clear()
    kioskHitMap = {}

    -- Row 1: Header with right-aligned badge
    local badge = kitchen.cfg.freeMode and "[UCRETSIZ]" or "[MENU]"
    target.setBackgroundColor(colors.blue)
    target.setTextColor(colors.white)
    target.setCursorPos(1, 1)
    target.write(string.rep(" ", mw))
    target.setCursorPos(2, 1)
    local hdrTitle = tostring(kitchen.cfg.restaurantName or "DRUNKEN BITES")
    target.write(hdrTitle:sub(1, math.max(8, mw - #badge - 3)))
    if mw > #badge + 2 then
        target.setCursorPos(mw - #badge, 1)
        target.write(badge)
    end

    -- Row 2: Subheader
    target.setBackgroundColor(colors.gray)
    target.setTextColor(colors.lightGray)
    target.setCursorPos(1, 2)
    local subHdr = kitchen.cfg.freeMode
        and " Dokunmatik Siparis -> Teslimat Ficisi"
        or " Drunken Bites Uygulamasindan Siparis Verin"
    target.write(padRight(subHdr, mw))

    local readyHeight = math.min(5, math.max(3, math.floor(mh * 0.28)))
    local listStart = 4
    local listEnd = mh - readyHeight - 2
    local perPage = math.max(1, listEnd - listStart + 1)
    local totalPages = math.max(1, math.ceil(#items / perPage))
    if kioskPage > totalPages then kioskPage = totalPages end
    if kioskPage < 1 then kioskPage = 1 end

    -- Row 3: Section Title & Page
    local pageStr = string.format("Sayfa %d/%d", kioskPage, totalPages)
    target.setBackgroundColor(colors.black)
    target.setTextColor(colors.yellow)
    target.setCursorPos(2, 3)
    target.write("MENU")
    if mw > #pageStr + 8 then
        target.setCursorPos(mw - #pageStr, 3)
        target.setTextColor(colors.lightGray)
        target.write(pageStr)
    end

    -- Menu Rows
    if #items == 0 then
        target.setBackgroundColor(colors.black)
        target.setTextColor(colors.lightGray)
        target.setCursorPos(2, listStart)
        target.write(padRight("(Su an menude hazir yemek yok)", mw - 2))
    else
        local startIdx = (kioskPage - 1) * perPage + 1
        for row = 0, perPage - 1 do
            local it = items[startIdx + row]
            local y = listStart + row
            if it and y <= listEnd then
                local rowBg = (row % 2 == 0) and colors.black or colors.gray
                target.setBackgroundColor(rowBg)
                target.setCursorPos(1, y)
                target.write(string.rep(" ", mw))

                if kitchen.cfg.freeMode then
                    local btn = "[SIPARIS]"
                    local maxName = math.max(8, mw - #btn - 4)
                    target.setCursorPos(2, y)
                    target.setTextColor(colors.white)
                    target.write(padRight(it.name, maxName))
                    target.setCursorPos(math.max(2, mw - #btn), y)
                    target.setBackgroundColor(colors.green)
                    target.setTextColor(colors.white)
                    target.write(btn)
                    table.insert(kioskHitMap, { y = y, action = "order", recipeKey = it.id, name = it.name })
                else
                    local priceTag = "$" .. tostring(it.price)
                    local maxName = math.max(8, mw - #priceTag - 4)
                    target.setCursorPos(2, y)
                    target.setTextColor(colors.white)
                    target.write(padRight(it.name, maxName))
                    target.setCursorPos(math.max(2, mw - #priceTag), y)
                    target.setTextColor(colors.yellow)
                    target.write(priceTag)
                end
            end
        end
    end

    -- Pagination Bar (dynamically positioned so nothing clips)
    local navY = listEnd + 1
    target.setBackgroundColor(colors.lightGray)
    target.setTextColor(colors.black)
    target.setCursorPos(1, navY)
    target.write(string.rep(" ", mw))
    local leftBtn = "[< ONCEKI]"
    local rightBtn = "[SONRAKI >]"
    target.setCursorPos(2, navY)
    target.write(leftBtn)
    if mw > #leftBtn + #rightBtn + 4 then
        target.setCursorPos(mw - #rightBtn, navY)
        target.write(rightBtn)
    end
    local midPage = string.format("%d/%d", kioskPage, totalPages)
    if mw > #leftBtn + #rightBtn + #midPage + 6 then
        target.setCursorPos(math.floor((mw - #midPage) / 2) + 1, navY)
        target.write(midPage)
    end
    table.insert(kioskHitMap, { y = navY, xMax = math.floor(mw / 2), action = "prev" })
    table.insert(kioskHitMap, { y = navY, xMin = math.floor(mw / 2) + 1, action = "next" })

    -- Feedback / Live Order Status Footer
    local boardY = navY + 1
    target.setBackgroundColor(colors.black)
    target.setCursorPos(1, boardY)
    target.write(string.rep(" ", mw))
    target.setCursorPos(2, boardY)
    if activeNotice ~= "" then
        target.setTextColor(kioskNoticeErr and colors.red or colors.lime)
        target.write(padRight(kioskNotice, mw - 2))
    else
        target.setTextColor(colors.cyan)
        target.write(padRight("CANLI SIPARIS DURUMU (Teslimat Ficisi):", mw - 2))
    end

    local rowY = boardY + 1
    local shownAny = false
    for _, oid in ipairs(orderHistory) do
        if rowY > mh then break end
        local o = activeOrders[oid]
        if o then
            shownAny = true
            target.setCursorPos(2, rowY)
            if o.state == "DELIVERED" then
                target.setTextColor(colors.lime)
                target.write(padRight(string.format("#%s %s -> HAZIR! (Ficidan Al)", o.id:sub(5, 7), o.customer), mw - 2))
            else
                target.setTextColor(colors.yellow)
                target.write(padRight(string.format("#%s %s -> HAZIRLANIYOR...", o.id:sub(5, 7), o.customer), mw - 2))
            end
            rowY = rowY + 1
        end
    end
    if not shownAny and rowY <= mh then
        target.setCursorPos(2, rowY)
        target.setTextColor(colors.lightGray)
        target.write(padRight("(Siparis vermek icin yukaridaki yemege dokunun)", mw - 2))
    end

    if isBuf then target.setVisible(true) end
end

local function getMenuStockSummary()
    local readyCnt, missingCnt = 0, 0
    local missingList = {}
    for _, rec in pairs(kitchen.recipes or {}) do
        if rec.onMenu then
            if kitchen:isRecipeAvailable(rec.key) then
                readyCnt = readyCnt + 1
            else
                local av = kitchen.availability and kitchen.availability[rec.key]
                if not (av and av.hopperExcluded) then
                    missingCnt = missingCnt + 1
                    local miss = (av and av.missing) or {}
                    table.insert(missingList, { name = rec.name or rec.key, missing = miss })
                end
            end
        end
    end
    table.sort(missingList, function(a, b) return a.name < b.name end)
    return readyCnt, missingCnt, missingList
end

local function drawKitchenMonitor(force, st)
    local monName = getKitchenMonitorName()
    if not monName then return end
    local mon = peripheral.wrap(monName)
    if not mon then return end

    st = st or kitchen:getKitchenStatus()
    local mw, mh = mon.getSize()

    local ordParts = {}
    for i = 1, math.min(6, #orderHistory) do
        local o = activeOrders[orderHistory[i]]
        if o then table.insert(ordParts, o.id .. ":" .. tostring(o.state)) end
    end
    local function stJobStr(jb)
        if not jb then return "-" end
        return tostring(jb.dest) .. ":" .. tostring(jb.recipe and jb.recipe.name or "")
    end

    local kdsSig = table.concat({
        monName, tostring(mw), tostring(mh),
        tostring(kitchen.paused), tostring(kitchen.cfg.freeMode), tostring(kitchen.cfg.restaurantName),
        tostring(kitchen.cfg.kitchenMonScale or 1.0),
        tostring(st.potOk), tostring(st.boardOk), tostring(st.smokerOk), tostring(st.turtleOk),
        stJobStr(kitchen.stationJobs.cooking_pot),
        stJobStr(kitchen.stationJobs.cutting_board),
        stJobStr(kitchen.stationJobs.smoking),
        stJobStr(kitchen.stationJobs.craft_turtle),
        tostring(st.meBridgeOk), tostring(st.ae2Ok),
        tostring(st.inputCount), tostring(st.customerCount), tostring(st.queuedTasks), tostring(st.pendingMeCount or 0),
        tostring(kitchen.totalCustomerDishes), tostring(kitchen.totalAutocraftDishes),
        tostring(kitchen.lastAction), tostring(kitchen.lastError),
        tostring(kitchen.availabilityAt or 0),
        tostring(#logLines), tostring(logLines[#logLines] or ""),
        table.concat(ordParts, ",")
    }, "|")

    if not force and kdsSig == lastKitchenMonSig then
        return
    end
    lastKitchenMonSig = kdsSig

    local target, isBuf = prepareMonitorTarget(mon, monName, mw, mh, true)
    target.setBackgroundColor(colors.black)
    target.setTextColor(colors.white)
    target.clear()

    -- Row 1: Header
    local badge = kitchen.paused and "[DURAKLAT]" or (kitchen.cfg.freeMode and "[BEDAVA]" or "[ACIK]")
    target.setBackgroundColor(colors.blue)
    target.setTextColor(colors.white)
    target.setCursorPos(1, 1)
    target.write(string.rep(" ", mw))
    target.setCursorPos(2, 1)
    local titleStr = "MUTFAK EKRANI - " .. (kitchen.cfg.restaurantName or "Drunken Bites")
    target.write(titleStr:sub(1, math.max(10, mw - #badge - 3)))
    if mw > #badge + 2 then
        target.setCursorPos(mw - #badge, 1)
        target.write(badge)
    end

    -- Row 2: Compact Summary Stats Bar
    target.setBackgroundColor(colors.gray)
    target.setTextColor(colors.white)
    target.setCursorPos(1, 2)
    local statLine = string.format(" Sip:%d | AE2:%d | Kyr:%d | ME:%s | AE2P:%s",
        kitchen.totalCustomerDishes, kitchen.totalAutocraftDishes, st.queuedTasks + (st.pendingMeCount or 0),
        st.meBridgeOk and "OK" or "YOK", st.ae2Ok and "OK" or "YOK")
    target.write(padRight(statLine, mw))

    local errRows = kitchen.lastError and 1 or 0
    local bodyBottom = mh - errRows

    local function writeKdsStation(x, maxW, y, label, okFlag, job)
        target.setBackgroundColor(colors.black)
        target.setCursorPos(x, y)
        target.setTextColor(colors.white)
        target.write(padRight(label, 7) .. ": ")
        local vw = math.max(5, maxW - 9)
        if not okFlag then
            target.setTextColor(colors.red)
            target.write(padRight("EKSIK", vw))
        elseif job then
            target.setTextColor(colors.yellow)
            local tag = (job.dest == "AE2") and "[AE2] " or "[SIP] "
            target.write(padRight(tag .. job.recipe.name, vw))
        else
            target.setTextColor(colors.lime)
            target.write(padRight("OK (Hazir)", vw))
        end
    end

    if mw >= 38 and bodyBottom >= 12 then
        -- 2-Column KDS Layout (Stations + Barrels + Logs on Left | Incoming Orders on Right)
        local midX = math.floor(mw * 0.46)
        local leftW = midX - 2
        local rx = midX + 2
        local rw = math.max(10, mw - rx)

        target.setBackgroundColor(colors.black)
        target.setCursorPos(2, 3); target.setTextColor(colors.yellow); target.write(padRight("ISTASYONLAR", leftW))
        writeKdsStation(2, leftW, 4, "Pot",    st.potOk,    kitchen.stationJobs.cooking_pot)
        writeKdsStation(2, leftW, 5, "Board",  st.boardOk,  kitchen.stationJobs.cutting_board)
        writeKdsStation(2, leftW, 6, "Smoker", st.smokerOk, kitchen.stationJobs.smoking)
        writeKdsStation(2, leftW, 7, "Turtle", st.turtleOk, kitchen.stationJobs.craft_turtle)

        target.setCursorPos(2, 8); target.setTextColor(colors.yellow); target.write(padRight("DEPOLAR", leftW))
        target.setCursorPos(2, 9); target.setTextColor(colors.white); target.write("Input  : ")
        target.setTextColor(st.inputOk and colors.lime or colors.red)
        target.write(padRight(st.inputOk and string.format("OK (%d)", st.inputCount) or "EKSIK", math.max(5, leftW - 9)))
        target.setCursorPos(2, 10); target.setTextColor(colors.white); target.write("Musteri: ")
        target.setTextColor(st.customerOk and colors.lime or colors.red)
        target.write(padRight(st.customerOk and string.format("OK (%d)", st.customerCount) or "EKSIK", math.max(5, leftW - 9)))

        if bodyBottom >= 13 then
            target.setCursorPos(2, 12); target.setTextColor(colors.cyan); target.write(padRight("SON KAYITLAR", leftW))
            local maxLogs = math.max(0, bodyBottom - 13 + 1)
            local startIdx = math.max(1, #logLines - maxLogs + 1)
            for i = 0, maxLogs - 1 do
                local ln = logLines[startIdx + i]
                if ln then
                    local shortLn = ln:gsub("^%[%d%d:%d%d:%d%d%]%s*", "")
                    target.setCursorPos(2, 13 + i)
                    target.setTextColor(shortLn:find("HATA:", 1, true) and colors.orange or colors.lightGray)
                    target.write(padRight(shortLn, leftW))
                end
            end
        end

        for ry = 3, bodyBottom do
            target.setCursorPos(midX, ry)
            target.setTextColor(colors.gray)
            target.write("|")
        end

        target.setCursorPos(rx, 3); target.setTextColor(colors.yellow); target.write(padRight("GELEN SIPARISLER", rw))
        local curY = 4
        if #orderHistory == 0 then
            target.setCursorPos(rx, curY)
            target.setTextColor(colors.lightGray)
            target.write(padRight("(Bekleyen siparis yok)", rw))
            curY = curY + 1
        else
            for _, oid in ipairs(orderHistory) do
                if curY > bodyBottom then break end
                local o = activeOrders[oid]
                if o then
                    local isDone = (o.state == "DELIVERED")
                    local tag = isDone and "[TESLIM]" or "[HAZIRL.]"
                    target.setCursorPos(rx, curY)
                    target.setTextColor(isDone and colors.lime or colors.yellow)
                    local head = string.format("#%s %s", o.id:sub(5, 7), tostring(o.customer):sub(1, math.max(6, rw - #tag - 6)))
                    target.write(padRight(head .. " " .. tag, rw))
                    curY = curY + 1
                    if curY <= bodyBottom and o.summary and o.summary ~= "" then
                        target.setCursorPos(rx, curY)
                        target.setTextColor(colors.white)
                        target.write(padRight("  " .. o.summary, rw))
                        curY = curY + 1
                    end
                end
            end
        end

        local missStart = curY + 1
        if (bodyBottom - missStart + 1) >= 2 and kitchen.availabilityKnown then
            local _, missingCnt, missingList = getMenuStockSummary()
            target.setCursorPos(rx, missStart)
            target.setTextColor(colors.orange)
            target.write(padRight(string.format("EKSIK MALZEMELI YEMEKLER (%d)", missingCnt), rw))
            local rowY = missStart + 1
            if missingCnt == 0 then
                if rowY <= bodyBottom then
                    target.setCursorPos(rx, rowY)
                    target.setTextColor(colors.lime)
                    target.write(padRight("(Tum menu hazir)", rw))
                end
            else
                for _, entry in ipairs(missingList) do
                    if rowY > bodyBottom then break end
                    local mStr = (#entry.missing > 0) and table.concat(entry.missing, ", ") or "stok yok"
                    target.setCursorPos(rx, rowY)
                    target.setTextColor(colors.lightGray)
                    target.write(padRight(entry.name .. ": " .. mStr, rw))
                    rowY = rowY + 1
                end
            end
        end
    else
        -- Compact single-column fallback for very narrow monitors
        target.setBackgroundColor(colors.black)
        target.setCursorPos(2, 3); target.setTextColor(colors.yellow); target.write("ISTASYONLAR")
        writeKdsStation(2, mw - 2, 4, "Pot",    st.potOk,    kitchen.stationJobs.cooking_pot)
        writeKdsStation(2, mw - 2, 5, "Board",  st.boardOk,  kitchen.stationJobs.cutting_board)
        writeKdsStation(2, mw - 2, 6, "Smoker", st.smokerOk, kitchen.stationJobs.smoking)

        local oStart = 8
        target.setCursorPos(2, oStart); target.setTextColor(colors.yellow); target.write("GELEN SIPARISLER")
        if #orderHistory == 0 then
            target.setCursorPos(2, oStart + 1); target.setTextColor(colors.lightGray); target.write("(Yok)")
        else
            local curY = oStart + 1
            for _, oid in ipairs(orderHistory) do
                if curY > bodyBottom then break end
                local o = activeOrders[oid]
                if o then
                    target.setCursorPos(2, curY)
                    target.setTextColor(o.state == "DELIVERED" and colors.lime or colors.yellow)
                    local tag = (o.state == "DELIVERED") and "[OK]" or "[..]"
                    target.write(padRight(string.format("#%s %s %s", o.id:sub(5, 7), tostring(o.summary or o.customer), tag), mw - 2))
                    curY = curY + 1
                end
            end
        end
    end

    if kitchen.lastError then
        target.setCursorPos(1, mh)
        target.setBackgroundColor(colors.red)
        target.setTextColor(colors.white)
        target.write(padRight(" >> HATA: " .. tostring(kitchen.lastError), mw))
    end

    if isBuf then target.setVisible(true) end
end

local function handleKioskTouch(side, tx, ty)
    local custMon = getCustomerMonitorName()
    if not custMon or side ~= custMon then return end
    for _, hit in ipairs(kioskHitMap) do
        if ty == hit.y then
            if hit.action == "prev" and (not hit.xMax or tx <= hit.xMax) then
                kioskPage = math.max(1, kioskPage - 1)
                return
            elseif hit.action == "next" and (not hit.xMin or tx >= hit.xMin) then
                kioskPage = kioskPage + 1
                return
            elseif hit.action == "order" and kitchen.cfg.freeMode then
                local oid = generateOrderId()
                local okE, resE = kitchen:enqueueCustomerOrder({
                    id       = oid,
                    customer = "Kiosk",
                    items    = { { id = hit.recipeKey, qty = 1 } }
                })
                local nowClk = os.clock and os.clock() or 0
                if okE then
                    activeOrders[oid] = {
                        id        = oid,
                        customer  = "Kiosk (" .. tostring(hit.name):sub(1, 10) .. ")",
                        summary   = "1x " .. tostring(hit.name),
                        total     = 0,
                        paid      = false,
                        state     = resE.state or "COOKING",
                        createdAt = os.epoch and os.epoch("utc") or 0
                    }
                    table.insert(orderHistory, 1, oid)
                    while #orderHistory > 12 do table.remove(orderHistory) end
                    kioskNotice = "Siparis alindi: " .. tostring(hit.name)
                    kioskNoticeErr = false
                    kioskNoticeUntil = nowClk + 6
                    logActivity("Kiosk siparisi: " .. tostring(hit.name))
                    if resE.state == "DELIVERED" then notifyOrderDelivered(oid) end
                else
                    kioskNotice = "Hata: " .. tostring(resE)
                    kioskNoticeErr = true
                    kioskNoticeUntil = nowClk + 6
                    logActivity("Kiosk hatasi: " .. tostring(resE), true)
                end
                return
            end
        end
    end
end

--==============================================================================
-- Settings & Menu Helpers for Admin TUI
--==============================================================================

local function getFilteredRecipes()
    local all = kitchen:getSortedRecipes()
    local copy = {}
    local needle = menuFilter:lower()
    for _, r in ipairs(all) do
        if needle == "" or r.name:lower():find(needle, 1, true) or r.category:lower():find(needle, 1, true) then
            table.insert(copy, r)
        end
    end
    table.sort(copy, function(a, b)
        if a.category ~= b.category then return a.category < b.category end
        return a.name < b.name
    end)
    return copy
end

local function cycleOption(currentVal, options, dir)
    local list = { "" }
    local seen = { [""] = true }
    for _, opt in ipairs(options or {}) do
        if type(opt) == "string" and opt ~= "" and not seen[opt] then
            seen[opt] = true
            table.insert(list, opt)
        end
    end
    local cur = tostring(currentVal or "")
    local curIdx = 1
    for i, v in ipairs(list) do
        if v == cur then curIdx = i; break end
    end
    local nextIdx = curIdx + (dir or 1)
    if nextIdx > #list then nextIdx = 1 end
    if nextIdx < 1 then nextIdx = #list end
    return list[nextIdx]
end

local function buildSettingsRows()
    cachedDisc = cachedDisc or kitchen:discoverPeripherals()
    local d = cachedDisc
    local st = kitchen.cfg.stations

    local allInvs = {}
    for _, lst in ipairs({ d.inventories, d.ae2Providers, d.depots }) do
        for _, n in ipairs(lst) do table.insert(allInvs, n) end
    end
    local exportOpts = { "up", "down", "north", "south", "east", "west" }
    for _, n in ipairs(allInvs) do table.insert(exportOpts, n) end

    return {
        { label = "Input Fici (AE2/Ara)", val = shortPeriph(kitchen.cfg.inputName),
          cycle = function(dir) kitchen.cfg.inputName = cycleOption(kitchen.cfg.inputName, allInvs, dir) end },
        { label = "Musteri Teslim Fici",  val = shortPeriph(kitchen.cfg.customerBarrel),
          cycle = function(dir) kitchen.cfg.customerBarrel = cycleOption(kitchen.cfg.customerBarrel, allInvs, dir) end },
        { label = "Kesme Toplayici Fici", val = (kitchen.cfg.collectorName and kitchen.cfg.collectorName ~= "") and shortPeriph(kitchen.cfg.collectorName) or "(Input ile Ayni)",
          cycle = function(dir)
              local v = cycleOption(kitchen.cfg.collectorName, allInvs, dir)
              kitchen.cfg.collectorName = (v ~= "") and v or nil
          end },
        { label = "AE2 Pattern Provider", val = shortPeriph(kitchen.cfg.ae2Name),
          cycle = function(dir)
              local opts = {}
              for _, x in ipairs(d.ae2Providers) do table.insert(opts, x) end
              for _, x in ipairs(d.inventories) do table.insert(opts, x) end
              kitchen.cfg.ae2Name = cycleOption(kitchen.cfg.ae2Name, opts, dir)
          end },
        { label = "ME Bridge",            val = shortPeriph(kitchen.cfg.meBridgeName),
          cycle = function(dir)
              local v = cycleOption(kitchen.cfg.meBridgeName, d.meBridges, dir)
              kitchen.cfg.meBridgeName = (v ~= "") and v or nil
          end },
        { label = "ME Export Hedef/Yon",  val = (kitchen.cfg.meExportTarget ~= "" and shortPeriph(kitchen.cfg.meExportTarget)) or "(Input Fici)",
          cycle = function(dir) kitchen.cfg.meExportTarget = cycleOption(kitchen.cfg.meExportTarget, exportOpts, dir) end },
        { label = "Cooking Pot UST",      val = shortPeriph(st.potTop),
          cycle = function(dir)
              local opts = {}
              for _, x in ipairs(d.cookingPots) do table.insert(opts, x) end
              for _, x in ipairs(d.inventories) do table.insert(opts, x) end
              local v = cycleOption(st.potTop, opts, dir)
              st.potTop = (v ~= "") and v or nil
          end },
        { label = "Cooking Pot YAN",      val = shortPeriph(st.potSide),
          cycle = function(dir)
              local v = cycleOption(st.potSide, d.cookingPots, dir)
              st.potSide = (v ~= "") and v or nil
          end },
        { label = "Cutting Board",        val = shortPeriph(st.cuttingBoard),
          cycle = function(dir)
              local v = cycleOption(st.cuttingBoard, d.cuttingBoards, dir)
              st.cuttingBoard = (v ~= "") and v or nil
          end },
        { label = "Bicak Deployer",       val = shortPeriph(st.knifeDeployer),
          cycle = function(dir)
              local v = cycleOption(st.knifeDeployer, d.deployers, dir)
              st.knifeDeployer = (v ~= "") and v or nil
          end },
        { label = "Kesme Redstone Relay", val = shortPeriph(st.cuttingRelay),
          cycle = function(dir)
              local opts = {}
              for _, x in ipairs(d.redstoneRelays or {}) do table.insert(opts, x) end
              for _, s in ipairs({ "top", "bottom", "front", "back", "left", "right" }) do table.insert(opts, s) end
              local v = cycleOption(st.cuttingRelay, opts, dir)
              st.cuttingRelay = (v ~= "") and v or nil
              kitchen:setCuttingRedstone(kitchen.stationJobs.cutting_board == nil, true)
          end },
        { label = "Kesme Redstone Yon",   val = (kitchen.cfg.cuttingRelayInvert == true) and "Ters (ON=Calis)" or "Normal (ON=Dur)",
          cycle = function()
              kitchen.cfg.cuttingRelayInvert = not (kitchen.cfg.cuttingRelayInvert == true)
              kitchen:setCuttingRedstone(kitchen.stationJobs.cutting_board == nil, true)
          end },
        { label = "Create Smoke Depot",   val = shortPeriph(st.smokeDepot),
          cycle = function(dir)
              local v = cycleOption(st.smokeDepot, d.depots, dir)
              st.smokeDepot = (v ~= "") and v or nil
          end },
        { label = "Vanilla Smoker UST",   val = shortPeriph(st.smokerTop),
          cycle = function(dir)
              local v = cycleOption(st.smokerTop, d.smokers, dir)
              st.smokerTop = (v ~= "") and v or nil
          end },
        { label = "Vanilla Smoker ALT",   val = shortPeriph(st.smokerBottom),
          cycle = function(dir)
              local v = cycleOption(st.smokerBottom, d.smokers, dir)
              st.smokerBottom = (v ~= "") and v or nil
          end },
        { label = "Crafty Turtle",        val = shortPeriph(st.craftTurtle),
          cycle = function(dir)
              local opts = {}
              for _, x in ipairs(d.turtles or {}) do table.insert(opts, x) end
              for _, x in ipairs(d.inventories or {}) do table.insert(opts, x) end
              local v = cycleOption(st.craftTurtle, opts, dir)
              st.craftTurtle = (v ~= "") and v or nil
          end },
        { label = "Mutfak Monitoru",      val = shortPeriph(kitchen.cfg.kitchenMonitor),
          cycle = function(dir)
              local v = cycleOption(kitchen.cfg.kitchenMonitor, d.monitors, dir)
              kitchen.cfg.kitchenMonitor = (v ~= "") and v or nil
              lastKitchenMonSig = nil; lastKioskSig = nil
          end },
        { label = "Musteri Monitoru",     val = shortPeriph(kitchen.cfg.customerMonitor),
          cycle = function(dir)
              local v = cycleOption(kitchen.cfg.customerMonitor, d.monitors, dir)
              kitchen.cfg.customerMonitor = (v ~= "") and v or nil
              lastKioskSig = nil; lastKitchenMonSig = nil
          end },
        { label = "Mutfak Font Boyutu",   val = tostring(kitchen.cfg.kitchenMonScale or 1.0) .. "x",
          cycle = function(dir)
              local scales = { "0.5", "1.0", "1.5", "2.0" }
              local cur = string.format("%.1f", tonumber(kitchen.cfg.kitchenMonScale) or 1.0)
              local idx = 2
              for i, sv in ipairs(scales) do if sv == cur then idx = i; break end end
              idx = ((idx - 1 + (dir or 1)) % #scales) + 1
              kitchen.cfg.kitchenMonScale = tonumber(scales[idx])
              lastKitchenMonSig = nil
          end },
        { label = "Musteri Font Boyutu",  val = tostring(kitchen.cfg.customerMonScale or 0.5) .. "x",
          cycle = function(dir)
              local scales = { "0.5", "1.0", "1.5" }
              local cur = string.format("%.1f", tonumber(kitchen.cfg.customerMonScale) or 0.5)
              local idx = 1
              for i, sv in ipairs(scales) do if sv == cur then idx = i; break end end
              idx = ((idx - 1 + (dir or 1)) % #scales) + 1
              kitchen.cfg.customerMonScale = tonumber(scales[idx])
              lastKioskSig = nil
          end },
        { label = "Ucretsiz Mod (Free)",  val = kitchen.cfg.freeMode and "ACIK (Bedava)" or "KAPALI (DB Bank)",
          cycle = function() kitchen.cfg.freeMode = not kitchen.cfg.freeMode end },
        { label = "Once ME Hazir Stok",   val = kitchen.cfg.useMeStockFirst and "EVET" or "HAYIR (Hep Pisir)",
          cycle = function() kitchen.cfg.useMeStockFirst = not kitchen.cfg.useMeStockFirst end },
        { label = "Eksik Yemekleri Gizle", val = (kitchen.cfg.hideUnavailable ~= false) and "EVET" or "HAYIR",
          cycle = function() kitchen.cfg.hideUnavailable = (kitchen.cfg.hideUnavailable == false); lastKioskSig = nil end },
        { label = "AE2 Oto-Craft",        val = (kitchen.cfg.useMeAutocraft ~= false) and "EVET" or "HAYIR",
          cycle = function() kitchen.cfg.useMeAutocraft = (kitchen.cfg.useMeAutocraft == false) end },
        { label = "Calisma Modu",         val = tostring(kitchen.cfg.operationMode or "auto"),
          cycle = function(dir)
              local modes = { "auto", "kitchen_only", "standalone" }
              local cur = kitchen.cfg.operationMode or "auto"
              local idx = 1
              for i, m in ipairs(modes) do if m == cur then idx = i; break end end
              idx = ((idx - 1 + (dir or 1)) % #modes) + 1
              kitchen.cfg.operationMode = modes[idx]
              syncRestaurantHosting()
          end },
        { label = "Restoran Adi",         val = tostring(kitchen.cfg.restaurantName or ""), editField = "restaurantName" },
        { label = "Banka Sahibi (Owner)", val = tostring(kitchen.cfg.ownerUsername or ""),  editField = "ownerUsername" },
    }
end

local function promptInlineText(promptLabel, curVal)
    local w, h = term.getSize()
    term.setBackgroundColor(colors.gray)
    term.setTextColor(colors.yellow)
    term.setCursorPos(1, h - 1)
    term.write(padRight(" " .. promptLabel .. ": ", w))
    term.setCursorPos(#promptLabel + 4, h - 1)
    term.setTextColor(colors.white)
    if term.setCursorBlink then term.setCursorBlink(true) end
    local ok, val = pcall(read, nil, nil, nil, tostring(curVal or ""))
    if term.setCursorBlink then term.setCursorBlink(false) end
    if ok and type(val) == "string" and val ~= "" then
        return val
    end
    return curVal
end

--==============================================================================
-- Terminal UI Renderer
--==============================================================================

local function drawHeader(w, rightBadge)
    term.setBackgroundColor(theme.headerBg)
    term.setTextColor(theme.headerTxt)
    term.setCursorPos(1, 1)
    term.write(string.rep(" ", w))
    local title = string.format("DRUNKEN BITES [%s]", kitchen.cfg.restaurantName or "Mutfak")
    term.setCursorPos(2, 1)
    term.write(title:sub(1, math.max(10, w - #rightBadge - 3)))
    if rightBadge and #rightBadge > 0 and w > #rightBadge + 2 then
        term.setCursorPos(w - #rightBadge, 1)
        term.write(rightBadge)
    end
end

local function drawMainView(w, h, st)
    st = st or kitchen:getKitchenStatus()
    local badge = kitchen.paused and "[DURAKLAT]" or (kitchen.cfg.freeMode and "[BEDAVA]" or "[ACIK]")
    drawHeader(w, badge)

    local midX = math.floor(w * 0.52)
    local leftW = midX - 2
    term.setBackgroundColor(theme.bg)

    -- Left Column: Hardware & Active Stations
    local function writeStationLine(y, label, okFlag, job)
        term.setCursorPos(2, y)
        term.setTextColor(theme.text)
        term.write(padRight(label, 7) .. ": ")
        local valW = math.max(6, leftW - 9)
        if not okFlag then
            term.setTextColor(theme.err)
            term.write(padRight("EKSIK", valW))
        elseif job then
            term.setTextColor(theme.accent)
            local tag = (job.dest == "AE2") and "[AE2] " or "[SIP] "
            term.write(padRight(tag .. job.recipe.name, valW))
        else
            term.setTextColor(theme.ok)
            term.write(padRight("OK (Hazir)", valW))
        end
    end

    term.setCursorPos(2, 2)
    term.setTextColor(theme.accent)
    term.write(padRight("ISTASYONLAR", leftW))

    writeStationLine(3, "Pot",    st.potOk,    kitchen.stationJobs.cooking_pot)
    writeStationLine(4, "Board",  st.boardOk,  kitchen.stationJobs.cutting_board)
    writeStationLine(5, "Smoker", st.smokerOk, kitchen.stationJobs.smoking)
    writeStationLine(6, "Turtle", st.turtleOk, kitchen.stationJobs.craft_turtle)

    term.setCursorPos(2, 7)
    term.setTextColor(theme.accent)
    term.write(padRight("BAGLANTILAR", leftW))

    term.setCursorPos(2, 8)
    term.setTextColor(theme.text); term.write("ME:")
    term.setTextColor(st.meBridgeOk and theme.ok or theme.warn); term.write(st.meBridgeOk and "OK " or "YOK")
    term.setTextColor(theme.text); term.write(" | AE2:")
    term.setTextColor(st.ae2Ok and theme.ok or theme.warn); term.write(st.ae2Ok and "OK" or "YOK")

    term.setCursorPos(2, 9)
    term.setTextColor(theme.text); term.write("Input  : ")
    term.setTextColor(st.inputOk and theme.ok or theme.err)
    term.write(st.inputOk and string.format("OK (%d)", st.inputCount) or "EKSIK!")

    term.setCursorPos(2, 10)
    term.setTextColor(theme.text); term.write("Musteri: ")
    term.setTextColor(st.customerOk and theme.ok or theme.err)
    term.write(st.customerOk and string.format("OK (%d)", st.customerCount) or "EKSIK!")

    term.setCursorPos(2, 12)
    term.setTextColor(theme.accent)
    term.write(padRight("URETIM & DURUM", leftW))

    term.setCursorPos(2, 13)
    term.setTextColor(theme.muted)
    term.write(padRight(string.format("Sip:%d | AE2:%d | Kyr:%d",
        kitchen.totalCustomerDishes, kitchen.totalAutocraftDishes, st.queuedTasks + (st.pendingMeCount or 0)), leftW))

    term.setCursorPos(2, 14)
    term.setTextColor(colors.cyan)
    term.write(padRight("Son: " .. tostring(kitchen.lastAction or "-"), leftW))

    local bodyBottom = h - 3
    if 15 <= bodyBottom then
        term.setCursorPos(2, 15)
        if not kitchen.availabilityKnown then
            term.setTextColor(theme.warn)
            term.write(padRight("Menu: stok bilinmiyor", leftW))
        else
            local readyCnt, missingCnt = getMenuStockSummary()
            term.setTextColor(missingCnt > 0 and theme.warn or theme.ok)
            term.write(padRight(string.format("Menu: %d hazir / %d eksik", readyCnt, missingCnt), leftW))
        end
    end
    if 16 <= bodyBottom then
        term.setCursorPos(2, 16)
        if isDelegatedToManager() then
            term.setTextColor(theme.ok)
            local mTxt = remoteManagerId and ("Mgr: #" .. tostring(remoteManagerId) .. " (2-PC)") or "Mgr: Bekleniyor (Kitchen)"
            term.write(padRight(mTxt, leftW))
        else
            term.setTextColor(theme.muted)
            term.write(padRight("Mod: Standalone (Tek PC)", leftW))
        end
    end

    -- Vertical Divider
    for ry = 2, bodyBottom do
        term.setCursorPos(midX, ry)
        term.setTextColor(colors.gray)
        term.write("|")
    end

    -- Right Column: Orders + Recent Logs
    local rx = midX + 2
    local rw = math.max(8, w - rx)
    term.setCursorPos(rx, 2)
    term.setTextColor(theme.accent)
    term.write(padRight("AKTIF SIPARISLER", rw))

    local shownOrders = 0
    for i = 1, math.min(4, #orderHistory) do
        local o = activeOrders[orderHistory[i]]
        if o then
            shownOrders = shownOrders + 1
            term.setCursorPos(rx, 2 + shownOrders)
            term.setTextColor(o.state == "DELIVERED" and theme.ok or theme.accent)
            local stLabel = (o.state == "DELIVERED") and "HAZIR" or "PIS"
            term.write(padRight(string.format("%s %s [%s]", o.id:sub(5, 7), o.customer:sub(1, 8), stLabel), rw))
        end
    end
    if shownOrders == 0 then
        term.setCursorPos(rx, 3)
        term.setTextColor(theme.muted)
        term.write(padRight("(Aktif siparis yok)", rw))
    end

    local logHdrY = 8
    term.setCursorPos(rx, logHdrY)
    term.setTextColor(theme.accent)
    term.write(padRight("SON KAYITLAR", rw))

    local logStart = logHdrY + 1
    local maxLogs = math.max(0, bodyBottom - logStart + 1)
    local startIdx = math.max(1, #logLines - maxLogs + 1)
    term.setTextColor(theme.muted)
    for i = 0, maxLogs - 1 do
        local ln = logLines[startIdx + i]
        if ln then
            term.setCursorPos(rx, logStart + i)
            term.write(padRight(ln:sub(11), rw))
        end
    end

    -- Status / Error Separator Line
    term.setCursorPos(1, h - 2)
    if kitchen.lastError then
        term.setTextColor(theme.err)
        term.write(padRight(" >> " .. tostring(kitchen.lastError), w))
    else
        term.setTextColor(colors.gray)
        term.write(string.rep("-", w))
    end

    -- Footer Controls
    term.setBackgroundColor(theme.barBg)
    term.setTextColor(theme.barTxt)
    term.setCursorPos(1, h - 1)
    term.write(padRight(" [P]:Duraklat [M]:Menu/Fiyat [S]:Donanim Ayari", w))
    term.setCursorPos(1, h)
    term.write(padRight(" [I]:Varsayilan Tarifler [X]:Temizle [Q]:Cikis", w))
    term.setBackgroundColor(theme.bg)
end

local function drawMenuEditor(w, h)
    local list = getFilteredRecipes()
    drawHeader(w, string.format("[%d Tarif]", #list))

    term.setBackgroundColor(colors.gray)
    term.setTextColor(colors.yellow)
    term.setCursorPos(1, 2)
    local fTxt = (menuFilter ~= "") and ("Filtre: '" .. menuFilter .. "' ([F] Degistir)") or "Tumu Gosteriliyor ([F] Ara)"
    term.write(padRight(" " .. fTxt, w))

    local vis = h - 5
    if #list == 0 then
        menuSel = 1; menuScroll = 0
    else
        if menuSel > #list then menuSel = #list end
        if menuSel < 1 then menuSel = 1 end
        if menuSel - menuScroll > vis then menuScroll = menuSel - vis end
        if menuSel - menuScroll < 1 then menuScroll = menuSel - 1 end
    end

    local stShort = { cooking_pot = "POT", cutting_board = "CUT", smoking = "SMK", craft_turtle = "CRT" }
    for i = 1, vis do
        local idx = menuScroll + i
        local y = 2 + i
        local r = list[idx]
        term.setCursorPos(1, y)
        if r then
            local isSel = (idx == menuSel)
            local av = kitchen.availability and kitchen.availability[r.key]
            local availMark, availCol
            if not kitchen.availabilityKnown or av == nil then
                availMark = "?"
                availCol = theme.muted
            elseif av.ok then
                availMark = "+"
                availCol = theme.ok
            else
                availMark = "!"
                availCol = theme.err
            end

            if isSel then
                term.setBackgroundColor(theme.selBg)
                term.setTextColor(theme.selTxt)
            else
                term.setBackgroundColor(theme.bg)
                term.setTextColor(r.onMenu and theme.text or theme.muted)
            end
            term.write(string.rep(" ", w))
            local mark = r.onMenu and "[X]" or "[ ]"
            local stTag = stShort[r.station] or "???"
            local priceStr = string.format("$%d", r.price)
            local nameLen = math.max(8, w - 20)

            term.setCursorPos(2, y)
            term.write(mark .. " ")
            term.setTextColor(isSel and theme.selTxt or availCol)
            term.write(availMark)
            term.setTextColor(isSel and theme.selTxt or (r.onMenu and theme.text or theme.muted))
            term.write(string.format(" [%s] %s %5s", stTag, padRight(r.name, nameLen), priceStr))
        else
            term.setBackgroundColor(theme.bg)
            term.write(string.rep(" ", w))
        end
    end

    -- Selected Recipe Stock/Missing Status Line (Row h - 2)
    term.setCursorPos(1, h - 2)
    term.setBackgroundColor(colors.gray)
    local selRec = list[menuSel]
    if selRec and kitchen.availabilityKnown then
        local av = kitchen.availability and kitchen.availability[selRec.key]
        if av and not av.ok then
            local mStr = (av.missing and #av.missing > 0) and table.concat(av.missing, ", ") or "Malzeme eksik"
            term.setTextColor(colors.orange)
            term.write(padRight(" Eksik: " .. mStr, w))
        elseif av and av.fromStock then
            term.setTextColor(colors.lime)
            term.write(padRight(" Hazir (ME'de hazir stok)", w))
        elseif av and av.viaMeCraft then
            term.setTextColor(colors.lime)
            term.write(padRight(" Hazir (AE2 Oto-Craft)", w))
        elseif av and av.viaCraft then
            term.setTextColor(colors.lime)
            term.write(padRight(" Hazir (Essence/Alt Tarif)", w))
        else
            term.setTextColor(colors.lime)
            term.write(padRight(" Hazir (ME stok yeterli)", w))
        end
    else
        term.setTextColor(colors.lightGray)
        term.write(padRight(selRec and " Stok durumu bilinmiyor ([R] ile tara)" or "", w))
    end

    term.setBackgroundColor(theme.barBg)
    term.setTextColor(theme.barTxt)
    term.setCursorPos(1, h - 1)
    term.write(padRight(" [Space]:Ac/Kapa [+/-]:Fiyat [F]:Ara [R]:Stok", w))
    term.setCursorPos(1, h)
    term.write(padRight(" [Tab/B]:Kaydet ve Ana Ekrana Don", w))
    term.setBackgroundColor(theme.bg)
end

local function drawSettingsView(w, h)
    local rows = buildSettingsRows()
    drawHeader(w, "[AYARLAR]")

    local vis = h - 3
    if settingsSel > #rows then settingsSel = #rows end
    if settingsSel < 1 then settingsSel = 1 end
    if settingsSel - settingsScroll > vis then settingsScroll = settingsSel - vis end
    if settingsSel - settingsScroll < 1 then settingsScroll = settingsSel - 1 end

    for i = 1, vis do
        local idx = settingsScroll + i
        local y = 1 + i
        local r = rows[idx]
        term.setCursorPos(1, y)
        if r then
            if idx == settingsSel then
                term.setBackgroundColor(theme.selBg)
                term.setTextColor(theme.selTxt)
            else
                term.setBackgroundColor(theme.bg)
                term.setTextColor(theme.text)
            end
            local lblW = math.min(22, math.floor(w * 0.44))
            local valW = math.max(8, w - lblW - 5)
            term.write(padRight(string.format(" %s : %s", padRight(r.label, lblW), tostring(r.val):sub(1, valW)), w))
        else
            term.setBackgroundColor(theme.bg)
            term.write(string.rep(" ", w))
        end
    end

    term.setBackgroundColor(theme.barBg)
    term.setTextColor(theme.barTxt)
    term.setCursorPos(1, h - 1)
    term.write(padRight(" [Sol/Sag/Enter]:Degistir  [R]:Donanim Yeniden Tara", w))
    term.setCursorPos(1, h)
    term.write(padRight(" [Tab/B]:Kaydet ve Don", w))
    term.setBackgroundColor(theme.bg)
end

local function jobSig(job)
    if not job then return "-" end
    return tostring(job.dest) .. ":" .. tostring(job.recipe and job.recipe.name or "?")
end

local function buildRenderSignature(st, w, h)
    local topOrd = orderHistory[1] and activeOrders[orderHistory[1]]
    local topOrdSig = topOrd and (topOrd.id .. ":" .. tostring(topOrd.state)) or "-"
    local base = {
        w, h, viewMode,
        tostring(kitchen.paused), tostring(kitchen.cfg.freeMode), tostring(kitchen.cfg.restaurantName),
        tostring(st.potOk), tostring(st.boardOk), tostring(st.smokerOk), tostring(st.turtleOk),
        tostring(st.meBridgeOk), tostring(st.ae2Ok),
        tostring(st.inputOk), tostring(st.inputCount),
        tostring(st.customerOk), tostring(st.customerCount),
        tostring(st.queuedTasks), tostring(st.pendingMeCount or 0),
        jobSig(kitchen.stationJobs.cooking_pot),
        jobSig(kitchen.stationJobs.cutting_board),
        jobSig(kitchen.stationJobs.smoking),
        jobSig(kitchen.stationJobs.craft_turtle),
        tostring(kitchen.totalCustomerDishes), tostring(kitchen.totalAutocraftDishes),
        tostring(kitchen.lastAction), tostring(kitchen.lastError),
        tostring(kitchen.availabilityAt or 0),
        tostring(#logLines), tostring(logLines[#logLines] or ""),
        tostring(#orderHistory), topOrdSig
    }
    if viewMode == "MENU" then
        table.insert(base, tostring(menuSel))
        table.insert(base, tostring(menuScroll))
        table.insert(base, tostring(menuFilter))
    elseif viewMode == "SETTINGS" then
        table.insert(base, tostring(settingsSel))
        table.insert(base, tostring(settingsScroll))
    end
    return table.concat(base, "|")
end

local function renderAll(force)
    local w, h = term.getSize()
    local st = kitchen:getKitchenStatus()
    local sig = buildRenderSignature(st, w, h)

    if force or sig ~= lastScreenSig then
        lastScreenSig = sig
        local useBuf = (window and window.create and term.current)
        if useBuf then
            local bw, bh = screenBuf and screenBuf.getSize and screenBuf.getSize()
            if not screenBuf or bw ~= w or bh ~= h then
                screenBuf = window.create(term.current(), 1, 1, w, h, false)
            end
            screenBuf.setVisible(false)
            local prev = term.redirect(screenBuf)
            term.setBackgroundColor(theme.bg)
            term.clear()
            if viewMode == "MENU" then
                drawMenuEditor(w, h)
            elseif viewMode == "SETTINGS" then
                drawSettingsView(w, h)
            else
                drawMainView(w, h, st)
            end
            term.redirect(prev)
            screenBuf.setVisible(true)
        else
            term.setBackgroundColor(theme.bg)
            term.clear()
            if viewMode == "MENU" then
                drawMenuEditor(w, h)
            elseif viewMode == "SETTINGS" then
                drawSettingsView(w, h)
            else
                drawMainView(w, h, st)
            end
        end
    end

    drawCustomerMonitor(force)
    drawKitchenMonitor(force, st)
end

--==============================================================================
-- Keyboard Input Handling
--==============================================================================

local function handleKey(key)
    if viewMode == "MAIN" then
        if key == keys.p then
            kitchen.paused = not kitchen.paused
            logActivity(kitchen.paused and "Mutfak duraklatildi." or "Mutfak devam ediyor.")
        elseif key == keys.m then
            viewMode = "MENU"
        elseif key == keys.s then
            cachedDisc = kitchen:discoverPeripherals()
            viewMode = "SETTINGS"
        elseif key == keys.i then
            local imp, err = kitchen:importDefaultRecipes({ overwrite = false })
            if err then
                logActivity(err, true)
            else
                logActivity(tostring(imp) .. " yeni tarif ice aktarildi.")
                pushSnapshotToManager()
            end
        elseif key == keys.x then
            kitchen.lastError = nil
            kitchen.stationJobs = {}
            kitchen:setCuttingRedstone(true, true)
            logActivity("Aktif istasyon kilitleri sifirlandi.")
        elseif key == keys.q then
            return "QUIT"
        end

    elseif viewMode == "MENU" then
        local list = getFilteredRecipes()
        if key == keys.up then
            menuSel = math.max(1, menuSel - 1)
        elseif key == keys.down then
            menuSel = math.min(math.max(1, #list), menuSel + 1)
        elseif key == keys.space or key == keys.enter then
            local r = list[menuSel]
            if r then
                r.onMenu = not r.onMenu
                kitchen:saveRecipes()
            end
        elseif key == keys.equal or key == keys.numPadAdd or key == keys.right then
            local r = list[menuSel]
            if r then
                r.price = r.price + 5
                kitchen:saveRecipes()
            end
        elseif key == keys.minus or key == keys.numPadSubtract or key == keys.left then
            local r = list[menuSel]
            if r then
                r.price = math.max(0, r.price - 5)
                kitchen:saveRecipes()
            end
        elseif key == keys.f then
            menuFilter = promptInlineText("Tarif Ara (Bos=Tumu)", menuFilter) or ""
            menuSel = 1; menuScroll = 0
        elseif key == keys.r then
            pcall(kitchen.refreshAvailability, kitchen, true)
            pushSnapshotToManager()
            logActivity("Stok yeniden kontrol edildi")
        elseif key == keys.tab or key == keys.b or key == keys.backspace then
            kitchen:saveRecipes()
            pushSnapshotToManager()
            viewMode = "MAIN"
        end

    elseif viewMode == "SETTINGS" then
        local rows = buildSettingsRows()
        if key == keys.up then
            settingsSel = math.max(1, settingsSel - 1)
        elseif key == keys.down then
            settingsSel = math.min(#rows, settingsSel + 1)
        elseif key == keys.right or key == keys.left or key == keys.enter or key == keys.space then
            local row = rows[settingsSel]
            if row then
                if row.editField and (key == keys.enter or key == keys.space) then
                    kitchen.cfg[row.editField] = promptInlineText(row.label, kitchen.cfg[row.editField])
                elseif row.cycle then
                    row.cycle(key == keys.left and -1 or 1)
                end
                kitchen:saveConfig()
            end
        elseif key == keys.r then
            cachedDisc = kitchen:discoverPeripherals()
            logActivity(" Cevre birimleri yeniden tarandi.")
        elseif key == keys.tab or key == keys.b then
            kitchen:saveConfig()
            viewMode = "MAIN"
        end
    end
    return nil
end

--==============================================================================
-- Main Event Loop
--==============================================================================

local function main()
    kitchen = KitchenCore.new({
        onOrderDelivered = function(ord)
            notifyOrderDelivered(ord.id)
        end
    })

    local okModem, modemName = openBestModem()
    if okModem then
        logActivity("Modem acildi (" .. tostring(modemName) .. ") -> " .. RESTAURANT_PROTOCOL .. " / " .. KitchenIPC.PROTOCOL)
        bankServerId = rednet.lookup(BANK_PROTOCOL, "bank.server")
        if bankServerId then
            logActivity("DB Bank bulundu (#" .. tostring(bankServerId) .. ")")
        end
        local foundMgr = rednet.lookup(KitchenIPC.PROTOCOL, KitchenIPC.HOST_MANAGER)
        if type(foundMgr) == "number" then
            remoteManagerId = foundMgr
            syncRestaurantHosting()
            logActivity("Restaurant Manager bulundu (#" .. tostring(foundMgr) .. ")")
        end
        pcall(rednet.broadcast, {
            type   = "kitchen_hello",
            nodeId = kitchen.cfg.nodeId,
            name   = kitchen.cfg.restaurantName,
        }, KitchenIPC.PROTOCOL)
    else
        logActivity("Modem yok: Sadece AE2 Autocraft / Yerel Kiosk modu.", true)
    end

    local newImp = kitchen:importDefaultRecipes({ overwrite = false })
    if newImp and newImp > 0 then
        logActivity(string.format("%d yeni varsayilan tarif eklendi.", newImp))
    end

    local recipeCnt = #kitchen:getSortedRecipes()
    logActivity(string.format("Mutfak hazir (%d tarif yuklu).", recipeCnt))

    local lastReadyCnt, lastMissingCnt = nil, nil
    local okInitAvail, r0, m0 = pcall(kitchen.refreshAvailability, kitchen, true)
    if okInitAvail and kitchen.availabilityKnown then
        lastReadyCnt, lastMissingCnt = r0, m0
        logActivity(string.format("Menu stok: %d hazir / %d eksik", r0 or 0, m0 or 0))
    end

    renderAll(true)
    local pollInterval = tonumber(kitchen.cfg.pollRate) or 0.25
    local pollTimer = os.startTimer(pollInterval)
    local tickCounter = 0

    local function rearmPollTimer(delay)
        if pollTimer and os.cancelTimer then pcall(os.cancelTimer, pollTimer) end
        pollTimer = os.startTimer(delay or pollInterval)
    end

    local lastLoggedKitchenErr = nil

    local function runKitchenStep()
        local okStep, stepRes = pcall(kitchen.step, kitchen)
        if not okStep then
            kitchen.lastError = tostring(stepRes)
            logActivity("Step hatasi: " .. tostring(stepRes), true)
        elseif type(stepRes) == "table" and stepRes.finished and #stepRes.finished > 0 then
            for _, fin in ipairs(stepRes.finished) do
                logActivity(string.format("[%s] %s -> %s", fin.dest, fin.recipe, fin.station))
            end
        end
        if kitchen.lastError and kitchen.lastError ~= lastLoggedKitchenErr then
            lastLoggedKitchenErr = kitchen.lastError
            logActivity(kitchen.lastError, true)
        elseif not kitchen.lastError then
            lastLoggedKitchenErr = nil
        end
    end

    local inbox = {}
    local wakeQueued = false

    local function enqueueInbox(ev, p1, p2, p3)
        table.insert(inbox, { ev = ev, p1 = p1, p2 = p2, p3 = p3 })
        if not wakeQueued and os and os.queueEvent then
            wakeQueued = true
            os.queueEvent("kitchen_inbox")
        end
    end

    local function handleQueuedEvent(ev, p1, p2, p3)
        if ev == "rednet_message" then
            local senderId, message, proto = p1, p2, p3
            if proto == RESTAURANT_PROTOCOL and type(message) == "table" and type(message.type) == "string" then
                local fn = handlers[message.type]
                if fn then
                    local okH, errH = pcall(fn, senderId, message)
                    if not okH then
                        logActivity("Istek hatasi (" .. tostring(message.type) .. "): " .. tostring(errH), true)
                    end
                    -- Yielding ME Bridge calls inside handlers can consume the pending pollTimer: dispatch immediately & re-arm!
                    runKitchenStep()
                    flushLogs()
                    renderAll(true)
                    rearmPollTimer(pollInterval)
                end
            elseif proto == KitchenIPC.PROTOCOL and type(message) == "table" and type(message.type) == "string" then
                local fnIpc = ipcHandlers[message.type]
                if fnIpc then
                    local okIpc, errIpc = pcall(fnIpc, senderId, message)
                    if not okIpc then
                        logActivity("IPC hatasi (" .. tostring(message.type) .. "): " .. tostring(errIpc), true)
                    end
                    runKitchenStep()
                    flushLogs()
                    renderAll(true)
                    rearmPollTimer(pollInterval)
                end
            elseif proto == KitchenCore.CHEF_PROTOCOL and type(message) == "table" then
                local prevId = kitchen.cfg.chefTurtleId
                local okChef, evChef = kitchen:handleChefMessage(senderId, message)
                if okChef then
                    if evChef == "paired" and kitchen.cfg.chefTurtleId ~= prevId then
                        kitchen:saveConfig()
                        logActivity("Crafty Turtle eslesti (#" .. tostring(senderId) .. ")")
                    end
                    runKitchenStep()
                    flushLogs()
                    renderAll(true)
                    rearmPollTimer(pollInterval)
                end
            end

        elseif ev == "key" then
            local res = handleKey(p1)
            if res == "QUIT" then
                kitchen:setCuttingRedstone(true, true)
                flushLogs()
                if rednetOpen then
                    pcall(rednet.unhost, RESTAURANT_PROTOCOL)
                    pcall(rednet.unhost, KitchenIPC.PROTOCOL)
                end
                term.setBackgroundColor(colors.black)
                term.setTextColor(colors.white)
                term.clear()
                term.setCursorPos(1, 1)
                print("Drunken Bites Mutfak Sunucusu kapatildi.")
                return "QUIT"
            end
            renderAll(true)
            rearmPollTimer(pollInterval)

        elseif ev == "monitor_touch" then
            handleKioskTouch(p1, p2, p3)
            runKitchenStep()
            flushLogs()
            renderAll(true)
            rearmPollTimer(pollInterval)

        elseif ev == "peripheral" or ev == "peripheral_detach" then
            cachedDisc = kitchen:discoverPeripherals()
            lastKitchenMonSig = nil
            lastKioskSig = nil
            if not rednetOpen then openBestModem() end
            renderAll(true)
            rearmPollTimer(pollInterval)
        end
        return nil
    end

    local function drainInbox()
        wakeQueued = false
        while #inbox > 0 do
            local item = table.remove(inbox, 1)
            if handleQueuedEvent(item.ev, item.p1, item.p2, item.p3) == "QUIT" then
                return "QUIT"
            end
        end
        return nil
    end

    local function inboxLoop()
        while true do
            local ev, p1, p2, p3 = os.pullEvent()
            if ev == "rednet_message" then
                if (p3 == RESTAURANT_PROTOCOL or p3 == KitchenCore.CHEF_PROTOCOL or p3 == KitchenIPC.PROTOCOL) and type(p2) == "table" then
                    enqueueInbox(ev, p1, p2, p3)
                end
            elseif ev == "key" or ev == "monitor_touch" or ev == "peripheral" or ev == "peripheral_detach" then
                enqueueInbox(ev, p1, p2, p3)
            end
        end
    end

    local function onPollTick()
        runKitchenStep()
        if drainInbox() == "QUIT" then return "QUIT" end

        tickCounter = tickCounter + 1
        if (tickCounter % 40 == 1) then
            local okA, r, m = pcall(kitchen.refreshAvailability, kitchen, false)
            if drainInbox() == "QUIT" then return "QUIT" end
            if okA and kitchen.availabilityKnown and (r ~= lastReadyCnt or m ~= lastMissingCnt) then
                lastReadyCnt, lastMissingCnt = r, m
                logActivity(string.format("Menu stok: %d hazir / %d eksik", r or 0, m or 0))
                pushSnapshotToManager()
            end
        end
        if tickCounter % 60 == 0 then
            pushSnapshotToManager()
        end
        if tickCounter % 20 == 0 then
            flushLogs()
            -- Clean up old delivered orders after 5 minutes
            local now = os.epoch and os.epoch("utc") or 0
            for oid, o in pairs(activeOrders) do
                if o.state == "DELIVERED" and (now - (o.createdAt or 0)) > 300000 then
                    activeOrders[oid] = nil
                end
            end
        end

        renderAll(false)
        rearmPollTimer(pollInterval)
        return nil
    end

    local function workerLoop()
        while true do
            if drainInbox() == "QUIT" then return end
            local ev, p1 = os.pullEvent()
            if ev == "kitchen_inbox" then
                if drainInbox() == "QUIT" then return end
            elseif ev == "timer" and p1 == pollTimer then
                if onPollTick() == "QUIT" then return end
            end
        end
    end

    if parallel and parallel.waitForAny then
        parallel.waitForAny(inboxLoop, workerLoop)
    else
        while true do
            local ev, p1, p2, p3 = os.pullEvent()
            if ev == "timer" and p1 == pollTimer then
                if onPollTick() == "QUIT" then return end
            else
                if handleQueuedEvent(ev, p1, p2, p3) == "QUIT" then return end
            end
        end
    end
end

while true do
    local ok, err = pcall(main)
    if ok then
        break
    end
    if fs and fs.open then
        local f = fs.open("restaurant_crash.log", "a")
        if f then
            f.writeLine(((os.date and os.date()) or "") .. " - FATAL: " .. tostring(err))
            f.close()
        end
    end
    printError("KRITIK HATA: " .. tostring(err))
    print("5 saniye icinde yeniden baslatiliyor...")
    sleep(5)
    if os.reboot then os.reboot() else break end
end
