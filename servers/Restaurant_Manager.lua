--[[
    Drunken OS - Restaurant Manager (Front-of-House POS, Rednet Gateway & Kiosk) (v2.0)
    by MuhendizBey

    Lightweight Front-of-House server decoupled from Kitchen/ME peripherals:
    - Hosts Drunken_Restaurant_v1 ("restaurant.server") for Pocket & Desktop clients
    - Manages DB_Bank payments & automatic refunds without stalling kitchen loops
    - Drives Customer Kiosk Monitor (paginated menu + touch ordering + live order board)
    - Communicates with Back-of-House Kitchen Controller via Drunken_Kitchen_IPC_v1
]]

local programDir = (shell and shell.getRunningProgram and fs.getDir(shell.getRunningProgram())) or ""
package.path = "/?.lua;/lib/?.lua;/lib/?/init.lua;"
    .. (programDir ~= "" and (fs.combine(programDir, "?.lua") .. ";" .. fs.combine(programDir, "lib/?.lua") .. ";") or "")
    .. package.path

local KitchenIPC = require("lib.kitchen_ipc")
local okTheme, sharedTheme = pcall(require, "lib.theme")

--==============================================================================
-- Constants & Config
--==============================================================================

local RESTAURANT_PROTOCOL = "Drunken_Restaurant_v1"
local BANK_PROTOCOL       = "DB_Bank"
local ALERT_PROTOCOL      = "Drunken_Restaurant_Alert"
local CONFIG_PATH         = "/etc/drunken_restaurant_mgr.cfg"
local LOG_FILE            = "logs/restaurant_manager.log"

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

local DEFAULT_CFG = {
    restaurantName     = "Drunken Bites Tavern",
    ownerUsername      = "admin",
    freeMode           = false,
    hideUnavailable    = true,
    customerMonitor    = nil,
    customerMonScale   = 0.5,
    kitchenId          = nil,
    pollRate           = 0.25,
    dispatchTimeout    = 10.0,
    _defaultsInherited = false,
}

--==============================================================================
-- Runtime State
--==============================================================================

local cfg = {}
local rednetOpen = false
local hostingRestaurant = false
local bankServerId = nil
local kitchenId = nil
local kitchenLastSeen = 0
local snapshot = nil
local itemIndex = {}

local nextOrderSeq = 1
local activeOrders = {}
local orderHistory = {}
local pendingDispatches = {}

local viewMode = "MAIN" -- "MAIN" | "MENU" | "SETTINGS"
local menuSel, menuScroll, menuFilter = 1, 0, ""
local settingsSel, settingsScroll = 1, 0
local discoveredMonitors = {}

local kioskPage = 1
local kioskHitMap = {}
local screenBuf = nil
local lastScreenSig = nil
local lastKioskSig = nil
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
-- Helpers & Persistence
--==============================================================================

local function padRight(s, len)
    s = tostring(s or "")
    if #s >= len then return s:sub(1, len) end
    return s .. string.rep(" ", len - #s)
end

local function shortPeriph(name)
    if type(name) ~= "string" or name == "" then return "(Secilmedi)" end
    return name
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

local function loadConfig()
    cfg = {}
    for k, v in pairs(DEFAULT_CFG) do cfg[k] = v end
    if fs and fs.exists and fs.exists(CONFIG_PATH) and textutils and textutils.unserialize then
        local f = fs.open(CONFIG_PATH, "r")
        if f then
            local raw = f.readAll()
            f.close()
            local parsed = textutils.unserialize(raw)
            if type(parsed) == "table" then
                for k, v in pairs(parsed) do cfg[k] = v end
            end
        end
    end
    kitchenId = type(cfg.kitchenId) == "number" and cfg.kitchenId or nil
end

local function saveConfig()
    if not (fs and fs.open and textutils and textutils.serialize) then return end
    local dir = fs.getDir and fs.getDir(CONFIG_PATH) or "/etc"
    if dir ~= "" and fs.exists and not fs.exists(dir) and fs.makeDir then
        pcall(fs.makeDir, dir)
    end
    local f = fs.open(CONFIG_PATH, "w")
    if f then
        f.write(textutils.serialize(cfg))
        f.close()
    end
end

local function discoverMonitors()
    local mons = {}
    if peripheral and peripheral.getNames then
        for _, name in ipairs(peripheral.getNames()) do
            if peripheral.hasType and peripheral.hasType(name, "monitor") then
                table.insert(mons, name)
            end
        end
    end
    table.sort(mons)
    discoveredMonitors = mons
    return mons
end

local function ensureRestaurantHost()
    if not (rednetOpen and rednet) then return false end
    if hostingRestaurant then return true end
    local okHost = pcall(rednet.host, RESTAURANT_PROTOCOL, "restaurant.server")
    if okHost then
        hostingRestaurant = true
        logActivity("Host aktif: " .. RESTAURANT_PROTOCOL .. " (restaurant.server)")
        flushLogs()
        return true
    end
    return false
end

local function openAllModems()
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
    if #opened > 0 then
        rednetOpen = true
        pcall(rednet.host, KitchenIPC.PROTOCOL, KitchenIPC.HOST_MANAGER)
        ensureRestaurantHost()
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

local function sendHelloToKitchen(targetId)
    if not (rednetOpen and rednet) then return end
    local payload = { type = "manager_hello", name = cfg.restaurantName }
    if type(targetId) == "number" then
        pcall(rednet.send, targetId, payload, KitchenIPC.PROTOCOL)
        pcall(rednet.send, targetId, { type = "request_snapshot" }, KitchenIPC.PROTOCOL)
    else
        pcall(rednet.broadcast, payload, KitchenIPC.PROTOCOL)
    end
end

--==============================================================================
-- Bank & Alert Helpers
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
        restaurant_owner = cfg.ownerUsername or "admin",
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
        restaurant_owner = cfg.ownerUsername or "admin",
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
        restaurant = cfg.restaurantName,
        order_id   = orderId,
        customer   = customer,
        message    = msg,
        timestamp  = os.epoch and os.epoch("utc") or 0,
    }, ALERT_PROTOCOL)
