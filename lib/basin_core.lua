-- lib/basin_core.lua
-- Drunken OS - Create 3-Heat Basin & Mechanical Mixer Core Engine (v1.0)
-- Automates Normal ("none"), Heated ("heated"), and Superheated ("superheated") Create Basin mixing
-- in parallel across up to 3 Basins, supporting solid + optional fluid ingredients/results,
-- shared #tag caching with lib/sequenced_core.lua, Touch-Map calibration, and DRUNKEN_BASE_BUS telemetry.

local BasinCore = {}
BasinCore.__index = BasinCore

BasinCore.VERSION = "1.0.0"
BasinCore.CONFIG_PATH = "/etc/drunken_crafter.cfg"
BasinCore.RECIPES_PATH = "/etc/drunken_basin_recipes.db"
BasinCore.DEFAULT_RECIPES_PATHS = {
    "/data/basin_recipes_default.db",
    "data/basin_recipes_default.db"
}
BasinCore.BASE_BUS_PROTOCOL = "DRUNKEN_BASE_BUS"
BasinCore.NODE_TYPE = "BASIN_MIXER"
BasinCore.HEAT_LEVELS = { "none", "heated", "superheated" }
BasinCore.SLOT_DEFS = {
    { slot = "none",              proc = "mixing",     heat = "none",        cfgTable = "basins",      label = "Mix-Normal" },
    { slot = "heated",            proc = "mixing",     heat = "heated",      cfgTable = "basins",      label = "Mix-Heated" },
    { slot = "superheated",       proc = "mixing",     heat = "superheated", cfgTable = "basins",      label = "Mix-Super" },
    { slot = "press_none",        proc = "compacting", heat = "none",        cfgTable = "pressBasins", label = "Prs-Normal" },
    { slot = "press_heated",      proc = "compacting", heat = "heated",      cfgTable = "pressBasins", label = "Prs-Heated" },
    { slot = "press_superheated", proc = "compacting", heat = "superheated", cfgTable = "pressBasins", label = "Prs-Super" }
}
BasinCore.DIRECT_SIDES = { "left", "right", "top", "bottom", "front", "back" }

BasinCore.DEFAULT_CONFIG = {
    mode          = "BASIN",
    nodeId        = "BASIN-01",
    inputName     = "",
    inputTankName = nil,
    ae2Name       = "",
    basins        = {
        none        = nil,
        heated      = nil,
        superheated = nil
    },
    pressBasins   = {
        none        = nil,
        heated      = nil,
        superheated = nil
    },
    pollRate      = 0.20,
    stepTimeout   = 20.0,
    basinTimeout  = 20.0,
    rednetEnabled = true
}

local FLUID_TAG_ALIASES = {
    ["c:milk"] = {
        ["minecraft:milk"] = true,
        ["neoforge:milk"] = true,
        ["farmersdelight:milk"] = true,
        ["create:milk"] = true
    },
    ["c:water"] = { ["minecraft:water"] = true },
    ["minecraft:water"] = { ["minecraft:water"] = true },
    ["c:lava"] = { ["minecraft:lava"] = true },
    ["minecraft:lava"] = { ["minecraft:lava"] = true },
    ["c:honey"] = {
        ["create:honey"] = true,
        ["create:flowing_honey"] = true,
        ["productivebees:honey"] = true,
        ["extended_industrialization:honey"] = true
    },
    ["c:tea"] = { ["create:tea"] = true, ["create:flowing_tea"] = true },
    ["c:chocolate"] = { ["create:chocolate"] = true, ["create:flowing_chocolate"] = true },
    ["c:oil"] = {
        ["oritech:still_oil"] = true,
        ["pneumaticcraft:oil"] = true,
        ["modern_industrialization:crude_oil"] = true
    },
    ["c:crude_oil"] = {
        ["oritech:still_oil"] = true,
        ["pneumaticcraft:oil"] = true,
        ["modern_industrialization:crude_oil"] = true
    },
    ["c:fuel"] = { ["createpropulsion:turpentine"] = true },
    ["c:biofuel"] = { ["oritech:still_biofuel"] = true },
    ["c:biodiesel"] = {
        ["oritech:still_biofuel"] = true,
        ["pneumaticcraft:biodiesel"] = true,
        ["modern_industrialization:biodiesel"] = true
    }
}

local unpackFn = table.unpack or unpack

local function loadSharedTagHelpers()
    local ok, seq = pcall(require, "lib.sequenced_core")
    if ok and type(seq) == "table" and type(seq.tagHelpers) == "table" then
        return seq.tagHelpers
    end
    local ok2, seq2 = pcall(require, "sequenced_core")
    if ok2 and type(seq2) == "table" and type(seq2.tagHelpers) == "table" then
        return seq2.tagHelpers
    end
    if fs and fs.exists then
        for _, path in ipairs({ "/lib/sequenced_core.lua", "lib/sequenced_core.lua" }) do
            if fs.exists(path) then
                local okD, mod = pcall(dofile, path)
                if okD and type(mod) == "table" and type(mod.tagHelpers) == "table" then
                    return mod.tagHelpers
                end
            end
        end
    end
    return nil
end

local sharedTagHelpers = loadSharedTagHelpers()

local function deepCopy(val)
    if type(val) ~= "table" then return val end
    local out = {}
    for k, v in pairs(val) do
        out[deepCopy(k)] = deepCopy(v)
    end
    return out
end

local function isDirectSide(val)
    if type(val) ~= "string" then return false end
    local low = val:lower()
    for _, s in ipairs(BasinCore.DIRECT_SIDES) do
        if low == s then return true end
    end
    return false
end

BasinCore.isDirectSide = isDirectSide

