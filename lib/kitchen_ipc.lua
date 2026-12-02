-- lib/kitchen_ipc.lua
-- Shared IPC protocol & menu snapshot helpers for Drunken Bites 2-computer split:
--   Front-of-House: servers/Restaurant_Manager.lua (POS, Rednet Gateway, Customer Kiosk)
--   Back-of-House : servers/Restaurant_Queue_Manager.lua (KitchenCore, Stations, ME Bridge)

local KitchenIPC = {}

KitchenIPC.VERSION      = "1.0.0"
KitchenIPC.PROTOCOL     = "Drunken_Kitchen_IPC_v1"
KitchenIPC.HOST_MANAGER = "kitchen.manager"
KitchenIPC.HOST_KITCHEN = "kitchen.controller"

local DEFAULT_CAT_ORDER = {
    "Ana Yemekler",
    "Corba & Yahni",
    "Izgara & Tutsu",
    "Icecek & Tatli",
    "Tatli & Dilim",
    "Hazirlik (Kesme)",
}

local function copyLimitedMissing(missing)
    local out = {}
    if type(missing) ~= "table" then return out end
    for i = 1, math.min(3, #missing) do
        if missing[i] ~= nil then
            table.insert(out, tostring(missing[i]))
        end
    end
    return out
end

--- Build a compact menu & availability snapshot from a KitchenCore instance.
function KitchenIPC.buildMenuSnapshot(kitchen)
    local items = {}
    local readyCount, missingCount, recipeCount = 0, 0, 0
    local availKnown = kitchen and (kitchen.availabilityKnown == true) or false
    local availMap = (kitchen and kitchen.availability) or {}

    for _, rec in pairs((kitchen and kitchen.recipes) or {}) do
        recipeCount = recipeCount + 1
        local av = availMap[rec.key]
        local isAvail
        if availKnown and kitchen and kitchen.isRecipeAvailable then
            isAvail = kitchen:isRecipeAvailable(rec.key)
        elseif av ~= nil then
            isAvail = (av.available == true)
        else
            isAvail = true
        end

        if rec.onMenu then
            if isAvail then
                readyCount = readyCount + 1
            elseif not (av and av.hopperExcluded) then
                missingCount = missingCount + 1
            end
        end

        table.insert(items, {
            id         = rec.key,
            name       = rec.name or tostring(rec.key),
            category   = rec.category or "Ana Yemekler",
            price      = tonumber(rec.price) or 0,
            onMenu     = rec.onMenu == true,
            available  = isAvail == true,
            viaStock   = (av and av.viaStock == true) or false,
            viaCraft   = (av and av.viaCraft == true) or false,
            viaMeCraft = (av and av.viaMeCraft == true) or false,
            station    = rec.station or "cooking_pot",
            missing    = copyLimitedMissing(av and av.missing),
        })
    end

    table.sort(items, function(a, b)
        if a.category ~= b.category then
            return a.category < b.category
        end
        if a.name ~= b.name then
            return a.name < b.name
        end
        return tostring(a.id) < tostring(b.id)
    end)

    local stations = nil
    if kitchen and kitchen.getStationStatus then
        local okSt, st = pcall(kitchen.getStationStatus, kitchen)
        if okSt and type(st) == "table" then
            stations = {
                cooking_pot   = st.cooking_pot == true,
                cutting_board = st.cutting_board == true,
                smoking       = st.smoking == true,
                craft_turtle  = st.craft_turtle == true,
                meBridge      = st.meBridge == true,
                customerBarrel = st.customerBarrel == true,
            }
        end
    end

    local cfg = (kitchen and kitchen.cfg) or {}
    return {
        items             = items,
        readyCount        = readyCount,
        missingCount      = missingCount,
        availabilityKnown = availKnown,
        availabilityAt    = (kitchen and kitchen.availabilityAt) or 0,
        recipeCount       = recipeCount,
        stations          = stations,
        defaults          = {
            restaurantName   = cfg.restaurantName,
            ownerUsername    = cfg.ownerUsername,
            freeMode         = cfg.freeMode == true,
            hideUnavailable  = cfg.hideUnavailable ~= false,
            customerMonitor  = cfg.customerMonitor,
            customerMonScale = cfg.customerMonScale or 0.5,
        },
    }
end

--- Convert a menu snapshot into the client/kiosk menu list format.
function KitchenIPC.buildClientMenu(snapshot, opts)
    opts = opts or {}
    local onlyAvailable = opts.onlyAvailable == true
    local freeMode = opts.freeMode == true

    local byCat = {}
    local catOrder = {}
    local seenCats = {}
    for _, c in ipairs(DEFAULT_CAT_ORDER) do
        table.insert(catOrder, c)
    end

    for _, it in ipairs((snapshot and snapshot.items) or {}) do
        if it.onMenu and (not onlyAvailable or it.available ~= false) then
            local cat = it.category or "Ana Yemekler"
            if not byCat[cat] then
                byCat[cat] = {}
                if not seenCats[cat] then
                    seenCats[cat] = true
                    local known = false
                    for _, kc in ipairs(catOrder) do
                        if kc == cat then known = true; break end
                    end
                    if not known then table.insert(catOrder, cat) end
                end
            end
            table.insert(byCat[cat], it)
        end
    end

    local menu = {}
    for _, cat in ipairs(catOrder) do
        local list = byCat[cat]
        if list and #list > 0 then
            table.sort(list, function(a, b) return (a.name or "") < (b.name or "") end)
            table.insert(menu, { type = "category", name = cat })
            for _, r in ipairs(list) do
                table.insert(menu, {
                    type     = "item",
                    id       = r.id,
                    name     = r.name,
                    price    = freeMode and 0 or (tonumber(r.price) or 0),
                    station  = r.station,
                    category = cat,
                })
            end
        end
    end
    return menu
end

--- Index snapshot items by recipe id for O(1) lookup during order validation.
function KitchenIPC.indexSnapshot(snapshot)
    local index = {}
    for _, it in ipairs((snapshot and snapshot.items) or {}) do
        if it.id then
            index[it.id] = it
        end
    end
    return index
end

--- Validate requested order lines against a snapshot item index.
-- Returns: ok (boolean), totalOrReason (number|string), summary (string|nil)
function KitchenIPC.validateOrderItems(itemIndex, items, opts)
    opts = opts or {}
    if type(items) ~= "table" or #items == 0 then
        return false, "Sepet bos.", nil
    end

    local hideUnavailable = opts.hideUnavailable ~= false
    local freeMode = opts.freeMode == true
    local total = 0
    local parts = {}

    for _, line in ipairs(items) do
        local it = type(line) == "table" and itemIndex and itemIndex[line.id]
        if not it or not it.onMenu then
            return false, "Menude yok: " .. tostring(type(line) == "table" and line.id or line), nil
        end
        if hideUnavailable and it.available == false then
            return false, "Su an hazirlanamiyor: " .. tostring(it.name or line.id), nil
        end
        local qty = math.max(1, math.floor(tonumber(line.qty) or 1))
        if not freeMode then
            total = total + ((tonumber(it.price) or 0) * qty)
        end
        table.insert(parts, string.format("%dx %s", qty, tostring(it.name or line.id)))
    end

    return true, total, table.concat(parts, ", ")
end

return KitchenIPC