end

--==============================================================================
-- Order Dispatch & Protocol Handlers
--==============================================================================

local function failPendingOrder(ord, reason)
    if not ord then return end
    logActivity(string.format("Siparis iptal (%s): %s", ord.id, reason), true)
    if ord.paid then
        refundCustomer(ord, reason)
    end
    sendAlert(ord.id, ord.customer, reason)
    if ord.isKiosk then
        local nowClk = os.clock and os.clock() or 0
        kioskNotice = "Hata: " .. reason
        kioskNoticeErr = true
        kioskNoticeUntil = nowClk + 6
    elseif rednetOpen and ord.client_id then
        pcall(rednet.send, ord.client_id, {
            type     = "order_rejected",
            order_id = ord.id,
            reason   = reason,
        }, RESTAURANT_PROTOCOL)
    end
end

local function dispatchOrderToKitchen(ord)
    local target = kitchenId or rednet.lookup(KitchenIPC.PROTOCOL, KitchenIPC.HOST_KITCHEN)
    if type(target) ~= "number" then
        failPendingOrder(ord, "Mutfak bilgisayari bagli degil.")
        return false
    end
    kitchenId = target
    ord.dispatchedAt = os.clock and os.clock() or 0
    pendingDispatches[ord.id] = ord
    pcall(rednet.send, target, {
        type     = "dispatch_order",
        order_id = ord.id,
        customer = ord.customer,
        items    = ord.items,
        total    = ord.total,
        paid     = ord.paid,
    }, KitchenIPC.PROTOCOL)
    return true
end

local function checkDispatchTimeouts()
    local nowClk = os.clock and os.clock() or 0
    local timeout = tonumber(cfg.dispatchTimeout) or 10.0
    local timedOut = {}
    for oid, ord in pairs(pendingDispatches) do
        if (nowClk - (ord.dispatchedAt or nowClk)) > timeout then
            table.insert(timedOut, oid)
        end
    end
    for _, oid in ipairs(timedOut) do
        local ord = pendingDispatches[oid]
        pendingDispatches[oid] = nil
        failPendingOrder(ord, "Mutfak bilgisayari yanit vermedi.")
    end
end

local handlers = {}

function handlers.ping(senderId)
    rednet.send(senderId, { type = "pong", server_name = cfg.restaurantName }, RESTAURANT_PROTOCOL)
end

function handlers.get_menu(senderId)
    local menu = KitchenIPC.buildClientMenu(snapshot, {
        onlyAvailable = (cfg.hideUnavailable ~= false),
        freeMode      = (cfg.freeMode == true),
    })
    rednet.send(senderId, {
        type            = "menu_response",
        restaurant_name = cfg.restaurantName or "Drunken Bites",
        menu            = menu,
        tables          = 0,
        free_mode       = cfg.freeMode == true,
    }, RESTAURANT_PROTOCOL)
end

