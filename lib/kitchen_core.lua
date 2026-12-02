-- lib/kitchen_core.lua
-- Drunken Bites v2 - Dual-Flow Automated Kitchen Engine
-- Drives Farmer's Delight Cooking Pot (potTop + potSide), Cutting Board (+ Knife Deployer),
-- and Smoker (Create Smoke Depot or Sided Smoker) simultaneously for:
--   1) Customer Orders (via AdvancedPeripherals ME Bridge -> Customer Pickup Barrel, with recursive sub-recipes)
--   2) AE2 Autocraft Orders (Input Barrel -> Station -> AE2 Pattern Provider / ME Bridge import)

local KitchenCore = {}
KitchenCore.__index = KitchenCore

KitchenCore.VERSION = "2.0.0"
KitchenCore.CONFIG_PATH = "/etc/drunken_kitchen.cfg"
KitchenCore.RECIPES_PATH = "/etc/drunken_kitchen_recipes.db"
KitchenCore.DEFAULT_RECIPES_PATHS = {
    "/data/kitchen_recipes_default.db",
    "data/kitchen_recipes_default.db"
}
KitchenCore.BASE_BUS_PROTOCOL = "DRUNKEN_BASE_BUS"
KitchenCore.CHEF_PROTOCOL = "Drunken_Chef_v1"
KitchenCore.NODE_TYPE = "DRUNKEN_BITES_KITCHEN"
KitchenCore.ME_TYPES = { "me_bridge", "meBridge", "advancedperipherals:me_bridge" }
KitchenCore.CARDINAL_DIRS = { "north", "south", "east", "west", "up", "down" }

KitchenCore.DEFAULT_CONFIG = {
    nodeId           = "KITCHEN-01",
    restaurantName   = "Drunken Bites Tavern",
    ownerUsername    = "admin",
    freeMode         = false,
    useMeStockFirst  = true,
    useMeAutocraft   = true,
    meCraftTimeout   = 45.0,
    chefTurtleId     = nil,
    inputName        = "",   -- Kitchen staging / AE2 input barrel (also catches Cutting Board drops if magnetized)
    collectorName    = nil,  -- Optional separate collector barrel under Cutting Board (defaults to inputName)
    customerBarrel   = "",   -- Customer Pickup / Counter Barrel
    ae2Name          = "",   -- AE2 Pattern Provider for returning Autocraft outputs
    meBridgeName     = nil,  -- AdvancedPeripherals ME Bridge peripheral name (auto-detected)
    meExportTarget   = "",   -- Direction from ME Bridge to input barrel (e.g. "up"/"north") or peripheral name
    kitchenMonitor   = nil,  -- Kitchen Display System (KDS) monitor showing orders & station status
    customerMonitor  = nil,  -- Customer Kiosk & live pickup status monitor
    kitchenMonScale  = 1.0,  -- Readable larger font for Kitchen KDS wall monitor (0.5 / 1.0 / 1.5 / 2.0)
    customerMonScale = 0.5,  -- Customer Kiosk monitor text scale (0.5 / 1.0 / 1.5)
    stations         = {
        potTop        = nil, -- Wired Modem on TOP of Cooking Pot (slots 1..6 ingredients)
        potSide       = nil, -- Wired Modem on SIDE of Cooking Pot (slot 8 container + slot 9 meal output)
        cuttingBoard  = nil, -- Wired Modem on Farmer's Delight Cutting Board (slot 1)
        knifeDeployer = nil, -- Wired Modem on Create Deployer holding Knife above Cutting Board
        smokeDepot    = nil, -- Wired Modem on Create Bulk Smoke Depot (Encased Fan + Campfire)
        smokerTop     = nil, -- Optional Vanilla/Fast Smoker TOP modem (slot 1 raw food)
        smokerBottom  = nil, -- Optional Vanilla/Fast Smoker BOTTOM modem (slot 3 cooked food)
        craftTurtle   = nil, -- Crafty Turtle peripheral name on Wired Modem network
        cuttingRelay  = nil  -- Optional Redstone Relay or local side ("left"/"back"/...) to lock Knife Deployer
    },
    cuttingRelaySide    = "all",
    cuttingRelayInvert  = false,
    pollRate            = 0.25,
    stationTimeout      = 30.0,
    rednetEnabled       = true,
    hideUnavailable     = true,
    availabilityRefresh = 10,
    operationMode       = "auto", -- "auto" | "kitchen_only" | "standalone"
    managerId           = nil
}

local COMMON_FOOD_TAG_ALIASES = {
    ["c:crops/carrot"]       = { "minecraft:carrot" },
    ["c:foods/carrot"]       = { "minecraft:carrot" },
    ["c:crops/potato"]       = { "minecraft:potato" },
    ["c:foods/potato"]       = { "minecraft:potato" },
    ["c:crops/beetroot"]     = { "minecraft:beetroot" },
    ["c:foods/beetroot"]     = { "minecraft:beetroot" },
    ["c:crops/onion"]        = { "farmersdelight:onion" },
    ["c:foods/onion"]        = { "farmersdelight:onion" },
    ["c:crops/tomato"]       = { "farmersdelight:tomato" },
    ["c:foods/tomato"]       = { "farmersdelight:tomato" },
    ["c:crops/rice"]         = { "farmersdelight:rice" },
    ["c:grains/rice"]        = { "farmersdelight:rice" },
    ["c:crops/cabbage"]      = { "farmersdelight:cabbage", "farmersdelight:cabbage_leaf" },
    ["c:foods/cabbage"]      = { "farmersdelight:cabbage", "farmersdelight:cabbage_leaf" },
    ["c:foods/leafy_green"]  = { "farmersdelight:cabbage_leaf", "farmersdelight:cabbage" },
    ["c:crops/wheat"]        = { "minecraft:wheat" },
    ["c:eggs"]               = { "minecraft:egg" },
    ["c:foods/cooked_egg"]   = { "farmersdelight:fried_egg" },
    ["c:drinks/milk"]        = { "farmersdelight:milk_bottle", "minecraft:milk_bucket" },
    ["c:foods/milk"]         = { "farmersdelight:milk_bottle", "minecraft:milk_bucket" },
    ["c:foods/pasta"]        = { "farmersdelight:raw_pasta" },
    ["c:foods/dough"]        = { "farmersdelight:wheat_dough", "create:dough" },
    ["c:foods/raw_beef"]     = { "minecraft:beef", "farmersdelight:minced_beef" },
    ["c:foods/cooked_beef"]  = { "minecraft:cooked_beef", "farmersdelight:beef_patty" },
    ["c:foods/raw_pork"]     = { "minecraft:porkchop", "farmersdelight:bacon" },
    ["c:foods/cooked_pork"]  = { "minecraft:cooked_porkchop", "farmersdelight:cooked_bacon" },
    ["c:foods/raw_bacon"]    = { "farmersdelight:bacon" },
    ["c:foods/cooked_bacon"] = { "farmersdelight:cooked_bacon" },
    ["c:foods/raw_chicken"]  = { "minecraft:chicken", "farmersdelight:chicken_cuts" },
    ["c:foods/cooked_chicken"] = { "minecraft:cooked_chicken", "farmersdelight:cooked_chicken_cuts" },
    ["c:foods/raw_mutton"]   = { "minecraft:mutton", "farmersdelight:mutton_chops" },
    ["c:foods/cooked_mutton"]= { "minecraft:cooked_mutton", "farmersdelight:cooked_mutton_chops" },
    ["c:foods/safe_raw_fish"]= { "minecraft:cod", "minecraft:salmon", "farmersdelight:cod_slice", "farmersdelight:salmon_slice" },
    ["c:foods/raw_fishes"]   = { "minecraft:cod", "minecraft:salmon", "farmersdelight:cod_slice", "farmersdelight:salmon_slice" },
    ["c:foods/raw_cod"]      = { "minecraft:cod", "farmersdelight:cod_slice" },
    ["c:foods/raw_salmon"]   = { "minecraft:salmon", "farmersdelight:salmon_slice" },
    ["c:foods/cooked_fishes"]= { "minecraft:cooked_cod", "minecraft:cooked_salmon", "farmersdelight:cooked_cod_slice", "farmersdelight:cooked_salmon_slice" },
    ["c:foods/cooked_cod"]   = { "minecraft:cooked_cod", "farmersdelight:cooked_cod_slice" },
    ["c:foods/cooked_salmon"]= { "minecraft:cooked_salmon", "farmersdelight:cooked_salmon_slice" },
    ["c:foods/berry"]        = { "minecraft:sweet_berries", "minecraft:glow_berries", "ars_nouveau:sourceberry_bush" },
    ["c:mushrooms"]          = { "minecraft:brown_mushroom", "minecraft:red_mushroom" },
    ["c:tools/knife"]        = {
        "farmersdelight:netherite_knife", "farmersdelight:diamond_knife",
        "farmersdelight:iron_knife", "farmersdelight:flint_knife", "farmersdelight:golden_knife"
    },
    ["c:tools/knives"]       = {
        "farmersdelight:netherite_knife", "farmersdelight:diamond_knife",
        "farmersdelight:iron_knife", "farmersdelight:flint_knife", "farmersdelight:golden_knife"
    }
}

local unpackFn = table.unpack or unpack

local function deepCopy(val)
    if type(val) ~= "table" then return val end
    local out = {}
    for k, v in pairs(val) do out[deepCopy(k)] = deepCopy(v) end
    return out
end

local function sortedNumericKeys(tbl)
    local keys = {}
    for k in pairs(tbl or {}) do
        if type(k) == "number" then table.insert(keys, k) end
    end
    table.sort(keys)
    return keys
end

local function safeClock()
    if os and os.clock then
        local ok, c = pcall(os.clock)
        if ok and type(c) == "number" then return c end
    end
    return 0
end

local function safeEpochUtc()
    if os and os.epoch then
        local ok, ts = pcall(os.epoch, "utc")
        if ok and type(ts) == "number" then return ts end
    end
    return 0
end

local function safeComputerId()
    if os and os.getComputerID then
        local ok, id = pcall(os.getComputerID)
        if ok and id ~= nil then return id end
    end
    return 0
end

local function ensureParentDir(path)
    if not (fs and fs.getDir and fs.makeDir) then return end
    local okDir, dir = pcall(fs.getDir, path)
    if okDir and dir and dir ~= "" and dir ~= "." then
        if not (fs.exists and fs.exists(dir)) then
            pcall(fs.makeDir, dir)
        end
    end
end

