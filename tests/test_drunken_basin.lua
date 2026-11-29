--[[
    Unit Test: Drunken Crafter — 3-Heat Basin & Mechanical Mixer (`create:mixing`)
    Verifies:
      1. test_heated_brass_mixing (Copper + Zinc #tag -> heated Basin -> 2x Brass Ingot to AE2)
      2. test_fluid_and_solid_mixing (Solid + inputTank fluid push + fluid/solid AE2 return)
      3. test_parallel_three_basins (Simultaneous none + heated + superheated mixing without collision)
      4. test_missing_basin_heat_warning (Uncalibrated superheated Basin warns cleanly without crashing)
      5. test_sequenced_and_basin_corunner_and_calibration (Co-running with SequencedCore, Touch-Map calibration, timeout, default DB, manifests)
]]

package.path = "./?.lua;" .. package.path

local function assert_eq(actual, expected, desc)
    if actual ~= expected then
        error(string.format("FAILED [%s]:\n  Expected: %s\n  Actual:   %s", desc, tostring(expected), tostring(actual)), 2)
    end
    print("  PASS: " .. desc)
end

local function assert_true(cond, desc)
    if not cond then
        error("FAILED [" .. desc .. "]: condition was false", 2)
    end
    print("  PASS: " .. desc)
end

print("=== Running Drunken Crafter 3-Heat Basin & Mixer Tests ===")

local orig_fs = _G.fs
local orig_textutils = _G.textutils
local orig_peripheral = _G.peripheral
local orig_redstone = _G.redstone
local orig_rednet = _G.rednet
local orig_os = _G.os
local orig_sleep = _G.sleep
local orig_term = _G.term
local orig_window = _G.window
local orig_colors = _G.colors
local orig_keys = _G.keys
local orig_loaded_crafter = package.loaded["lib.crafter_core"]
local orig_loaded_seq = package.loaded["lib.sequenced_core"]
local orig_loaded_basin = package.loaded["lib.basin_core"]

local function restoreGlobals()
    _G.fs = orig_fs
    _G.textutils = orig_textutils
    _G.peripheral = orig_peripheral
    _G.redstone = orig_redstone
    _G.rednet = orig_rednet
    _G.os = orig_os
    _G.sleep = orig_sleep
    _G.term = orig_term
    _G.window = orig_window
    _G.colors = orig_colors
    _G.keys = orig_keys
    package.loaded["lib.crafter_core"] = orig_loaded_crafter
    package.loaded["lib.sequenced_core"] = orig_loaded_seq
    package.loaded["lib.basin_core"] = orig_loaded_basin
end

local function serializeLuaVal(val, indent)
    indent = indent or ""
    if type(val) == "string" then
        return string.format("%q", val)
    elseif type(val) == "number" or type(val) == "boolean" then
        return tostring(val)
    elseif type(val) == "table" then
        local parts = {}
        for k, v in pairs(val) do
            local kStr = (type(k) == "number") and ("[" .. k .. "]") or ("[" .. string.format("%q", tostring(k)) .. "]")
            table.insert(parts, indent .. "  " .. kStr .. " = " .. serializeLuaVal(v, indent .. "  "))
        end
        return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
    end
    return "nil"
end

local function createBasinEnv()
    local state = {
        files = {},
        dirs = { ["/"] = true },
        periphs = {},
        types = {},
        itemTags = {},
        rednetOpen = {},
        rednetBroadcasts = {},
        rednetSends = {},
        epochMs = 1700000000000,
        clockSec = 500.0,
        computerId = 14
    }

    _G.window = nil
    _G.fs = {
        exists = function(path) return state.files[path] ~= nil or state.dirs[path] == true end,
        getDir = function(path) return path:match("^(.*)/[^/]+$") or "" end,
        makeDir = function(dir) state.dirs[dir] = true; return true end,
        copy = function(src, dst)
            assert(state.files[src] ~= nil, "fs.copy missing src: " .. tostring(src))
            state.files[dst] = state.files[src]
        end,
        open = function(path, mode)
            if mode == "r" then
                local content = state.files[path]
                if not content then return nil end
                return { readAll = function() return content end, close = function() end }
            elseif mode == "w" then
                local buf = ""
                return {
                    write = function(s) buf = buf .. tostring(s) end,
                    close = function() state.files[path] = buf end
                }
            end
            return nil
        end
    }

    _G.textutils = {
        serialize = function(tbl) return serializeLuaVal(tbl) end,
        unserialize = function(str)
            if type(str) ~= "string" then return nil end
            local fn = load("return " .. str, "unserialize", "t", {})
            if not fn then return nil end
            local ok, res = pcall(fn)
            return ok and res or nil
        end
    }

    _G.colors = {
        white = 1, orange = 2, magenta = 4, lightBlue = 8, yellow = 16, lime = 32,
        pink = 64, gray = 128, lightGray = 256, cyan = 512, purple = 1024, blue = 2048,
        brown = 4096, green = 8192, red = 16384, black = 32768
    }

    _G.keys = {
        escape = 1, one = 2, two = 3, three = 4, tab = 15, enter = 28, numPadEnter = 156,
        backspace = 14, delete = 211, up = 200, down = 208, left = 203, right = 205,
        pageUp = 201, pageDown = 209, c = 46, d = 32, i = 23, l = 38, m = 50, p = 25,
        q = 16, r = 19, s = 31, t = 20, x = 45
    }

    _G.sleep = function(sec) state.clockSec = state.clockSec + (tonumber(sec) or 0) end
    _G.redstone = { setOutput = function() end, getOutput = function() return false end }

    _G.rednet = {
        open = function(name) state.rednetOpen[name] = true end,
        isOpen = function(name)
            if name then return state.rednetOpen[name] == true end
            for _, v in pairs(state.rednetOpen) do if v then return true end end
            return false
        end,
        broadcast = function(msg, proto)
            table.insert(state.rednetBroadcasts, { msg = msg, protocol = proto })
        end,
        send = function(targetId, msg, proto)
            table.insert(state.rednetSends, { targetId = targetId, msg = msg, protocol = proto })
        end
    }

    _G.os = {
        getComputerID = function() return state.computerId end,
        epoch = function() return state.epochMs end,
        time = function() return state.epochMs / 1000 end,
        clock = function() return state.clockSec end,
        startTimer = function() return 1 end,
        pullEvent = function() return "terminate" end
    }

    local function makeContainer(name, ptypes, initialSlots, initialFluids, maxSlots)
        maxSlots = maxSlots or 16
        local inv = {
            _slots = {},
            _fluids = {}
        }
        for k, v in pairs(initialSlots or {}) do
            inv._slots[k] = { name = v.name, count = v.count, nbt = v.nbt }
        end
        for fk, fv in pairs(initialFluids or {}) do
            inv._fluids[fk] = fv
        end

        function inv.size() return maxSlots end
        function inv.list()
            local out = {}
            for s, item in pairs(inv._slots) do
                if item and item.count > 0 then
                    out[s] = { name = item.name, count = item.count, nbt = item.nbt }
                end
            end
            return out
        end
        function inv.getItemDetail(slot)
            local item = inv._slots[slot]
            if item and item.count > 0 then
                return {
                    name = item.name,
                    count = item.count,
                    nbt = item.nbt,
                    maxCount = 64,
                    tags = state.itemTags[item.name]
                }
            end
            return nil
        end
        function inv.pushItems(targetName, fromSlot, limit, toSlot)
            local tgt = state.periphs[targetName]
            if not tgt or not tgt._slots then return 0 end
            local src = inv._slots[fromSlot]
            if not src or src.count <= 0 then return 0 end
            local toMove = math.min(src.count, limit or src.count)
            if toSlot then
                local ex = tgt._slots[toSlot]
                if ex and (ex.name ~= src.name or ex.nbt ~= src.nbt) then return 0 end
                if ex then ex.count = ex.count + toMove
                else tgt._slots[toSlot] = { name = src.name, count = toMove, nbt = src.nbt } end
            else
                local placed = false
                for i = 1, (tgt.size and tgt.size() or 16) do
                    local ex = tgt._slots[i]
                    if ex and ex.name == src.name and ex.nbt == src.nbt and ex.count < 64 then
                        local add = math.min(toMove, 64 - ex.count)
                        ex.count = ex.count + add
                        toMove = add
                        placed = true
                        break
                    end
                end
                if not placed then
                    for i = 1, (tgt.size and tgt.size() or 16) do
                        if not tgt._slots[i] then
                            tgt._slots[i] = { name = src.name, count = toMove, nbt = src.nbt }
                            placed = true
                            break
                        end
                    end
                end
                if not placed then return 0 end
            end
            src.count = src.count - toMove
            if src.count <= 0 then inv._slots[fromSlot] = nil end
            return toMove
        end
        function inv.pullItems(fromName, fromSlot, limit, toSlot)
            local srcP = state.periphs[fromName]
            if not srcP or not srcP.pushItems then return 0 end
            return srcP.pushItems(name, fromSlot, limit, toSlot)
        end
        function inv.tanks()
            local list = {}
            for fn, amt in pairs(inv._fluids) do
                if amt > 0 then
                    table.insert(list, { name = fn, amount = amt })
                end
            end
            table.sort(list, function(a, b) return a.name < b.name end)
            return list
        end
        function inv.pushFluid(targetName, limit, fluidName)
            local tgt = state.periphs[targetName]
            if not tgt or not tgt._fluids then return 0 end
            local chosen = fluidName
            if not chosen then
                for fn, amt in pairs(inv._fluids) do
                    if amt > 0 then chosen = fn; break end
                end
            end
            if not chosen then return 0 end
            local avail = inv._fluids[chosen] or 0
            if avail <= 0 then return 0 end
            local toMove = math.min(avail, limit or avail)
            inv._fluids[chosen] = avail - toMove
            if inv._fluids[chosen] <= 0 then inv._fluids[chosen] = nil end
            tgt._fluids[chosen] = (tgt._fluids[chosen] or 0) + toMove
            return toMove
        end
        function inv.pullFluid(fromName, limit, fluidName)
            local srcP = state.periphs[fromName]
            if not srcP or not srcP.pushFluid then return 0 end
            return srcP.pushFluid(name, limit, fluidName)
        end

        state.periphs[name] = inv
        state.types[name] = type(ptypes) == "table" and ptypes or { ptypes }
        return inv
    end

    _G.peripheral = {
        getNames = function()
            local list = {}
            for k in pairs(state.periphs) do table.insert(list, k) end
            table.sort(list)
            return list
        end,
        isPresent = function(name) return state.periphs[name] ~= nil end,
        getType = function(name)
            local t = state.types[name]
            if not t then return nil end
            return (table.unpack or unpack)(t)
        end,
        hasType = function(name, target)
            for _, x in ipairs(state.types[name] or {}) do
                if x == target then return true end
            end
            return false
        end,
        wrap = function(name) return state.periphs[name] end,
        call = function(name, method, ...)
            local p = state.periphs[name]
            assert(p and type(p[method]) == "function", "Missing method " .. tostring(method) .. " on " .. tostring(name))
            return p[method](...)
        end
    }

    -- Default peripherals: input barrel, input fluid tank, AE2 provider, 3 basins, wireless modem
    makeContainer("sophisticatedstorage:barrel_0", { "sophisticatedstorage:barrel", "inventory" }, {}, nil, 27)
    makeContainer("create:fluid_tank_0", { "create:fluid_tank", "fluid_storage" }, nil, {}, 0)
    makeContainer("extendedae:ex_pattern_provider_0", { "extendedae:ex_pattern_provider", "inventory", "fluid_storage" }, {}, {}, 27)
    makeContainer("create:basin_0", { "create:basin", "inventory", "fluid_storage" }, {}, {}, 9)
    makeContainer("create:basin_1", { "create:basin", "inventory", "fluid_storage" }, {}, {}, 9)
    makeContainer("create:basin_2", { "create:basin", "inventory", "fluid_storage" }, {}, {}, 9)
    state.periphs["modem_0"] = { isWireless = function() return true end }
    state.types["modem_0"] = { "modem" }

    state.itemTags = {
        ["minecraft:copper_ingot"] = { ["c:ingots/copper"] = true },
        ["create:zinc_ingot"]      = { ["c:ingots/zinc"] = true },
        ["create:zinc_nugget"]     = { ["c:nuggets/zinc"] = true },
        ["minecraft:cobblestone"]  = { ["c:cobblestones"] = true },
        ["minecraft:redstone"]     = { ["c:dusts/redstone"] = true },
        ["minecraft:quartz"]       = { ["c:gems/quartz"] = true }
    }

    local fReal = assert(io.open("data/basin_recipes_default.db", "r"), "data/basin_recipes_default.db exists")
    state.files["/data/basin_recipes_default.db"] = fReal:read("*a")
    fReal:close()

    state.makeContainer = makeContainer
    return state
end

local okAll, errAll = pcall(function()
    -- 1. test_heated_brass_mixing
    do
        print("[1] test_heated_brass_mixing")
        local env = createBasinEnv()
        package.loaded["lib.sequenced_core"] = nil
        package.loaded["lib.basin_core"] = nil
        local BasinCore = require("lib.basin_core")

        local core = BasinCore.new({
            autoLoad = true,
            config = {
                nodeId = "BASIN-01",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                basins = {
                    none = "create:basin_0",
                    heated = "create:basin_1",
                    superheated = "create:basin_2"
                }
            }
        })
        core:openBaseBus()
        assert_true(core.autoImportedDefaultCount >= 90, "Auto-imported FTB Skies 2 basin DB (" .. tostring(core.autoImportedDefaultCount) .. ")")

        local inputBarrel = env.periphs["sophisticatedstorage:barrel_0"]
        local heatedBasin = env.periphs["create:basin_1"]
        local ae2 = env.periphs["extendedae:ex_pattern_provider_0"]

        inputBarrel._slots[1] = { name = "minecraft:copper_ingot", count = 1 }
        inputBarrel._slots[2] = { name = "create:zinc_ingot", count = 1 }

        local r1 = core:step()
        assert_eq(r1.action, "STARTED", "Brass Ingot mixing started")
        assert_true(core.activeJobs.heated ~= nil, "Job assigned to heated Basin")
        assert_true(core.activeJobs.none == nil and core.activeJobs.superheated == nil, "Normal & Superheated basins untouched")
        assert_eq(heatedBasin._slots[1].name, "minecraft:copper_ingot", "Copper pushed to heated Basin")
        assert_eq(heatedBasin._slots[2].name, "create:zinc_ingot", "Zinc pushed to heated Basin")

        -- Before mixer finishes, step() keeps waiting in MIXING state
        assert_eq(core:step().action, "MIXING", "Stays in MIXING while mixer spins")

        -- Simulate Mechanical Mixer completing heated Brass Ingot
        heatedBasin._slots = { [1] = { name = "create:brass_ingot", count = 2 } }
        local r2 = core:step()
        assert_eq(r2.action, "FINISHED", "Detected 2x Brass Ingot completion")
        assert_eq(core.totalCrafted, 1, "totalCrafted == 1")
        assert_true(core.activeJobs.heated == nil, "heated activeJob cleared")
        assert_true(heatedBasin._slots[1] == nil, "heated Basin drained clean")
        assert_eq(ae2._slots[1].name, "create:brass_ingot", "Brass Ingot returned to AE2 Pattern Provider")
        assert_eq(ae2._slots[1].count, 2, "2x Brass Ingot count returned to AE2")
        assert_eq(#env.rednetBroadcasts, 1, "CRAFT_EVENT broadcast emitted")
        assert_eq(env.rednetBroadcasts[1].msg.nodeType, "BASIN_MIXER", "Broadcast nodeType == BASIN_MIXER")
        assert_eq(env.rednetBroadcasts[1].msg.heat, "heated", "Broadcast heat == heated")
    end

    -- 2. test_fluid_and_solid_mixing
    do
        print("[2] test_fluid_and_solid_mixing")
        local env = createBasinEnv()
        package.loaded["lib.basin_core"] = nil
        local BasinCore = require("lib.basin_core")

        local core = BasinCore.new({
            autoLoad = true,
            config = {
                nodeId = "BASIN-FLUID",
                inputName = "sophisticatedstorage:barrel_0",
                inputTankName = "create:fluid_tank_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                basins = {
                    none = "create:basin_0",
                    heated = "create:basin_1"
                }
            }
        })

        local inputBarrel = env.periphs["sophisticatedstorage:barrel_0"]
        local inputTank = env.periphs["create:fluid_tank_0"]
        local noneBasin = env.periphs["create:basin_0"]
        local heatedBasin = env.periphs["create:basin_1"]
        local ae2 = env.periphs["extendedae:ex_pattern_provider_0"]

        -- Part A: Solid + Water -> Solid output (AE2 Fluix Crystal in `none` Basin)
        inputBarrel._slots[1] = { name = "minecraft:redstone", count = 1 }
        inputBarrel._slots[2] = { name = "ae2:charged_certus_quartz_crystal", count = 1 }
        inputBarrel._slots[3] = { name = "minecraft:quartz", count = 1 }
        inputTank._fluids["minecraft:water"] = 500

        local sA = core:step()
        assert_eq(sA.action, "STARTED", "Fluix Crystal solid+fluid mixing started")
        assert_eq(noneBasin._fluids["minecraft:water"], 250, "250 mB water pushed from inputTank to none Basin")
        assert_eq(inputTank._fluids["minecraft:water"], 250, "Remaining 250 mB stayed in inputTank")

        noneBasin._slots = { [1] = { name = "ae2:fluix_crystal", count = 2 } }
        noneBasin._fluids = {}
        local fA = core:step()
        assert_eq(fA.action, "FINISHED", "Fluix Crystal finished")
        assert_eq(ae2._slots[1].name, "ae2:fluix_crystal", "2x Fluix Crystal returned to AE2")

        -- Part B: Solid + #c:milk tag fluid -> Fluid output (Create Chocolate in `heated` Basin)
        inputBarrel._slots = {
            [1] = { name = "minecraft:sugar", count = 1 },
            [2] = { name = "minecraft:cocoa_beans", count = 1 }
        }
        inputTank._fluids["minecraft:milk"] = 250

        local sB = core:step()
        assert_eq(sB.action, "STARTED", "Chocolate mixing started via #c:milk fluid tag")
        assert_eq(heatedBasin._fluids["minecraft:milk"], 250, "250 mB milk pushed to heated Basin")

        heatedBasin._slots = {}
        heatedBasin._fluids = { ["create:chocolate"] = 250 }
        local fB = core:step()
        assert_eq(fB.action, "FINISHED", "Chocolate fluid mixing finished")
        assert_eq(ae2._fluids["create:chocolate"], 250, "250 mB create:chocolate pushed back to AE2 Pattern Provider")
        assert_true(heatedBasin._fluids["create:chocolate"] == nil, "heated Basin fluid drained clean")
    end

    -- 3. test_parallel_three_basins
    do
        print("[3] test_parallel_three_basins")
        local env = createBasinEnv()
        package.loaded["lib.basin_core"] = nil
        local BasinCore = require("lib.basin_core")

        local core = BasinCore.new({
            autoLoad = false,
            autoImportDefault = false,
            config = {
                nodeId = "BASIN-PAR",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                basins = {
                    none = "create:basin_0",
                    heated = "create:basin_1",
                    superheated = "create:basin_2"
                }
            }
        })

        core.recipes = {
            andesite_alloy = {
                name = "Andesite Alloy",
                heatRequirement = "none",
                totalCount = 2,
                ingredients = { ["minecraft:andesite"] = 1, ["#c:nuggets/zinc"] = 1 },
                fluidIngredients = {},
                results = { { item = "create:andesite_alloy", count = 1 } },
                fluidResults = {}
            },
            brass_ingot = {
                name = "Brass Ingot",
                heatRequirement = "heated",
                totalCount = 2,
                ingredients = { ["#c:ingots/copper"] = 1, ["#c:ingots/zinc"] = 1 },
                fluidIngredients = {},
                results = { { item = "create:brass_ingot", count = 2 } },
                fluidResults = {}
            },
            lava_cobble = {
                name = "Lava",
                heatRequirement = "superheated",
                totalCount = 1,
                ingredients = { ["#c:cobblestones"] = 1 },
                fluidIngredients = {},
                results = {},
                fluidResults = { ["minecraft:lava"] = 50 }
            }
        }

        local inputBarrel = env.periphs["sophisticatedstorage:barrel_0"]
        inputBarrel._slots[1] = { name = "minecraft:andesite", count = 1 }
        inputBarrel._slots[2] = { name = "create:zinc_nugget", count = 1 }
        inputBarrel._slots[3] = { name = "minecraft:copper_ingot", count = 1 }
        inputBarrel._slots[4] = { name = "create:zinc_ingot", count = 1 }
        inputBarrel._slots[5] = { name = "minecraft:cobblestone", count = 1 }

        local rStart = core:step()
        assert_eq(rStart.action, "STARTED", "Parallel batch started")
        assert_eq(#rStart.started, 3, "All 3 heat-level Basins started in a single tick")
        assert_eq(core:countActiveJobs(), 3, "countActiveJobs() == 3")
        assert_true(next(inputBarrel.list()) == nil, "All 5 ingredients dispatched cleanly from input barrel")

        -- Complete all 3 basins simultaneously
        env.periphs["create:basin_0"]._slots = { [1] = { name = "create:andesite_alloy", count = 1 } }
        env.periphs["create:basin_1"]._slots = { [1] = { name = "create:brass_ingot", count = 2 } }
        env.periphs["create:basin_2"]._slots = {}
        env.periphs["create:basin_2"]._fluids = { ["minecraft:lava"] = 50 }

        local rFin = core:step()
        assert_eq(rFin.action, "FINISHED", "All 3 parallel basins finished cleanly")
        assert_eq(#rFin.finished, 3, "3 finished events reported")
        assert_eq(core.totalCrafted, 3, "totalCrafted == 3")
        assert_eq(core:countActiveJobs(), 0, "All 3 activeJobs cleared")
        assert_eq(env.periphs["extendedae:ex_pattern_provider_0"]._fluids["minecraft:lava"], 50, "Superheated 50 mB lava pushed to AE2")
    end

    -- 4. test_missing_basin_heat_warning
    do
        print("[4] test_missing_basin_heat_warning")
        local env = createBasinEnv()
        package.loaded["lib.basin_core"] = nil
        local BasinCore = require("lib.basin_core")

        local core = BasinCore.new({
            autoLoad = true,
            config = {
                nodeId = "BASIN-WARN",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                basins = {
                    none = "create:basin_0",
                    heated = "create:basin_1",
                    superheated = nil -- Intentionally NOT calibrated!
                }
            }
        })

        local inputBarrel = env.periphs["sophisticatedstorage:barrel_0"]
        inputBarrel._slots[1] = { name = "minecraft:cobblestone", count = 1 } -- Lava from cobble requires superheated
        inputBarrel._slots[2] = { name = "minecraft:copper_ingot", count = 1 }
        inputBarrel._slots[3] = { name = "create:zinc_ingot", count = 1 }

        local res = core:step()
        assert_eq(res.action, "MISSING_BASIN", "Uncalibrated superheated Basin surfaced MISSING_BASIN warning cleanly")
        assert_true(core.warnings.superheated ~= nil, "superheated warning recorded without crashing")
        assert_true(core.activeJobs.heated ~= nil, "Calibrated heated Basin STILL started Brass Ingot alongside warning!")
        assert_eq(inputBarrel._slots[1].name, "minecraft:cobblestone", "Superheated ingredient kept safely in input barrel")
    end

    -- 5. test_sequenced_and_basin_corunner_and_calibration
    do
        print("[5] test_sequenced_and_basin_corunner_and_calibration")
        local env = createBasinEnv()
        env.makeContainer("create:deployer_0", { "create:deployer", "inventory" }, {}, nil, 2)
        env.makeContainer("create:depot_0", { "create:depot", "inventory" }, {}, nil, 1)

        package.loaded["lib.sequenced_core"] = nil
        package.loaded["lib.basin_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local BasinCore = require("lib.basin_core")

        local seqCore = SequencedCore.new({
            autoLoad = false,
            autoImportDefault = false,
            config = {
                nodeId = "SEQ-BASIN-01",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                stations = {
                    deployer = "create:deployer_0",
                    deployerDepot = "create:depot_0"
                },
                basins = {}
            }
        })
        local basinCore = BasinCore.new({
            autoLoad = true,
            sharedConfig = seqCore.cfg,
            tagCache = seqCore.tagCache,
            basinTimeout = 20.0
        })

        -- Touch-Map calibration test
        local snap = basinCore:takeBasinSnapshot({ "create:basin_0", "create:basin_1", "create:basin_2" })
        env.periphs["create:basin_1"]._slots[1] = { name = "minecraft:dirt", count = 1 }
        local matched = basinCore:calibrateBasinTarget({ "create:basin_0", "create:basin_1", "create:basin_2" }, snap, true)
        assert_eq(matched, "create:basin_1", "Touch-Map detected block placed in create:basin_1")
        assert_true(env.periphs["create:basin_1"]._slots[1] == nil, "Calibration block returned to input barrel")
        env.periphs["sophisticatedstorage:barrel_0"]._slots = {}
        seqCore.cfg.basins.heated = matched

        -- Verify timeout warning on Basin (> 20s)
        env.periphs["sophisticatedstorage:barrel_0"]._slots[1] = { name = "minecraft:copper_ingot", count = 1 }
        env.periphs["sophisticatedstorage:barrel_0"]._slots[2] = { name = "create:zinc_ingot", count = 1 }
        assert_eq(basinCore:step({ reservedMatchers = seqCore:getRemainingReservedMatchers() }).action, "STARTED", "Co-runner started Brass Ingot")
        env.clockSec = env.clockSec + 25.0
        local tRes = basinCore:step()
        assert_eq(tRes.action, "TIMEOUT", "20s Basin timeout triggered warning")
        -- Once burner is refueled and Brass appears, Basin auto-recovers and finishes!
        env.periphs["create:basin_1"]._slots = { [1] = { name = "create:brass_ingot", count = 2 } }
        assert_eq(basinCore:step().action, "FINISHED", "Basin auto-recovered after Burner refueled")

        -- Verify manifests include lib/basin_core.lua and data/basin_recipes_default.db
        local rootManifest = dofile("manifest.lua")
        local instManifest = dofile("installer/manifest.lua")
        local pkg = rootManifest.packages.drunken_crafter
        assert_true(pkg ~= nil and instManifest.packages.drunken_crafter ~= nil, "Both manifests define drunken_crafter")
        local allListed = {}
        for _, p in ipairs(pkg.files or {}) do allListed[p] = true end
        for _, p in ipairs(pkg.remote_files or {}) do allListed[p] = true end
        assert_true(allListed["lib/basin_core.lua"], "Manifest lists lib/basin_core.lua")
        assert_true(allListed["data/basin_recipes_default.db"], "Manifest lists data/basin_recipes_default.db")
    end

    -- 6. test_press_basin_compacting_heated_and_superheated
    do
        print("[6] test_press_basin_compacting_heated_and_superheated")
        local env = createBasinEnv()
        env.makeContainer("create:basin_3", { "create:basin", "inventory", "fluid_storage" }, {}, {}, 9)
        env.makeContainer("create:basin_4", { "create:basin", "inventory", "fluid_storage" }, {}, {}, 9)
        env.makeContainer("create:basin_5", { "create:basin", "inventory", "fluid_storage" }, {}, {}, 9)

        env.itemTags["minecraft:egg"]        = { ["c:eggs"] = true }
        env.itemTags["minecraft:iron_ingot"] = { ["c:ingots/iron"] = true }
        env.itemTags["minecraft:coal"]       = { ["minecraft:coals"] = true }
        env.itemTags["minecraft:stone"]      = { ["c:stones"] = true }

        package.loaded["lib.basin_core"] = nil
        local BasinCore = require("lib.basin_core")
        local core = BasinCore.new({
            autoLoad = true,
            config = {
                nodeId = "BASIN-PRESS-MIX",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                basins = {
                    heated = "create:basin_1"
                },
                pressBasins = {
                    none        = "create:basin_3",
                    heated      = "create:basin_4",
                    superheated = "create:basin_5"
                }
            }
        })
        assert_true(core.autoImportedDefaultCount >= 120, "Default DB includes mixing + compacting (" .. tostring(core.autoImportedDefaultCount) .. ")")

        local inputBarrel = env.periphs["sophisticatedstorage:barrel_0"]
        local ae2 = env.periphs["extendedae:ex_pattern_provider_0"]

        -- Drop ingredients for ALL 4 recipes at once:
        -- 1) Heated Mixer Basin: Brass Ingot (copper + zinc)
        -- 2) Normal Press Basin: Blaze Cake Base (egg + sugar + cinder_flour)
        -- 3) Heated Press Basin: Cast Iron Ingot (iron_ingot + coal)
        -- 4) Superheated Press Basin: Blank Circuit (stone + redstone + iron_ingot + quartz -> 4x blank_circuit)
        inputBarrel._slots[1]  = { name = "minecraft:copper_ingot", count = 1 }
        inputBarrel._slots[2]  = { name = "create:zinc_ingot",      count = 1 }
        inputBarrel._slots[3]  = { name = "minecraft:egg",          count = 1 }
        inputBarrel._slots[4]  = { name = "minecraft:sugar",        count = 1 }
        inputBarrel._slots[5]  = { name = "create:cinder_flour",    count = 1 }
        inputBarrel._slots[6]  = { name = "minecraft:iron_ingot",   count = 2 }
        inputBarrel._slots[7]  = { name = "minecraft:coal",         count = 1 }
        inputBarrel._slots[8]  = { name = "minecraft:stone",        count = 1 }
        inputBarrel._slots[9]  = { name = "minecraft:redstone",     count = 1 }
        inputBarrel._slots[10] = { name = "minecraft:quartz",       count = 1 }

        local r1 = core:step()
        assert_eq(r1.action, "STARTED", "Started Mixer + 3 Press Basins in parallel")
        assert_eq(core:countActiveJobs(), 4, "4 parallel Basin jobs active (1 Mixer + 3 Press)")
        assert_true(core.activeJobs.heated ~= nil, "Mixer heated Basin active (Brass Ingot)")
        assert_true(core.activeJobs.press_none ~= nil, "Press normal Basin active (Blaze Cake Base)")
        assert_true(core.activeJobs.press_heated ~= nil, "Press heated Basin active (Cast Iron Ingot)")
        assert_true(core.activeJobs.press_superheated ~= nil, "Press superheated Basin active (Blank Circuit)")

        -- Complete all 4 basins
        env.periphs["create:basin_1"]._slots = { [1] = { name = "create:brass_ingot", count = 2 } }
        env.periphs["create:basin_3"]._slots = { [1] = { name = "create:blaze_cake_base", count = 1 } }
        env.periphs["create:basin_4"]._slots = { [1] = { name = "createbigcannons:cast_iron_ingot", count = 1 } }
        env.periphs["create:basin_5"]._slots = { [1] = { name = "create_new_age:blank_circuit", count = 4 } }

        local r2 = core:step()
        assert_eq(r2.action, "FINISHED", "All 4 Mixer & Press Basin jobs finished")
        assert_eq(core.totalCrafted, 4, "totalCrafted == 4")
        assert_eq(core:countActiveJobs(), 0, "All activeJobs cleared")

        local ae2Counts = {}
        for _, it in pairs(ae2.list()) do ae2Counts[it.name] = (ae2Counts[it.name] or 0) + it.count end
        assert_eq(ae2Counts["create:brass_ingot"], 2, "2x Brass Ingot returned to AE2")
        assert_eq(ae2Counts["create:blaze_cake_base"], 1, "1x Blaze Cake Base returned to AE2")
        assert_eq(ae2Counts["createbigcannons:cast_iron_ingot"], 1, "1x Cast Iron Ingot returned to AE2")
        assert_eq(ae2Counts["create_new_age:blank_circuit"], 4, "4x Blank Circuit returned to AE2")
    end

    -- 7. test_unified_output_and_slot10_ae2_return
    do
        print("[7] test_unified_output_and_slot10_ae2_return")
        local env = createBasinEnv()
        -- Make create:basin_1 an 18-slot Basin (slots 1..9 inputInventory + 10..18 outputInventory, like real Create!)
        env.makeContainer("create:basin_1", { "create:basin", "inventory", "fluid_storage" }, {}, {}, 18)

        package.loaded["lib.sequenced_core"] = nil
        package.loaded["lib.basin_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local BasinCore = require("lib.basin_core")

        local core = BasinCore.new({
            autoLoad = true,
            config = {
                nodeId = "BASIN-UNIFIED",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                basins = { heated = "create:basin_1" }
            }
        })

        -- Verify deduplication replaced shadowed create:brass_ingot with ftbmaterials:brass_ingot
        assert_true(core.recipes["ftbmaterials:brass_ingot"] ~= nil, "DB contains unified ftbmaterials:brass_ingot")
        assert_eq(core.recipes["create:brass_ingot"], nil, "Shadowed create:brass_ingot deduplicated out")

        -- Even if AlmostUnified dynamically rewrites output to a completely different namespace at runtime,
        -- AND places it in slot 10 (Create's outputInventory), BasinCore detects and returns it to AE2!
        local inputBarrel = env.periphs["sophisticatedstorage:barrel_0"]
        local heatedBasin = env.periphs["create:basin_1"]
        local ae2 = env.periphs["extendedae:ex_pattern_provider_0"]

        inputBarrel._slots[1] = { name = "minecraft:copper_ingot", count = 1 }
        inputBarrel._slots[2] = { name = "create:zinc_ingot", count = 1 }
        assert_eq(core:step().action, "STARTED", "Started Brass Ingot mixing")

        heatedBasin._slots = { [10] = { name = "custompack:unified_brass_ingot", count = 2 } }
        local fin = core:step()
        assert_eq(fin.action, "FINISHED", "Detected runtime-unified output in Basin slot 10")
        assert_eq(ae2._slots[1].name, "custompack:unified_brass_ingot", "Runtime-unified output pushed to AE2")
        assert_eq(ae2._slots[1].count, 2, "2x runtime-unified output returned to AE2")

        -- Verify SequencedCore with trashName configured NEVER routes a 100%-chance unified output to trash!
        env.makeContainer("sophisticatedstorage:barrel_trash", { "sophisticatedstorage:barrel", "inventory" }, {}, nil, 27)
        env.makeContainer("create:depot_1", { "create:depot", "inventory" }, {}, nil, 1)
        local seqCore = SequencedCore.new({
            autoLoad = false,
            autoImportDefault = false,
            config = {
                nodeId = "SEQ-UNIFIED",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                trashName = "sophisticatedstorage:barrel_trash",
                stations = { pressDepot = "create:depot_1" }
            }
        })
        seqCore.recipes["sturdy"] = {
            name = "Sturdy Sheet",
            result = "create:sturdy_sheet",
            chance = 1.0,
            baseIngredient = "minecraft:cobblestone",
            transitionalItem = "create:unprocessed_obsidian_sheet",
            loops = 1,
            totalCount = 1,
            ingredients = { ["minecraft:cobblestone"] = 1 },
            sequence = { { type = "pressing" } }
        }
        inputBarrel._slots = { [1] = { name = "minecraft:cobblestone", count = 1 } }
        ae2._slots = {}
        assert_eq(seqCore:step().action, "MOVED", "Started Sturdy Sheet")
        env.periphs["create:depot_1"]._slots[1] = { name = "ftbmaterials:obsidian_plate", count = 1 }
        local sFin = seqCore:step()
        assert_eq(sFin.action, "FINISHED", "100%-chance unified sequenced output treated as FINISHED, not SCRAP")
        assert_eq(ae2._slots[1].name, "ftbmaterials:obsidian_plate", "Unified sequenced output returned to AE2")
        assert_true(env.periphs["sophisticatedstorage:barrel_trash"]._slots[1] == nil, "Trash barrel stayed empty")
    end
end)

restoreGlobals()

if not okAll then
    error(errAll, 0)
end

print(">>> All Drunken Crafter 3-Heat Basin & Mixer tests passed successfully!")