function handlers.place_order(senderId, message)
    if not snapshot then
        local reason = "Mutfak menusu henuz yuklenmedi."
        logActivity("Siparis red (#" .. tostring(senderId) .. "): " .. reason, true)
        rednet.send(senderId, { type = "order_rejected", reason = reason }, RESTAURANT_PROTOCOL)
        return
    end
    if not kitchenId then
        kitchenId = rednet.lookup(KitchenIPC.PROTOCOL, KitchenIPC.HOST_KITCHEN)
    end
    if not kitchenId then
        local reason = "Mutfak bilgisayari bagli degil."
        logActivity("Siparis red (#" .. tostring(senderId) .. "): " .. reason, true)
        rednet.send(senderId, { type = "order_rejected", reason = reason }, RESTAURANT_PROTOCOL)
        return
    end

    local okVal, totalOrErr, summary = KitchenIPC.validateOrderItems(itemIndex, message.items, {
        hideUnavailable = (cfg.hideUnavailable ~= false),
        freeMode        = (cfg.freeMode == true),
    })
    if not okVal then
        logActivity("Siparis red (#" .. tostring(senderId) .. "): " .. tostring(totalOrErr), true)
        rednet.send(senderId, { type = "order_rejected", reason = tostring(totalOrErr) }, RESTAURANT_PROTOCOL)
        return
    end

    local total = totalOrErr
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
        summary       = summary,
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

    dispatchOrderToKitchen(ordRecord)
end

local ipcHandlers = {}

function ipcHandlers.kitchen_hello(senderId)
    local prev = kitchenId
    kitchenId = senderId
    kitchenLastSeen = os.clock and os.clock() or 0
    if cfg.kitchenId ~= senderId then
        cfg.kitchenId = senderId
        saveConfig()
    end
    if prev ~= senderId then
        logActivity("Mutfak bilgisayari baglandi (#" .. tostring(senderId) .. ")")
    end
    if not hostingRestaurant then ensureRestaurantHost() end
    sendHelloToKitchen(senderId)
end

function ipcHandlers.kitchen_unhosted()
    ensureRestaurantHost()
end

function ipcHandlers.kitchen_pong(senderId)
    kitchenId = senderId
    kitchenLastSeen = os.clock and os.clock() or 0
end

function ipcHandlers.menu_snapshot(senderId, message)
    if type(message.snapshot) ~= "table" then return end
    kitchenId = senderId
    kitchenLastSeen = os.clock and os.clock() or 0
    snapshot = message.snapshot
    itemIndex = KitchenIPC.indexSnapshot(snapshot)
    if not hostingRestaurant then ensureRestaurantHost() end

    if not cfg._defaultsInherited and type(snapshot.defaults) == "table" then
        local d = snapshot.defaults
        if d.restaurantName and d.restaurantName ~= "" then cfg.restaurantName = d.restaurantName end
        if d.ownerUsername and d.ownerUsername ~= "" then cfg.ownerUsername = d.ownerUsername end
        if d.freeMode ~= nil then cfg.freeMode = (d.freeMode == true) end
        if d.hideUnavailable ~= nil then cfg.hideUnavailable = (d.hideUnavailable ~= false) end
        if d.customerMonitor and d.customerMonitor ~= "" then cfg.customerMonitor = d.customerMonitor end
        if d.customerMonScale then cfg.customerMonScale = tonumber(d.customerMonScale) or 0.5 end
        cfg._defaultsInherited = true
        cfg.kitchenId = senderId
        saveConfig()
        logActivity("Mutfak varsayilan ayarlari alindi.")
    end
    lastKioskSig = nil
end

function ipcHandlers.order_ack(senderId, message)
    kitchenLastSeen = os.clock and os.clock() or 0
    local oid = message.order_id
    local ord = oid and pendingDispatches[oid]
    if not ord then return end
    pendingDispatches[oid] = nil

    if not message.accepted then
        failPendingOrder(ord, tostring(message.reason or "Mutfak siparisi reddetti."))
        return
    end

    ord.state = message.state or "COOKING"
    activeOrders[oid] = ord
    table.insert(orderHistory, 1, oid)
    while #orderHistory > 12 do table.remove(orderHistory) end

    if ord.isKiosk then
        local nowClk = os.clock and os.clock() or 0
        kioskNotice = "Siparis alindi: " .. tostring(ord.displayName or oid)
        kioskNoticeErr = false
        kioskNoticeUntil = nowClk + 6
        logActivity("Kiosk siparisi: " .. tostring(ord.displayName or oid))
    else
        logActivity(string.format("Siparis alindi: %s (%s, $%d)", oid, ord.customer, ord.total))
        if rednetOpen and ord.client_id then
            pcall(rednet.send, ord.client_id, {
                type     = "order_accepted",
                order_id = oid,
                total    = ord.total,
                status   = "paid",
            }, RESTAURANT_PROTOCOL)
        end
    end

    if ord.state == "DELIVERED" then
        ipcHandlers.order_delivered(senderId, { order_id = oid })
    end