local function runParallel(fns)
    if type(fns) ~= "table" or #fns == 0 then return end
    if #fns == 1 then fns[1](); return end
    if parallel and parallel.waitForAll then
        parallel.waitForAll(unpackFn(fns))
        return
    end
    for _, fn in ipairs(fns) do fn() end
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
    if os and os.time then
        local ok, ts = pcall(os.time)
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
    if not (fs and fs.exists and fs.open and textutils and textutils.unserialize) then
        return nil
    end
    local okEx, exists = pcall(fs.exists, path)
    if not (okEx and exists) then return nil end
    local okOpen, f = pcall(fs.open, path, "r")
    if not (okOpen and f) then return nil end
    local okRead, raw = pcall(f.readAll)
    pcall(f.close)
    if not (okRead and type(raw) == "string" and #raw > 0) then return nil end
    local okUn, data = pcall(textutils.unserialize, raw)
    if okUn and type(data) == "table" then return data end
    return nil
end

local function writeSerializedTable(path, tbl)
    if not (fs and fs.open and textutils and textutils.serialize) then
        return false, "fs or textutils unavailable"
    end
    ensureParentDir(path)
    local okSer, raw = pcall(textutils.serialize, tbl)
    if not (okSer and type(raw) == "string") then return false, "serialize failed" end
    local okOpen, f = pcall(fs.open, path, "w")
    if not (okOpen and f) then return false, "failed to open: " .. tostring(path) end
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
    return false, "method unavailable: " .. tostring(method)
end

local function isPeriphPresent(name)
    if not peripheral or type(name) ~= "string" or name == "" then return false end
    if peripheral.isPresent then
        local ok, present = pcall(peripheral.isPresent, name)
        if ok then return present == true end
    end
    if peripheral.getNames then
        local ok, names = pcall(peripheral.getNames)
        if ok and type(names) == "table" then
            for _, n in ipairs(names) do
                if n == name then return true end
            end
        end
    end
    return false
end

local function getPeriphTypes(name)
    local out = {}
    if not (peripheral and peripheral.getType) or type(name) ~= "string" or name == "" then
        return out
    end
    local results = { pcall(peripheral.getType, name) }
    if results[1] then
        for i = 2, #results do
            if type(results[i]) == "string" and results[i] ~= "" then
                table.insert(out, results[i])
            end
        end
    end
    return out
end

local function hasPeriphType(name, targetType)
    if peripheral and peripheral.hasType then
        local ok, has = pcall(peripheral.hasType, name, targetType)
        if ok and has then return true end
    end
    for _, t in ipairs(getPeriphTypes(name)) do
        if t == targetType then return true end
    end
    return false
end

local function normalizeId(s)
    return (tostring(s or ""):lower():gsub("[_%s%-]", ""))
end

local function nameOrTypeContains(name, needle)
    local normNeedle = normalizeId(needle)
    if type(name) == "string" then
        local lname = name:lower()
        if lname:find(needle, 1, true) or normalizeId(lname):find(normNeedle, 1, true) then
            return true
        end
    end
    for _, t in ipairs(getPeriphTypes(name)) do
        local lt = t:lower()
        if lt:find(needle, 1, true) or normalizeId(lt):find(normNeedle, 1, true) then
            return true
        end
    end
    return false
end

local function stripFluidFlowPrefix(fluidId)
    local ns, path = tostring(fluidId or ""):match("^([^:]+):(.+)$")
    if not ns then return tostring(fluidId or "") end
    path = path:gsub("^flowing_", ""):gsub("^still_", "")
    return ns .. ":" .. path
end

local function normalizeBasinRecipe(rawKey, rec)
    if type(rec) ~= "table" then return nil, nil end
    local heat = tostring(rec.heatRequirement or rec.heat_requirement or "none"):lower()
    if heat ~= "none" and heat ~= "heated" and heat ~= "superheated" then
        return nil, nil
    end
    local proc = tostring(rec.processType or rec.process_type or "mixing"):lower()
    if proc ~= "mixing" and proc ~= "compacting" then
        return nil, nil
    end

    local normIngs = {}
    local calcTotal = 0
    for k, v in pairs(rec.ingredients or {}) do
        local cnt = math.floor(tonumber(v) or 0)
        if type(k) == "string" and k ~= "" and cnt > 0 then
            normIngs[k] = cnt
            calcTotal = calcTotal + cnt
        end
    end

    local normFluidIngs = {}
    local fluidCount = 0
    for fk, fv in pairs(rec.fluidIngredients or {}) do
        local amt = math.floor(tonumber(fv) or 0)
        if type(fk) == "string" and fk ~= "" and amt > 0 then
            normFluidIngs[fk] = amt
            fluidCount = fluidCount + 1
        end
    end

    if calcTotal == 0 and fluidCount == 0 then
        return nil, nil
    end

    local normResults = {}
    if type(rec.results) == "table" then
        for _, r in ipairs(rec.results) do
            if type(r) == "table" then
                local itemId = r.item or r.id
                local cnt = math.max(1, math.floor(tonumber(r.count) or 1))
                if type(itemId) == "string" and itemId ~= "" then
                    table.insert(normResults, { item = itemId, count = cnt })
                end
            end
        end
    end

    local normFluidResults = {}
    local hasFluidRes = false
    for fk, fv in pairs(rec.fluidResults or {}) do
        local amt = math.floor(tonumber(fv) or 0)
        if type(fk) == "string" and fk ~= "" and amt > 0 then
            normFluidResults[fk] = amt
            hasFluidRes = true
        end
    end

    if #normResults == 0 and not hasFluidRes then
        return nil, nil
    end

    local primaryResult = rec.result
    if type(primaryResult) ~= "string" or primaryResult == "" then
        if #normResults > 0 then
            primaryResult = normResults[1].item
        else
            for fk in pairs(normFluidResults) do
                primaryResult = fk
                break
            end
        end
    end

    local rKey = tostring(rawKey or primaryResult or rec.name or "")
    if rKey == "" then return nil, nil end

    return rKey, {
        name             = rec.name or rKey,
        result           = primaryResult or rKey,
        processType      = proc,
        heatRequirement  = heat,
        totalCount       = tonumber(rec.totalCount) or calcTotal,
        ingredients      = normIngs,
        fluidIngredients = normFluidIngs,
        results          = normResults,
        fluidResults     = normFluidResults
    }
end

function BasinCore.new(opts)
    opts = opts or {}
    local self = setmetatable({}, BasinCore)

    self.configPath = opts.configPath or BasinCore.CONFIG_PATH
    self.recipesPath = opts.recipesPath or BasinCore.RECIPES_PATH
    self.sharedMode = (type(opts.sharedConfig) == "table")
    if self.sharedMode then
        self.cfg = opts.sharedConfig
        self.cfg.basins = self.cfg.basins or { none = nil, heated = nil, superheated = nil }
        self.cfg.pressBasins = self.cfg.pressBasins or { none = nil, heated = nil, superheated = nil }
    else
        self.cfg = deepCopy(BasinCore.DEFAULT_CONFIG)
    end

    self.recipes = {}
    self._sortedRecipes = nil
    self._sortedRecipesRef = nil
    self._sortedRecipesCount = 0
    self.tagCache = type(opts.tagCache) == "table" and opts.tagCache or {}
    self.fluidTagCache = {}

    self.paused = false
    self.status = "IDLE"
    self.lastQueuedReservations = nil
    self.activeJobs = {}
    self.warnings = {}
    self.totalCrafted = 0
    self.lastRecipe = nil
    self.lastCraftTs = nil
    self.lastError = nil
    self.lastAction = "Hazir"
    self.rednetModemName = nil
    self.lastHeartbeatClock = -999
    self.heartbeatInterval = 10.0
    self.autoImportedDefaultCount = 0
    self.lastBasinStatus = nil
    self.basinTimeout = opts.basinTimeout

    if opts.autoLoad ~= false then
        if not self.sharedMode then
            self:loadConfig()
        end
        self:loadRecipes()
    end

    if next(self.recipes) == nil and opts.autoImportDefault ~= false then
        local imported = self:importDefaultRecipes({ overwrite = false })
        if imported > 0 then
            self.autoImportedDefaultCount = imported
            self.lastAction = tostring(imported) .. " basin tarif yuklendi"
        end
    end

    if type(opts.config) == "table" then
        for k, v in pairs(opts.config) do
            if (k == "basins" or k == "pressBasins") and type(v) == "table" then
                self.cfg[k] = self.cfg[k] or { none = nil, heated = nil, superheated = nil }
                for bk, bv in pairs(v) do
                    self.cfg[k][bk] = deepCopy(bv)
                end
            else
                self.cfg[k] = deepCopy(v)
            end
        end
    end
    self.cfg.basins = self.cfg.basins or { none = nil, heated = nil, superheated = nil }
    self.cfg.pressBasins = self.cfg.pressBasins or { none = nil, heated = nil, superheated = nil }

    return self
end

function BasinCore:loadConfig()
    local loaded = readSerializedTable(self.configPath)
    if type(loaded) == "table" then
        for k, v in pairs(loaded) do
            if (k == "basins" or k == "pressBasins") and type(v) == "table" then
                self.cfg[k] = deepCopy(BasinCore.DEFAULT_CONFIG[k])
                for bk, bv in pairs(v) do
                    self.cfg[k][bk] = deepCopy(bv)
                end
            else
                self.cfg[k] = deepCopy(v)
            end
        end
        if not self.sharedMode and self.cfg.mode == nil then
            self.cfg.mode = "BASIN"
        end
        self.cfg.basins = self.cfg.basins or deepCopy(BasinCore.DEFAULT_CONFIG.basins)
        self.cfg.pressBasins = self.cfg.pressBasins or deepCopy(BasinCore.DEFAULT_CONFIG.pressBasins)
        return true
    end
    return false
end

function BasinCore:saveConfig()
    if not self.sharedMode then
        self.cfg.mode = self.cfg.mode or "BASIN"
    end
    return writeSerializedTable(self.configPath, self.cfg)
end

function BasinCore:loadRecipes()
    local loaded = readSerializedTable(self.recipesPath)
    if type(loaded) == "table" then
        local clean = {}
        for k, rec in pairs(loaded) do
            local rKey, norm = normalizeBasinRecipe(k, rec)
            if rKey and norm then
                clean[rKey] = norm
            end
        end
        self.recipes = clean
        self._sortedRecipes = nil
        return true
    end
    return false
end

function BasinCore:saveRecipes()
    return writeSerializedTable(self.recipesPath, self.recipes)
end

function BasinCore:importDefaultRecipes(opts)
    opts = opts or {}
    local candidates = opts.path and { opts.path } or BasinCore.DEFAULT_RECIPES_PATHS
    local sourceData, usedPath = nil, nil
    for _, path in ipairs(candidates) do
        local data = readSerializedTable(path)
        if type(data) == "table" then
            sourceData = data
            usedPath = path
            break
        end
    end
    if not sourceData then
        return 0, "Varsayilan veritabani bulunamadi (data/basin_recipes_default.db)"
    end

    local wasEmpty = (next(self.recipes) == nil)
    local imported = 0
    for rawKey, rec in pairs(sourceData) do
        local rKey, norm = normalizeBasinRecipe(rawKey, rec)
        if rKey and norm then
            if opts.overwrite or self.recipes[rKey] == nil then
                self.recipes[rKey] = norm
                imported = imported + 1
            end
        end
    end

    if imported > 0 then
        self._sortedRecipes = nil
        local copied = false
        if wasEmpty and opts.overwrite ~= true and usedPath
            and fs and fs.copy and fs.exists and not fs.exists(self.recipesPath) then
            ensureParentDir(self.recipesPath)
            local okCopy = pcall(fs.copy, usedPath, self.recipesPath)
            copied = (okCopy == true)
        end
        if not copied then
            self:saveRecipes()
        end
        self.lastAction = tostring(imported) .. " basin tarif aktarildi"
    end
    return imported, nil, usedPath
end

function BasinCore:deleteRecipe(keyOrName)
    if not keyOrName then return false end
    local targetKey = nil
    if self.recipes[keyOrName] then
        targetKey = keyOrName
    else
        for k, rec in pairs(self.recipes) do
            if rec.name == keyOrName then targetKey = k; break end
        end
    end
    if not targetKey then return false end
    local removedName = (self.recipes[targetKey] and self.recipes[targetKey].name) or tostring(targetKey)
    self.recipes[targetKey] = nil
    self._sortedRecipes = nil
    self:saveRecipes()
    self.lastAction = "Silindi: " .. tostring(removedName)
    return true
end

local function countFluidReqTypes(rec)
    local n, mb = 0, 0
    for _, amt in pairs(rec.fluidIngredients or {}) do
        if (tonumber(amt) or 0) > 0 then
            n = n + 1
            mb = mb + (tonumber(amt) or 0)
        end
    end
    return n, mb
end

local function countDistinctSolidTypes(rec)
    local n = 0
    for _, qty in pairs(rec.ingredients or {}) do
        if (tonumber(qty) or 0) > 0 then
            n = n + 1
        end
    end
    return n
end

function BasinCore:getSortedRecipes()
    local curCount = 0
    for _ in pairs(self.recipes) do
        curCount = curCount + 1
    end
    if self._sortedRecipes ~= nil and self._sortedRecipesRef == self.recipes and self._sortedRecipesCount == curCount then
        return self._sortedRecipes
    end
    local list = {}
    for _, rec in pairs(self.recipes) do
        table.insert(list, rec)
    end
    table.sort(list, function(a, b)
        local fa, mba = countFluidReqTypes(a)
        local fb, mbb = countFluidReqTypes(b)
        local da = countDistinctSolidTypes(a) + fa
        local db = countDistinctSolidTypes(b) + fb
        if da ~= db then return da > db end
        local ca = tonumber(a.totalCount) or 0
        local cb = tonumber(b.totalCount) or 0
        if ca ~= cb then return ca > cb end
        if fa ~= fb then return fa > fb end
        if mba ~= mbb then return mba > mbb end
        local sa, sb = tostring(a.result or ""), tostring(b.result or "")
        local ac = sa:find("^create:") ~= nil or sa:find("^ftbmaterials:") ~= nil or sa:find("^create_new_age:") ~= nil
        local bc = sb:find("^create:") ~= nil or sb:find("^ftbmaterials:") ~= nil or sb:find("^create_new_age:") ~= nil
        if ac ~= bc then return ac end
        return tostring(a.name or "") < tostring(b.name or "")
    end)
    self._sortedRecipes = list
    self._sortedRecipesRef = self.recipes
    self._sortedRecipesCount = curCount
    return list
end

--==============================================================================
-- Peripheral Discovery & Touch-Map Basin Calibration
--==============================================================================

function BasinCore:discoverPeripherals()
    local res = {
        basins = {},
        fluidTanks = {},
        inventories = {},
        ae2Providers = {},
        wirelessModems = {},
        monitors = {}
    }
    if not (peripheral and peripheral.getNames) then return res end
    local ok, names = pcall(peripheral.getNames)
    if not (ok and type(names) == "table") then return res end

    local seenNames = {}
    for _, name in ipairs(names) do
        if not seenNames[name] then
            seenNames[name] = true
            local isCrafter = nameOrTypeContains(name, "mechanical_crafter")
            local isDeployer = nameOrTypeContains(name, "deployer")
            local isDepot = nameOrTypeContains(name, "depot")
            local isBasin = nameOrTypeContains(name, "basin")
            local isProvider = nameOrTypeContains(name, "pattern_provider")
            local isSpout = nameOrTypeContains(name, "spout")

            if hasPeriphType(name, "monitor") then
                table.insert(res.monitors, name)
            elseif hasPeriphType(name, "modem") then
                local okW, isW = callPeriph(name, "isWireless")
                if okW and isW then table.insert(res.wirelessModems, name) end
            elseif isBasin then
                table.insert(res.basins, name)
            elseif isProvider then
                table.insert(res.ae2Providers, name)
            elseif not isCrafter and not isDeployer and not isDepot and not nameOrTypeContains(name, "redstone_relay") then
                local isTank = hasPeriphType(name, "fluid_storage") or nameOrTypeContains(name, "tank")
                if not isTank and not isSpout then
                    local okT, tVal = callPeriph(name, "tanks")
                    if okT and type(tVal) == "table" then isTank = true end
                end
                if isTank and not isSpout then
                    table.insert(res.fluidTanks, name)
                end

                local isInv = hasPeriphType(name, "inventory") or nameOrTypeContains(name, "ingredient_buffer")
                if not isInv and not nameOrTypeContains(name, "tank") then
                    local okL = callPeriph(name, "list")
                    local okS = callPeriph(name, "size")
                    isInv = (okL or okS) == true
                end
                if isInv then
                    table.insert(res.inventories, name)
                end
            end
        end
    end

    table.sort(res.basins)
    table.sort(res.fluidTanks)
    table.sort(res.inventories)
    table.sort(res.ae2Providers, function(a, b)
        local da, db = isDirectSide(a), isDirectSide(b)
        if da ~= db then return not da end
        return a < b
    end)
    res.ae2DirectSideOnly = (#res.ae2Providers > 0 and isDirectSide(res.ae2Providers[1]))
    table.sort(res.wirelessModems)
    table.sort(res.monitors)
    return res
end

function BasinCore:getInventoryCounts(periphName)
    local counts, slots, totalItems = {}, {}, 0
    if type(periphName) ~= "string" or periphName == "" or not isPeriphPresent(periphName) then
        return counts, slots, 0, false
    end
    local ok, listTbl = callPeriph(periphName, "list")
    if not ok or type(listTbl) ~= "table" then
        return counts, slots, 0, false
    end
    for slot, item in pairs(listTbl) do
        local numSlot = tonumber(slot)
        if numSlot and type(item) == "table" and type(item.name) == "string" then
            local cnt = tonumber(item.count) or 0
            if cnt > 0 then
                slots[numSlot] = { name = item.name, count = cnt, nbt = item.nbt }
                counts[item.name] = (counts[item.name] or 0) + cnt
                totalItems = totalItems + cnt
            end
        end
    end
    return counts, slots, totalItems, true
end

function BasinCore:getFluidTankAmounts(periphName)
    local fluids, totalMb = {}, 0
    if type(periphName) ~= "string" or periphName == "" or not isPeriphPresent(periphName) then
        return fluids, 0, false
    end
    local ok, tanksTbl = callPeriph(periphName, "tanks")
    if not ok or type(tanksTbl) ~= "table" then
        return fluids, 0, false
    end
    for _, tank in pairs(tanksTbl) do
        if type(tank) == "table" and type(tank.name) == "string" and tank.name ~= "" and tank.name ~= "minecraft:empty" then
            local amt = math.floor(tonumber(tank.amount) or 0)
            if amt > 0 then
                fluids[tank.name] = (fluids[tank.name] or 0) + amt
                totalMb = totalMb + amt
                if type(tank.tags) == "table" then
                    local ftags = self.fluidTagCache[tank.name] or {}
                    for tk, tv in pairs(tank.tags) do
                        if tv then ftags[tk] = true end
                    end
                    self.fluidTagCache[tank.name] = ftags
                end
            end
        end
    end
    return fluids, totalMb, true
end

function BasinCore:returnItemToInput(sourcePeriph, slot)
    slot = slot or 1
    local inputName = self.cfg.inputName
    if type(inputName) ~= "string" or inputName == "" or not isPeriphPresent(inputName) then
        return 0
    end
    local okPush, moved = callPeriph(sourcePeriph, "pushItems", inputName, slot, 64)
    if okPush and (tonumber(moved) or 0) > 0 then return tonumber(moved) end
    local okPull, pulled = callPeriph(inputName, "pullItems", sourcePeriph, slot, 64)
    if okPull and (tonumber(pulled) or 0) > 0 then return tonumber(pulled) end
    return 0
end

local function computeSlotsSignature(slots)
    local parts = {}
    for _, slot in ipairs(sortedNumericKeys(slots)) do
        local info = slots[slot]
        if info and info.count > 0 then
            table.insert(parts, string.format("%d:%s:%s:%d", slot, tostring(info.name), tostring(info.nbt or ""), info.count))
        end
    end
    return table.concat(parts, ";")
end

function BasinCore:takeBasinSnapshot(basinNames)
    local names = basinNames or self:discoverPeripherals().basins
    local snap = {}
    local tasks = {}
    for _, name in ipairs(names) do
        local bname = name
        table.insert(tasks, function()
            local _, slots = self:getInventoryCounts(bname)
            snap[bname] = computeSlotsSignature(slots)
        end)
    end
    runParallel(tasks)
    return snap
end

function BasinCore:calibrateBasinTarget(basinNames, baseline, returnToInput)
    local names = basinNames or self:discoverPeripherals().basins
    baseline = baseline or {}
    local scanned = {}
    local tasks = {}

    for _, name in ipairs(names) do
        local bname = name
        table.insert(tasks, function()
            local _, slots = self:getInventoryCounts(bname)
            local firstSlot = sortedNumericKeys(slots)[1]
            scanned[bname] = {
                slots = slots,
                firstSlot = firstSlot,
                sig = computeSlotsSignature(slots)
            }
        end)
    end
    runParallel(tasks)

    local matched = nil
    for _, name in ipairs(names) do
        local info = scanned[name]
        if not info or info.sig == "" then
            baseline[name] = ""
        elseif not matched then
            local baseVal = baseline[name]
            local isNew = (baseVal == nil or baseVal == false or baseVal == "")
                or (type(baseVal) == "string" and baseVal ~= info.sig)
            if isNew then
                matched = name
                if returnToInput ~= false and info.firstSlot then
                    for _, s in ipairs(sortedNumericKeys(info.slots)) do
                        self:returnItemToInput(name, s)
                    end
                    local _, postSlots = self:getInventoryCounts(name)
                    baseline[name] = computeSlotsSignature(postSlots)
                else
                    baseline[name] = info.sig
                end
            end
        end
    end
    return matched
end

--==============================================================================
-- Shared #tag Item & Fluid Matching Helpers
--==============================================================================

function BasinCore:ensureItemTags(periphName, slot, itemName)
    if sharedTagHelpers and sharedTagHelpers.ensureItemTags then
        return sharedTagHelpers.ensureItemTags(self.tagCache, periphName, slot, itemName)
    end
    if type(itemName) ~= "string" or itemName == "" then return nil end
    if self.tagCache[itemName] ~= nil then return self.tagCache[itemName] end
    local tags = {}
    if type(periphName) == "string" and periphName ~= "" and slot then
        local okDet, detail = callPeriph(periphName, "getItemDetail", slot)
        if okDet and type(detail) == "table" and type(detail.tags) == "table" then
            for k, v in pairs(detail.tags) do
                if v then tags[k] = true end
            end
        end
    end
    self.tagCache[itemName] = tags
    return tags
end

function BasinCore:cacheInventoryTags(periphName, invSlots)
    if sharedTagHelpers and sharedTagHelpers.cacheInventoryTags then
        return sharedTagHelpers.cacheInventoryTags(self.tagCache, periphName, invSlots)
    end
    if type(invSlots) ~= "table" then return end
    for _, slot in ipairs(sortedNumericKeys(invSlots)) do
        local info = invSlots[slot]
        if info and info.name and self.tagCache[info.name] == nil then
            self:ensureItemTags(periphName, slot, info.name)
        end
    end
end

function BasinCore:itemMatchesMatcher(itemName, matcher)
    if sharedTagHelpers and sharedTagHelpers.itemMatchesMatcher then
        return sharedTagHelpers.itemMatchesMatcher(self.tagCache, itemName, matcher)
    end
    if type(itemName) ~= "string" or type(matcher) ~= "string" then return false end
    if matcher:sub(1, 1) ~= "#" then
        return itemName == matcher
    end
    local tagName = matcher:sub(2)
    local cached = self.tagCache[itemName]
    return type(cached) == "table" and cached[tagName] == true
end

function BasinCore:fluidMatchesMatcher(fluidName, matcher)
    if type(fluidName) ~= "string" or type(matcher) ~= "string" then return false end
    if matcher:sub(1, 1) ~= "#" then
        if fluidName == matcher then return true end
        return stripFluidFlowPrefix(fluidName) == stripFluidFlowPrefix(matcher)
    end
    local tagName = matcher:sub(2)
    local cached = self.fluidTagCache[fluidName]
    if type(cached) == "table" and cached[tagName] == true then
        return true
    end
    local aliasMap = FLUID_TAG_ALIASES[tagName]
    if aliasMap and (aliasMap[fluidName] or aliasMap[stripFluidFlowPrefix(fluidName)]) then
        return true
    end
    local tagLeaf = tagName:match("([^/:]+)$") or tagName
    local fluidLeaf = stripFluidFlowPrefix(fluidName):match(":(.+)$") or fluidName
    return fluidLeaf == tagLeaf
end

--==============================================================================
-- Parallel 6-Slot Basin State Machine (3 Mixer + 3 Press Basins)
--==============================================================================

local function slotForRecipe(rec)
    local proc = (rec and rec.processType == "compacting") and "compacting" or "mixing"
    local heat = (rec and rec.heatRequirement) or "none"
    if proc == "compacting" then
        return "press_" .. heat, "pressBasins", proc, heat
    end
    return heat, "basins", "mixing", heat
end

function BasinCore:hasAnyConfiguredBasin()
    local b = self.cfg.basins or {}
    local p = self.cfg.pressBasins or {}
    for _, heat in ipairs(BasinCore.HEAT_LEVELS) do
        if (type(b[heat]) == "string" and b[heat] ~= "")
            or (type(p[heat]) == "string" and p[heat] ~= "") then
            return true
        end
    end
    return false
end

function BasinCore:countActiveJobs()
    local n = 0
    for _, def in ipairs(BasinCore.SLOT_DEFS) do
        if self.activeJobs[def.slot] ~= nil then n = n + 1 end
    end
    return n
end

function BasinCore:resetActiveJobs(targetSlot)
    if targetSlot then
        self.activeJobs[targetSlot] = nil
        self.warnings[targetSlot] = nil
    else
        for _, def in ipairs(BasinCore.SLOT_DEFS) do
            self.activeJobs[def.slot] = nil
            self.warnings[def.slot] = nil
        end
    end
    self.lastError = nil
    self.status = self.paused and "PAUSED" or (self:countActiveJobs() > 0 and "CRAFTING" or "IDLE")
    self.lastAction = "Basin isleri sifirlandi"
end

function BasinCore:getBasinStatus(cachedInputCount, cachedInputOk)
    local b = self.cfg.basins or {}
    local p = self.cfg.pressBasins or {}
    local inputOk, inputCount = cachedInputOk, cachedInputCount
    if inputOk == nil then
        local _, _, cnt, ok = self:getInventoryCounts(self.cfg.inputName)
        inputOk, inputCount = ok, cnt
    end
    local tankName = self.cfg.inputTankName
    local tankOk = (type(tankName) == "string" and tankName ~= "" and isPeriphPresent(tankName)) == true
    local status = {
        inputOk              = inputOk == true,
        inputCount           = tonumber(inputCount) or 0,
        tankOk               = tankOk,
        ae2Ok                = isPeriphPresent(self.cfg.ae2Name),
        ae2IsDirectSide      = isDirectSide(self.cfg.ae2Name),
        noneOk               = (type(b.none) == "string" and b.none ~= "" and isPeriphPresent(b.none)) == true,
        heatedOk             = (type(b.heated) == "string" and b.heated ~= "" and isPeriphPresent(b.heated)) == true,
        superheatedOk        = (type(b.superheated) == "string" and b.superheated ~= "" and isPeriphPresent(b.superheated)) == true,
        noneBusy             = self.activeJobs.none ~= nil,
        heatedBusy           = self.activeJobs.heated ~= nil,
        superheatedBusy      = self.activeJobs.superheated ~= nil,
        pressNoneOk          = (type(p.none) == "string" and p.none ~= "" and isPeriphPresent(p.none)) == true,
        pressHeatedOk        = (type(p.heated) == "string" and p.heated ~= "" and isPeriphPresent(p.heated)) == true,
        pressSuperheatedOk   = (type(p.superheated) == "string" and p.superheated ~= "" and isPeriphPresent(p.superheated)) == true,
        pressNoneBusy        = self.activeJobs.press_none ~= nil,
        pressHeatedBusy      = self.activeJobs.press_heated ~= nil,
        pressSuperheatedBusy = self.activeJobs.press_superheated ~= nil,
        baseBusOpen          = self:isBaseBusOpen()
    }
    status.anyPressConfigured = (type(p.none) == "string" and p.none ~= "")
        or (type(p.heated) == "string" and p.heated ~= "")
        or (type(p.superheated) == "string" and p.superheated ~= "")
    self.lastBasinStatus = status
    return status
end

function BasinCore:getEffectiveStatus()
    if self.paused then return "PAUSED" end
    if self.lastError ~= nil then return "ERROR" end
    if self:countActiveJobs() > 0 then return "CRAFTING" end
    return self.status or "IDLE"
end

local function pushItemSlotToAE2(srcPeriph, ae2Name, slot, count)
    local rem = tonumber(count) or 0
    if rem <= 0 then return 0 end
    local okP, moved = callPeriph(srcPeriph, "pushItems", ae2Name, slot, rem)
    local total = (okP and tonumber(moved)) or 0
    rem = rem - total
    if rem > 0 then
        local okPull, pulled = callPeriph(ae2Name, "pullItems", srcPeriph, slot, rem)
        local p = (okPull and tonumber(pulled)) or 0
        total = total + p
        rem = rem - p
    end
    if rem > 0 then
        local okSz, ae2Size = callPeriph(ae2Name, "size")
        local maxTgt = (okSz and tonumber(ae2Size)) or 9
        for tgtSlot = 1, math.min(27, maxTgt) do
            local okS, mS = callPeriph(srcPeriph, "pushItems", ae2Name, slot, rem, tgtSlot)
            local got = (okS and tonumber(mS)) or 0
            total = total + got
            rem = rem - got
            if rem <= 0 then break end
        end
    end
    return total
end

local function isRecipeOutputReady(self, job, basinCounts, basinSlots, basinFluids)
    local rec = job.recipe

    -- Hardware check: Create Basin slots 10..18 are `outputInventory` (forbidInsertion)
    if type(basinSlots) == "table" then
        for slotNum, info in pairs(basinSlots) do
            if (tonumber(slotNum) or 0) >= 10 and info and (tonumber(info.count) or 0) > 0 then
                return true
            end
        end
    end

    -- Exact expected outputs check
    local exactReady = true
    for _, resSpec in ipairs(rec.results or {}) do
        local have = tonumber(basinCounts[resSpec.item]) or 0
        local need = tonumber(resSpec.count) or 1
        local pushedIn = tonumber(job.pushedInputs and job.pushedInputs[resSpec.item]) or 0
        if have < need then
            exactReady = false
            break
        end
        if pushedIn > 0 and have <= pushedIn then
            for inItem, inCnt in pairs(job.pushedInputs or {}) do
                if inItem ~= resSpec.item and (tonumber(basinCounts[inItem]) or 0) >= inCnt then
                    exactReady = false
                    break
                end
            end
        end
    end

    if exactReady then
        for reqFluid, reqAmt in pairs(rec.fluidResults or {}) do
            local matchedAmt = 0
            for bFluid, bAmt in pairs(basinFluids or {}) do
                if self:fluidMatchesMatcher(bFluid, reqFluid) then
                    matchedAmt = matchedAmt + (tonumber(bAmt) or 0)
                end
            end
            if matchedAmt < (tonumber(reqAmt) or 1) then
                exactReady = false
                break
            end
        end
    end
    if exactReady then
        return true
    end

    -- Unified / KubeJS runtime output check (e.g. create:brass_ingot -> ftbmaterials:brass_ingot):
    -- If pushed inputs were consumed AND a new non-input item or fluid appeared in the Basin, it finished!
    local pushedInputs = job.pushedInputs or {}
    local pushedFluids = job.pushedFluids or {}
    local inputConsumed = false
    for inItem, inCnt in pairs(pushedInputs) do
        if (tonumber(basinCounts[inItem]) or 0) < inCnt then
            inputConsumed = true
            break
        end
    end
    if not inputConsumed then
        for inFluid, inAmt in pairs(pushedFluids) do
            if (tonumber(basinFluids and basinFluids[inFluid]) or 0) < inAmt then
                inputConsumed = true
                break
            end
        end
    end

    if inputConsumed then
        for bItem, bCnt in pairs(basinCounts or {}) do
            if (tonumber(bCnt) or 0) > (tonumber(pushedInputs[bItem]) or 0) then
                return true
            end
        end
        for bFluid, bAmt in pairs(basinFluids or {}) do
            if (tonumber(bAmt) or 0) > (tonumber(pushedFluids[bFluid]) or 0) then
                return true
            end
        end
    end

    return false
end

function BasinCore:pollActiveJobs()
    local finished = {}
    local timeouts = {}
    local ae2Name = self.cfg.ae2Name
    local ae2Ready = (type(ae2Name) == "string" and ae2Name ~= "" and isPeriphPresent(ae2Name))
    local timeoutLimit = tonumber(self.basinTimeout or self.cfg.basinTimeout or self.cfg.stepTimeout) or 20.0
    local now = safeClock()

    for _, def in ipairs(BasinCore.SLOT_DEFS) do
        local slotKey = def.slot
        local job = self.activeJobs[slotKey]
        if job then
            local basinName = job.basinName
            if isPeriphPresent(basinName) then
                local rec = job.recipe
                local basinCounts, basinSlots = self:getInventoryCounts(basinName)
                local needFluidCheck = (rec.fluidResults and next(rec.fluidResults) ~= nil)
                    or (job.pushedFluids and next(job.pushedFluids) ~= nil)
                    or (rec.results == nil or #rec.results == 0)
                local basinFluids = {}
                if needFluidCheck or job.phase == "DRAINING" then
                    basinFluids = self:getFluidTankAmounts(basinName)
                end

                if job.phase ~= "DRAINING" and isRecipeOutputReady(self, job, basinCounts, basinSlots, basinFluids) then
                    job.phase = "DRAINING"
                    job.timedOut = false
                    self.warnings[slotKey] = nil
                end

                if job.phase == "DRAINING" then
                    local pushedInputs = job.pushedInputs or {}
                    local pushedFluids = job.pushedFluids or {}

                    if ae2Ready then
                        for _, slot in ipairs(sortedNumericKeys(basinSlots)) do
                            local info = basinSlots[slot]
                            if info and info.count > 0 then
                                -- Drain output slots (>=10) or any produced/remaining items once mixing completed
                                local isUnconsumedRawInput = (slot < 10)
                                    and (pushedInputs[info.name] ~= nil)
                                    and (tonumber(basinCounts[info.name]) or 0) <= (tonumber(pushedInputs[info.name]) or 0)
                                    and next(rec.fluidResults or {}) ~= nil
                                if not isUnconsumedRawInput then
                                    pushItemSlotToAE2(basinName, ae2Name, slot, info.count)
                                end
                            end
                        end
                        for bFluid, bAmt in pairs(basinFluids) do
                            local inAmt = tonumber(pushedFluids[bFluid]) or 0
                            local isExpectedFluid = false
                            for reqFluid in pairs(rec.fluidResults or {}) do
                                if self:fluidMatchesMatcher(bFluid, reqFluid) then
                                    isExpectedFluid = true
                                    break
                                end
                            end
                            if bAmt > 0 and (isExpectedFluid or bAmt > inAmt or inAmt == 0) then
                                local okF, movedF = callPeriph(basinName, "pushFluid", ae2Name, bAmt, bFluid)
                                if not (okF and (tonumber(movedF) or 0) > 0) then
                                    callPeriph(ae2Name, "pullFluid", basinName, bAmt, bFluid)
                                end
                            end
                        end
                    end

                    local postCounts, postSlots = self:getInventoryCounts(basinName)
                    local itemsEmpty = true
                    for sNum, sInfo in pairs(postSlots) do
                        if sInfo and sInfo.count > 0 then
                            local isRawCatalyst = (sNum < 10) and (pushedInputs[sInfo.name] ~= nil) and next(rec.fluidResults or {}) ~= nil
                            if not isRawCatalyst then
                                itemsEmpty = false
                                break
                            end
                        end
                    end
                    local fluidsEmpty = true
                    if needFluidCheck then
                        local postFluids = self:getFluidTankAmounts(basinName)
                        for reqFluid in pairs(rec.fluidResults or {}) do
                            for bFluid, bAmt in pairs(postFluids) do
                                if bAmt > 0 and self:fluidMatchesMatcher(bFluid, reqFluid) then
                                    fluidsEmpty = false
                                    break
                                end
                            end
                        end
                    end

                    if itemsEmpty and fluidsEmpty then
                        self.activeJobs[slotKey] = nil
                        self.warnings[slotKey] = nil
                        self.totalCrafted = self.totalCrafted + 1
                        self.lastRecipe = rec.name
                        self.lastCraftTs = safeEpochUtc()
                        self.lastError = nil
                        self.lastAction = string.format("%s [%s] -> OK", tostring(rec.name), def.label)
                        self:broadcastCraftEvent(rec.name, def.heat, def.proc)
                        table.insert(finished, { slot = slotKey, heat = def.heat, processType = def.proc, recipe = rec.name })
                    else
                        self.lastAction = string.format("AE2 iade bekleniyor (%s)", tostring(rec.name))
                    end
                elseif (now - (job.startedAt or now)) > timeoutLimit then
                    local machineHint = (def.proc == "compacting") and "Press RPM / Burner!" or "Mixer RPM / Burner!"
                    local warnMsg = string.format("Zaman asimi (%s: %s) - %s", def.label, tostring(rec.name), machineHint)
                    job.timedOut = true
                    self.warnings[slotKey] = warnMsg
                    self.lastError = warnMsg
                    self.lastAction = warnMsg
                    table.insert(timeouts, { slot = slotKey, heat = def.heat, recipe = rec.name, error = warnMsg })
                end
            end
        elseif ae2Ready then
            -- Sweep any stranded finished output sitting in Create's outputInventory (slots 10..18) of an idle Basin
            local cfgTbl = self.cfg[def.cfgTable] or {}
            local idleBasin = cfgTbl[def.heat]
            if type(idleBasin) == "string" and idleBasin ~= "" and isPeriphPresent(idleBasin) then
                local _, idleSlots = self:getInventoryCounts(idleBasin)
                for sNum, sInfo in pairs(idleSlots) do
                    if (tonumber(sNum) or 0) >= 10 and sInfo and sInfo.count > 0 then
                        local moved = pushItemSlotToAE2(idleBasin, ae2Name, sNum, sInfo.count)
                        if moved > 0 then
                            self.lastAction = string.format("AE2 iade (%s): %dx", def.label, moved)
                        end
                    end
                end
            end
        end
    end

    return finished, timeouts
end

local function matchPlanAgainstPools(self, rec, invPool, fluidPool)
    local itemNames = {}
    for k, cnt in pairs(invPool) do
        if (tonumber(cnt) or 0) > 0 then table.insert(itemNames, k) end
    end
    table.sort(itemNames)

    local fluidNames = {}
    for fk, famt in pairs(fluidPool) do
        if (tonumber(famt) or 0) > 0 then table.insert(fluidNames, fk) end
    end
    table.sort(fluidNames)

    local simItems = {}
    for _, k in ipairs(itemNames) do simItems[k] = invPool[k] end
    local simFluids = {}
    for _, fk in ipairs(fluidNames) do simFluids[fk] = fluidPool[fk] end

    local exactItems, tagItems = {}, {}
    for matcher, qty in pairs(rec.ingredients or {}) do
        local q = tonumber(qty) or 0
        if q > 0 then
            if matcher:sub(1, 1) == "#" then
                table.insert(tagItems, { matcher = matcher, qty = q })
            else
                table.insert(exactItems, { matcher = matcher, qty = q })
            end
        end
    end
    table.sort(exactItems, function(a, b) return a.matcher < b.matcher end)
    table.sort(tagItems, function(a, b) return a.matcher < b.matcher end)

    local itemPlan = {}
    for _, req in ipairs(exactItems) do
        local avail = simItems[req.matcher] or 0
        if avail < req.qty then return nil, nil end
        simItems[req.matcher] = avail - req.qty
        table.insert(itemPlan, { itemName = req.matcher, count = req.qty })
    end
    for _, req in ipairs(tagItems) do
        local needed = req.qty
        for _, iname in ipairs(itemNames) do
            local avail = simItems[iname] or 0
            if avail > 0 and self:itemMatchesMatcher(iname, req.matcher) then
                local take = math.min(avail, needed)
                simItems[iname] = avail - take
                needed = needed - take
                table.insert(itemPlan, { itemName = iname, count = take })
                if needed <= 0 then break end
            end
        end
        if needed > 0 then return nil, nil end
    end

    local fluidPlan = {}
    local fKeys = {}
    for fMatcher in pairs(rec.fluidIngredients or {}) do table.insert(fKeys, fMatcher) end
    table.sort(fKeys, function(a, b)
        local ta = (a:sub(1, 1) == "#")
        local tb = (b:sub(1, 1) == "#")
        if ta ~= tb then return not ta end
        return a < b
    end)

    for _, fMatcher in ipairs(fKeys) do
        local needed = tonumber(rec.fluidIngredients[fMatcher]) or 0
        for _, fname in ipairs(fluidNames) do
            local avail = simFluids[fname] or 0
            if avail > 0 and self:fluidMatchesMatcher(fname, fMatcher) then
                local take = math.min(avail, needed)
                simFluids[fname] = avail - take
                needed = needed - take
                table.insert(fluidPlan, { fluidName = fname, amount = take })
                if needed <= 0 then break end
            end
        end
        if needed > 0 then return nil, nil end
    end

    return itemPlan, fluidPlan
end

local function applyReservedMatchers(self, invPool, reservedMatchers)
    if type(reservedMatchers) ~= "table" then return end
    local itemNames = {}
    for k, cnt in pairs(invPool) do
        if (tonumber(cnt) or 0) > 0 then table.insert(itemNames, k) end
    end
    table.sort(itemNames)

    for matcher, qty in pairs(reservedMatchers) do
        local needed = tonumber(qty) or 0
        if needed > 0 and matcher:sub(1, 1) ~= "#" then
            local avail = invPool[matcher] or 0
            local take = math.min(avail, needed)
            invPool[matcher] = avail - take
        end
    end
    for matcher, qty in pairs(reservedMatchers) do
        local needed = tonumber(qty) or 0
        if needed > 0 and matcher:sub(1, 1) == "#" then
            for _, iname in ipairs(itemNames) do
                local avail = invPool[iname] or 0
                if avail > 0 and self:itemMatchesMatcher(iname, matcher) then
                    local take = math.min(avail, needed)
                    invPool[iname] = avail - take
                    needed = needed - take
                    if needed <= 0 then break end
                end
            end
        end
    end
end

function BasinCore:getQueuedReservedItems()
    return self.lastQueuedReservations
end

function BasinCore:tryStartJobs(reservedMatchers)
    local started = {}
    local missingWarnings = {}
    self.lastQueuedReservations = nil

    local inputName = self.cfg.inputName
    local invCounts, invSlots, invTotal, invOk = self:getInventoryCounts(inputName)
    self:cacheInventoryTags(inputName, invSlots)

    local tankName = self.cfg.inputTankName
    local tankFluids, tankTotalMb = {}, 0
    if type(tankName) == "string" and tankName ~= "" and isPeriphPresent(tankName) then
        tankFluids, tankTotalMb = self:getFluidTankAmounts(tankName)
    end

    self:getBasinStatus(invTotal, invOk)

    if not invOk and tankTotalMb == 0 then
        return started, missingWarnings
    end
    if invTotal == 0 and tankTotalMb == 0 then
        return started, missingWarnings
    end

    local invPool = {}
    for k, v in pairs(invCounts) do invPool[k] = v end
    applyReservedMatchers(self, invPool, reservedMatchers)

    local fluidPool = {}
    for fk, fv in pairs(tankFluids) do fluidPool[fk] = fv end

    local sortedRecipes = self:getSortedRecipes()
    local queuedRes = {}

    -- Pass 1: Launch recipes whose target Mixer Basin or Press Basin IS calibrated & online,
    -- AND reserve any additional queued sets waiting for a busy Basin so lower-specificity
    -- Basins (e.g. Quartz Enriched Iron) or 1-item Press Depots (e.g. Iron Plate) never steal them!
    for _, rec in ipairs(sortedRecipes) do
        local slotKey, cfgTblKey, proc, heat = slotForRecipe(rec)
        local targetTbl = self.cfg[cfgTblKey] or {}
        local basinName = targetTbl[heat]
        local basinOnline = (type(basinName) == "string" and basinName ~= ""
            and isPeriphPresent(basinName) and nameOrTypeContains(basinName, "basin"))

        if basinOnline then
            if self.activeJobs[slotKey] == nil then
                local itemPlan, fluidPlan = matchPlanAgainstPools(self, rec, invPool, fluidPool)
                if itemPlan and fluidPlan then
                    local _, existingSlots, existingTotal = self:getInventoryCounts(basinName)
                    if existingTotal == 0 or next(existingSlots) == nil then
                        local pushedInputs = {}
                        local allPushed = true

                        for _, stepItem in ipairs(itemPlan) do
                            local rem = stepItem.count
                            for _, slot in ipairs(sortedNumericKeys(invSlots)) do
                                local sInfo = invSlots[slot]
                                if sInfo and sInfo.count > 0 and sInfo.name == stepItem.itemName then
                                    local toMove = math.min(sInfo.count, rem)
                                    local okP, moved = callPeriph(inputName, "pushItems", basinName, slot, toMove)
                                    local actual = (okP and tonumber(moved)) or 0
                                    if actual <= 0 then
                                        local okPull, pulled = callPeriph(basinName, "pullItems", inputName, slot, toMove)
                                        actual = (okPull and tonumber(pulled)) or 0
                                    end
                                    if actual > 0 then
                                        sInfo.count = sInfo.count - actual
                                        if sInfo.count <= 0 then invSlots[slot] = nil end
                                        invPool[stepItem.itemName] = math.max(0, (invPool[stepItem.itemName] or 0) - actual)
                                        pushedInputs[stepItem.itemName] = (pushedInputs[stepItem.itemName] or 0) + actual
                                        rem = rem - actual
                                    end
                                    if rem <= 0 then break end
                                end
                            end
                            if rem > 0 then
                                allPushed = false
                                break
                            end
                        end

                        local pushedFluids = {}
                        if allPushed then
                            for _, stepFluid in ipairs(fluidPlan) do
                                local okF, movedF = callPeriph(tankName, "pushFluid", basinName, stepFluid.amount, stepFluid.fluidName)
                                local actualF = (okF and tonumber(movedF)) or 0
                                if actualF <= 0 then
                                    local okPF, pulledF = callPeriph(basinName, "pullFluid", tankName, stepFluid.amount, stepFluid.fluidName)
                                    actualF = (okPF and tonumber(pulledF)) or 0
                                end
                                if actualF > 0 then
                                    fluidPool[stepFluid.fluidName] = math.max(0, (fluidPool[stepFluid.fluidName] or 0) - actualF)
                                    pushedFluids[stepFluid.fluidName] = (pushedFluids[stepFluid.fluidName] or 0) + actualF
                                else
                                    allPushed = false
                                    break
                                end
                            end
                        end

                        if allPushed then
                            self.activeJobs[slotKey] = {
                                recipe       = rec,
                                slot         = slotKey,
                                processType  = proc,
                                heat         = heat,
                                basinName    = basinName,
                                phase        = "MIXING",
                                startedAt    = safeClock(),
                                pushedInputs = pushedInputs,
                                pushedFluids = pushedFluids,
                                timedOut     = false
                            }
                            self.warnings[slotKey] = nil
                            self.lastError = nil
                            local kindLbl = (proc == "compacting") and "PressBasin" or "Basin"
                            self.lastAction = string.format("%s -> %s %s", tostring(rec.name), heat, kindLbl)
                            table.insert(started, { slot = slotKey, processType = proc, heat = heat, recipe = rec.name, basin = basinName })
                        end
                    end
                end
            end

            -- Reserve any remaining complete sets waiting for this online Basin while it is busy
            if self.activeJobs[slotKey] ~= nil then
                while true do
                    local qItems, qFluids = matchPlanAgainstPools(self, rec, invPool, fluidPool)
                    if not qItems or not qFluids then break end
                    local progressed = false
                    for _, qi in ipairs(qItems) do
                        if qi.count > 0 then
                            invPool[qi.itemName] = math.max(0, (invPool[qi.itemName] or 0) - qi.count)
                            queuedRes[qi.itemName] = (queuedRes[qi.itemName] or 0) + qi.count
                            progressed = true
                        end
                    end
                    for _, qf in ipairs(qFluids) do
                        if qf.amount > 0 then
                            fluidPool[qf.fluidName] = math.max(0, (fluidPool[qf.fluidName] or 0) - qf.amount)
                            progressed = true
                        end
                    end
                    if not progressed then break end
                end
            end
        end
    end

    if next(queuedRes) ~= nil then
        self.lastQueuedReservations = queuedRes
    end

    -- Pass 2: Check remaining unconsumed ingredients for recipes missing a calibrated Basin
    local checkedMissingSlot = {}
    for _, rec in ipairs(sortedRecipes) do
        local slotKey, cfgTblKey, proc, heat = slotForRecipe(rec)
        if self.activeJobs[slotKey] == nil and not checkedMissingSlot[slotKey] then
            local targetTbl = self.cfg[cfgTblKey] or {}
            local basinName = targetTbl[heat]
            if type(basinName) ~= "string" or basinName == "" or not isPeriphPresent(basinName) then
                local itemPlan, fluidPlan = matchPlanAgainstPools(self, rec, invPool, fluidPool)
                if itemPlan and fluidPlan then
                    checkedMissingSlot[slotKey] = true
                    local kindLbl = (proc == "compacting") and "Press Basin" or "Basin"
                    local warnMsg = string.format("Eksik %s (%s): %s kalibre edilmedi!", kindLbl, heat, tostring(rec.name))
                    self.warnings[slotKey] = warnMsg
                    self.lastError = warnMsg
                    self.lastAction = warnMsg
                    table.insert(missingWarnings, { slot = slotKey, processType = proc, heat = heat, recipe = rec.name, error = warnMsg })
                end
            end
        end
    end

    return started, missingWarnings
end

function BasinCore:step(opts)
    opts = opts or {}
    if self.paused then
        self.status = "PAUSED"
        self:getBasinStatus()
        return { action = "PAUSED" }
    end

    local ae2Name = self.cfg.ae2Name
    if isDirectSide(ae2Name) then
        self.status = "ERROR"
        self.lastError = "AE2 yon olarak bagli! Wired Modem takin."
        self:getBasinStatus()
        return { action = "ERROR", error = self.lastError }
    end

    local finished, timeouts = self:pollActiveJobs()
    local started, missingWarnings = self:tryStartJobs(opts.reservedMatchers)

    local activeCnt = self:countActiveJobs()
    if #timeouts > 0 or #missingWarnings > 0 then
        self.status = activeCnt > 0 and "CRAFTING" or "ERROR"
    elseif activeCnt > 0 then
        self.status = "CRAFTING"
    else
        self.status = "IDLE"
    end

    if #finished > 0 then
        return {
            action   = "FINISHED",
            finished = finished,
            started  = started,
            recipe   = finished[#finished].recipe
        }
    elseif #timeouts > 0 then
        return {
            action   = "TIMEOUT",
            timeouts = timeouts,
            started  = started,
            error    = timeouts[1].error
        }
    elseif #missingWarnings > 0 then
        return {
            action   = "MISSING_BASIN",
            warnings = missingWarnings,
            started  = started,
            error    = missingWarnings[1].error
        }
    elseif #started > 0 then
        return {
            action  = "STARTED",
            started = started,
            recipe  = started[1].recipe
        }
    end

    return { action = activeCnt > 0 and "MIXING" or "IDLE" }
end

--==============================================================================
-- Drunken Base Bus Rednet Integration
--==============================================================================

function BasinCore:openBaseBus()
    if not self.cfg.rednetEnabled or not rednet or not rednet.open then
        return false
    end
    local disc = self:discoverPeripherals()
    for _, mName in ipairs(disc.wirelessModems) do
        local okOpen = pcall(rednet.open, mName)
        if okOpen then
            self.rednetModemName = mName
            return true
        end
    end
    if peripheral and peripheral.getNames then
        local okN, names = pcall(peripheral.getNames)
        if okN and type(names) == "table" then
            for _, n in ipairs(names) do
                if hasPeriphType(n, "modem") then
                    local okO = pcall(rednet.open, n)
                    if okO then
                        self.rednetModemName = n
                        return true
                    end
                end
            end
        end
    end
    return false
end

function BasinCore:isBaseBusOpen()
    if not (self.cfg.rednetEnabled and rednet and rednet.isOpen) then
        return false
    end
    if self.rednetModemName then
        local ok, open = pcall(rednet.isOpen, self.rednetModemName)
        if ok and open then return true end
    end
    local okAny, anyOpen = pcall(rednet.isOpen)
    return okAny and anyOpen == true
end

function BasinCore:buildTelemetryPacket(packetType)
    local bStat = self.lastBasinStatus or self:getBasinStatus()
    local recipeCount = 0
    for _ in pairs(self.recipes) do recipeCount = recipeCount + 1 end

    local activeSummary = {}
    for _, def in ipairs(BasinCore.SLOT_DEFS) do
        local j = self.activeJobs[def.slot]
        if j and j.recipe then
            activeSummary[def.slot] = j.recipe.name
        end
    end

    return {
        type          = packetType or "TELEMETRY",
        protocol      = BasinCore.BASE_BUS_PROTOCOL,
        nodeType      = BasinCore.NODE_TYPE,
        nodeId        = self.cfg.nodeId,
        computerId    = safeComputerId(),
        status        = self:getEffectiveStatus(),
        paused        = self.paused,
        activeJobs    = activeSummary,
        recipeCount   = recipeCount,
        totalCrafted  = self.totalCrafted,
        lastRecipe    = self.lastRecipe,
        lastCraftTs   = self.lastCraftTs,
        lastAction    = self.lastAction,
        lastError     = self.lastError,
        basins        = bStat,
        timestamp     = safeEpochUtc()
    }
end

function BasinCore:buildCraftEventPacket(recipeName, heat, processType)
    local pkt = self:buildTelemetryPacket("CRAFT_EVENT")
    pkt.craftedRecipe = recipeName
    pkt.heat = heat
    pkt.processType = processType or "mixing"
    return pkt
end

function BasinCore:broadcastTelemetry()
    if not (self:isBaseBusOpen() and rednet and rednet.broadcast) then return false end
    local ok = pcall(rednet.broadcast, self:buildTelemetryPacket(), BasinCore.BASE_BUS_PROTOCOL)
    return ok == true
end

function BasinCore:broadcastCraftEvent(recipeName, heat, processType)
    if not (self:isBaseBusOpen() and rednet and rednet.broadcast) then return false end
    local ok = pcall(rednet.broadcast, self:buildCraftEventPacket(recipeName, heat, processType), BasinCore.BASE_BUS_PROTOCOL)
    return ok == true
end

function BasinCore:maybeBroadcastHeartbeat(nowClock)
    local now = nowClock or safeClock()
    if (now - (self.lastHeartbeatClock or -999)) >= (self.heartbeatInterval or 10.0) then
        self.lastHeartbeatClock = now
        return self:broadcastTelemetry()
    end
    return false
end

function BasinCore:handleBaseBusMessage(senderId, msg, protocol)
    if protocol ~= BasinCore.BASE_BUS_PROTOCOL or type(msg) ~= "table" then
        return false, nil
    end
    if msg.targetNode ~= nil and msg.targetNode ~= self.cfg.nodeId then
        return false, nil
    end
    local cmd = msg.type or msg.cmd
    if type(cmd) ~= "string" then return false, nil end

    local function reply(packet)
        if self:isBaseBusOpen() and rednet and rednet.send and senderId ~= nil then
            pcall(rednet.send, senderId, packet, BasinCore.BASE_BUS_PROTOCOL)
        end
    end

    if cmd == "CMD_PING" or cmd == "CMD_GET_STATUS" then
        local pkt = self:buildTelemetryPacket()
        reply(pkt)
        return true, pkt
    elseif cmd == "CMD_PAUSE" then
        self.paused = true
        self.status = "PAUSED"
        self.lastAction = "Uzaktan Duraklatildi"
        local pkt = self:buildTelemetryPacket()
        reply(pkt)
        return true, pkt
    elseif cmd == "CMD_RESUME" then
        self.paused = false
        self.status = self:countActiveJobs() > 0 and "CRAFTING" or "IDLE"
        self.lastAction = "Uzaktan Devam"
        local pkt = self:buildTelemetryPacket()
        reply(pkt)
        return true, pkt
    elseif cmd == "CMD_LIST_RECIPES" then
        local items = {}
        for _, rec in ipairs(self:getSortedRecipes()) do
            table.insert(items, { name = rec.name, heatRequirement = rec.heatRequirement, totalCount = rec.totalCount })
        end
        local pkt = {
            type       = "RECIPE_LIST",
            nodeType   = BasinCore.NODE_TYPE,
            nodeId     = self.cfg.nodeId,
            computerId = safeComputerId(),
            recipes    = items
        }
        reply(pkt)
        return true, pkt
    end
    return false, nil
end

--==============================================================================
-- Standalone 3-Heat Basin & Mixer TUI Runner (delegated from Drunken_Crafter.lua)
--==============================================================================

function BasinCore.runStandaloneTui(ui, context)
    context = context or {}
    local parentTerm = context.term or context.parent or term.current()
    local core = context.core or BasinCore.new({ configPath = context.configPath })
    core:openBaseBus()

    local setColors = ui.setColors
    local clearLineAt = ui.clearLineAt
    local writeAt = ui.writeAt
    local shortPeriphLabel = ui.shortPeriphLabel
    local findExternalMonitors = ui.findExternalMonitors
    local seqStatusBadge = ui.seqStatusBadge
    local formatBasinLine = ui.formatBasinLine

    local monitors = findExternalMonitors()
    local uiMode = "MAIN"
    local selectedRecipeIdx = 1
    local recipeScroll = 0
    local confirmDeleteName = nil
    local statusToast = (core.autoImportedDefaultCount and core.autoImportedDefaultCount > 0)
        and (tostring(core.autoImportedDefaultCount) .. " basin tarif otomatik yuklendi.")
        or "Basin & Mixer hazir."
    local running = true
    local switchResult = nil

    local calStage = "BASIN_NONE"
    local calWasPaused = false
    local calBasins = {}
    local calBaseline = {}
    local calLastMsg = ""

    local settingsCursor = 1
    local settingsEditing = false
    local settingsBuffer = ""
    local discovered = core:discoverPeripherals()

    local surfaceBuffers = setmetatable({}, { __mode = "k" })
    local lastTermSig = nil
    local stepTimer = nil
    local cachedStat = core:getBasinStatus()

    local function withBuffer(surf, drawFn)
        if not surf then return end
        if window and window.create then
            local w, h = surf.getSize()
            local entry = surfaceBuffers[surf]
            if not entry or entry.w ~= w or entry.h ~= h then
                local okWin, win = pcall(window.create, surf, 1, 1, w, h, false)
                entry = (okWin and win) and { win = win, w = w, h = h } or nil
                surfaceBuffers[surf] = entry
            end
            if entry and entry.win then
                if entry.win.setVisible then entry.win.setVisible(false) end
                drawFn(entry.win)
                if entry.win.setVisible then entry.win.setVisible(true) end
                return
            end
        end
        drawFn(surf)
    end

    local function scheduleStepTimer()
        local interval = (uiMode == "CALIBRATE") and 0.15 or (tonumber(core.cfg.pollRate) or 0.20)
        if interval < 0.05 then interval = 0.05 end
        return (os and os.startTimer) and os.startTimer(interval) or nil
    end

    local function getBasinSettingsFields()
        return {
            { key = "nodeId",        label = "Dugum Adi",      kind = "string" },
            { key = "inputName",     label = "Input Fici",     kind = "periph", listKey = "inventories" },
            { key = "inputTankName", label = "Input Tank",     kind = "periph", listKey = "fluidTanks", optional = true },
            { key = "ae2Name",       label = "AE2 Provider",   kind = "periph", listKey = "ae2Providers" },
            { key = "none",          label = "MixerB Normal",  kind = "periph", listKey = "basins", basin = true, optional = true },
            { key = "heated",        label = "MixerB Heated",  kind = "periph", listKey = "basins", basin = true, optional = true },
            { key = "superheated",   label = "MixerB Super",   kind = "periph", listKey = "basins", basin = true, optional = true },
            { key = "none",          label = "PressB Normal",  kind = "periph", listKey = "basins", pressBasin = true, optional = true },
            { key = "heated",        label = "PressB Heated",  kind = "periph", listKey = "basins", pressBasin = true, optional = true },
            { key = "superheated",   label = "PressB Super",   kind = "periph", listKey = "basins", pressBasin = true, optional = true },
            { key = "pollRate",      label = "Kontrol (sn)",   kind = "number", step = 0.05, min = 0.05, max = 2.0 },
            { key = "stepTimeout",   label = "Zaman Asim(sn)", kind = "number", step = 1.0,  min = 3.0,  max = 120.0 },
            { key = "rednetEnabled", label = "Base Bus",       kind = "bool" }
        }
    end

    local function getFVal(f)
        if f.basin then return core.cfg.basins and core.cfg.basins[f.key] end
        if f.pressBasin then return core.cfg.pressBasins and core.cfg.pressBasins[f.key] end
        return core.cfg[f.key]
    end
    local function setFVal(f, val)
        if f.basin then core.cfg.basins = core.cfg.basins or {}; core.cfg.basins[f.key] = val
        elseif f.pressBasin then core.cfg.pressBasins = core.cfg.pressBasins or {}; core.cfg.pressBasins[f.key] = val
        else core.cfg[f.key] = val end
    end
    local function cycleOpt(cur, opts, dir)
        if #opts == 0 then return cur end
        local idx = 0
        for i, v in ipairs(opts) do if v == cur then idx = i; break end end
        if idx == 0 then return (dir > 0) and opts[1] or opts[#opts] end
        return opts[((idx - 1 + dir) % #opts) + 1]
    end

    local function startBasinCal()
        calWasPaused = core.paused
        core.paused = true
        discovered = core:discoverPeripherals()
        calBasins = discovered.basins
        calBaseline = core:takeBasinSnapshot(calBasins)
        calStage = "BASIN_NONE"
        calLastMsg = ""
        uiMode = "CALIBRATE"
        statusToast = "Normal (Isisiz) Basin icine 1 blok koyun ([S]:Atla)"
        stepTimer = scheduleStepTimer()
    end

    local function finishBasinCal(msg)
        uiMode = "MAIN"
        core.paused = calWasPaused
        cachedStat = core:getBasinStatus()
        statusToast = msg or "3 Basin kalibrasyonu kaydedildi."
        stepTimer = scheduleStepTimer()
    end

    local function advanceBasinCal(matched)
        core.cfg.basins = core.cfg.basins or {}
        core.cfg.pressBasins = core.cfg.pressBasins or {}
        if calStage == "BASIN_NONE" then
            if matched then core.cfg.basins.none = matched; core:saveConfig() end
            calStage = "BASIN_HEATED"
        elseif calStage == "BASIN_HEATED" then
            if matched then core.cfg.basins.heated = matched; core:saveConfig() end
            calStage = "BASIN_SUPERHEATED"
        elseif calStage == "BASIN_SUPERHEATED" then
            if matched then core.cfg.basins.superheated = matched; core:saveConfig() end
            calStage = "PRESS_BASIN_NONE"
        elseif calStage == "PRESS_BASIN_NONE" then
            if matched then core.cfg.pressBasins.none = matched; core:saveConfig() end
            calStage = "PRESS_BASIN_HEATED"
        elseif calStage == "PRESS_BASIN_HEATED" then
            if matched then core.cfg.pressBasins.heated = matched; core:saveConfig() end
            calStage = "PRESS_BASIN_SUPERHEATED"
        elseif calStage == "PRESS_BASIN_SUPERHEATED" then
            if matched then core.cfg.pressBasins.superheated = matched; core:saveConfig() end
            finishBasinCal("Mixer + Press Basin kalibrasyonu tamamlandi!")
        end
    end

    local function drawBasinDash(surf, isMonitor)
        local w, h = surf.getSize()
        setColors(surf, colors.white, colors.black)
        surf.clear()
        local bStat = cachedStat
        local recipes = core:getSortedRecipes()
        if selectedRecipeIdx > #recipes then selectedRecipeIdx = math.max(1, #recipes) end
        local badgeText, badgeFg, badgeBg = seqStatusBadge(core)

        clearLineAt(surf, 1, colors.blue)
        local title = string.format(" DRUNKEN CRAFTER [%s | BASIN]", tostring(core.cfg.nodeId))
        writeAt(surf, 1, 1, title:sub(1, math.max(1, w - #badgeText - 1)), colors.white, colors.blue)
        writeAt(surf, math.max(2, w - #badgeText), 1, badgeText, badgeFg, badgeBg)
        if isMonitor and (w < 40 or h < 14) then
            local bTxt = formatBasinLine(bStat)
            writeAt(surf, 1, 3, bTxt:sub(1, w), colors.lime, colors.black)
            writeAt(surf, 1, 4, ("T:" .. tostring(core.totalCrafted) .. " " .. tostring(core.lastRecipe or "-")):sub(1, w), colors.yellow, colors.black)
            return
        end

        local leftW = math.max(22, math.min(26, math.floor(w * 0.50)))
        local divX = leftW + 1
        local rightX = divX + 2
        local rightW = math.max(10, w - rightX + 1)
        writeAt(surf, 2, 2, "3-ISI BASIN HATTI", colors.cyan, colors.black)
        writeAt(surf, divX, 2, "|", colors.gray, colors.black)
        writeAt(surf, rightX, 2, string.format("MIX TARIFLER (%d)", #recipes), colors.cyan, colors.black)
        for r = 3, math.max(3, h - 4) do writeAt(surf, divX, r, "|", colors.gray, colors.black) end

        local rows = {
            { key = "none",              label = "MIX-N ", ok = bStat.noneOk,             col = colors.white },
            { key = "heated",            label = "MIX-H ", ok = bStat.heatedOk,           col = colors.orange },
            { key = "superheated",       label = "MIX-S ", ok = bStat.superheatedOk,      col = colors.cyan },
            { key = "press_none",        label = "PRS-N ", ok = bStat.pressNoneOk,        col = colors.lightGray },
            { key = "press_heated",      label = "PRS-H ", ok = bStat.pressHeatedOk,      col = colors.orange },
            { key = "press_superheated", label = "PRS-S ", ok = bStat.pressSuperheatedOk, col = colors.cyan }
        }
        for idx, info in ipairs(rows) do
            local ry = 2 + idx
            local jb = core.activeJobs[info.key]
            local stTxt = jb and tostring(jb.recipe.name) or (info.ok and "HAZIR" or "--")
            local stCol = jb and colors.yellow or (info.ok and colors.lime or colors.gray)
            writeAt(surf, 2, ry, info.label .. ":", info.col, colors.black)
            writeAt(surf, 9, ry, stTxt:sub(1, leftW - 8), stCol, colors.black)
        end

        local bTxt, bCol = formatBasinLine(bStat)
        writeAt(surf, 2, 10, bTxt:sub(1, leftW - 1), bCol, colors.black)
        writeAt(surf, 2, 11, string.format("Input : %s (%d) | Tank:%s", bStat.inputOk and "OK" or "YOK", bStat.inputCount, bStat.tankOk and "OK" or "--"):sub(1, leftW - 1), bStat.inputOk and colors.lime or colors.red, colors.black)
        writeAt(surf, 2, 12, (bStat.ae2IsDirectSide and "AE2: YON! Modem tak" or ("AE2   : " .. (bStat.ae2Ok and "OK" or "YOK"))):sub(1, leftW - 1), bStat.ae2Ok and colors.cyan or colors.orange, colors.black)

        local maxRows = math.max(3, math.min(6, h - 10))
        if selectedRecipeIdx < recipeScroll + 1 then recipeScroll = math.max(0, selectedRecipeIdx - 1)
        elseif selectedRecipeIdx > recipeScroll + maxRows then recipeScroll = selectedRecipeIdx - maxRows end
        for row = 1, maxRows do
            local idx = recipeScroll + row
            if idx <= #recipes then
                local rec = recipes[idx]
                local isSel = (idx == selectedRecipeIdx)
                local pTag = (rec.processType == "compacting") and "P" or "M"
                local hTag = "[" .. pTag .. ":" .. tostring(rec.heatRequirement or "none"):sub(1, 1):upper() .. "]"
                local maxN = math.max(4, rightW - #hTag - 3)
                local ln = string.format("%s%s %s", isSel and "> " or "  ", tostring(rec.name):sub(1, maxN), hTag)
                writeAt(surf, rightX, 2 + row, ln, isSel and colors.black or colors.white, isSel and colors.lime or colors.black)
            end
        end
        writeAt(surf, rightX, 10, "SON ISLEM:", colors.yellow, colors.black)
        writeAt(surf, rightX, 11, tostring(core.lastAction or "-"):sub(1, rightW), colors.white, colors.black)
        writeAt(surf, rightX, 12, string.format("Urt:%d Bus:%s", core.totalCrafted, bStat.baseBusOpen and "ACIK" or "YOK"):sub(1, rightW), colors.lightGray, colors.black)
        if h >= 15 then writeAt(surf, 2, h - 3, string.rep("-", w - 2), colors.gray, colors.black) end
        if h >= 14 then
            local err = core.lastError
            writeAt(surf, 2, h - 2, (">> " .. (err and ("HATA: " .. err) or statusToast)):sub(1, w - 2), err and colors.red or colors.yellow, colors.black)
        end
        if not isMonitor then
            writeAt(surf, 2, h - 1, "[P]:Duraklat [C]:3-Basin Kalibre [I]:Tarif Yukle", colors.cyan, colors.black)
            writeAt(surf, 2, h,     "[S]:Ayar/Mod [X]:Isi Sifirla [D]:Sil [Q]:Cik", colors.lightGray, colors.black)
        end
    end

    local function drawBasinCal(surf)
        local w, h = surf.getSize()
        setColors(surf, colors.white, colors.black)
        surf.clear()
        clearLineAt(surf, 1, colors.blue)
        writeAt(surf, 2, 1, "3-BASIN DOKUN-ESLE KALIBRASYON SIHIRBAZI", colors.white, colors.blue)
        local bs = core.cfg.basins or {}
        local pb = core.cfg.pressBasins or {}
        writeAt(surf, 2, 3, string.format("Mixer N/H/S: %s / %s / %s",
            shortPeriphLabel(bs.none or "-", 9), shortPeriphLabel(bs.heated or "-", 9), shortPeriphLabel(bs.superheated or "-", 9)):sub(1, w - 2), colors.lime, colors.black)
        writeAt(surf, 2, 4, string.format("Press N/H/S: %s / %s / %s",
            shortPeriphLabel(pb.none or "-", 9), shortPeriphLabel(pb.heated or "-", 9), shortPeriphLabel(pb.superheated or "-", 9)):sub(1, w - 2), colors.cyan, colors.black)
        writeAt(surf, 2, 6, string.rep("-", w - 2), colors.gray, colors.black)
        local calPrompts = {
            BASIN_NONE              = { "ADIM 1/6: Mixer Normal Basin'e 1 blok koyun", colors.yellow },
            BASIN_HEATED            = { "ADIM 2/6: Mixer Heated Basin'e 1 blok koyun", colors.orange },
            BASIN_SUPERHEATED       = { "ADIM 3/6: Mixer Superheated Basin'e 1 blok koyun", colors.cyan },
            PRESS_BASIN_NONE        = { "ADIM 4/6: Press Normal Basin'e 1 blok koyun", colors.yellow },
            PRESS_BASIN_HEATED      = { "ADIM 5/6: Press Heated Basin'e 1 blok koyun", colors.orange },
            PRESS_BASIN_SUPERHEATED = { "ADIM 6/6: Press Superheated Basin'e 1 blok koyun", colors.cyan }
        }
        local cp = calPrompts[calStage] or calPrompts.BASIN_NONE
        writeAt(surf, 2, 8, cp[1], cp[2], colors.black)
        if calLastMsg ~= "" then writeAt(surf, 2, 12, calLastMsg:sub(1, w - 2), colors.lime, colors.black) end
        writeAt(surf, 2, 14, string.format("Agdaki Basin Sayisi: %d", #calBasins), colors.lightGray, colors.black)
        writeAt(surf, 2, h - 1, statusToast:sub(1, w - 2), colors.yellow, colors.black)
        writeAt(surf, 2, h, "[S]:Atla | [Esc/Q]:Kaydet ve Bitir", colors.lightGray, colors.black)
    end

    local function drawBasinSet(surf)
        local w, h = surf.getSize()
        setColors(surf, colors.white, colors.black)
        surf.clear()
        clearLineAt(surf, 1, colors.blue)
        writeAt(surf, 2, 1, "BASIN & MIXER - DONANIM & DUGUM AYARLARI", colors.white, colors.blue)
        local fields = getBasinSettingsFields()
        local maxRows = math.max(4, h - 7)
        local startIdx = math.max(1, math.min(settingsCursor - 3, math.max(1, #fields - maxRows + 1)))
        for i = startIdx, math.min(#fields, startIdx + maxRows - 1) do
            local f = fields[i]
            local isSel = (i == settingsCursor)
            local raw = getFVal(f)
            local vStr = tostring(raw == nil and "" or raw)
            if f.kind == "bool" then vStr = raw and "ACIK" or "KAPALI"
            elseif f.kind == "periph" and vStr == "" then vStr = "(Secilmedi)"
            elseif f.kind == "periph" and not (isSel and settingsEditing) then vStr = shortPeriphLabel(vStr, math.max(12, w - 22)) end
            if isSel and settingsEditing then vStr = settingsBuffer .. "_" end
            writeAt(surf, 2, 3 + (i - startIdx), string.format("%s %-16s: %s", isSel and ">" or " ", f.label, vStr):sub(1, w - 2),
                isSel and colors.black or colors.white, isSel and colors.cyan or colors.black)
        end
        local sf = fields[settingsCursor]
        local fv = sf and tostring(getFVal(sf) or "") or ""
        writeAt(surf, 2, h - 4, ("SECILI: " .. (fv ~= "" and fv or "(Secilmedi)")):sub(1, w - 2), colors.cyan, colors.black)
        writeAt(surf, 2, h - 3, string.format("Ag: %d Basin | %d Tank | %d Depo | %d AE2",
            #discovered.basins, #discovered.fluidTanks, #discovered.inventories, #discovered.ae2Providers):sub(1, w - 2), colors.lightGray, colors.black)
        writeAt(surf, 2, h - 2, statusToast:sub(1, w - 2), colors.yellow, colors.black)
        writeAt(surf, 2, h - 1, "[Up/Dn]:Sec [Lt/Rt]:Degis [Enter]:Yaz [Del]:Temizle", colors.cyan, colors.black)
        writeAt(surf, 2, h,     "[R]:Tara [M]:Mechanical Moda Gec [Esc/Q]:Don", colors.lightGray, colors.black)
    end

    local function renderAll(force)
        local sig = table.concat({
            uiMode, tostring(core.cfg.nodeId), tostring(core:getEffectiveStatus()),
            tostring(core.totalCrafted), tostring(core.lastAction), tostring(core.lastError),
            statusToast, tostring(selectedRecipeIdx), tostring(recipeScroll),
            tostring(settingsCursor), tostring(settingsEditing), settingsBuffer, calStage, calLastMsg,
            tostring(cachedStat.noneOk), tostring(cachedStat.heatedOk), tostring(cachedStat.superheatedOk),
            tostring(cachedStat.noneBusy), tostring(cachedStat.heatedBusy), tostring(cachedStat.superheatedBusy),
            tostring(cachedStat.pressNoneOk), tostring(cachedStat.pressHeatedOk), tostring(cachedStat.pressSuperheatedOk),
            tostring(cachedStat.pressNoneBusy), tostring(cachedStat.pressHeatedBusy), tostring(cachedStat.pressSuperheatedBusy),
            tostring(cachedStat.inputCount), tostring(cachedStat.tankOk)
        }, "|")
        if force or sig ~= lastTermSig then
            lastTermSig = sig
            withBuffer(parentTerm, function(buf)
                if uiMode == "CALIBRATE" then drawBasinCal(buf)
                elseif uiMode == "SETTINGS" then drawBasinSet(buf)
                else drawBasinDash(buf, false) end
            end)
        end
        for _, mon in ipairs(monitors) do
            pcall(withBuffer, mon, function(buf) drawBasinDash(buf, true) end)
        end
    end

    renderAll(true)
    stepTimer = scheduleStepTimer()

    while running do
        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "timer" and p1 == stepTimer then
            if uiMode == "CALIBRATE" then
                local matched = core:calibrateBasinTarget(calBasins, calBaseline, true)
                if matched then
                    calLastMsg = "[OK] " .. calStage .. " -> " .. shortPeriphLabel(matched, 22)
                    statusToast = calLastMsg
                    advanceBasinCal(matched)
                end
            else
                local res = core:step()
                if res and res.action == "FINISHED" then statusToast = "Tamamlandi: " .. tostring(res.recipe)
                elseif res and res.error then statusToast = "HATA: " .. tostring(res.error) end
                cachedStat = core.lastBasinStatus or core:getBasinStatus()
            end
            core:maybeBroadcastHeartbeat()
            renderAll(false)
            stepTimer = scheduleStepTimer()
        elseif ev == "rednet_message" then
            if core:handleBaseBusMessage(p1, p2, p3) then renderAll(false) end
        elseif ev == "peripheral" or ev == "peripheral_detach" then
            monitors = findExternalMonitors()
            discovered = core:discoverPeripherals()
            calBasins = discovered.basins
            core:openBaseBus()
            cachedStat = core:getBasinStatus()
            renderAll(true)
        elseif ev == "char" and uiMode == "SETTINGS" and settingsEditing then
            settingsBuffer = settingsBuffer .. tostring(p1)
            renderAll(false)
        elseif ev == "key" then
            local key = p1
            if uiMode == "CALIBRATE" then
                if key == keys.s then calLastMsg = "[ATLANDI] " .. calStage; advanceBasinCal(nil)
                elseif key == keys.escape or key == keys.q then finishBasinCal("Kalibrasyon kaydedilip cikildi.") end
            elseif uiMode == "SETTINGS" then
                local fields = getBasinSettingsFields()
                local f = fields[settingsCursor]
                if settingsEditing then
                    if key == keys.enter or key == keys.numPadEnter then
                        if f then
                            if f.kind == "number" then
                                local n = tonumber(settingsBuffer)
                                if n then setFVal(f, math.max(f.min or n, math.min(f.max or n, n))) end
                            else
                                setFVal(f, settingsBuffer ~= "" and settingsBuffer or (f.optional and nil or ""))
                            end
                            core:saveConfig(); cachedStat = core:getBasinStatus()
                        end
                        settingsEditing = false
                    elseif key == keys.backspace then settingsBuffer = settingsBuffer:sub(1, math.max(0, #settingsBuffer - 1))
                    elseif key == keys.escape then settingsEditing = false end
                else
                    if key == keys.up then settingsCursor = math.max(1, settingsCursor - 1)
                    elseif key == keys.down then settingsCursor = math.min(#fields, settingsCursor + 1)
                    elseif key == keys.r then discovered = core:discoverPeripherals(); statusToast = "Cihazlar tarandi."
                    elseif (key == keys.delete or key == keys.backspace) and f and f.optional then
                        setFVal(f, nil); core:saveConfig(); cachedStat = core:getBasinStatus()
                    elseif keys.m and key == keys.m then
                        core.cfg.mode = "MECHANICAL"; core:saveConfig()
                        switchResult = "SWITCH_MECHANICAL"; running = false
                    elseif key == keys.escape or key == keys.q then
                        uiMode = "MAIN"; cachedStat = core:getBasinStatus()
                    elseif key == keys.enter or key == keys.numPadEnter then
                        if f and f.kind == "bool" then setFVal(f, not getFVal(f)); core:saveConfig(); core:openBaseBus()
                        elseif f then settingsEditing = true; settingsBuffer = tostring(getFVal(f) or "") end
                    elseif (key == keys.left or key == keys.right) and f then
                        local dir = (key == keys.right) and 1 or -1
                        if f.kind == "periph" then
                            local opts = discovered[f.listKey] or {}
                            if #opts > 0 then setFVal(f, cycleOpt(getFVal(f), opts, dir)); core:saveConfig(); cachedStat = core:getBasinStatus() end
                        elseif f.kind == "bool" then setFVal(f, not getFVal(f)); core:saveConfig(); core:openBaseBus()
                        elseif f.kind == "number" then
                            local v = (tonumber(getFVal(f)) or 0) + dir * (f.step or 1)
                            setFVal(f, math.max(f.min or v, math.min(f.max or v, tonumber(string.format("%.2f", v)))))
                            core:saveConfig()
                        end
                    end
                end
            else
                local recipes = core:getSortedRecipes()
                if key ~= keys.d then confirmDeleteName = nil end
                if key == keys.q then running = false
                elseif key == keys.p then
                    core.paused = not core.paused
                    if not core.paused then core.lastError = nil end
                    statusToast = core.paused and "Basin DURAKLATILDI." or "Basin AKTIF."
                    core:broadcastTelemetry()
                elseif key == keys.c then startBasinCal()
                elseif keys.i and key == keys.i then
                    local imp, errI = core:importDefaultRecipes({ overwrite = false })
                    statusToast = errI and ("Hata: " .. tostring(errI)) or (imp > 0 and (tostring(imp) .. " basin tarif yuklendi.") or "Tum tarifler zaten yuklu.")
                elseif key == keys.s then discovered = core:discoverPeripherals(); settingsEditing = false; uiMode = "SETTINGS"
                elseif keys.x and key == keys.x then core:resetActiveJobs(); statusToast = "Basin isleri sifirlandi."
                elseif key == keys.d then
                    local sel = recipes[selectedRecipeIdx]
                    if sel then
                        if confirmDeleteName == sel.name then core:deleteRecipe(sel.name); confirmDeleteName = nil; statusToast = "Silindi: " .. sel.name
                        else confirmDeleteName = sel.name; statusToast = "Silmek icin tekrar [D]: " .. sel.name end
                    end
                elseif key == keys.up then selectedRecipeIdx = math.max(1, selectedRecipeIdx - 1)
                elseif key == keys.down then selectedRecipeIdx = math.min(math.max(1, #recipes), selectedRecipeIdx + 1)
                end
            end
            renderAll(false)
        elseif ev == "terminate" then
            running = false
        end
    end

    setColors(parentTerm, colors.white, colors.black)
    parentTerm.clear()
    parentTerm.setCursorPos(1, 1)
    return switchResult
end

return BasinCore