local function readSerializedTable(path)
    if not (fs and fs.exists and fs.open and textutils and textutils.unserialize) then return nil end
    local okEx, exists = pcall(fs.exists, path)
    if not (okEx and exists) then return nil end
    local okO, f = pcall(fs.open, path, "r")
    if not (okO and f) then return nil end
    local okR, raw = pcall(f.readAll)
    pcall(f.close)
    if not (okR and type(raw) == "string" and #raw > 0) then return nil end
    local okU, tbl = pcall(textutils.unserialize, raw)
    if okU and type(tbl) == "table" then return tbl end
    return nil
end

local function writeSerializedTable(path, tbl, compact)
    if not (fs and fs.open and textutils and textutils.serialize) then
        return false, "fs/textutils unavailable"
    end
    ensureParentDir(path)
    local okS, raw
    if compact then okS, raw = pcall(textutils.serialize, tbl, { compact = true }) end
    if not (okS and type(raw) == "string") then
        okS, raw = pcall(textutils.serialize, tbl)
    end
    if not (okS and type(raw) == "string") then return false, "serialize failed" end
    local okO, f = pcall(fs.open, path, "w")
    if not (okO and f) then return false, "open failed: " .. tostring(path) end
    local okW, errW = pcall(f.write, raw)
    pcall(f.close)
    if not okW then return false, tostring(errW) end
    return true
end

local function callPeriph(name, method, ...)
    if not peripheral or type(name) ~= "string" or name == "" then
        return false, "no peripheral"
    end
    if peripheral.call then
        return pcall(peripheral.call, name, method, ...)
    end
    if peripheral.wrap then
        local okW, p = pcall(peripheral.wrap, name)
        if okW and type(p) == "table" and type(p[method]) == "function" then
            return pcall(p[method], ...)
        end
    end
    return false, "method unavailable"
end

local function isPeriphPresent(name)
    if not peripheral or type(name) ~= "string" or name == "" then return false end
    if peripheral.isPresent then
        local ok, p = pcall(peripheral.isPresent, name)
        if ok then return p == true end
    end
    if peripheral.getNames then
        local ok, names = pcall(peripheral.getNames)
        if ok and type(names) == "table" then
            for _, n in ipairs(names) do if n == name then return true end end
        end
    end
    return false
end

local function getPeriphTypes(name)
    local out = {}
    if not (peripheral and peripheral.getType) or type(name) ~= "string" or name == "" then return out end
    local r = { pcall(peripheral.getType, name) }
    if r[1] then
        for i = 2, #r do
            if type(r[i]) == "string" and r[i] ~= "" then table.insert(out, r[i]) end
        end
    end
    return out
end

local function hasPeriphType(name, target)
    if peripheral and peripheral.hasType then
        local ok, h = pcall(peripheral.hasType, name, target)
        if ok and h then return true end
    end
    for _, t in ipairs(getPeriphTypes(name)) do
        if t == target then return true end
    end
    return false
end

local function normalizeId(s)
    return (tostring(s or ""):lower():gsub("[_%s%-]", ""))
end

local function nameOrTypeContains(name, needle)
    local nn = normalizeId(needle)
    if type(name) == "string" then
        local ln = name:lower()
        if ln:find(needle, 1, true) or normalizeId(ln):find(nn, 1, true) then return true end
    end
    for _, t in ipairs(getPeriphTypes(name)) do
        local lt = t:lower()
        if lt:find(needle, 1, true) or normalizeId(lt):find(nn, 1, true) then return true end
    end
    return false
end

local function isCardinalDir(s)
    if type(s) ~= "string" then return false end
    local low = s:lower()
    for _, d in ipairs(KitchenCore.CARDINAL_DIRS) do
        if low == d then return true end
    end
    return false
end

local function shortItemName(m)
    local s = tostring(m or "?"):gsub("^#", "")
    s = s:gsub("^[%w_]+:", ""):gsub("^crops/", ""):gsub("^foods/", ""):gsub("^tools/", ""):gsub("^drinks/", "")
    return s
end
KitchenCore.shortItemName = shortItemName

local function normalizeKitchenRecipe(rawKey, rec)
    if type(rec) ~= "table" or type(rec.ingredients) ~= "table" then return nil, nil end
    local rKey = tostring(rawKey or rec.result or rec.name or "")
    local station = tostring(rec.station or "cooking_pot")
    if rKey == "" or (station ~= "cooking_pot" and station ~= "cutting_board" and station ~= "smoking" and station ~= "craft_turtle") then
        return nil, nil
    end
    local normIngs, calcTotal, distinct = {}, 0, 0
    for k, v in pairs(rec.ingredients) do
        local n = math.floor(tonumber(v) or 0)
        if type(k) == "string" and k ~= "" and n > 0 then
            normIngs[k] = n
            calcTotal = calcTotal + n
            distinct = distinct + 1
        end
    end
    if calcTotal == 0 then return nil, nil end
    local normGrid = nil
    if type(rec.grid) == "table" then
        normGrid = {}
        for slotK, itemV in pairs(rec.grid) do
            local sNum = tonumber(slotK)
            if sNum and sNum >= 1 and sNum <= 16 and type(itemV) == "string" and itemV ~= "" then
                normGrid[sNum] = itemV
            end
        end
        if next(normGrid) == nil then normGrid = nil end
    end
    local container = (type(rec.container) == "string" and rec.container ~= "") and rec.container or ""
    return rKey, {
        key           = rKey,
        name          = tostring(rec.name or rKey),
        result        = tostring(rec.result or rKey),
        resultCount   = math.max(1, math.floor(tonumber(rec.resultCount) or 1)),
        station       = station,
        category      = tostring(rec.category or "Ana Yemekler"),
        price         = math.max(0, math.floor(tonumber(rec.price) or 15)),
        onMenu        = (rec.onMenu ~= false),
        container     = container,
        totalCount    = tonumber(rec.totalCount) or calcTotal,
        distinctCount = distinct + (container ~= "" and 1 or 0),
        ingredients   = normIngs,
        grid          = normGrid
    }
end

function KitchenCore.new(opts)
    opts = opts or {}
    local self = setmetatable({}, KitchenCore)

    self.configPath = opts.configPath or KitchenCore.CONFIG_PATH
    self.recipesPath = opts.recipesPath or KitchenCore.RECIPES_PATH
    self.cfg = deepCopy(KitchenCore.DEFAULT_CONFIG)
    self.recipes = {}
    self._sortedRecipes = nil
    self._resultIndex = nil
    self.tagCache = {}

    self.paused = false
    self.status = "IDLE"
    self.lastError = nil
    self.lastAction = "Hazir"
    self.totalCustomerDishes = 0
    self.totalAutocraftDishes = 0
    self.lastDish = nil

    -- Active station jobs: { cooking_pot = job, cutting_board = job, smoking = job }
    self.stationJobs = {}
    -- Pending customer micro-tasks queued in order: { { recipe, dest="CUSTOMER"|"INTERNAL", orderId, ... }, ... }
    self.taskQueue = {}
    -- Active customer orders: { [orderId] = { id, customer, expectedItems = {[result]=qty}, deliveredItems = {[result]=qty}, state } }
    self.customerOrders = {}
    -- Items inside inputName reserved for customer/internal tasks so AE2 Autocraft never touches them
    self.customerReserved = {}
    -- Items inside inputName reserved for queued AE2 Autocraft batches while a station is busy
    self.lastAutocraftReserved = {}

    self.onOrderDelivered = opts.onOrderDelivered
    self.onOrderFailed = opts.onOrderFailed
    self.rednetModemName = nil
    self.lastHeartbeatClock = -999
    self.heartbeatInterval = 10.0

    self.availability = {}
    self.availabilityKnown = false
    self.availabilityAt = -999
    self._availKnife = nil
    self._planCraftable = nil
    self.pendingMeExports = {}
    self.lastMeExportPoll = -999
    self._craftJobSeq = 0

    if opts.autoLoad ~= false then
        self:loadConfig()
        self:loadRecipes()
    end
    if next(self.recipes) == nil and opts.autoImportDefault ~= false then
        local imp = self:importDefaultRecipes({ overwrite = false })
        if imp > 0 then
            self.lastAction = tostring(imp) .. " mutfak tarifi yuklendi"
        end
    end

    if type(opts.config) == "table" then
        for k, v in pairs(opts.config) do
            if k == "stations" and type(v) == "table" then
                for sk, sv in pairs(v) do self.cfg.stations[sk] = deepCopy(sv) end
            else
                self.cfg[k] = deepCopy(v)
            end
        end
    end
    self._lastCuttingRedstone = nil
    self:setCuttingRedstone(true, true)
    self.cfg.stations = self.cfg.stations or deepCopy(KitchenCore.DEFAULT_CONFIG.stations)
    return self
end

function KitchenCore:loadConfig()
    local loaded = readSerializedTable(self.configPath)
    if type(loaded) == "table" then
        for k, v in pairs(loaded) do
            if k == "stations" and type(v) == "table" then
                self.cfg.stations = deepCopy(KitchenCore.DEFAULT_CONFIG.stations)
                for sk, sv in pairs(v) do self.cfg.stations[sk] = deepCopy(sv) end
            else
                self.cfg[k] = deepCopy(v)
            end
        end
        self.cfg.stations = self.cfg.stations or deepCopy(KitchenCore.DEFAULT_CONFIG.stations)
        return true
    end
    return false
end

function KitchenCore:saveConfig()
    return writeSerializedTable(self.configPath, self.cfg, false)
end

function KitchenCore:loadRecipes()
    local loaded = readSerializedTable(self.recipesPath)
    if type(loaded) == "table" then
        local clean = {}
        for k, rec in pairs(loaded) do
            local rKey, norm = normalizeKitchenRecipe(k, rec)
            if rKey and norm then clean[rKey] = norm end
        end
        self.recipes = clean
        self._sortedRecipes = nil
        self._resultIndex = nil
        return true
    end
    return false
end

function KitchenCore:saveRecipes()
    return writeSerializedTable(self.recipesPath, self.recipes, true)
end

function KitchenCore:importDefaultRecipes(opts)
    opts = opts or {}
    local paths = opts.path and { opts.path } or KitchenCore.DEFAULT_RECIPES_PATHS
    local src, usedPath = nil, nil
    for _, p in ipairs(paths) do
        local d = readSerializedTable(p)
        if type(d) == "table" then src, usedPath = d, p; break end
    end
    if not src then
        return 0, "Varsayilan mutfak veritabani bulunamadi (data/kitchen_recipes_default.db)"
    end
    local wasEmpty = (next(self.recipes) == nil)
    local imported = 0
    for rawKey, rec in pairs(src) do
        local rKey, norm = normalizeKitchenRecipe(rawKey, rec)
        if rKey and norm and (opts.overwrite or self.recipes[rKey] == nil) then
            self.recipes[rKey] = norm
            imported = imported + 1
        end
    end
    if imported > 0 then
        self._sortedRecipes = nil
        self._resultIndex = nil
        local copied = false
        if wasEmpty and not opts.overwrite and usedPath and fs and fs.copy and fs.exists and not fs.exists(self.recipesPath) then
            ensureParentDir(self.recipesPath)
            copied = (pcall(fs.copy, usedPath, self.recipesPath) == true)
        end
        if not copied then self:saveRecipes() end
    end
    return imported, nil, usedPath
end

function KitchenCore:getSortedRecipes()
    if self._sortedRecipes then return self._sortedRecipes end
    local list = {}
    for _, rec in pairs(self.recipes) do table.insert(list, rec) end
    table.sort(list, function(a, b)
        if (a.distinctCount or 0) ~= (b.distinctCount or 0) then
            return (a.distinctCount or 0) > (b.distinctCount or 0)
        end
        if (a.totalCount or 0) ~= (b.totalCount or 0) then
            return (a.totalCount or 0) > (b.totalCount or 0)
        end
        if a.station ~= b.station then
            -- Prefer cooking_pot > smoking > cutting_board > craft_turtle
            local rank = { cooking_pot = 3, smoking = 2, cutting_board = 1, craft_turtle = 0 }
            return (rank[a.station] or 0) > (rank[b.station] or 0)
        end
        return tostring(a.name or "") < tostring(b.name or "")
    end)
    self._sortedRecipes = list
    return list
end

function KitchenCore:getMenuItems(opts)
    local onlyAvail = opts and opts.onlyAvailable and (self.cfg.hideUnavailable ~= false)
    local byCat = {}
    local catOrder = { "Ana Yemekler", "Corba & Yahni", "Izgara & Tutsu", "Icecek & Tatli", "Tatli & Dilim", "Hazirlik (Kesme)" }
    local seenCats = {}
    for _, rec in pairs(self.recipes) do
        if rec.onMenu and (not onlyAvail or self:isRecipeAvailable(rec.key)) then
            local c = rec.category or "Ana Yemekler"
            if not byCat[c] then
                byCat[c] = {}
                if not seenCats[c] then
                    seenCats[c] = true
                    local known = false
                    for _, kc in ipairs(catOrder) do if kc == c then known = true; break end end
                    if not known then table.insert(catOrder, c) end
                end
            end
            table.insert(byCat[c], rec)
        end
    end
    local menu = {}
    for _, cat in ipairs(catOrder) do
        local items = byCat[cat]
        if items and #items > 0 then
            table.sort(items, function(a, b) return a.name < b.name end)
            table.insert(menu, { type = "category", name = cat })
            for _, r in ipairs(items) do
                table.insert(menu, {
                    type     = "item",
                    id       = r.key,
                    name     = r.name,
                    price    = r.price,
                    result   = r.result,
                    station  = r.station,
                    category = cat
                })
            end
        end
    end
    return menu
end

function KitchenCore:findRecipesProducing(itemIdOrMatcher)
    local matches = {}
    for _, rec in ipairs(self:getSortedRecipes()) do
        if rec.result == itemIdOrMatcher or self:itemMatchesMatcher(rec.result, itemIdOrMatcher) then
            table.insert(matches, rec)
        end
    end
    return matches
end

--==============================================================================
-- Tag Caching, Peripheral Discovery & ME Bridge Helpers
--==============================================================================

local function ingestRawTags(targetSet, rawTags)
    if type(rawTags) ~= "table" then return end
    for k, v in pairs(rawTags) do
        if type(k) == "string" and v then
            local clean = k:gsub("^item:", ""):gsub("^minecraft:item/", ""):gsub("^#", "")
            targetSet[clean] = true
        elseif type(k) == "number" and type(v) == "string" then
            local clean = v:gsub("^item:", ""):gsub("^minecraft:item/", ""):gsub("^#", "")
            targetSet[clean] = true
        end
    end
end

function KitchenCore:ensureItemTags(periphName, slot, itemName)
    if type(itemName) ~= "string" or itemName == "" then return nil end
    if self.tagCache[itemName] ~= nil then return self.tagCache[itemName] end
    local tags = {}
    if type(periphName) == "string" and periphName ~= "" and slot then
        local okD, det = callPeriph(periphName, "getItemDetail", slot)
        if okD and type(det) == "table" and type(det.tags) == "table" then
            ingestRawTags(tags, det.tags)
        end
    end
    self.tagCache[itemName] = tags
    return tags
end

function KitchenCore:cacheInventoryTags(periphName, invSlots)
    for _, slot in ipairs(sortedNumericKeys(invSlots)) do
        local inf = invSlots[slot]
        if inf and inf.name and self.tagCache[inf.name] == nil then
            self:ensureItemTags(periphName, slot, inf.name)
        end
    end
end

function KitchenCore:itemMatchesMatcher(itemName, matcher, optRawTags)
    if type(itemName) ~= "string" or type(matcher) ~= "string" then return false end
    if matcher:sub(1, 1) ~= "#" then
        return itemName == matcher
    end
    local tagName = matcher:sub(2)
    if optRawTags then
        local tmp = self.tagCache[itemName] or {}
        ingestRawTags(tmp, optRawTags)
        self.tagCache[itemName] = tmp
    end
    local cached = self.tagCache[itemName]
    if type(cached) == "table" and cached[tagName] == true then
        return true
    end
    local aliases = COMMON_FOOD_TAG_ALIASES[tagName]
    if aliases then
        for _, cand in ipairs(aliases) do
            if cand == itemName then return true end
        end
    end
    return false
end

function KitchenCore:discoverPeripherals()
    local res = {
        cookingPots = {},
        cuttingBoards = {},
        deployers = {},
        depots = {},
        smokers = {},
        meBridges = {},
        ae2Providers = {},
        turtles = {},
        redstoneRelays = {},
        inventories = {},
        wirelessModems = {},
        monitors = {}
    }
    if not (peripheral and peripheral.getNames) then return res end
    local ok, names = pcall(peripheral.getNames)
    if not (ok and type(names) == "table") then return res end

    local seen = {}
    for _, name in ipairs(names) do
        if not seen[name] then
            seen[name] = true
            local isPot = nameOrTypeContains(name, "cooking_pot")
            local isBoard = nameOrTypeContains(name, "cutting_board")
            local isDeployer = nameOrTypeContains(name, "deployer")
            local isDepot = nameOrTypeContains(name, "depot")
            local isSmoker = nameOrTypeContains(name, "smoker")
            local isProvider = nameOrTypeContains(name, "pattern_provider")
            local isMe = nameOrTypeContains(name, "mebridge") or hasPeriphType(name, "meBridge") or hasPeriphType(name, "me_bridge")
            local isTurtle = hasPeriphType(name, "turtle") or nameOrTypeContains(name, "turtle")
            local isRelay = hasPeriphType(name, "redstone_relay") or nameOrTypeContains(name, "redstone_relay")

            if hasPeriphType(name, "monitor") then
                table.insert(res.monitors, name)
            elseif hasPeriphType(name, "modem") then
                local okW, isW = callPeriph(name, "isWireless")
                if okW and isW then table.insert(res.wirelessModems, name) end
            elseif isMe then
                table.insert(res.meBridges, name)
            elseif isTurtle then
                table.insert(res.turtles, name)
            elseif isRelay then
                table.insert(res.redstoneRelays, name)
            elseif isPot then
                table.insert(res.cookingPots, name)
            elseif isBoard then
                table.insert(res.cuttingBoards, name)
            elseif isDeployer then
                table.insert(res.deployers, name)
            elseif isDepot then
                table.insert(res.depots, name)
            elseif isSmoker then
                table.insert(res.smokers, name)
            elseif isProvider then
                table.insert(res.ae2Providers, name)
            elseif hasPeriphType(name, "inventory") or nameOrTypeContains(name, "barrel") or nameOrTypeContains(name, "chest") or nameOrTypeContains(name, "ingredient_buffer") then
                table.insert(res.inventories, name)
            end
        end
    end

    for _, tbl in pairs(res) do table.sort(tbl) end
    return res
end

function KitchenCore:getMeBridgeName()
    local cur = self.cfg.meBridgeName
    if type(cur) == "string" and cur ~= "" and isPeriphPresent(cur) then return cur end
    local disc = self:discoverPeripherals()
    if #disc.meBridges > 0 then
        self.cfg.meBridgeName = disc.meBridges[1]
        return disc.meBridges[1]
    end
    return nil
end

function KitchenCore:getMeStock()
    local stock, craftable = {}, {}
    local meName = self:getMeBridgeName()
    if not meName then return stock, craftable, false end

    local list = nil
    local okL, resL = callPeriph(meName, "listItems")
    if okL and type(resL) == "table" then
        list = resL
    else
        local okG, resG = callPeriph(meName, "getItems")
        if okG and type(resG) == "table" then list = resG end
    end
    if type(list) == "table" then
        for _, it in pairs(list) do
            if type(it) == "table" then
                local id = it.name or it.id
                local cnt = tonumber(it.amount or it.count) or 0
                if type(id) == "string" and id ~= "" then
                    if it.tags then
                        local tset = self.tagCache[id] or {}
                        ingestRawTags(tset, it.tags)
                        self.tagCache[id] = tset
                    end
                    if cnt > 0 then stock[id] = (stock[id] or 0) + cnt end
                    if it.isCraftable then craftable[id] = true end
                end
            end
        end
    end

    local okC, cList = callPeriph(meName, "listCraftableItems")
    if not (okC and type(cList) == "table") then
        okC, cList = callPeriph(meName, "getCraftableItems")
    end
    if okC and type(cList) == "table" then
        for _, it in pairs(cList) do
            if type(it) == "table" and (it.name or it.id) then
                craftable[it.name or it.id] = true
            end
        end
    end
    return stock, craftable, true
end

local function extractMovedCount(ok, res)
    if not ok then return 0 end
    if type(res) == "number" then return math.max(0, math.floor(res)) end
    if type(res) == "table" then return math.max(0, math.floor(tonumber(res.count or res.amount) or 0)) end
    return 0
end

function KitchenCore:exportFromMe(itemName, count)
    local meName = self:getMeBridgeName()
    if not meName or count <= 0 then return 0 end
    local target = (type(self.cfg.meExportTarget) == "string" and self.cfg.meExportTarget ~= "")
        and self.cfg.meExportTarget or self.cfg.inputName
    if type(target) ~= "string" or target == "" then return 0 end

    local filter = { name = itemName, count = count }
    if isCardinalDir(target) then
        local ok1, r1 = callPeriph(meName, "exportItem", filter, target)
        local m1 = extractMovedCount(ok1, r1)
        if m1 > 0 then return m1 end
        local ok2, r2 = callPeriph(meName, "exportItemToPeripheral", filter, target)
        return extractMovedCount(ok2, r2)
    else
        local ok1, r1 = callPeriph(meName, "exportItemToPeripheral", filter, target)
        local m1 = extractMovedCount(ok1, r1)
        if m1 > 0 then return m1 end
        local ok2, r2 = callPeriph(meName, "exportItem", filter, target)
        return extractMovedCount(ok2, r2)
    end
end

function KitchenCore:importToMe(itemName, count, srcTarget)
    local meName = self:getMeBridgeName()
    if not meName or count <= 0 then return 0 end
    local src = srcTarget or self.cfg.meExportTarget or self.cfg.inputName
    if type(src) ~= "string" or src == "" then return 0 end
    local filter = { name = itemName, count = count }
    if isCardinalDir(src) then
        local ok1, r1 = callPeriph(meName, "importItem", filter, src)
        local m1 = extractMovedCount(ok1, r1)
        if m1 > 0 then return m1 end
        local ok2, r2 = callPeriph(meName, "importItemFromPeripheral", filter, src)
        return extractMovedCount(ok2, r2)
    else
        local ok1, r1 = callPeriph(meName, "importItemFromPeripheral", filter, src)
        local m1 = extractMovedCount(ok1, r1)
        if m1 > 0 then return m1 end
        local ok2, r2 = callPeriph(meName, "importItem", filter, src)
        return extractMovedCount(ok2, r2)
    end
end

function KitchenCore:requestMeCraft(itemName, count)
    local meName = self:getMeBridgeName()
    if not meName or type(itemName) ~= "string" or itemName == "" or (tonumber(count) or 0) <= 0 then
        return false
    end
    local ok, res = callPeriph(meName, "craftItem", { name = itemName, count = math.max(1, math.floor(count)) })
    if not ok then return false end
    if res == false or res == nil then return false end
    return true
end

function KitchenCore:findCraftableMatch(matcher, craftableMap)
    if type(craftableMap) ~= "table" or type(matcher) ~= "string" or matcher == "" then return nil end
    if matcher:sub(1, 1) ~= "#" then
        return craftableMap[matcher] and matcher or nil
    end
    local tagName = matcher:sub(2)
    local aliases = COMMON_FOOD_TAG_ALIASES[tagName]
    if aliases then
        for _, cand in ipairs(aliases) do
            if craftableMap[cand] then return cand end
        end
    end
    local keys = {}
    for k, v in pairs(craftableMap) do
        if v then table.insert(keys, k) end
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
        if self:itemMatchesMatcher(k, matcher) then return k end
    end
    return nil
end

--==============================================================================
-- Inventory & Station Status Helpers
--==============================================================================

function KitchenCore:getInventoryCounts(periphName)
    local counts, slots, total = {}, {}, 0
    if type(periphName) ~= "string" or periphName == "" or not isPeriphPresent(periphName) then
        return counts, slots, 0, false
    end
    local ok, listTbl = callPeriph(periphName, "list")
    if not ok or type(listTbl) ~= "table" then
        return counts, slots, 0, false
    end
    for slot, item in pairs(listTbl) do
        local sNum = tonumber(slot)
        if sNum and type(item) == "table" and type(item.name) == "string" then
            local cnt = math.floor(tonumber(item.count) or 0)
            if cnt > 0 then
                slots[sNum] = { name = item.name, count = cnt, nbt = item.nbt }
                counts[item.name] = (counts[item.name] or 0) + cnt
                total = total + cnt
            end
        end
    end
    return counts, slots, total, true
end

local function pushStackFlexible(srcPeriph, dstPeriph, fromSlot, count, toSlot)
    if count <= 0 or type(dstPeriph) ~= "string" or dstPeriph == "" or not isPeriphPresent(dstPeriph) then
        return 0
    end
    local okP, mv = callPeriph(srcPeriph, "pushItems", dstPeriph, fromSlot, count, toSlot)
    local got = (okP and tonumber(mv)) or 0
    if got > 0 then return got end
    local okPull, pl = callPeriph(dstPeriph, "pullItems", srcPeriph, fromSlot, count, toSlot)
    return (okPull and tonumber(pl)) or 0
end

function KitchenCore:setCuttingRedstone(lockStop, force)
    local st = self.cfg and self.cfg.stations or {}
    local relay = st.cuttingRelay
    if type(relay) ~= "string" or relay == "" then return end
    local isStop = (lockStop == true)
    local outVal = isStop
    if self.cfg.cuttingRelayInvert == true then
        outVal = not isStop
    end
    if not force and self._lastCuttingRedstone == outVal then return end
    self._lastCuttingRedstone = outVal

    local localSides = { top = true, bottom = true, front = true, back = true, left = true, right = true }
    if localSides[relay] then
        if redstone and redstone.setOutput then
            pcall(redstone.setOutput, relay, outVal)
        end
        return
    end
    if not isPeriphPresent(relay) then return end
    local sideCfg = self.cfg.cuttingRelaySide or "all"
    if sideCfg == "all" then
        for _, s in ipairs({ "top", "bottom", "front", "back", "left", "right" }) do
            callPeriph(relay, "setOutput", s, outVal)
        end
    else
        callPeriph(relay, "setOutput", sideCfg, outVal)
    end
end

function KitchenCore:isStationReady(stationType)
    local st = self.cfg.stations or {}
    if stationType == "cooking_pot" then
        return isPeriphPresent(st.potTop) and isPeriphPresent(st.potSide)
    elseif stationType == "cutting_board" then
        return isPeriphPresent(st.cuttingBoard) and isPeriphPresent(st.knifeDeployer)
    elseif stationType == "smoking" then
        if st.smokeDepot and st.smokeDepot ~= "" and isPeriphPresent(st.smokeDepot) then
            return true
        end
        return isPeriphPresent(st.smokerTop) and isPeriphPresent(st.smokerBottom)
    elseif stationType == "craft_turtle" then
        return type(st.craftTurtle) == "string" and st.craftTurtle ~= "" and isPeriphPresent(st.craftTurtle)
    end
    return false
end

function KitchenCore:getKitchenStatus()
    local st = self.cfg.stations or {}
    local _, _, inCnt, inOk = self:getInventoryCounts(self.cfg.inputName)
    local _, _, custCnt, custOk = self:getInventoryCounts(self.cfg.customerBarrel)
    local meName = self:getMeBridgeName()
    return {
        inputOk        = inOk,
        inputCount     = inCnt,
        customerOk     = custOk,
        customerCount  = custCnt,
        ae2Ok          = isPeriphPresent(self.cfg.ae2Name),
        meBridgeOk     = (meName ~= nil and isPeriphPresent(meName)),
        meBridgeName   = meName,
        potOk          = self:isStationReady("cooking_pot"),
        potBusy        = (self.stationJobs.cooking_pot ~= nil),
        boardOk        = self:isStationReady("cutting_board"),
        boardBusy      = (self.stationJobs.cutting_board ~= nil),
        smokerOk       = self:isStationReady("smoking"),
        smokerBusy     = (self.stationJobs.smoking ~= nil),
        turtleOk       = self:isStationReady("craft_turtle"),
        turtleBusy     = (self.stationJobs.craft_turtle ~= nil),
        queuedTasks    = #self.taskQueue,
        pendingMeCount = #self.pendingMeExports
    }
end

--==============================================================================
-- Customer Order Planner (ME Bridge Stock + Recursive Sub-Recipes)
--==============================================================================

local function pickFromPool(self, pool, matcher, needed)
    local picks = {}
    if needed <= 0 then return picks, 0 end
    if matcher:sub(1, 1) ~= "#" then
        local avail = pool[matcher] or 0
        if avail > 0 then
            local take = math.min(avail, needed)
            pool[matcher] = avail - take
            needed = needed - take
            table.insert(picks, { name = matcher, count = take })
        end
        return picks, needed
    end
    local names = {}
    for k, v in pairs(pool) do if v > 0 then table.insert(names, k) end end
    table.sort(names)
    for _, name in ipairs(names) do
        local avail = pool[name] or 0
        if avail > 0 and self:itemMatchesMatcher(name, matcher) then
            local take = math.min(avail, needed)
            pool[name] = avail - take
            needed = needed - take
            table.insert(picks, { name = name, count = take })
            if needed <= 0 then break end
        end
    end
    return picks, needed
end

function KitchenCore:isHopperPotIncompatible(rec)
    if type(rec) ~= "table" or rec.station ~= "cooking_pot" then return false end
    local potTop = self.cfg and self.cfg.stations and self.cfg.stations.potTop
    if not nameOrTypeContains(potTop, "hopper") then return false end
    for _, qty in pairs(rec.ingredients or {}) do
        if (tonumber(qty) or 0) > 1 then
            return true
        end
    end
    return false
end

function KitchenCore:planCustomerRecipe(rec, qty, simMePool, exportsOut, tasksOut, depth, meCraftsOut, visited)
    depth = depth or 0
    if depth > 4 then return false, "Tarif derinligi asildi: " .. tostring(rec.name) end
    visited = visited or {}
    if visited[rec.key] then return false, "Dongusel tarif: " .. tostring(rec.name) end
    if self:isHopperPotIncompatible(rec) then
        return false, "Hopper ayni malzemeden 2+ desteklemez: " .. tostring(rec.name)
    end
    if not self:isStationReady(rec.station) then
        return false, "Istasyon hazir degil: " .. tostring(rec.station)
    end
    meCraftsOut = meCraftsOut or {}

    local branchVis = {}
    for k, v in pairs(visited) do branchVis[k] = v end
    branchVis[rec.key] = true

    local runs = math.max(1, math.ceil(qty / math.max(1, rec.resultCount or 1)))
    for _ = 1, runs do
        -- Ensure Knife is in Deployer or ME for cutting_board
        if rec.station == "cutting_board" then
            local hasKnife
            if self._availKnife ~= nil then
                hasKnife = self._availKnife
            else
                local depName = self.cfg.stations and self.cfg.stations.knifeDeployer
                local _, depSlots = self:getInventoryCounts(depName)
                hasKnife = (depSlots[1] ~= nil and depSlots[1].count > 0)
                if not hasKnife then
                    local _, inSlots = self:getInventoryCounts(self.cfg.inputName)
                    self:cacheInventoryTags(self.cfg.inputName, inSlots)
                    for _, inf in pairs(inSlots) do
                        if self:itemMatchesMatcher(inf.name, "#c:tools/knife") then
                            hasKnife = true; break
                        end
                    end
                end
            end
            if not hasKnife then
                for expName, expCnt in pairs(exportsOut) do
                    if expCnt > 0 and self:itemMatchesMatcher(expName, "#c:tools/knife") then
                        hasKnife = true; break
                    end
                end
            end
            if not hasKnife then
                local kPicks, kRem = pickFromPool(self, simMePool, "#c:tools/knife", 1)
                if kRem > 0 then
                    return false, "Bicak eksik (#c:tools/knife)"
                end
                for _, p in ipairs(kPicks) do
                    exportsOut[p.name] = (exportsOut[p.name] or 0) + p.count
                end
            end
        end

        -- Helper to resolve a single missing item/matcher via local sub-recipes OR AE2 autocraft fallback
        local function resolveMissingMatcher(matcher, remNeeded, errPrefix)
            local subCandidates = self:findRecipesProducing(matcher)
            for _, subRec in ipairs(subCandidates) do
                if not branchVis[subRec.key] and not self:isHopperPotIncompatible(subRec) and self:isStationReady(subRec.station) then
                    local snapPool = deepCopy(simMePool)
                    local snapExp = deepCopy(exportsOut)
                    local snapMe = deepCopy(meCraftsOut)
                    local snapTasks = {}
                    local okSub = self:planCustomerRecipe(subRec, remNeeded, snapPool, snapExp, snapTasks, depth + 1, snapMe, branchVis)
                    if okSub then
                        for k in pairs(simMePool) do simMePool[k] = nil end
                        for k, v in pairs(snapPool) do simMePool[k] = v end
                        for k in pairs(exportsOut) do exportsOut[k] = nil end
                        for k, v in pairs(snapExp) do exportsOut[k] = v end
                        for k in pairs(meCraftsOut) do meCraftsOut[k] = nil end
                        for k, v in pairs(snapMe) do meCraftsOut[k] = v end
                        for _, st in ipairs(snapTasks) do
                            st.dest = "INTERNAL"
                            table.insert(tasksOut, st)
                        end
                        local produced = math.ceil(remNeeded / math.max(1, subRec.resultCount or 1)) * (subRec.resultCount or 1)
                        local leftover = produced - remNeeded
                        if leftover > 0 then
                            simMePool[subRec.result] = (simMePool[subRec.result] or 0) + leftover
                        end
                        return true
                    end
                end
            end
            if self.cfg.useMeAutocraft ~= false and self._planCraftable then
                local cand = self:findCraftableMatch(matcher, self._planCraftable)
                if cand then
                    meCraftsOut[cand] = (meCraftsOut[cand] or 0) + remNeeded
                    return true
                end
            end
            return false, errPrefix .. tostring(matcher)
        end

        -- Container (bowl / bottle / pumpkin)
        if rec.container and rec.container ~= "" then
            local cPicks, cRem = pickFromPool(self, simMePool, rec.container, 1)
            for _, p in ipairs(cPicks) do
                exportsOut[p.name] = (exportsOut[p.name] or 0) + p.count
            end
            if cRem > 0 then
                local okCont, errCont = resolveMissingMatcher(rec.container, cRem, "Kap eksik: ")
                if not okCont then return false, errCont end
            end
        end

        -- Ingredients (with automatic sub-recipe + Crafty Turtle + AE2 autocraft fallback!)
        for matcher, reqCnt in pairs(rec.ingredients) do
            local picks, rem = pickFromPool(self, simMePool, matcher, reqCnt)
            for _, p in ipairs(picks) do
                exportsOut[p.name] = (exportsOut[p.name] or 0) + p.count
            end
            if rem > 0 then
                local okSub, errSub = resolveMissingMatcher(matcher, rem, "Malzeme eksik: ")
                if not okSub then return false, errSub end
            end
        end

        table.insert(tasksOut, {
            recipe = rec,
            dest   = "CUSTOMER"
        })
    end
    return true, nil
end

function KitchenCore:listMissingForRecipe(rec, pool, fallbackErr)
    local missing = {}
    local seen = {}
    local function addMiss(s)
        if type(s) == "string" and s ~= "" and not seen[s] then
            seen[s] = true
            table.insert(missing, s)
        end
    end

    if not self:isStationReady(rec.station) then
        local stNames = {
            cooking_pot   = "Cooking Pot",
            cutting_board = "Kesme Tahtasi",
            smoking       = "Smoker",
            craft_turtle  = "Crafty Turtle"
        }
        addMiss("Istasyon: " .. (stNames[rec.station] or tostring(rec.station)))
    end

    local function canCraftOrSub(matcher, remNeeded)
        for _, sub in ipairs(self:findRecipesProducing(matcher)) do
            if sub.key ~= rec.key and not self:isHopperPotIncompatible(sub) and self:isStationReady(sub.station) and self:planCustomerRecipe(sub, remNeeded, deepCopy(pool or {}), {}, {}, 1, {}, { [rec.key] = true }) then
                return true
            end
        end
        if self.cfg.useMeAutocraft ~= false and self._planCraftable and self:findCraftableMatch(matcher, self._planCraftable) then
            return true
        end
        return false
    end

    local sim = deepCopy(pool or {})
    if rec.container and rec.container ~= "" then
        local _, cRem = pickFromPool(self, sim, rec.container, 1)
        if cRem > 0 and not canCraftOrSub(rec.container, cRem) then
            addMiss(shortItemName(rec.container))
        end
    end

    if rec.station == "cutting_board" and self._availKnife == false then
        local _, kRem = pickFromPool(self, deepCopy(sim), "#c:tools/knife", 1)
        if kRem > 0 then
            addMiss("bicak")
        end
    end

    local ingKeys = {}
    for m in pairs(rec.ingredients) do table.insert(ingKeys, m) end
    table.sort(ingKeys)
    for _, matcher in ipairs(ingKeys) do
        local cnt = rec.ingredients[matcher]
        local _, rem = pickFromPool(self, sim, matcher, cnt)
        if rem > 0 and not canCraftOrSub(matcher, rem) then
            addMiss((rem > 1 and (rem .. "x ") or "") .. shortItemName(matcher))
        end
    end

    if #missing == 0 and fallbackErr then
        addMiss(fallbackErr)
    end
    return missing
end

function KitchenCore:refreshAvailability(force)
    local now = safeClock()
    local interval = tonumber(self.cfg.availabilityRefresh) or 10
    if not force and self.availabilityKnown and (now - self.availabilityAt) < interval then
        local readyCnt, missingCnt = 0, 0
        for _, rec in pairs(self.recipes) do
            if rec.onMenu then
                local a = self.availability[rec.key]
                if self:isRecipeAvailable(rec.key) then
                    readyCnt = readyCnt + 1
                elseif not (a and a.hopperExcluded) then
                    missingCnt = missingCnt + 1
                end
            end
        end
        return readyCnt, missingCnt
    end

    local stock, craftable, meOk = self:getMeStock()
    local pool = deepCopy(stock)
    if not meOk then
        local inCounts, _, _, inOk = self:getInventoryCounts(self.cfg.inputName)
        if not inOk then
            self.availabilityKnown = false
            self.availability = {}
            self.availabilityAt = now
            return 0, 0
        end
        for iname, cnt in pairs(inCounts) do
            local free = math.max(0, cnt - (self.customerReserved[iname] or 0))
            if free > 0 then pool[iname] = (pool[iname] or 0) + free end
        end
    end

    -- Compute knife presence once per pass so cutting_board checks do no per-recipe peripheral calls
    local knifeFound = false
    local depName = self.cfg.stations and self.cfg.stations.knifeDeployer
    if type(depName) == "string" and depName ~= "" and isPeriphPresent(depName) then
        local _, depSlots = self:getInventoryCounts(depName)
        if depSlots[1] and depSlots[1].count > 0 then knifeFound = true end
    end
    if not knifeFound and type(self.cfg.inputName) == "string" and self.cfg.inputName ~= "" and isPeriphPresent(self.cfg.inputName) then
        local _, inSlots = self:getInventoryCounts(self.cfg.inputName)
        self:cacheInventoryTags(self.cfg.inputName, inSlots)
        for _, inf in pairs(inSlots) do
            if self:itemMatchesMatcher(inf.name, "#c:tools/knife") then knifeFound = true; break end
        end
    end
    if not knifeFound then
        for itemName, cnt in pairs(pool) do
            if cnt > 0 and self:itemMatchesMatcher(itemName, "#c:tools/knife") then
                knifeFound = true; break
            end
        end
    end

    self._availKnife = knifeFound
    self._planCraftable = (meOk and self.cfg.useMeAutocraft ~= false) and craftable or nil
    local result = {}
    local readyCnt, missingCnt = 0, 0
    local okLoop, loopErr = pcall(function()
        for key, rec in pairs(self.recipes) do
            if self.cfg.useMeStockFirst and meOk and (stock[rec.result] or 0) > 0 then
                result[key] = { ok = true, fromStock = true }
                if rec.onMenu then readyCnt = readyCnt + 1 end
            else
                local planTasks, planMeCrafts = {}, {}
                local okPlan, errPlan = self:planCustomerRecipe(rec, 1, deepCopy(pool), {}, planTasks, 0, planMeCrafts, {})
                if okPlan then
                    result[key] = {
                        ok = true,
                        viaCraft = (#planTasks > 1),
                        viaMeCraft = (next(planMeCrafts) ~= nil)
                    }
                    if rec.onMenu then readyCnt = readyCnt + 1 end
                elseif self.cfg.useMeAutocraft ~= false and meOk and craftable[rec.result] then
                    result[key] = { ok = true, viaMeCraft = true }
                    if rec.onMenu then readyCnt = readyCnt + 1 end
                elseif self:isHopperPotIncompatible(rec) then
                    result[key] = { ok = false, missing = {}, hopperExcluded = true }
                else
                    result[key] = { ok = false, missing = self:listMissingForRecipe(rec, pool, errPlan) }
                    if rec.onMenu then missingCnt = missingCnt + 1 end
                end
            end
        end
    end)
    self._availKnife = nil
    self._planCraftable = nil
    if not okLoop then
        self.availabilityKnown = false
        self.availability = {}
        self.availabilityAt = safeClock()
        error(loopErr)
    end

    self.availability = result
    self.availabilityKnown = true
    self.availabilityAt = safeClock()
    return readyCnt, missingCnt
end

function KitchenCore:isRecipeAvailable(key)
    if not self.availabilityKnown then return true end
    local a = self.availability[key]
    return (a == nil) or (a.ok == true)
end

function KitchenCore:enqueueCustomerOrder(orderSpec)
    if type(orderSpec) ~= "table" or type(orderSpec.items) ~= "table" or #orderSpec.items == 0 then
        return false, "Bos siparis"
    end
    if type(self.cfg.customerBarrel) ~= "string" or self.cfg.customerBarrel == "" or not isPeriphPresent(self.cfg.customerBarrel) then
        return false, "Musteri Teslimat Barrel bagli degil!"
    end

    local meStock, meCraftable, meOk = self:getMeStock()
    -- Also allow fallback to items already sitting unreserved in inputName if ME Bridge isn't used
    local inCounts, inSlots = self:getInventoryCounts(self.cfg.inputName)
    self:cacheInventoryTags(self.cfg.inputName, inSlots)
    local simMePool = deepCopy(meStock)
    if not meOk then
        for iname, cnt in pairs(inCounts) do
            local free = math.max(0, cnt - (self.customerReserved[iname] or 0))
            if free > 0 then simMePool[iname] = (simMePool[iname] or 0) + free end
        end
    end

    local orderId = tostring(orderSpec.id or ("ORD-" .. tostring(safeEpochUtc() % 100000)))
    local directStockExports = {}
    local directDishCrafts = {}
    local meCraftsNeeded = {}
    local neededExports = {}
    local plannedTasks = {}
    local expectedItems = {}
    local deliveredItems = {}

    self._planCraftable = (meOk and self.cfg.useMeAutocraft ~= false) and meCraftable or nil
    local planErrOut = nil
    for _, line in ipairs(orderSpec.items) do
        local rec = self.recipes[line.id]
        if not rec then
            for _, r in pairs(self.recipes) do
                if r.result == line.id or r.name == line.id then rec = r; break end
            end
        end
        if not rec then
            planErrOut = "Bilinmeyen yemek: " .. tostring(line.id)
            break
        end
        local wantQty = math.max(1, math.floor(tonumber(line.qty) or 1))
        expectedItems[rec.result] = (expectedItems[rec.result] or 0) + wantQty

        local remQty = wantQty
        if self.cfg.useMeStockFirst and meOk and (simMePool[rec.result] or 0) > 0 then
            local fromStock = math.min(simMePool[rec.result], remQty)
            simMePool[rec.result] = simMePool[rec.result] - fromStock
            directStockExports[rec.result] = (directStockExports[rec.result] or 0) + fromStock
            remQty = remQty - fromStock
        end

        if remQty > 0 then
            local subTasks = {}
            local okPlan, errPlan = self:planCustomerRecipe(rec, remQty, simMePool, neededExports, subTasks, 0, meCraftsNeeded, {})
            if okPlan then
                for _, t in ipairs(subTasks) do
                    t.orderId = orderId
                    table.insert(plannedTasks, t)
                end
            elseif self.cfg.useMeAutocraft ~= false and meOk and meCraftable[rec.result] then
                directDishCrafts[rec.result] = (directDishCrafts[rec.result] or 0) + remQty
            else
                planErrOut = errPlan
                break
            end
        end
    end
    self._planCraftable = nil
    if planErrOut then
        return false, planErrOut
    end

    -- 1. Export any ready-made meals from ME -> inputName -> immediately push to customerBarrel!
    if meOk then
        for dishId, qty in pairs(directStockExports) do
            local exp = self:exportFromMe(dishId, qty)
            if exp < qty then
                return false, "ME'den hazir yemek cekilemedi: " .. tostring(dishId)
            end
            local _, slotsNow = self:getInventoryCounts(self.cfg.inputName)
            local remMove = exp
            for _, s in ipairs(sortedNumericKeys(slotsNow)) do
                local inf = slotsNow[s]
                if inf and inf.name == dishId and remMove > 0 then
                    local mv = pushStackFlexible(self.cfg.inputName, self.cfg.customerBarrel, s, math.min(inf.count, remMove))
                    remMove = remMove - mv
                end
            end
            local actualDeliv = exp - remMove
            deliveredItems[dishId] = (deliveredItems[dishId] or 0) + actualDeliv
            self.totalCustomerDishes = self.totalCustomerDishes + actualDeliv
            self.lastDish = dishId
        end

        -- 2. Export all raw ingredients needed for cooking tasks into inputName & reserve them!
        for itemName, qty in pairs(neededExports) do
            local exp = self:exportFromMe(itemName, qty)
            if exp < qty then
                return false, "ME'den malzeme cekilemedi: " .. tostring(itemName)
            end
            self.customerReserved[itemName] = (self.customerReserved[itemName] or 0) + exp
        end

        -- 3. Trigger AE2 Autocraft for any craftable ingredients/containers or direct dishes!
        local nowClk = safeClock()
        for itemName, qty in pairs(meCraftsNeeded) do
            self:requestMeCraft(itemName, qty)
            table.insert(self.pendingMeExports, {
                itemName  = itemName,
                remaining = qty,
                orderId   = orderId,
                dest      = "INTERNAL",
                startedAt = nowClk
            })
        end
        for dishId, qty in pairs(directDishCrafts) do
            self:requestMeCraft(dishId, qty)
            table.insert(self.pendingMeExports, {
                itemName  = dishId,
                remaining = qty,
                orderId   = orderId,
                dest      = "CUSTOMER",
                startedAt = nowClk
            })
        end
    else
        for itemName, qty in pairs(neededExports) do
            self.customerReserved[itemName] = (self.customerReserved[itemName] or 0) + qty
        end
    end

    local hasPendingMe = (next(meCraftsNeeded) ~= nil or next(directDishCrafts) ~= nil)
    local orderObj = {
        id             = orderId,
        customer       = orderSpec.customer or "Misafir",
        expectedItems  = expectedItems,
        deliveredItems = deliveredItems,
        state          = (#plannedTasks == 0 and not hasPendingMe) and "DELIVERED" or "COOKING",
        createdAt      = safeEpochUtc()
    }
    self.customerOrders[orderId] = orderObj

    for _, t in ipairs(plannedTasks) do
        table.insert(self.taskQueue, t)
    end

    if orderObj.state == "DELIVERED" then
        self.lastAction = "Stoktan teslim: " .. tostring(orderId)
        if type(self.onOrderDelivered) == "function" then
            pcall(self.onOrderDelivered, orderObj)
        end
    else
        self.lastAction = "Siparis pisiriliyor: " .. tostring(orderId)
    end
    return true, orderObj
end

--==============================================================================
-- Station Dispatch & Polling (Cooking Pot, Cutting Board, Smoker)
--==============================================================================

local function consumeIngredientsToTarget(self, invSlots, reqMap, targetPeriph, maxSlotIdx, deductCustomerReserve)
    local inputName = self.cfg.inputName
    local movedTotal = 0
    local nextTargetSlot = 1

    for matcher, reqQty in pairs(reqMap) do
        local rem = reqQty
        for _, slot in ipairs(sortedNumericKeys(invSlots)) do
            local inf = invSlots[slot]
            if inf and inf.count > 0 and self:itemMatchesMatcher(inf.name, matcher) then
                while inf.count > 0 and rem > 0 do
                    local chunk = maxSlotIdx and 1 or math.min(inf.count, rem)
                    local tgtSlot = maxSlotIdx and nextTargetSlot or nil
                    local got = pushStackFlexible(inputName, targetPeriph, slot, chunk, tgtSlot)
                    if got <= 0 and tgtSlot then
                        got = pushStackFlexible(inputName, targetPeriph, slot, chunk, nil)
                    end
                    if got <= 0 then break end
                    inf.count = inf.count - got
                    rem = rem - got
                    movedTotal = movedTotal + got
                    if deductCustomerReserve and self.customerReserved[inf.name] then
                        self.customerReserved[inf.name] = math.max(0, self.customerReserved[inf.name] - got)
                        if self.customerReserved[inf.name] == 0 then self.customerReserved[inf.name] = nil end
                    end
                    if maxSlotIdx then
                        nextTargetSlot = math.min(maxSlotIdx, nextTargetSlot + 1)
                    end
                end
                if inf.count <= 0 then invSlots[slot] = nil end
                if rem <= 0 then break end
            end
        end
        if rem > 0 then return false, matcher end
    end
    return true, movedTotal
end

local function sweepTurtleToInput(self, tName, hintSlots, importToMeFlag)
    if type(tName) ~= "string" or tName == "" or not isPeriphPresent(tName) then return end
    local inputName = self.cfg.inputName
    local _, curTSlots, _, tListOk = self:getInventoryCounts(tName)

    local function sweepSlot(sNum, remInfo)
        local cnt = (remInfo and remInfo.count) or 64
        local mv = pushStackFlexible(tName, inputName, sNum, cnt)
        if importToMeFlag and mv > 0 and remInfo and remInfo.name then
            if self:getMeBridgeName() then
                self:importToMe(remInfo.name, mv, self.cfg.meExportTarget or inputName)
            elseif isPeriphPresent(self.cfg.ae2Name) then
                -- Move from inputName to ae2Name if needed
                local _, inSlotsNow = self:getInventoryCounts(inputName)
                for _, islot in ipairs(sortedNumericKeys(inSlotsNow)) do
                    local iinf = inSlotsNow[islot]
                    if iinf and iinf.name == remInfo.name and iinf.count > 0 then
                        local pushed = pushStackFlexible(inputName, self.cfg.ae2Name, islot, math.min(iinf.count, mv))
                        mv = mv - pushed
                        if mv <= 0 then break end
                    end
                end
            end
        end
    end

    if tListOk then
        for _, sNum in ipairs(sortedNumericKeys(curTSlots)) do
            local remInfo = curTSlots[sNum]
            if remInfo and remInfo.count > 0 then
                sweepSlot(sNum, remInfo)
            end
        end
    elseif type(hintSlots) == "table" then
        for _, sNum in ipairs(sortedNumericKeys(hintSlots)) do
            local remInfo = hintSlots[sNum]
            if remInfo and remInfo.count > 0 then
                sweepSlot(sNum, remInfo)
            end
        end
    else
        for sNum = 1, 16 do
            sweepSlot(sNum, nil)
        end
    end
end

function KitchenCore:startStationJob(rec, dest, orderId, invSlots)
    local st = self.cfg.stations or {}
    local isCust = (dest == "CUSTOMER" or dest == "INTERNAL")
    local inputName = self.cfg.inputName

    if rec.station == "cooking_pot" then
        if not self:isStationReady("cooking_pot") then return false, "Cooking Pot bagli degil" end
        -- Ensure Pot output slot 9 is empty before starting
        local _, sideSlots = self:getInventoryCounts(st.potSide)
        if sideSlots[9] and sideSlots[9].count > 0 then
            return false, "Cooking Pot cikisi dolu"
        end
        -- Sweep any mismatched container in potSide slot 8 back to inputName
        if sideSlots[8] and sideSlots[8].count > 0 then
            local matchesReq = rec.container and rec.container ~= "" and self:itemMatchesMatcher(sideSlots[8].name, rec.container)
            if not matchesReq then
                pushStackFlexible(st.potSide, inputName, 8, sideSlots[8].count)
            end
        end
        -- Sweep any stray leftover items in potTop slots 1..6 when potTop is a cooking_pot or buffer inventory (non-hopper)
        local maxPotSlot = (not nameOrTypeContains(st.potTop, "hopper")) and 6 or nil
        if maxPotSlot then
            local _, topSlots = self:getInventoryCounts(st.potTop)
            for sNum, remInfo in pairs(topSlots) do
                if sNum <= 6 and remInfo and remInfo.count > 0 then
                    pushStackFlexible(st.potTop, inputName, sNum, remInfo.count)
                end
            end
        end
        -- Push container (bowl/bottle) to potSide slot 8 first if required
        if rec.container and rec.container ~= "" then
            local _, sideAfter = self:getInventoryCounts(st.potSide)
            local hasContInPot = (sideAfter[8] and sideAfter[8].count > 0 and self:itemMatchesMatcher(sideAfter[8].name, rec.container))
            if not hasContInPot then
                local okC, errC = consumeIngredientsToTarget(self, invSlots, { [rec.container] = 1 }, st.potSide, nil, isCust)
                if not okC then return false, "Kap itilemedi: " .. tostring(errC) end
            elseif isCust and self.customerReserved[sideAfter[8].name] then
                self.customerReserved[sideAfter[8].name] = math.max(0, self.customerReserved[sideAfter[8].name] - 1)
            end
        end
        -- Push up to 6 ingredients into potTop (if potTop is a Hopper/inventory, push without fixed 6-slot indexing)
        local okIng, errIng = consumeIngredientsToTarget(self, invSlots, rec.ingredients, st.potTop, maxPotSlot, isCust)
        if not okIng then return false, "Pot malzemesi itilemedi: " .. tostring(errIng) end

        self.stationJobs.cooking_pot = {
            recipe    = rec,
            station   = "cooking_pot",
            dest      = dest,
            orderId   = orderId,
            startedAt = safeClock()
        }
        self.lastAction = "Pot: " .. rec.name
        return true

    elseif rec.station == "cutting_board" then
        if not self:isStationReady("cutting_board") then return false, "Cutting Board bagli degil" end
        self:setCuttingRedstone(true)
        -- Ensure Knife in knifeDeployer
        local _, depSlots = self:getInventoryCounts(st.knifeDeployer)
        if not (depSlots[1] and depSlots[1].count > 0) then
            local okK = consumeIngredientsToTarget(self, invSlots, { ["#c:tools/knife"] = 1 }, st.knifeDeployer, 1, isCust)
            if not okK then return false, "Deployer bicagi eksik!" end
        end
        local collName = (type(self.cfg.collectorName) == "string" and self.cfg.collectorName ~= "" and isPeriphPresent(self.cfg.collectorName))
            and self.cfg.collectorName or inputName
        local baseCounts = self:getInventoryCounts(collName)
        local beforeResCnt = baseCounts[rec.result] or 0

        local okCut, errCut = consumeIngredientsToTarget(self, invSlots, rec.ingredients, st.cuttingBoard, 1, isCust)
        if not okCut then return false, "Kesme tahtasina itilemedi: " .. tostring(errCut) end

        -- Adjust baseline if rec.ingredients was the same item (never happens, but safe)
        local postCounts = self:getInventoryCounts(collName)
        beforeResCnt = postCounts[rec.result] or 0

        self.stationJobs.cutting_board = {
            recipe       = rec,
            station      = "cutting_board",
            dest         = dest,
            orderId      = orderId,
            collector    = collName,
            baselineCnt  = beforeResCnt,
            startedAt    = safeClock()
        }
        self:setCuttingRedstone(false)
        self.lastAction = "Kesme: " .. rec.name
        return true

    elseif rec.station == "smoking" then
        if not self:isStationReady("smoking") then return false, "Smoker bagli degil" end
        local useDepot = (st.smokeDepot and st.smokeDepot ~= "" and isPeriphPresent(st.smokeDepot))
        local targetIn = useDepot and st.smokeDepot or st.smokerTop
        local okSm, errSm = consumeIngredientsToTarget(self, invSlots, rec.ingredients, targetIn, 1, isCust)
        if not okSm then return false, "Smoker'a itilemedi: " .. tostring(errSm) end

        self.stationJobs.smoking = {
            recipe    = rec,
            station   = "smoking",
            dest      = dest,
            orderId   = orderId,
            useDepot  = useDepot,
            startedAt = safeClock()
        }
        self.lastAction = "Smoker: " .. rec.name
        return true

    elseif rec.station == "craft_turtle" then
        if not self:isStationReady("craft_turtle") then return false, "Crafty Turtle bagli degil" end
        local tName = st.craftTurtle
        -- Sweep any leftover items out of all 16 turtle slots before loading a new pattern
        -- (TurtlePeripheral over Wired Modem does not expose .list(); pullItems handles all 1..16 slots)
        sweepTurtleToInput(self, tName, nil, false)

        if type(rec.grid) == "table" and next(rec.grid) ~= nil then
            for _, targetSlot in ipairs(sortedNumericKeys(rec.grid)) do
                local matcher = rec.grid[targetSlot]
                local placed = false
                for _, slot in ipairs(sortedNumericKeys(invSlots)) do
                    local inf = invSlots[slot]
                    if inf and inf.count > 0 and self:itemMatchesMatcher(inf.name, matcher) then
                        local got = pushStackFlexible(inputName, tName, slot, 1, targetSlot)
                        if got > 0 then
                            inf.count = inf.count - got
                            if inf.count <= 0 then invSlots[slot] = nil end
                            if isCust and self.customerReserved[inf.name] then
                                self.customerReserved[inf.name] = math.max(0, self.customerReserved[inf.name] - got)
                                if self.customerReserved[inf.name] == 0 then self.customerReserved[inf.name] = nil end
                            end
                            placed = true
                            break
                        end
                    end
                end
                if not placed then
                    return false, "Turtle izgarasina itilemedi: " .. tostring(matcher)
                end
            end
        else
            local okT, errT = consumeIngredientsToTarget(self, invSlots, rec.ingredients, tName, 11, isCust)
            if not okT then return false, "Turtle'a itilemedi: " .. tostring(errT) end
        end

        self._craftJobSeq = (self._craftJobSeq or 0) + 1
        local jobId = "CRAFT-" .. tostring(self._craftJobSeq)
        self.stationJobs.craft_turtle = {
            recipe    = rec,
            station   = "craft_turtle",
            dest      = dest,
            orderId   = orderId,
            jobId     = jobId,
            startedAt = safeClock(),
            retried   = false,
            craftAck  = false
        }
        if rednet and self.cfg.rednetEnabled ~= false then
            local msg = {
                type        = "craft_now",
                job_id      = jobId,
                turtle_name = tName,
                output_slot = 4,
                result      = rec.result
            }
            if type(self.cfg.chefTurtleId) == "number" and rednet.send then
                pcall(rednet.send, self.cfg.chefTurtleId, msg, KitchenCore.CHEF_PROTOCOL)
            elseif rednet.broadcast then
                pcall(rednet.broadcast, msg, KitchenCore.CHEF_PROTOCOL)
            end
        end
        self.lastAction = "Turtle Craft: " .. rec.name
        return true
    end
    return false, "Bilinmeyen istasyon"
end

function KitchenCore:handleChefMessage(senderId, msg)
    if type(msg) ~= "table" or type(msg.type) ~= "string" then return false end
    if msg.type == "chef_hello" then
        self.cfg.chefTurtleId = senderId
        return true, "paired"
    elseif msg.type == "craft_done" then
        local tJob = self.stationJobs.craft_turtle
        if tJob and (not msg.job_id or msg.job_id == tJob.jobId) then
            if msg.ok then
                tJob.craftAck = true
                if type(msg.slots) == "table" then
                    tJob.reportedSlots = msg.slots
                else
                    tJob.reportedSlots = {
                        [tonumber(msg.output_slot) or 4] = {
                            name  = tJob.recipe.result,
                            count = tJob.recipe.resultCount or 1
                        }
                    }
                end
            else
                self.lastError = "Crafty Turtle basarisiz (" .. tostring(tJob.recipe.name) .. "): " .. tostring(msg.reason or "tarif hatasi")
                local tName = self.cfg.stations and self.cfg.stations.craftTurtle
                sweepTurtleToInput(self, tName, msg.slots, false)
                self.stationJobs.craft_turtle = nil
            end
        end
        return true, "craft_done"
    end
    return false
end

function KitchenCore:routeFinishedOutput(job, srcPeriph, srcSlot, itemName, count)
    local rec = job.recipe
    if job.dest == "INTERNAL" then
        local mv = 0
        if srcPeriph ~= self.cfg.inputName then
            mv = pushStackFlexible(srcPeriph, self.cfg.inputName, srcSlot, count)
        else
            mv = count
        end
        if mv > 0 then
            self.customerReserved[itemName] = (self.customerReserved[itemName] or 0) + mv
        end
        return mv >= count
    elseif job.dest == "CUSTOMER" then
        local mv = pushStackFlexible(srcPeriph, self.cfg.customerBarrel, srcSlot, count)
        if mv > 0 then
            self.totalCustomerDishes = self.totalCustomerDishes + mv
            self.lastDish = rec.name
            if job.orderId and self.customerOrders[job.orderId] then
                local ord = self.customerOrders[job.orderId]
                ord.deliveredItems[itemName] = (ord.deliveredItems[itemName] or 0) + mv
                if itemName ~= rec.result then
                    ord.deliveredItems[rec.result] = (ord.deliveredItems[rec.result] or 0) + mv
                end
                local allDone = true
                for reqId, reqQty in pairs(ord.expectedItems) do
                    if (ord.deliveredItems[reqId] or 0) < reqQty then
                        allDone = false; break
                    end
                end
                if allDone and ord.state ~= "DELIVERED" then
                    ord.state = "DELIVERED"
                    self.lastAction = "Siparis hazir: " .. tostring(ord.id)
                    if type(self.onOrderDelivered) == "function" then
                        pcall(self.onOrderDelivered, ord)
                    end
                end
            end
        end
        return mv >= count
    else
        -- AE2 Autocraft return
        local moved = 0
        if type(self.cfg.ae2Name) == "string" and self.cfg.ae2Name ~= "" and isPeriphPresent(self.cfg.ae2Name) then
            moved = pushStackFlexible(srcPeriph, self.cfg.ae2Name, srcSlot, count)
        elseif self:getMeBridgeName() then
            if srcPeriph ~= self.cfg.inputName then
                local toIn = pushStackFlexible(srcPeriph, self.cfg.inputName, srcSlot, count)
                if toIn > 0 then moved = self:importToMe(itemName, toIn, self.cfg.meExportTarget or self.cfg.inputName) end
            else
                moved = self:importToMe(itemName, count, self.cfg.meExportTarget or self.cfg.inputName)
            end
        end
        if moved > 0 then
            self.totalAutocraftDishes = self.totalAutocraftDishes + moved
            self.lastDish = rec.name
            self.lastAction = "AE2 Mutfak: " .. rec.name .. " -> OK"
        end
        return moved >= count
    end
end

function KitchenCore:pollActiveStations()
    local st = self.cfg.stations or {}
    local now = safeClock()
    local timeout = tonumber(self.cfg.stationTimeout) or 30.0
    local events = {}

    -- 1. Cooking Pot (meal appears in potSide slot 9; also sweep empty bowl/bottle remainders from potTop slots 1..6!)
    local potJob = self.stationJobs.cooking_pot
    if potJob then
        local _, sideSlots = self:getInventoryCounts(st.potSide)
        local outSlot = sideSlots[9]
        if outSlot and outSlot.count > 0 then
            if self:routeFinishedOutput(potJob, st.potSide, 9, outSlot.name, outSlot.count) then
                -- Sweep any empty bowl/bottle craft remainders left in potTop slots 1..6 back to AE2 / ME
                local _, topSlots = self:getInventoryCounts(st.potTop)
                for sNum, remInfo in pairs(topSlots) do
                    if sNum <= 6 and remInfo and remInfo.count > 0 then
                        if potJob.dest == "AE2" and isPeriphPresent(self.cfg.ae2Name) then
                            pushStackFlexible(st.potTop, self.cfg.ae2Name, sNum, remInfo.count)
                        elseif self:getMeBridgeName() then
                            local mv = pushStackFlexible(st.potTop, self.cfg.inputName, sNum, remInfo.count)
                            if mv > 0 then
                                self:importToMe(remInfo.name, mv, self.cfg.meExportTarget or self.cfg.inputName)
                            end
                        elseif isPeriphPresent(self.cfg.ae2Name) then
                            pushStackFlexible(st.potTop, self.cfg.ae2Name, sNum, remInfo.count)
                        else
                            pushStackFlexible(st.potTop, self.cfg.inputName, sNum, remInfo.count)
                        end
                    end
                end
                self.stationJobs.cooking_pot = nil
                self.lastError = nil
                table.insert(events, { station = "cooking_pot", action = "FINISHED", recipe = potJob.recipe.name, dest = potJob.dest })
            end
        elseif (now - potJob.startedAt) > timeout then
            local hopperMulti = false
            if nameOrTypeContains(st.potTop, "hopper") and potJob.recipe and potJob.recipe.ingredients then
                for _, reqQty in pairs(potJob.recipe.ingredients) do
                    if (tonumber(reqQty) or 0) > 1 then
                        hopperMulti = true
                        break
                    end
                end
            end
            if hopperMulti then
                self.lastError = "Pot zaman asimi: Hopper ayni malzemeyi ust uste koyar! Pot UST'e Wired Modem takin."
            else
                self.lastError = "Cooking Pot zaman asimi (Alti isitiliyor mu? / Kase var mi?)"
            end
        end
    end

    -- 2. Cutting Board (slot 1 empties AND sliced item lands in collector barrel!)
    local cutJob = self.stationJobs.cutting_board
    if cutJob then
        local _, cbSlots = self:getInventoryCounts(st.cuttingBoard)
        local boardEmpty = (cbSlots[1] == nil or cbSlots[1].count <= 0)
        if boardEmpty then
            self:setCuttingRedstone(true)
            local coll = cutJob.collector or self.cfg.inputName
            local collCounts, collSlots = self:getInventoryCounts(coll)
            local curResCnt = collCounts[cutJob.recipe.result] or 0
            local gained = curResCnt - (cutJob.baselineCnt or 0)
            if gained >= 1 then
                local needRoute = math.min(gained, cutJob.recipe.resultCount or 1)
                if cutJob.dest == "INTERNAL" and coll == self.cfg.inputName then
                    self.customerReserved[cutJob.recipe.result] = (self.customerReserved[cutJob.recipe.result] or 0) + needRoute
                    self.stationJobs.cutting_board = nil
                    self.lastError = nil
                    table.insert(events, { station = "cutting_board", action = "FINISHED", recipe = cutJob.recipe.name, dest = cutJob.dest })
                else
                    local routed = 0
                    for _, s in ipairs(sortedNumericKeys(collSlots)) do
                        local inf = collSlots[s]
                        if inf and inf.name == cutJob.recipe.result and routed < needRoute then
                            local chunk = math.min(inf.count, needRoute - routed)
                            if self:routeFinishedOutput(cutJob, coll, s, inf.name, chunk) then
                                routed = routed + chunk
                            end
                        end
                    end
                    if routed >= needRoute then
                        self.stationJobs.cutting_board = nil
                        self.lastError = nil
                        table.insert(events, { station = "cutting_board", action = "FINISHED", recipe = cutJob.recipe.name, dest = cutJob.dest })
                    end
                end
            elseif (now - cutJob.startedAt) > timeout then
                self.lastError = "Kesilen urun toplayici ficiya dusmedi (Magnet/Hopper kontrol edin)!"
            end
        elseif (now - cutJob.startedAt) > timeout then
            self:setCuttingRedstone(true)
            self.lastError = "Cutting Board zaman asimi (Deployer donuyor mu?)"
        end
    end

    -- 3. Smoker (Create Smoke Depot slot 1 changes name, OR Vanilla Smoker bottom slot 3 has output)
    local smJob = self.stationJobs.smoking
    if smJob then
        if smJob.useDepot then
            local _, dSlots = self:getInventoryCounts(st.smokeDepot)
            local s1 = dSlots[1]
            if s1 and s1.count > 0 and not self:itemMatchesMatcher(s1.name, next(smJob.recipe.ingredients)) then
                if self:routeFinishedOutput(smJob, st.smokeDepot, 1, s1.name, s1.count) then
                    self.stationJobs.smoking = nil
                    self.lastError = nil
                    table.insert(events, { station = "smoking", action = "FINISHED", recipe = smJob.recipe.name, dest = smJob.dest })
                end
            elseif (now - smJob.startedAt) > timeout then
                self.lastError = "Smoke Depot zaman asimi (Fan + Campfire aktif mi?)"
            end
        else
            local okSz, bSize = callPeriph(st.smokerBottom, "size")
            local _, bSlots = self:getInventoryCounts(st.smokerBottom)
            local outSlotIdx = (okSz and tonumber(bSize) and tonumber(bSize) < 3) and 1 or 3
            local outS = bSlots[outSlotIdx]
            local rawMatcher = next(smJob.recipe.ingredients)
            if outS and outS.count > 0 and (not rawMatcher or not self:itemMatchesMatcher(outS.name, rawMatcher)) then
                if self:routeFinishedOutput(smJob, st.smokerBottom, outSlotIdx, outS.name, outS.count) then
                    self.stationJobs.smoking = nil
                    self.lastError = nil
                    table.insert(events, { station = "smoking", action = "FINISHED", recipe = smJob.recipe.name, dest = smJob.dest })
                end
            elseif (now - smJob.startedAt) > timeout then
                self.lastError = "Smoker zaman asimi (Yakit var mi?)"
            end
        end
    end

    -- 4. Crafty Turtle (rec.result appears in any turtle slot -> route output & sweep remainder items like empty buckets)
    local tJob = self.stationJobs.craft_turtle
    if tJob then
        local tName = st.craftTurtle
        local _, tSlots, _, tListOk = self:getInventoryCounts(tName)
        if not tListOk and tJob.craftAck then
            tSlots = tJob.reportedSlots or {}
        end
        local foundSlot, foundInf = nil, nil
        for _, s in ipairs(sortedNumericKeys(tSlots)) do
            local inf = tSlots[s]
            if inf and inf.count > 0 and self:itemMatchesMatcher(inf.name, tJob.recipe.result) then
                foundSlot, foundInf = s, inf
                break
            end
        end
        if foundSlot and foundInf then
            if self:routeFinishedOutput(tJob, tName, foundSlot, foundInf.name, foundInf.count) then
                if tListOk then
                    sweepTurtleToInput(self, tName, nil, true)
                elseif type(tJob.reportedSlots) == "table" then
                    local remHint = {}
                    for sNum, remInfo in pairs(tJob.reportedSlots) do
                        if sNum ~= foundSlot and remInfo and remInfo.count > 0 then
                            remHint[sNum] = remInfo
                        end
                    end
                    if next(remHint) ~= nil then
                        sweepTurtleToInput(self, tName, remHint, true)
                    end
                end
                self.stationJobs.craft_turtle = nil
                self.lastError = nil
                table.insert(events, { station = "craft_turtle", action = "FINISHED", recipe = tJob.recipe.name, dest = tJob.dest })
            end
        else
            local elapsed = now - tJob.startedAt
            if not tJob.retried and elapsed > (timeout * 0.4) and rednet and self.cfg.rednetEnabled ~= false then
                tJob.retried = true
                local msg = {
                    type        = "craft_now",
                    job_id      = tJob.jobId,
                    turtle_name = tName,
                    output_slot = 4,
                    result      = tJob.recipe.result
                }
                if type(self.cfg.chefTurtleId) == "number" and rednet.send then
                    pcall(rednet.send, self.cfg.chefTurtleId, msg, KitchenCore.CHEF_PROTOCOL)
                elseif rednet.broadcast then
                    pcall(rednet.broadcast, msg, KitchenCore.CHEF_PROTOCOL)
                end
            elseif elapsed > timeout then
                self.lastError = "Crafty Turtle yanit vermedi (Chef_Turtle calisiyor mu?)"
            end
        end
    end

    return events
end

local function canMatchFromPool(self, rec, pool)
    local sim = {}
    for k, v in pairs(pool) do sim[k] = v end
    if rec.container and rec.container ~= "" then
        local _, remC = pickFromPool(self, sim, rec.container, 1)
        if remC > 0 then return nil end
    end
    for matcher, qty in pairs(rec.ingredients) do
        local _, rem = pickFromPool(self, sim, matcher, qty)
        if rem > 0 then return nil end
    end
    return sim
end

function KitchenCore:step()
    if self.paused then
        self:setCuttingRedstone(true)
        self.status = "PAUSED"
        return { action = "PAUSED" }
    end

    local finishedEvents = self:pollActiveStations()
    if self.stationJobs.cutting_board == nil then
        self:setCuttingRedstone(true)
    end

    -- 0. Non-blocking poll for any pending AE2 autocrafted items (every 1s)
    local nowClk = safeClock()
    if #self.pendingMeExports > 0 and (nowClk - (self.lastMeExportPoll or -999)) >= 1.0 then
        self.lastMeExportPoll = nowClk
        local meTimeout = tonumber(self.cfg.meCraftTimeout) or 45.0
        local idx = 1
        while idx <= #self.pendingMeExports do
            local pe = self.pendingMeExports[idx]
            local got = self:exportFromMe(pe.itemName, pe.remaining)
            if got > 0 then
                if pe.dest == "CUSTOMER" then
                    local _, slotsNow = self:getInventoryCounts(self.cfg.inputName)
                    local remMove = got
                    for _, s in ipairs(sortedNumericKeys(slotsNow)) do
                        local inf = slotsNow[s]
                        if inf and inf.name == pe.itemName and remMove > 0 then
                            local mv = pushStackFlexible(self.cfg.inputName, self.cfg.customerBarrel, s, math.min(inf.count, remMove))
                            remMove = remMove - mv
                        end
                    end
                    local actualDeliv = got - remMove
                    if actualDeliv > 0 then
                        self.totalCustomerDishes = self.totalCustomerDishes + actualDeliv
                        self.lastDish = pe.itemName
                        local ord = pe.orderId and self.customerOrders[pe.orderId]
                        if ord then
                            ord.deliveredItems[pe.itemName] = (ord.deliveredItems[pe.itemName] or 0) + actualDeliv
                            local allDone = true
                            for reqId, reqQty in pairs(ord.expectedItems) do
                                if (ord.deliveredItems[reqId] or 0) < reqQty then allDone = false; break end
                            end
                            if allDone and ord.state ~= "DELIVERED" then
                                ord.state = "DELIVERED"
                                self.lastAction = "AE2 -> Siparis hazir: " .. tostring(ord.id)
                                if type(self.onOrderDelivered) == "function" then pcall(self.onOrderDelivered, ord) end
                            end
                        end
                    end
                else
                    self.customerReserved[pe.itemName] = (self.customerReserved[pe.itemName] or 0) + got
                end
                pe.remaining = pe.remaining - got
                if pe.remaining <= 0 then
                    table.remove(self.pendingMeExports, idx)
                else
                    idx = idx + 1
                end
            else
                if (nowClk - (pe.startedAt or nowClk)) > meTimeout then
                    self.lastError = "AE2 oto-craft zaman asimi: " .. shortItemName(pe.itemName)
                end
                idx = idx + 1
            end
        end
    end

    local inCounts, inSlots, inTotal, inOk = self:getInventoryCounts(self.cfg.inputName)
    if inOk and inTotal > 0 then
        self:cacheInventoryTags(self.cfg.inputName, inSlots)
    end

    -- 1. Dispatch queued Customer / Internal sub-tasks first when their station is free!
    if #self.taskQueue > 0 and inOk then
        local idx = 1
        while idx <= #self.taskQueue do
            local task = self.taskQueue[idx]
            local stType = task.recipe.station
            if self.stationJobs[stType] == nil then
                local custPool = {}
                for k, v in pairs(inCounts) do custPool[k] = v end
                if canMatchFromPool(self, task.recipe, custPool) then
                    local okStart, errStart = self:startStationJob(task.recipe, task.dest, task.orderId, inSlots)
                    if okStart then
                        table.remove(self.taskQueue, idx)
                        inCounts, inSlots = self:getInventoryCounts(self.cfg.inputName)
                    else
                        if errStart then self.lastError = errStart end
                        idx = idx + 1
                    end
                else
                    idx = idx + 1
                end
            else
                idx = idx + 1
            end
        end
    end

    -- 1b. If all customer/internal tasks, pending AE2 crafts, and jobs are done, return any surplus sub-recipe items to ME/AE2!
    if #self.taskQueue == 0 and #self.pendingMeExports == 0 and next(self.customerReserved) ~= nil then
        local anyCustJob = false
        for _, jb in pairs(self.stationJobs) do
            if jb.dest == "CUSTOMER" or jb.dest == "INTERNAL" then anyCustJob = true; break end
        end
        if not anyCustJob then
            for itemName, resQty in pairs(deepCopy(self.customerReserved)) do
                if resQty > 0 then
                    local ret = 0
                    if self:getMeBridgeName() then
                        ret = self:importToMe(itemName, resQty, self.cfg.meExportTarget or self.cfg.inputName)
                    end
                    if ret < resQty and isPeriphPresent(self.cfg.ae2Name) then
                        local remPush = resQty - ret
                        for _, s in ipairs(sortedNumericKeys(inSlots)) do
                            local inf = inSlots[s]
                            if inf and inf.name == itemName and remPush > 0 then
                                local mv = pushStackFlexible(self.cfg.inputName, self.cfg.ae2Name, s, math.min(inf.count, remPush))
                                ret = ret + mv
                                remPush = remPush - mv
                            end
                        end
                    end
                    if ret >= resQty then
                        self.customerReserved[itemName] = nil
                    elseif ret > 0 then
                        self.customerReserved[itemName] = resQty - ret
                    end
                end
            end
            inCounts, inSlots, inTotal, inOk = self:getInventoryCounts(self.cfg.inputName)
        end
    end

    -- 2. Scan remaining UNRESERVED items in inputName for spontaneous AE2 Autocraft orders!
    self.lastAutocraftReserved = {}
    if inOk and inTotal > 0 then
        local ae2Pool = {}
        for k, v in pairs(inCounts) do
            local free = math.max(0, v - (self.customerReserved[k] or 0))
            if free > 0 then ae2Pool[k] = free end
        end

        -- Build filtered invSlots containing only unreserved counts for AE2 Autocraft consumption
        local ae2Slots = {}
        local remRes = deepCopy(self.customerReserved)
        for _, s in ipairs(sortedNumericKeys(inSlots)) do
            local inf = inSlots[s]
            local r = remRes[inf.name] or 0
            local takeRes = math.min(inf.count, r)
            remRes[inf.name] = r - takeRes
            local freeCnt = inf.count - takeRes
            if freeCnt > 0 then
                ae2Slots[s] = { name = inf.name, count = freeCnt, nbt = inf.nbt }
            end
        end

        for _, rec in ipairs(self:getSortedRecipes()) do
            local stType = rec.station
            if stType ~= "craft_turtle" and self:isStationReady(stType) then
                if self.stationJobs[stType] == nil then
                    local afterSim = canMatchFromPool(self, rec, ae2Pool)
                    if afterSim then
                        if self:startStationJob(rec, "AE2", nil, ae2Slots) then
                            ae2Pool = afterSim
                        end
                    end
                end
                -- Busy-station queue reservation: lock remaining sets of higher-specificity recipes!
                if self.stationJobs[stType] ~= nil then
                    while true do
                        local nextSim = canMatchFromPool(self, rec, ae2Pool)
                        if not nextSim then break end
                        ae2Pool = nextSim
                    end
                end
            end
        end
    end

    local activeCnt = 0
    for _ in pairs(self.stationJobs) do activeCnt = activeCnt + 1 end
    self.status = (activeCnt > 0 or #self.taskQueue > 0 or #self.pendingMeExports > 0) and "COOKING" or "IDLE"

    return {
        action   = (#finishedEvents > 0) and "FINISHED" or self.status,
        finished = finishedEvents
    }
end

return KitchenCore