end

function ipcHandlers.order_delivered(senderId, message)
    kitchenLastSeen = os.clock and os.clock() or 0
    local oid = message.order_id
    local recOrd = oid and activeOrders[oid]
    if not recOrd then return end
    recOrd.state = "DELIVERED"
    logActivity(string.format("Teslim edildi: %s (%s)", oid, recOrd.customer))
    if rednetOpen and recOrd.client_id then
        pcall(rednet.send, recOrd.client_id, {
            type     = "order_status",
            order_id = oid,
            status   = "delivered",
            message  = "Afiyet olsun! Siparisiniz Teslimat Ficisinda hazir!",
        }, RESTAURANT_PROTOCOL)
    end
end

--==============================================================================
-- Customer Kiosk Monitor
--==============================================================================

local function getCustomerMonitorName()
    local name = cfg.customerMonitor
    if not (type(name) == "string" and name ~= "" and peripheral.isPresent(name)) then
        if #discoveredMonitors == 0 then discoverMonitors() end
        name = discoveredMonitors[1]
    end
    if type(name) == "string" and name ~= "" and peripheral.isPresent(name) then
        local scale = tonumber(cfg.customerMonScale) or 0.5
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

local function prepareKioskTarget(mon, monName, mw, mh)
    if window and window.create then
        if not kioskMonBuf then
            kioskMonBuf = window.create(mon, 1, 1, mw, mh, false)
        else
            local bw, bh = kioskMonBuf.getSize()
            if bw ~= mw or bh ~= mh then
                kioskMonBuf = window.create(mon, 1, 1, mw, mh, false)
            end
        end
        kioskMonBuf.setVisible(false)
        return kioskMonBuf, true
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
    for _, e in ipairs(KitchenIPC.buildClientMenu(snapshot, {
        onlyAvailable = (cfg.hideUnavailable ~= false),
        freeMode      = (cfg.freeMode == true),
    })) do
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
        tostring(cfg.freeMode), tostring(cfg.restaurantName),
        tostring(cfg.customerMonScale or 0.5),
        tostring(cfg.hideUnavailable ~= false),
        tostring(snapshot and snapshot.availabilityAt or 0),
        tostring(#items), table.concat(orderStates, ","), activeNotice
    }, "|")
    if not force and kioskSig == lastKioskSig then return end
    lastKioskSig = kioskSig

    local target, isBuf = prepareKioskTarget(mon, monName, mw, mh)
    target.setBackgroundColor(colors.black)
    target.setTextColor(colors.white)
    target.clear()
    kioskHitMap = {}

    local badge = cfg.freeMode and "[UCRETSIZ]" or "[MENU]"
    target.setBackgroundColor(colors.blue)
    target.setTextColor(colors.white)
    target.setCursorPos(1, 1)
    target.write(string.rep(" ", mw))
    target.setCursorPos(2, 1)
    target.write(tostring(cfg.restaurantName or "DRUNKEN BITES"):sub(1, math.max(8, mw - #badge - 3)))
    if mw > #badge + 2 then
        target.setCursorPos(mw - #badge, 1)
        target.write(badge)
    end

    target.setBackgroundColor(colors.gray)
    target.setTextColor(colors.lightGray)
    target.setCursorPos(1, 2)
    local subHdr = cfg.freeMode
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

    if #items == 0 then
        target.setBackgroundColor(colors.black)
        target.setTextColor(colors.lightGray)
        target.setCursorPos(2, listStart)
        target.write(padRight(snapshot and "(Su an menude hazir yemek yok)" or "(Mutfak verisi bekleniyor...)", mw - 2))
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
                if cfg.freeMode then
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
            elseif hit.action == "order" and cfg.freeMode then
                local oid = generateOrderId()
                local ord = {
                    id          = oid,
                    customer    = "Kiosk (" .. tostring(hit.name):sub(1, 10) .. ")",
                    displayName = hit.name,
                    items       = { { id = hit.recipeKey, qty = 1 } },
                    summary     = "1x " .. tostring(hit.name),
                    total       = 0,
                    paid        = false,
                    isKiosk     = true,
                    state       = "PENDING",
                    createdAt   = os.epoch and os.epoch("utc") or 0,
                }
                dispatchOrderToKitchen(ord)
                return
            end
        end
    end
end

--==============================================================================
-- Admin Terminal TUI
--==============================================================================

local function cycleOption(currentVal, options, dir)
    if #options == 0 then return currentVal end
    local idx = 0
    for i, opt in ipairs(options) do
        if opt == currentVal then idx = i; break end
    end
    idx = idx + (dir or 1)
    if idx < 1 then idx = #options elseif idx > #options then idx = 1 end
    return options[idx]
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

local function getFilteredItems()
    local q = menuFilter:lower()
    local res = {}
    for _, it in ipairs((snapshot and snapshot.items) or {}) do
        if q == "" or (it.name or ""):lower():find(q, 1, true) or (it.id or ""):lower():find(q, 1, true) then
            table.insert(res, it)
        end
    end
    return res
end

local function buildSettingsRows()
    return {
        { label = "Musteri Monitoru",     val = shortPeriph(cfg.customerMonitor),
          cycle = function(dir)
              local mons = discoverMonitors()
              local v = cycleOption(cfg.customerMonitor, mons, dir)
              cfg.customerMonitor = (v ~= "") and v or nil
              lastKioskSig = nil
          end },
        { label = "Musteri Font Boyutu",  val = tostring(cfg.customerMonScale or 0.5) .. "x",
          cycle = function(dir)
              local scales = { "0.5", "1.0", "1.5" }
              local cur = string.format("%.1f", tonumber(cfg.customerMonScale) or 0.5)
              local idx = 1
              for i, sv in ipairs(scales) do if sv == cur then idx = i; break end end
              idx = ((idx - 1 + (dir or 1)) % #scales) + 1
              cfg.customerMonScale = tonumber(scales[idx])
              lastKioskSig = nil
          end },
        { label = "Ucretsiz Mod (Free)",  val = cfg.freeMode and "ACIK (Bedava)" or "KAPALI (DB Bank)",
          cycle = function() cfg.freeMode = not cfg.freeMode; lastKioskSig = nil end },
        { label = "Eksik Yemekleri Gizle", val = (cfg.hideUnavailable ~= false) and "EVET" or "HAYIR",
          cycle = function() cfg.hideUnavailable = (cfg.hideUnavailable == false); lastKioskSig = nil end },
        { label = "Restoran Adi",         val = tostring(cfg.restaurantName or ""), editField = "restaurantName" },
        { label = "Banka Sahibi (Owner)", val = tostring(cfg.ownerUsername or ""),  editField = "ownerUsername" },
    }
end

local function drawHeader(w, rightBadge)
    term.setCursorPos(1, 1)
    term.setBackgroundColor(theme.headerBg)
    term.setTextColor(theme.headerTxt)
    term.write(string.rep(" ", w))
    term.setCursorPos(2, 1)
    local title = string.format("RESTAURANT MGR [%s]", tostring(cfg.restaurantName or "Drunken Bites"))
    term.write(title:sub(1, math.max(10, w - #rightBadge - 3)))
    if #rightBadge > 0 then
        term.setCursorPos(math.max(2, w - #rightBadge), 1)
        term.write(rightBadge)
    end
    term.setBackgroundColor(theme.bg)
end

local function drawMainView(w, h)
    local badge = cfg.freeMode and "[BEDAVA]" or "[POS]"
    drawHeader(w, badge)

    local midX = math.floor(w * 0.50)
    local leftW = midX - 2
    term.setBackgroundColor(theme.bg)

    term.setCursorPos(2, 2)
    term.setTextColor(theme.accent)
    term.write(padRight("ON KASA & BAGLANTI", leftW))

    term.setCursorPos(2, 3)
    term.setTextColor(theme.text); term.write("Mutfak : ")
    if kitchenId then
        term.setTextColor(theme.ok)
        term.write(padRight("#" .. tostring(kitchenId) .. " (Bagli)", leftW - 9))
    else
        term.setTextColor(theme.err)
        term.write(padRight("BEKLENIYOR!", leftW - 9))
    end

    term.setCursorPos(2, 4)
    term.setTextColor(theme.text); term.write("Banka  : ")
    term.setTextColor(bankServerId and theme.ok or theme.warn)
    term.write(padRight(bankServerId and ("#" .. tostring(bankServerId)) or (cfg.freeMode and "Devre Disi" or "YOK"), leftW - 9))

    term.setCursorPos(2, 5)
    term.setTextColor(theme.text); term.write("Kiosk  : ")
    local mon = getCustomerMonitorName()
    term.setTextColor(mon and theme.ok or theme.warn)
    term.write(padRight(mon or "Secilmedi", leftW - 9))

    term.setCursorPos(2, 7)
    term.setTextColor(theme.accent)
    term.write(padRight("MENU OZETI", leftW))

    term.setCursorPos(2, 8)
    if snapshot then
        local miss = tonumber(snapshot.missingCount) or 0
        term.setTextColor(miss > 0 and theme.warn or theme.ok)
        term.write(padRight(string.format("%d hazir / %d eksik", tonumber(snapshot.readyCount) or 0, miss), leftW))
    else
        term.setTextColor(theme.warn)
        term.write(padRight("Snapshot bekleniyor...", leftW))
    end

    local bodyBottom = h - 3
    for ry = 2, bodyBottom do
        term.setCursorPos(midX, ry)
        term.setTextColor(colors.gray)
        term.write("|")
    end

    local rx = midX + 2
    local rw = math.max(8, w - rx)
    term.setCursorPos(rx, 2)
    term.setTextColor(theme.accent)
    term.write(padRight("AKTIF SIPARISLER", rw))

    local shown = 0
    for i = 1, math.min(4, #orderHistory) do
        local o = activeOrders[orderHistory[i]]
        if o then
            shown = shown + 1
            term.setCursorPos(rx, 2 + shown)
            term.setTextColor(o.state == "DELIVERED" and theme.ok or theme.accent)
            local stLbl = (o.state == "DELIVERED") and "HAZIR" or "PIS"
            term.write(padRight(string.format("%s %s [%s]", o.id:sub(5, 7), o.customer:sub(1, 8), stLbl), rw))
        end
    end
    if shown == 0 then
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

    term.setCursorPos(1, h - 2)
    term.setTextColor(colors.gray)
    term.write(string.rep("-", w))

    term.setBackgroundColor(theme.barBg)
    term.setTextColor(theme.barTxt)
    term.setCursorPos(1, h - 1)
    term.write(padRight(" [M]:Menu/Fiyat [S]:Ayarlar [R]:Mutfak Senk.", w))
    term.setCursorPos(1, h)
    term.write(padRight(" [Q]:Cikis", w))
    term.setBackgroundColor(theme.bg)
end

local function drawMenuEditor(w, h)
    drawHeader(w, "[MENU]")
    local list = getFilteredItems()
    local vis = math.max(1, h - 5)
    if menuSel > #list then menuSel = math.max(1, #list) end
    if menuSel < menuScroll + 1 then menuScroll = math.max(0, menuSel - 1) end
    if menuSel > menuScroll + vis then menuScroll = menuSel - vis end

    term.setCursorPos(2, 2)
    term.setTextColor(theme.accent)
    term.write(padRight(string.format("Toplam %d tarif | Ara: %s", #list, menuFilter ~= "" and menuFilter or "(Tumu)"), w - 2))

    for row = 1, vis do
        local idx = menuScroll + row
        local it = list[idx]
        local y = row + 2
        term.setCursorPos(1, y)
        if it then
            local isSel = (idx == menuSel)
            term.setBackgroundColor(isSel and theme.selBg or theme.bg)
            term.setTextColor(isSel and theme.selTxt or theme.text)
            local flag = it.onMenu and "[X]" or "[ ]"
            local stockTag = it.available and "OK" or "EX"
            local line = string.format(" %s [%s] %-22s $%-4d", flag, stockTag, tostring(it.name or it.id):sub(1, 22), tonumber(it.price) or 0)
            term.write(padRight(line, w))
        else
            term.setBackgroundColor(theme.bg)
            term.write(string.rep(" ", w))
        end
    end

    term.setBackgroundColor(theme.barBg)
    term.setTextColor(theme.barTxt)
    term.setCursorPos(1, h - 1)
    term.write(padRight(" [Space]:Menu Ac/Kapa [+/-]:Fiyat ($5) [F]:Ara", w))
    term.setCursorPos(1, h)
    term.write(padRight(" [R]:Mutfaktan Cek [Tab/B]:Geri", w))
    term.setBackgroundColor(theme.bg)
end

local function drawSettingsView(w, h)
    drawHeader(w, "[AYAR]")
    local rows = buildSettingsRows()
    local vis = math.max(1, h - 5)
    if settingsSel > #rows then settingsSel = #rows end
    if settingsSel < settingsScroll + 1 then settingsScroll = math.max(0, settingsSel - 1) end
    if settingsSel > settingsScroll + vis then settingsScroll = settingsSel - vis end

    term.setCursorPos(2, 2)
    term.setTextColor(theme.accent)
    term.write(padRight("ON KASA & MONITOR AYARLARI", w - 2))

    for row = 1, vis do
        local idx = settingsScroll + row
        local r = rows[idx]
        local y = row + 2
        term.setCursorPos(1, y)
        if r then
            local isSel = (idx == settingsSel)
            term.setBackgroundColor(isSel and theme.selBg or theme.bg)
            term.setTextColor(isSel and theme.selTxt or theme.text)
            term.write(padRight(string.format(" %-22s: %s", r.label, tostring(r.val)), w))
        else
            term.setBackgroundColor(theme.bg)
            term.write(string.rep(" ", w))
        end
    end

    term.setBackgroundColor(theme.barBg)
    term.setTextColor(theme.barTxt)
    term.setCursorPos(1, h - 1)
    term.write(padRight(" [Yukari/Asagi]:Sec [Sol/Sag/Enter]:Degistir", w))
    term.setCursorPos(1, h)
    term.write(padRight(" [R]:Monitor Tara [Tab/B]:Kaydet & Don", w))
    term.setBackgroundColor(theme.bg)
end

local function renderAll(force)
    local w, h = term.getSize()
    local sig = table.concat({
        viewMode, tostring(w), tostring(h), tostring(kitchenId), tostring(bankServerId),
        tostring(cfg.freeMode), tostring(cfg.customerMonitor),
        tostring(snapshot and snapshot.availabilityAt or 0),
        tostring(#logLines), tostring(#orderHistory),
        tostring(menuSel), tostring(menuScroll), menuFilter,
        tostring(settingsSel), tostring(settingsScroll)
    }, "|")

    if force or sig ~= lastScreenSig then
        lastScreenSig = sig
        local orig = term.current and term.current()
        if window and window.create and orig then
            if not screenBuf then
                screenBuf = window.create(orig, 1, 1, w, h, false)
            else
                local bw, bh = screenBuf.getSize()
                if bw ~= w or bh ~= h then screenBuf = window.create(orig, 1, 1, w, h, false) end
            end
            screenBuf.setVisible(false)
            term.redirect(screenBuf)
        end
        term.setBackgroundColor(theme.bg)
        term.clear()
        if viewMode == "MENU" then
            drawMenuEditor(w, h)
        elseif viewMode == "SETTINGS" then
            drawSettingsView(w, h)
        else
            drawMainView(w, h)
        end
        if screenBuf and orig then
            term.redirect(orig)
            screenBuf.setVisible(true)
        end
    end

    drawCustomerMonitor(force)
end

--==============================================================================
-- Keyboard & Main Event Loop
--==============================================================================

local function handleKey(key)
    if viewMode == "MAIN" then
        if key == keys.m then
            viewMode = "MENU"
        elseif key == keys.s then
            discoverMonitors()
            viewMode = "SETTINGS"
        elseif key == keys.r then
            sendHelloToKitchen(kitchenId)
            logActivity("Mutfak ile senkron istendi.")
        elseif key == keys.q then
            return "QUIT"
        end
    elseif viewMode == "MENU" then
        local list = getFilteredItems()
        if key == keys.up then
            menuSel = math.max(1, menuSel - 1)
        elseif key == keys.down then
            menuSel = math.min(math.max(1, #list), menuSel + 1)
        elseif key == keys.space or key == keys.enter then
            local it = list[menuSel]
            if it and kitchenId then
                it.onMenu = not it.onMenu
                pcall(rednet.send, kitchenId, { type = "update_menu_item", id = it.id, onMenu = it.onMenu }, KitchenIPC.PROTOCOL)
            end
        elseif key == keys.equal or key == keys.numPadAdd or key == keys.right then
            local it = list[menuSel]
            if it and kitchenId then
                it.price = (tonumber(it.price) or 0) + 5
                pcall(rednet.send, kitchenId, { type = "update_menu_item", id = it.id, price = it.price }, KitchenIPC.PROTOCOL)
            end
        elseif key == keys.minus or key == keys.numPadSubtract or key == keys.left then
            local it = list[menuSel]
            if it and kitchenId then
                it.price = math.max(0, (tonumber(it.price) or 0) - 5)
                pcall(rednet.send, kitchenId, { type = "update_menu_item", id = it.id, price = it.price }, KitchenIPC.PROTOCOL)
            end
        elseif key == keys.f then
            menuFilter = promptInlineText("Tarif Ara (Bos=Tumu)", menuFilter) or ""
            menuSel = 1; menuScroll = 0
        elseif key == keys.r then
            sendHelloToKitchen(kitchenId)
            logActivity("Mutfaktan menu cekildi.")
        elseif key == keys.tab or key == keys.b or key == keys.backspace then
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
                    cfg[row.editField] = promptInlineText(row.label, cfg[row.editField])
                elseif row.cycle then
                    row.cycle(key == keys.left and -1 or 1)
                end
                saveConfig()
            end
        elseif key == keys.r then
            discoverMonitors()
            logActivity("Monitorler yeniden tarandi.")
        elseif key == keys.tab or key == keys.b then
            saveConfig()
            viewMode = "MAIN"
        end
    end
    return nil
end

local function main()
    loadConfig()
    discoverMonitors()

    local okModem, modemName = openAllModems()
    if okModem then
        logActivity("Modem acildi (" .. tostring(modemName) .. ") -> " .. RESTAURANT_PROTOCOL)
        bankServerId = rednet.lookup(BANK_PROTOCOL, "bank.server")
        if bankServerId then
            logActivity("DB Bank bulundu (#" .. tostring(bankServerId) .. ")")
        end
        local foundKitchen = rednet.lookup(KitchenIPC.PROTOCOL, KitchenIPC.HOST_KITCHEN)
        if type(foundKitchen) == "number" then
            kitchenId = foundKitchen
            cfg.kitchenId = foundKitchen
            saveConfig()
            logActivity("Mutfak bulundu (#" .. tostring(foundKitchen) .. ")")
        end
        sendHelloToKitchen(kitchenId)
    else
        logActivity("Modem yok! Kablosuz ve Wired modem baglayin.", true)
    end

    renderAll(true)
    local pollInterval = tonumber(cfg.pollRate) or 0.25
    local pollTimer = os.startTimer(pollInterval)
    local tickCounter = 0

    local function rearmPollTimer(delay)
        if pollTimer and os.cancelTimer then pcall(os.cancelTimer, pollTimer) end
        pollTimer = os.startTimer(delay or pollInterval)
    end

    local inbox = {}
    local wakeQueued = false

    local function enqueueInbox(ev, p1, p2, p3)
        table.insert(inbox, { ev = ev, p1 = p1, p2 = p2, p3 = p3 })
        if not wakeQueued and os and os.queueEvent then
            wakeQueued = true
            os.queueEvent("mgr_inbox")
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
                    flushLogs()
                    renderAll(true)
                    rearmPollTimer(pollInterval)
                end
            end
        elseif ev == "key" then
            if handleKey(p1) == "QUIT" then
                flushLogs()
                if rednetOpen then
                    pcall(rednet.unhost, RESTAURANT_PROTOCOL)
                    pcall(rednet.unhost, KitchenIPC.PROTOCOL)
                end
                hostingRestaurant = false
                term.setBackgroundColor(colors.black)
                term.setTextColor(colors.white)
                term.clear()
                term.setCursorPos(1, 1)
                print("Drunken Bites Restaurant Manager kapatildi.")
                return "QUIT"
            end
            renderAll(true)
            rearmPollTimer(pollInterval)
        elseif ev == "monitor_touch" then
            handleKioskTouch(p1, p2, p3)
            flushLogs()
            renderAll(true)
            rearmPollTimer(pollInterval)
        elseif ev == "peripheral" or ev == "peripheral_detach" then
            discoverMonitors()
            lastKioskSig = nil
            if not rednetOpen then openAllModems() end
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
                if (p3 == RESTAURANT_PROTOCOL or p3 == KitchenIPC.PROTOCOL) and type(p2) == "table" then
                    enqueueInbox(ev, p1, p2, p3)
                end
            elseif ev == "key" or ev == "monitor_touch" or ev == "peripheral" or ev == "peripheral_detach" then
                enqueueInbox(ev, p1, p2, p3)
            end
        end
    end

    local function onPollTick()
        checkDispatchTimeouts()
        tickCounter = tickCounter + 1
        if rednetOpen and not hostingRestaurant and (tickCounter % 8 == 0) then
            ensureRestaurantHost()
        end
        if tickCounter % 20 == 0 then
            flushLogs()
            local now = os.epoch and os.epoch("utc") or 0
            for oid, o in pairs(activeOrders) do
                if o.state == "DELIVERED" and (now - (o.createdAt or 0)) > 300000 then
                    activeOrders[oid] = nil
                end
            end
        end
        if tickCounter % 40 == 0 then
            if not snapshot then
                sendHelloToKitchen(kitchenId)
            elseif kitchenId and rednetOpen then
                pcall(rednet.send, kitchenId, { type = "manager_ping" }, KitchenIPC.PROTOCOL)
            end
        end
        renderAll(false)
        rearmPollTimer(pollInterval)
    end

    local function workerLoop()
        while true do
            if drainInbox() == "QUIT" then return end
            local ev, p1 = os.pullEvent()
            if ev == "mgr_inbox" then
                if drainInbox() == "QUIT" then return end
            elseif ev == "timer" and p1 == pollTimer then
                onPollTick()
            end
        end
    end

    if parallel and parallel.waitForAny then
        parallel.waitForAny(inboxLoop, workerLoop)
    else
        while true do
            local ev, p1, p2, p3 = os.pullEvent()
            if ev == "timer" and p1 == pollTimer then
                onPollTick()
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
        local f = fs.open("restaurant_manager_crash.log", "a")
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
