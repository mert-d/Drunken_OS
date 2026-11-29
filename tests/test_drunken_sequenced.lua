--[[
    Unit Test: Drunken Crafter v2 — Beltless Multi-Depot Sequenced Assembly & Unified Mode Router
    Verifies:
      1. test_legacy_config_defaults_to_mechanical (zero breaking change on existing Mechanical config + wizard test)
      2. test_precision_mechanism_full_5_loops (5 loops x 3 deploying steps, NBT tracking, AE2 return, CRAFT_EVENT)
      3. test_probabilistic_scrap_routing (scrap routed to trashName barrel when present, fallback to AE2)
      4. test_spout_and_press_sequence (Sturdy Sheet: Lava Spout depot -> Press depot x2 using real default DB)
      5. test_timeout_calibration_tui_and_base_bus (stepTimeout guard, depot calibration, Base Bus, Sequenced TUI)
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

print("=== Running Drunken Crafter v2 Sequenced Assembly Tests ===")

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
local orig_loaded_seq = package.loaded["lib.sequenced_core"]
local orig_loaded_mech = package.loaded["lib.crafter_core"]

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
    package.loaded["lib.sequenced_core"] = orig_loaded_seq
    package.loaded["lib.crafter_core"] = orig_loaded_mech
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

local function createSeqEnv(opts)
    opts = opts or {}
    local state = {
        files = {},
        dirs = { ["/"] = true },
        periphs = {},
        types = {},
        itemTags = opts.itemTags or {},
        rednetOpen = {},
        rednetBroadcasts = {},
        rednetSends = {},
        epochMs = 1700000000000,
        clockSec = 100.0,
        computerId = opts.computerId or 88
    }

    _G.fs = {
        exists = function(path)
            return state.files[path] ~= nil or state.dirs[path] == true
        end,
        getDir = function(path)
            return path:match("^(.*)/[^/]+$") or ""
        end,
        makeDir = function(dir)
            state.dirs[dir] = true
            return true
        end,
        copy = function(src, dst)
            assert(state.files[src] ~= nil, "copy missing src: " .. tostring(src))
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
        serialize = function(v) return serializeLuaVal(v) end,
        unserialize = function(str)
            local fn = load("return " .. tostring(str))
            if fn then return fn() end
            return nil
        end
    }

    _G.colors = {
        white = 1, orange = 2, magenta = 4, lightBlue = 8, yellow = 16, lime = 32,
        pink = 64, gray = 128, lightGray = 256, cyan = 512, purple = 1024,
        blue = 2048, brown = 4096, green = 8192, red = 16384, black = 32768
    }
    _G.window = nil

    _G.keys = {
        escape = 1, one = 2, two = 3, tab = 15, enter = 28, numPadEnter = 156, backspace = 14, delete = 211,
        up = 200, down = 208, left = 203, right = 205, pageUp = 201, pageDown = 209,
        c = 46, d = 32, i = 23, l = 38, m = 50, p = 25, q = 16, r = 19, s = 31, t = 20, x = 45
    }

    _G.sleep = function(sec)
        state.clockSec = state.clockSec + (tonumber(sec) or 0)
    end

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

    local function makeInventory(name, ptype, initialSlots, optsInv)
        optsInv = optsInv or {}
        local slots = {}
        for k, v in pairs(initialSlots or {}) do
            slots[k] = { name = v.name, count = v.count, nbt = v.nbt }
        end
        local maxSlots = optsInv.maxSlots or 27

        local inv = { _slots = slots }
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
                if ex then
                    ex.count = ex.count + toMove
                else
                    tgt._slots[toSlot] = { name = src.name, count = toMove, nbt = src.nbt }
                end
            else
                local placed = false
                for i = 1, (tgt.size and tgt.size() or 27) do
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
                    for i = 1, (tgt.size and tgt.size() or 27) do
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
        function inv.pullItems(sourceName, fromSlot, limit, toSlot)
            local src = state.periphs[sourceName]
            if not src or not src.pushItems then return 0 end
            return src.pushItems(name, fromSlot, limit, toSlot)
        end

        state.periphs[name] = inv
        state.types[name] = ptype
        return inv
    end

    state.makeInventory = makeInventory

    _G.peripheral = {
        getNames = function()
            local out = {}
            for k in pairs(state.periphs) do table.insert(out, k) end
            table.sort(out)
            return out
        end,
        isPresent = function(name) return state.periphs[name] ~= nil end,
        getType = function(name)
            local t = state.types[name]
            if type(t) == "table" then return table.unpack(t) end
            return t
        end,
        hasType = function(name, t)
            local st = state.types[name]
            if type(st) == "table" then
                for _, v in ipairs(st) do if v == t then return true end end
                return false
            end
            return st == t
        end,
        wrap = function(name) return state.periphs[name] end,
        call = function(name, method, ...)
            local p = state.periphs[name]
            if not p then error("No peripheral: " .. tostring(name), 2) end
            return p[method](...)
        end
    }

    makeInventory("sophisticatedstorage:barrel_0", { "sophisticatedstorage:barrel", "inventory" }, {})
    makeInventory("sophisticatedstorage:barrel_trash", { "sophisticatedstorage:barrel", "inventory" }, {})
    makeInventory("extendedae:ex_pattern_provider_0", { "extendedae:ex_pattern_provider", "inventory" }, {})
    makeInventory("create:deployer_0", { "create:deployer", "inventory" }, {}, { maxSlots = 1 })
    makeInventory("create:depot_0", { "create:depot", "inventory" }, {}, { maxSlots = 1 })
    makeInventory("create:depot_1", { "create:depot", "inventory" }, {}, { maxSlots = 1 })
    makeInventory("create:depot_2", { "create:depot", "inventory" }, {}, { maxSlots = 1 })
    makeInventory("create:depot_3", { "create:depot", "inventory" }, {}, { maxSlots = 1 })

    state.periphs["top"] = { isWireless = function() return true end }
    state.types["top"] = "modem"

    return state
end

local okAll, errAll = pcall(function()
    -- 1. test_legacy_config_defaults_to_mechanical + First-Run Mode Wizard
    do
        print("[1] test_legacy_config_defaults_to_mechanical")
        local env = createSeqEnv()
        -- Legacy config WITHOUT `mode` field
        env.files["/etc/drunken_crafter.cfg"] = [[{
            nodeId = "CRAFTER-01",
            inputName = "sophisticatedstorage:barrel_0",
            outputName = "sophisticatedstorage:barrel_trash",
            ae2Name = "extendedae:ex_pattern_provider_0",
            gridMap = {}
        }]]

        package.loaded["lib.crafter_core"] = nil
        package.loaded["lib.sequenced_core"] = nil
        local clientChunk = assert(loadfile("clients/Drunken_Crafter.lua"))
        local clientMod = clientChunk("Drunken_Crafter")

        local fakeTerm = {
            getSize = function() return 51, 19 end,
            isColor = function() return true end,
            setTextColor = function() end,
            setBackgroundColor = function() end,
            setCursorPos = function() end,
            clear = function() end,
            write = function() end
        }
        _G.term = { current = function() return fakeTerm end }

        local resolved = clientMod.resolveInitialMode({}, fakeTerm, "/etc/drunken_crafter.cfg")
        assert_eq(resolved, "MECHANICAL", "Legacy config without `mode` defaults silently to MECHANICAL")

        -- Now test fresh system (no config file): wizard selects [2] Sequenced
        env.files["/etc/drunken_crafter.cfg"] = nil
        local wizEvents = { { "key", _G.keys.two } }
        local wizIdx = 0
        _G.os.pullEvent = function()
            wizIdx = wizIdx + 1
            local e = wizEvents[wizIdx]
            if not e then return "terminate" end
            return e[1], e[2]
        end
        local wizMode = clientMod.resolveInitialMode({}, fakeTerm, "/etc/drunken_crafter.cfg")
        assert_eq(wizMode, "SEQUENCED", "First-run wizard [2] selects SEQUENCED mode")
        local savedCfg = _G.textutils.unserialize(env.files["/etc/drunken_crafter.cfg"])
        assert_eq(savedCfg.mode, "SEQUENCED", "First-run wizard persisted mode = SEQUENCED")
    end

    -- 2. test_precision_mechanism_full_5_loops
    do
        print("[2] test_precision_mechanism_full_5_loops")
        local env = createSeqEnv({
            itemTags = {
                ["create:golden_sheet"]   = { ["c:plates/gold"] = true },
                ["minecraft:iron_nugget"] = { ["c:nuggets/iron"] = true }
            }
        })
        package.loaded["lib.sequenced_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local core = SequencedCore.new({
            autoLoad = false,
            autoImportDefault = false,
            config = {
                nodeId = "SEQ-01",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                trashName = "sophisticatedstorage:barrel_trash",
                stations = {
                    deployer = "create:deployer_0",
                    deployerDepot = "create:depot_0",
                    pressDepot = "create:depot_1"
                }
            }
        })
        core:openBaseBus()

        core.recipes["create:precision_mechanism"] = {
            name             = "Precision Mechanism",
            result           = "create:precision_mechanism",
            resultCount      = 1,
            chance           = 0.80,
            baseIngredient   = "#c:plates/gold",
            transitionalItem = "create:incomplete_precision_mechanism",
            loops            = 5,
            totalCount       = 16,
            ingredients      = {
                ["#c:plates/gold"]        = 1,
                ["create:cogwheel"]       = 5,
                ["create:large_cogwheel"] = 5,
                ["#c:nuggets/iron"]       = 5
            },
            sequence = {
                { type = "deploying", item = "create:cogwheel" },
                { type = "deploying", item = "create:large_cogwheel" },
                { type = "deploying", item = "#c:nuggets/iron" }
            }
        }

        local inputBarrel = env.periphs["sophisticatedstorage:barrel_0"]
        inputBarrel._slots[1] = { name = "create:golden_sheet", count = 1 }
        inputBarrel._slots[2] = { name = "create:cogwheel", count = 5 }
        inputBarrel._slots[3] = { name = "create:large_cogwheel", count = 5 }
        inputBarrel._slots[4] = { name = "minecraft:iron_nugget", count = 5 }

        local expectedHeldPerStep = { "create:cogwheel", "create:large_cogwheel", "minecraft:iron_nugget" }
        local dep = env.periphs["create:deployer_0"]
        local dDepot = env.periphs["create:depot_0"]

        for loop = 1, 5 do
            for sIdx = 1, 3 do
                -- Trigger MOVE_TO_STATION
                local moveRes = core:step()
                assert_eq(moveRes.action, "MOVED", string.format("L%d S%d moved to station", loop, sIdx))
                assert_true(dep._slots[1] ~= nil, string.format("L%d S%d fed Deployer hand", loop, sIdx))
                assert_eq(dep._slots[1].name, expectedHeldPerStep[sIdx], string.format("L%d S%d correct Deployer item", loop, sIdx))

                -- Before machine processes, step() must stay in WAITING_PROCESS
                local waitRes = core:step()
                assert_eq(waitRes.action, "WAITING_PROCESS", string.format("L%d S%d waits before NBT change", loop, sIdx))

                -- Simulate Create Deployer strike: consumes held item & updates depot item/NBT
                dep._slots[1] = nil
                if loop == 5 and sIdx == 3 then
                    dDepot._slots[1] = { name = "create:precision_mechanism", count = 1, nbt = nil }
                else
                    dDepot._slots[1] = {
                        name = "create:incomplete_precision_mechanism",
                        count = 1,
                        nbt = string.format("seq_hash_%d_%d", loop, sIdx)
                    }
                end

                -- Poll completion
                local doneRes = core:step()
                if loop == 5 and sIdx == 3 then
                    assert_eq(doneRes.action, "FINISHED", "Final step 15 completed and finished job")
                else
                    assert_eq(doneRes.action, "STEP_DONE", string.format("L%d S%d detected NBT/item change", loop, sIdx))
                end
            end
        end

        assert_eq(core.totalCrafted, 1, "totalCrafted == 1")
        assert_eq(core.activeJob, nil, "activeJob cleared after completion")
        assert_true(dDepot._slots[1] == nil, "Deployer depot emptied after AE2 return")
        assert_eq(env.periphs["extendedae:ex_pattern_provider_0"]._slots[1].name, "create:precision_mechanism", "Finished Precision Mechanism returned to AE2")
        assert_true(#env.rednetBroadcasts >= 1, "CRAFT_EVENT broadcast sent")
        assert_eq(env.rednetBroadcasts[1].msg.nodeType, "SEQUENCED_ASSEMBLER", "CRAFT_EVENT nodeType == SEQUENCED_ASSEMBLER")
    end

    -- 3. test_probabilistic_scrap_routing
    do
        print("[3] test_probabilistic_scrap_routing")
        local env = createSeqEnv()
        package.loaded["lib.sequenced_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local core = SequencedCore.new({
            autoLoad = false,
            autoImportDefault = false,
            config = {
                nodeId = "SEQ-01",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                trashName = "sophisticatedstorage:barrel_trash",
                stations = { pressDepot = "create:depot_1" }
            }
        })

        core.recipes["lucky_plate"] = {
            name = "Lucky Plate",
            result = "create:precision_mechanism",
            chance = 0.80,
            baseIngredient = "minecraft:gold_ingot",
            transitionalItem = "create:incomplete_precision_mechanism",
            loops = 1,
            totalCount = 1,
            ingredients = { ["minecraft:gold_ingot"] = 1 },
            sequence = { { type = "pressing" } }
        }

        env.periphs["sophisticatedstorage:barrel_0"]._slots[1] = { name = "minecraft:gold_ingot", count = 1 }
        assert_eq(core:step().action, "MOVED", "Moved gold_ingot to pressDepot")

        -- Simulate bad roll producing scrap (clock instead of precision_mechanism)
        env.periphs["create:depot_1"]._slots[1] = { name = "minecraft:clock", count = 1 }
        local res = core:step()
        assert_eq(res.action, "SCRAP", "Detected probabilistic scrap result")
        assert_eq(core.totalScraps, 1, "totalScraps incremented to 1")
        assert_eq(core.totalCrafted, 0, "totalCrafted stayed 0 on scrap")
        assert_eq(env.periphs["sophisticatedstorage:barrel_trash"]._slots[1].name, "minecraft:clock", "Scrap routed to trashName barrel")
        assert_true(env.periphs["extendedae:ex_pattern_provider_0"]._slots[1] == nil, "Scrap NOT pushed to AE2 when trash barrel exists")
    end

    -- 4. test_spout_and_press_sequence (Sturdy Sheet from real default DB)
    do
        print("[4] test_spout_and_press_sequence")
        local env = createSeqEnv({
            itemTags = {
                ["create:powdered_obsidian"] = { ["c:dusts/obsidian"] = true }
            }
        })
        local fReal = assert(io.open("data/sequenced_recipes_default.db", "r"), "data/sequenced_recipes_default.db exists")
        env.files["/data/sequenced_recipes_default.db"] = fReal:read("*a")
        fReal:close()

        package.loaded["lib.sequenced_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local core = SequencedCore.new({
            autoLoad = true,
            config = {
                nodeId = "SEQ-01",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                stations = {
                    pressDepot = "create:depot_1",
                    spouts = { ["minecraft:lava"] = "create:depot_2" }
                }
            }
        })
        assert_true(core.autoImportedDefaultCount >= 250, "Auto-imported FTB Skies 2 sequenced DB (" .. tostring(core.autoImportedDefaultCount) .. ")")

        env.periphs["sophisticatedstorage:barrel_0"]._slots[1] = { name = "create:powdered_obsidian", count = 1 }

        -- Step 1: Filling with minecraft:lava on depot_2
        local r1 = core:step()
        assert_eq(r1.action, "MOVED", "Sturdy Sheet Step 1 moved powdered_obsidian to Lava Spout depot_2")
        assert_eq(env.periphs["create:depot_2"]._slots[1].name, "create:powdered_obsidian", "Item is on Lava Spout depot_2")

        env.periphs["create:depot_2"]._slots[1] = { name = "create:unprocessed_obsidian_sheet", count = 1, nbt = "step1_lava" }
        assert_eq(core:step().action, "STEP_DONE", "Step 1 (Lava Filling) detected completion")

        -- Step 2: Pressing #1 -> moves from depot_2 to pressDepot (depot_1)
        local r2 = core:step()
        assert_eq(r2.action, "MOVED", "Sturdy Sheet Step 2 moved transitional item to Press depot_1")
        assert_true(env.periphs["create:depot_2"]._slots[1] == nil, "Lava Spout depot_2 emptied")
        assert_eq(env.periphs["create:depot_1"]._slots[1].name, "create:unprocessed_obsidian_sheet", "Transitional item arrived at Press depot_1")

        env.periphs["create:depot_1"]._slots[1] = { name = "create:unprocessed_obsidian_sheet", count = 1, nbt = "step2_press1" }
        assert_eq(core:step().action, "STEP_DONE", "Step 2 (Pressing #1) detected NBT progress update")

        -- Step 3: Pressing #2 -> stays on depot_1
        local r3 = core:step()
        assert_eq(r3.action, "MOVED", "Sturdy Sheet Step 3 kept item on Press depot_1")
        assert_eq(env.periphs["create:depot_1"]._slots[1].nbt, "step2_press1", "Item stayed on Press depot_1 without extra move")

        env.periphs["create:depot_1"]._slots[1] = { name = "create:sturdy_sheet", count = 1, nbt = nil }
        local rFin = core:step()
        assert_eq(rFin.action, "FINISHED", "Step 3 (Pressing #2) finished Sturdy Sheet")
        assert_eq(env.periphs["extendedae:ex_pattern_provider_0"]._slots[1].name, "create:sturdy_sheet", "Sturdy Sheet returned to AE2 Pattern Provider")
    end

    -- 5. test_timeout_calibration_tui_and_base_bus
    do
        print("[5] test_timeout_calibration_tui_and_base_bus")
        local env = createSeqEnv()
        package.loaded["lib.sequenced_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local core = SequencedCore.new({
            autoLoad = false,
            autoImportDefault = false,
            config = {
                nodeId = "SEQ-01",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                stepTimeout = 5.0,
                stations = { pressDepot = "create:depot_1" }
            }
        })
        core:openBaseBus()

        -- Auto-detect deployer & depot calibration
        assert_eq(core:autoDetectDeployer(), "create:deployer_0", "autoDetectDeployer finds create:deployer_0")
        local snap = core:takeDepotSnapshot({ "create:depot_0", "create:depot_1", "create:depot_2" })
        env.periphs["create:depot_2"]._slots[1] = { name = "minecraft:cobblestone", count = 1 }
        local calDepot = core:calibrateDepotTarget({ "create:depot_0", "create:depot_1", "create:depot_2" }, snap, true)
        assert_eq(calDepot, "create:depot_2", "calibrateDepotTarget detected newly placed block on create:depot_2")
        assert_true(env.periphs["create:depot_2"]._slots[1] == nil, "Calibration block returned to input barrel")
        env.periphs["sophisticatedstorage:barrel_0"]._slots = {}

        -- Timeout protection test
        core.recipes["press_test"] = {
            name = "Press Test",
            result = "minecraft:iron_Weighted",
            baseIngredient = "minecraft:iron_ingot",
            transitionalItem = "minecraft:iron_ingot",
            loops = 1,
            totalCount = 1,
            ingredients = { ["minecraft:iron_ingot"] = 1 },
            sequence = { { type = "pressing" } }
        }
        env.periphs["sophisticatedstorage:barrel_0"]._slots[1] = { name = "minecraft:iron_ingot", count = 1 }
        assert_eq(core:step().action, "MOVED", "Started Press Test job")
        env.clockSec = env.clockSec + 6.0
        local tRes = core:step()
        assert_eq(tRes.action, "TIMEOUT", "stepTimeout triggered TIMEOUT safely")
        assert_eq(core.paused, true, "Node auto-paused on timeout")
        assert_eq(env.periphs["create:depot_1"]._slots[1].name, "minecraft:iron_ingot", "Item preserved on depot after timeout")

        -- Base Bus telemetry & commands
        local tel = core:buildTelemetryPacket()
        assert_eq(tel.nodeType, "SEQUENCED_ASSEMBLER", "Telemetry nodeType == SEQUENCED_ASSEMBLER")
        core:handleBaseBusMessage(55, { type = "CMD_RESUME", targetNode = "SEQ-01" }, "DRUNKEN_BASE_BUS")
        assert_eq(core.paused, false, "CMD_RESUME resumed Sequenced node")

        -- Sequenced TUI smoke test (no idle redraws)
        core:resetActiveJob()
        local writes = 0
        local fakeTerm = {
            getSize = function() return 51, 19 end,
            isColor = function() return true end,
            setTextColor = function() end,
            setBackgroundColor = function() end,
            setCursorPos = function() end,
            clear = function() end,
            write = function() writes = writes + 1 end
        }
        _G.term = { current = function() return fakeTerm end }
        local writesAfter1 = nil
        local events = {
            { "timer", 1 },
            { "timer", 1 },
            { "key", _G.keys.q }
        }
        local idx = 0
        _G.os.pullEvent = function()
            idx = idx + 1
            if idx == 2 then writesAfter1 = writes
            elseif idx == 3 then assert_eq(writes, writesAfter1, "Sequenced TUI zero idle writes on unchanged tick") end
            local e = events[idx]
            if not e then return "terminate" end
            return e[1], e[2]
        end
        local clientMod = assert(loadfile("clients/Drunken_Crafter.lua"))("Drunken_Crafter")
        clientMod.run({ term = fakeTerm, core = core })
        assert_true(writes > 0, "Sequenced TUI rendered dashboard")

        -- Verify manifests include lib/sequenced_core.lua and data/sequenced_recipes_default.db
        local rootManifest = dofile("manifest.lua")
        local instManifest = dofile("installer/manifest.lua")
        local pkg = rootManifest.packages.drunken_crafter
        assert_true(pkg ~= nil, "manifest.lua defines drunken_crafter")
        assert_true(instManifest.packages.drunken_crafter ~= nil, "installer/manifest.lua defines drunken_crafter")
        local allListed = {}
        for _, p in ipairs(pkg.files or {}) do allListed[p] = true end
        for _, p in ipairs(pkg.remote_files or {}) do allListed[p] = true end
        assert_true(allListed["clients/Drunken_Crafter.lua"], "Manifest lists clients/Drunken_Crafter.lua")
        assert_true(allListed["lib/crafter_core.lua"], "Manifest lists lib/crafter_core.lua")
        assert_true(allListed["lib/sequenced_core.lua"], "Manifest lists lib/sequenced_core.lua")
        assert_true(allListed["data/crafter_recipes_default.db"], "Manifest lists data/crafter_recipes_default.db")
        assert_true(allListed["data/sequenced_recipes_default.db"], "Manifest lists data/sequenced_recipes_default.db")
    end

    -- 6. test_auto_spout_fluid_read_and_dynamic_single_spout
    do
        print("[6] test_auto_spout_fluid_read_and_dynamic_single_spout")
        local env = createSeqEnv()

        local function makeFluidPeriph(name, ptype, initFluids)
            local fp = { _fluids = {} }
            for fk, fv in pairs(initFluids or {}) do fp._fluids[fk] = fv end
            function fp.tanks()
                local out = {}
                for fn, fa in pairs(fp._fluids) do
                    if fa > 0 then table.insert(out, { name = fn, amount = fa }) end
                end
                table.sort(out, function(a, b) return a.name < b.name end)
                return out
            end
            function fp.pushFluid(targetName, limit, fluidName)
                local tgt = env.periphs[targetName]
                if not tgt or not tgt._fluids then return 0 end
                local fn = fluidName
                if not fn then
                    for k, v in pairs(fp._fluids) do if v > 0 then fn = k; break end end
                end
                if not fn then return 0 end
                local avail = fp._fluids[fn] or 0
                if avail <= 0 then return 0 end
                local move = math.min(avail, limit or avail)
                fp._fluids[fn] = avail - move
                if fp._fluids[fn] <= 0 then fp._fluids[fn] = nil end
                tgt._fluids[fn] = (tgt._fluids[fn] or 0) + move
                return move
            end
            function fp.pullFluid(fromName, limit, fluidName)
                local src = env.periphs[fromName]
                if not src or not src.pushFluid then return 0 end
                return src.pushFluid(name, limit, fluidName)
            end
            env.periphs[name] = fp
            env.types[name] = { ptype, "fluid_storage" }
            return fp
        end

        local spout0 = makeFluidPeriph("create:spout_0", "create:spout", { ["minecraft:lava"] = 1000 })
        local tank0 = makeFluidPeriph("create:fluid_tank_0", "create:fluid_tank", {
            ["minecraft:water"] = 1000,
            ["minecraft:lava"] = 1000
        })

        package.loaded["lib.sequenced_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local core = SequencedCore.new({
            autoLoad = false,
            autoImportDefault = false,
            config = {
                nodeId = "SEQ-SPOUT",
                inputName = "sophisticatedstorage:barrel_0",
                inputTankName = "create:fluid_tank_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                stations = {
                    pressDepot = "create:depot_1",
                    spoutLinks = { ["create:spout_0"] = "create:depot_2" }
                }
            }
        })

        -- Part A: Direct readSpoutFluid & live spoutLinks routing (zero manual fluid typing!)
        local disc = core:discoverPeripherals()
        assert_eq(disc.spouts[1], "create:spout_0", "discoverPeripherals finds create:spout_0")
        local scanned = core:scanNetworkSpouts(disc.spouts)
        assert_eq(scanned[1].fluid, "minecraft:lava", "scanNetworkSpouts reads minecraft:lava from create:spout_0.tanks()")
        assert_eq(scanned[1].amount, 1000, "scanNetworkSpouts reads 1000 mB")

        local dLava = core:getDepotForStep({ type = "filling", fluid = "minecraft:lava", amount = 500 })
        assert_eq(dLava, "create:depot_2", "Live spoutLinks routes lava to create:depot_2")

        -- Swap pipe fluid inside create:spout_0 to water without recalibrating -> live-reads water!
        spout0._fluids = { ["minecraft:water"] = 1000 }
        local dWater = core:getDepotForStep({ type = "filling", fluid = "minecraft:water", amount = 500 })
        assert_eq(dWater, "create:depot_2", "Live spoutLinks dynamically adapts when Spout fluid changes to water")

        -- Part B: Single Dynamic Spout handling BOTH water (500 mB) AND lava (500 mB) in one recipe!
        spout0._fluids = { ["minecraft:milk"] = 250 } -- Leftover unrelated fluid to test auto-drain!
        core.cfg.stations.spoutLinks = {}
        core.cfg.stations.dynamicSpout = "create:spout_0"
        core.cfg.stations.dynamicSpoutDepot = "create:depot_2"

        core.recipes = {
            dual_fluid_plate = {
                name = "Hardened Obsidian Plate",
                result = "nep:hardened_obsidian_plate",
                baseIngredient = "create:powdered_obsidian",
                transitionalItem = "nep:incomplete_hardened_obsidian_plate",
                loops = 1,
                totalCount = 1,
                ingredients = { ["create:powdered_obsidian"] = 1 },
                sequence = {
                    { type = "filling", fluid = "minecraft:water", amount = 500 },
                    { type = "filling", fluid = "minecraft:lava",  amount = 500 },
                    { type = "pressing" }
                }
            }
        }

        env.periphs["sophisticatedstorage:barrel_0"]._slots[1] = { name = "create:powdered_obsidian", count = 1 }

        -- Step 1: Dynamic Spout drains leftover milk -> pushes 500 mB water -> moves item to depot_2
        local s1 = core:step()
        assert_eq(s1.action, "MOVED", "Step 1 moved obsidian to dynamicSpoutDepot")
        assert_eq(tank0._fluids["minecraft:milk"], 250, "Leftover milk drained from Dynamic Spout back to Input Tank")
        assert_eq(spout0._fluids["minecraft:water"], 500, "500 mB water pushed into Dynamic Spout")
        assert_eq(tank0._fluids["minecraft:water"], 500, "500 mB water deducted from Input Tank")

        -- Simulate Spout pouring 500 mB water (plus leave 50 mB extra to test post-step drain!)
        spout0._fluids["minecraft:water"] = 50
        env.periphs["create:depot_2"]._slots[1] = { name = "nep:incomplete_hardened_obsidian_plate", count = 1, nbt = "step1" }
        assert_eq(core:step().action, "STEP_DONE", "Step 1 (Water Filling) completed")
        assert_true(spout0._fluids["minecraft:water"] == nil, "Leftover water auto-drained before Lava step")

        -- Step 2: Dynamic Spout pushes 500 mB lava into the SAME Spout while item stays on depot_2
        local s2 = core:step()
        assert_eq(s2.action, "MOVED", "Step 2 prepared Lava on Dynamic Spout")
        assert_eq(spout0._fluids["minecraft:lava"], 500, "500 mB lava pushed into Dynamic Spout")
        assert_eq(tank0._fluids["minecraft:lava"], 500, "500 mB lava deducted from Input Tank")

        spout0._fluids = {}
        env.periphs["create:depot_2"]._slots[1] = { name = "nep:incomplete_hardened_obsidian_plate", count = 1, nbt = "step2" }
        assert_eq(core:step().action, "STEP_DONE", "Step 2 (Lava Filling) completed")

        -- Step 3: Move to pressDepot -> finish -> return to AE2
        assert_eq(core:step().action, "MOVED", "Step 3 moved item to pressDepot")
        env.periphs["create:depot_1"]._slots[1] = { name = "nep:hardened_obsidian_plate", count = 1 }
        local fin = core:step()
        assert_eq(fin.action, "FINISHED", "Dual-fluid single Dynamic Spout recipe finished!")
        assert_eq(env.periphs["extendedae:ex_pattern_provider_0"]._slots[1].name, "nep:hardened_obsidian_plate", "Finished plate returned to AE2")
    end

    -- 7. test_standalone_deploying_copper_circuit_and_mold_safety
    do
        print("[7] test_standalone_deploying_copper_circuit_and_mold_safety")
        local env = createSeqEnv({
            itemTags = {
                ["minecraft:gold_ingot"]   = { ["c:ingots/gold"] = true },
                ["minecraft:copper_ingot"] = { ["c:ingots/copper"] = true },
                ["ftbmaterials:zinc_ingot"] = { ["c:ingots/zinc"] = true }
            }
        })
        local fReal = assert(io.open("data/sequenced_recipes_default.db", "r"), "data/sequenced_recipes_default.db exists")
        env.files["/data/sequenced_recipes_default.db"] = fReal:read("*a")
        fReal:close()

        package.loaded["lib.sequenced_core"] = nil
        local SequencedCore = require("lib.sequenced_core")
        local core = SequencedCore.new({
            autoLoad = true,
            config = {
                nodeId = "SEQ-01",
                inputName = "sophisticatedstorage:barrel_0",
                ae2Name = "extendedae:ex_pattern_provider_0",
                stations = {
                    deployer = "create:deployer_0",
                    deployerDepot = "create:depot_0",
                    pressDepot = "create:depot_1"
                }
            }
        })

        -- A) Copper Circuit standalone 1-step deploying from real FTB Skies 2 DB
        local ccRec = core.recipes["create_new_age:copper_circuit"]
        assert_true(ccRec ~= nil, "Real DB contains create_new_age:copper_circuit")
        assert_eq(ccRec.baseIngredient, "create_new_age:blank_circuit", "Copper Circuit base == blank_circuit")
        assert_eq(ccRec.sequence[1].item, "ftbskies2aerocompanion:overcharged_copper_wire", "Copper Circuit held == overcharged_copper_wire")

        local barrel = env.periphs["sophisticatedstorage:barrel_0"]
        local dep = env.periphs["create:deployer_0"]
        local dDepot = env.periphs["create:depot_0"]
        local pDepot = env.periphs["create:depot_1"]
        local ae2 = env.periphs["extendedae:ex_pattern_provider_0"]

        barrel._slots[1] = { name = "create_new_age:blank_circuit", count = 1 }
        barrel._slots[2] = { name = "ftbskies2aerocompanion:overcharged_copper_wire", count = 1 }

        local mv = core:step({ minTotalCount = 2 })
        assert_eq(mv.action, "MOVED", "Copper Circuit matched with minTotalCount=2 and moved to Deployer")
        assert_eq(dDepot._slots[1].name, "create_new_age:blank_circuit", "blank_circuit placed on deployerDepot")
        assert_eq(dep._slots[1].name, "ftbskies2aerocompanion:overcharged_copper_wire", "overcharged_copper_wire fed to deployer hand")

        -- Simulate Create Deployer strike
        dep._slots[1] = nil
        dDepot._slots[1] = { name = "create_new_age:copper_circuit", count = 1 }
        local finCC = core:step()
        assert_eq(finCC.action, "FINISHED", "Copper Circuit finished in 1 step")
        assert_eq(ae2._slots[1].name, "create_new_age:copper_circuit", "Copper Circuit pushed to AE2 Pattern Provider")
        ae2._slots = {}

        -- B) Mold safety: 1x gold_ingot WITHOUT spell_casing_mold presses into gold_plate (no false mold match!)
        barrel._slots = { [1] = { name = "minecraft:gold_ingot", count = 1 } }
        assert_eq(core:step({ minTotalCount = 2 }).action, "WAITING_ITEMS", "1x gold_ingot skipped when minTotalCount=2")
        local mvGold = core:step()
        assert_eq(mvGold.action, "MOVED", "1x gold_ingot matched standalone pressing")
        assert_eq(pDepot._slots[1].name, "minecraft:gold_ingot", "gold_ingot placed on pressDepot (not deployerDepot)")
        pDepot._slots[1] = { name = "ftbmaterials:gold_plate", count = 1 }
        assert_eq(core:step().action, "FINISHED", "Gold Plate finished")
        assert_eq(ae2._slots[1].name, "ftbmaterials:gold_plate", "Gold Plate returned to AE2")
        ae2._slots = {}

        -- C) With spell_casing_mold present, gold_ingot + mold matches empty_advanced_spellcaster_casing (count=16)!
        barrel._slots = {
            [1] = { name = "minecraft:gold_ingot", count = 1 },
            [2] = { name = "apprenticecodex:spell_casing_mold", count = 1 }
        }
        local mvMold = core:step({ minTotalCount = 2 })
        assert_eq(mvMold.action, "MOVED", "gold_ingot + spell_casing_mold matched mold deploying with effectiveCount=2")
        assert_eq(dep._slots[1].name, "apprenticecodex:spell_casing_mold", "Mold fed to deployer")
        dDepot._slots[1] = { name = "apprenticecodex:empty_advanced_spellcaster_casing", count = 16 }
        assert_eq(core:step().action, "FINISHED", "Mold casing finished")
        assert_eq(ae2._slots[1].count, 16, "All 16 casings returned to AE2")
        ae2._slots = {}
        dep._slots = {}

        -- D) Basin priority guard: copper_ingot + zinc_ingot waits on minTotalCount=2 so BasinCore can mix Brass Ingot!
        barrel._slots = {
            [1] = { name = "minecraft:copper_ingot", count = 1 },
            [2] = { name = "ftbmaterials:zinc_ingot", count = 1 }
        }
        assert_eq(core:step({ minTotalCount = 2 }).action, "WAITING_ITEMS", "copper + zinc NOT stolen by 1-item copper_plate when minTotalCount=2")
        assert_eq(barrel._slots[1].count, 1, "copper_ingot untouched for BasinCore Brass Ingot mixing")

        -- E) Batch Deployer pre-stacking + zero-wait chaining (16x Copper Circuit)
        barrel._slots = {
            [1] = { name = "create_new_age:blank_circuit", count = 16 },
            [2] = { name = "ftbskies2aerocompanion:overcharged_copper_wire", count = 16 }
        }
        local craftedBefore = core.totalCrafted
        local bStart = core:step({ minTotalCount = 2 })
        assert_eq(bStart.action, "MOVED", "Batch Copper Circuit started")
        assert_eq(dep._slots[1].count, 16, "All 16x overcharged_copper_wire pre-loaded into Deployer hand in ONE shot!")
        assert_eq(dDepot._slots[1].count, 1, "1st blank_circuit placed on deployerDepot")
        assert_true(barrel._slots[2] == nil, "Input barrel wire slot emptied into Deployer hand")

        for i = 1, 16 do
            -- Simulate Deployer consuming 1 wire from its held stack and converting Depot item
            dep._slots[1].count = dep._slots[1].count - 1
            if dep._slots[1].count <= 0 then dep._slots[1] = nil end
            dDepot._slots[1] = { name = "create_new_age:copper_circuit", count = 1 }

            local bTick = core:step()
            assert_eq(bTick.action, "FINISHED", "Copper Circuit #" .. i .. " finished")
            if i < 16 then
                assert_eq(bTick.chained, true, "Copper Circuit #" .. i .. " zero-wait chained #" .. (i + 1) .. " on same tick!")
                assert_eq(dDepot._slots[1].name, "create_new_age:blank_circuit", "Next blank_circuit IMMEDIATELY on deployerDepot")
            else
                assert_eq(core.activeJob, nil, "Batch completed cleanly after #16")
            end
        end
        assert_eq(core.totalCrafted - craftedBefore, 16, "totalCrafted incremented by 16")
        assert_eq(ae2._slots[1].count, 16, "All 16x Copper Circuit delivered to AE2")
        assert_true(dep._slots[1] == nil, "Deployer hand empty after 16x batch")
        ae2._slots = {}

        -- F) Bulk Press Depot: 48x copper_ingot crushed into 48x copper_plate in ONE single Press hit!
        barrel._slots = {
            [1] = { name = "minecraft:copper_ingot", count = 32 },
            [2] = { name = "minecraft:copper_ingot", count = 16 }
        }
        local pBefore = core.totalCrafted
        local mvBulk = core:step()
        assert_eq(mvBulk.action, "MOVED", "Bulk Copper Plate started")
        assert_eq(mvBulk.batchCount, 48, "Merged 32 + 16 = 48x copper_ingot onto pressDepot at once")
        assert_eq(pDepot._slots[1].count, 48, "pressDepot holds full 48x copper_ingot stack")
        pDepot._slots[1] = { name = "ftbmaterials:copper_plate", count = 48 }
        local finBulk = core:step()
        assert_eq(finBulk.action, "FINISHED", "48x Copper Plate finished in 1 single Press hit")
        assert_eq(core.totalCrafted - pBefore, 48, "totalCrafted incremented by 48")
        assert_eq(ae2._slots[1].count, 48, "All 48x Copper Plate delivered to AE2")
        ae2._slots = {}

        -- G) Live Computer #14 Reproduction: 10x Blank Circuit + 40x Copper Circuit with busy Basins & leftover Depot item
        package.loaded["lib.basin_core"] = nil
        local BasinCore = require("lib.basin_core")
        local fBasin = assert(io.open("data/basin_recipes_default.db", "r"), "data/basin_recipes_default.db exists")
        env.files["/data/basin_recipes_default.db"] = fBasin:read("*a")
        fBasin:close()

        env.makeInventory("create:basin_none", { "create:basin", "inventory" }, {})
        env.makeInventory("create:basin_superpress", { "create:basin", "inventory" }, {})
        env.itemTags["minecraft:stone"]       = { ["c:stones"] = true }
        env.itemTags["minecraft:redstone"]    = { ["c:dusts/redstone"] = true }
        env.itemTags["minecraft:iron_ingot"]  = { ["c:ingots/iron"] = true }
        env.itemTags["minecraft:quartz"]      = { ["c:gems/quartz"] = true }

        core.cfg.basins = { none = "create:basin_none" }
        core.cfg.pressBasins = { superheated = "create:basin_superpress" }
        local basinCore = BasinCore.new({
            sharedConfig = core.cfg,
            tagCache = core.tagCache,
            autoLoad = true
        })

        -- Leftover finished copper_circuit on deployerDepot (post-reboot recovery test!)
        dDepot._slots = { [1] = { name = "create_new_age:copper_circuit", count = 1 } }
        pDepot._slots = {}
        dep._slots = {}
        barrel._slots = {
            [1] = { name = "minecraft:stone", count = 10 },
            [2] = { name = "minecraft:redstone", count = 10 },
            [3] = { name = "minecraft:iron_ingot", count = 10 },
            [4] = { name = "minecraft:quartz", count = 10 },
            [5] = { name = "ftbskies2aerocompanion:overcharged_copper_wire", count = 40 }
        }

        local basinNone = env.periphs["create:basin_none"]
        local basinSuper = env.periphs["create:basin_superpress"]

        for tick = 1, 80 do
            -- Exact stepCombinedEngines order from clients/Drunken_Crafter.lua
            if core.activeJob then
                core:step({ reservedItems = basinCore:getQueuedReservedItems() })
                basinCore:step({ reservedMatchers = core:getRemainingReservedMatchers() })
            else
                local r = core:step({ minTotalCount = 2 })
                basinCore:step({ reservedMatchers = core:getRemainingReservedMatchers() })
                if not core.activeJob and r.action == "WAITING_ITEMS" then
                    core:step({ reservedItems = basinCore:getQueuedReservedItems() })
                end
            end

            -- Assert ZERO cannibalization into Quartz Enriched Iron (basin_none) or Iron Plate (pDepot)!
            assert_true(next(basinNone._slots) == nil, "Tick " .. tick .. ": Normal Mixer Basin did NOT steal iron+quartz for Quartz Enriched Iron!")
            assert_true(pDepot._slots[1] == nil, "Tick " .. tick .. ": Press Depot did NOT steal iron_ingot for Iron Plate!")

            -- Simulate Superheated Press Basin finishing every 3 ticks (so it stays BUSY for 2 ticks each batch!)
            if tick % 3 == 0 and basinCore.activeJobs["press_superheated"] then
                basinSuper._slots = { [10] = { name = "create_new_age:blank_circuit", count = 4 } }
                -- In AE2 crafting chain, Blank Circuit goes to AE2 and AE2 feeds it back for Copper Circuit:
                basinCore:step({ reservedMatchers = core:getRemainingReservedMatchers() })
                for s, it in pairs(ae2._slots) do
                    if it.name == "create_new_age:blank_circuit" then
                        -- Move blank_circuit from AE2 into barrel (simulating AE2 sub-craft feeding parent Copper Circuit!)
                        barrel._slots[20] = barrel._slots[20] or { name = "create_new_age:blank_circuit", count = 0 }
                        barrel._slots[20].count = barrel._slots[20].count + it.count
                        ae2._slots[s] = nil
                    end
                end
            end

            -- Simulate Deployer striking whenever blank_circuit is on dDepot and wire is in dep
            if dDepot._slots[1] and dDepot._slots[1].name == "create_new_age:blank_circuit" and dep._slots[1] then
                dep._slots[1].count = dep._slots[1].count - 1
                if dep._slots[1].count <= 0 then dep._slots[1] = nil end
                dDepot._slots[1] = { name = "create_new_age:copper_circuit", count = 1 }
            end
        end

        local totalCCInAe2 = 0
        for _, it in pairs(ae2._slots) do
            if it.name == "create_new_age:copper_circuit" then
                totalCCInAe2 = totalCCInAe2 + it.count
            end
        end
        assert_eq(totalCCInAe2, 41, "All 40 crafted + 1 swept = 41x Copper Circuit delivered to AE2 with ZERO loss!")
        assert_true(next(barrel._slots) == nil or (barrel._slots[20] and barrel._slots[20].count == 0), "Zero stranded ingredients left in Input Barrel!")
        ae2._slots = {}
        barrel._slots = {}

        -- H) 256 RPM Sturdy Sheet -> Obsidian Plate double-press & leftover pressDepot sweep
        env.itemTags["ftbmaterials:obsidian_dust"] = { ["c:dusts/obsidian"] = true }
        core.cfg.stations.spouts = { ["minecraft:lava"] = "create:depot_2" }
        pDepot._slots = { [1] = { name = "ftbmaterials:obsidian_plate", count = 1 } } -- stranded #1 on pressDepot!
        barrel._slots = { [1] = { name = "ftbmaterials:obsidian_dust", count = 2 } }

        -- Craft #1: Step 1 (Lava) -> Step 2 (Press hits once -> STEP_DONE, then hits AGAIN during 0.15s gap before Step 3 MOVE_TO_STATION!)
        assert_eq(core:step().action, "MOVED", "Obsidian Plate #1 moved obsidian_dust to Lava Spout depot")
        env.periphs["create:depot_2"]._slots[1] = { name = "create:unprocessed_obsidian_sheet", count = 1, nbt = "s1" }
        assert_eq(core:step().action, "STEP_DONE", "Obsidian Plate #1 Step 1 (Lava) done")

        -- Moving from depot_2 -> pressDepot sweeps stranded Obsidian Plate to AE2 first!
        assert_eq(core:step().action, "MOVED", "Moved unprocessed_obsidian_sheet to pressDepot (sweeping stranded plate)")
        assert_eq(ae2._slots[1].name, "ftbmaterials:obsidian_plate", "Stranded Obsidian Plate swept to AE2 before Step 2!")
        assert_eq(ae2._slots[1].count, 1, "1x stranded Obsidian Plate swept")

        -- Simulate Press #1 completing (STEP_DONE), and 256 RPM Press #2 ALREADY turning it into ftbmaterials:obsidian_plate before Step 3 MOVE_TO_STATION!
        pDepot._slots[1] = { name = "create:unprocessed_obsidian_sheet", count = 1, nbt = "s2" }
        assert_eq(core:step().action, "STEP_DONE", "Step 2 Press #1 detected")
        pDepot._slots[1] = { name = "ftbmaterials:obsidian_plate", count = 1, nbt = nil }
        local rEarlyMove = core:step()
        assert_eq(rEarlyMove.action, "FINISHED", "Step 3 MOVE_TO_STATION detected item is ALREADY ftbmaterials:obsidian_plate and finished immediately!")
        assert_eq(ae2._slots[1].count, 2, "2nd Obsidian Plate delivered to AE2 without timeout!")

        -- Craft #2: Simulate BOTH Press #1 + Press #2 completing inside a single WAITING_PROCESS poll on Step 2!
        assert_eq(core:step().action, "MOVED", "Obsidian Plate #2 moved obsidian_dust to Lava Spout depot")
        env.periphs["create:depot_2"]._slots[1] = { name = "create:unprocessed_obsidian_sheet", count = 1, nbt = "s1" }
        assert_eq(core:step().action, "STEP_DONE", "Obsidian Plate #2 Step 1 done")
        assert_eq(core:step().action, "MOVED", "Obsidian Plate #2 moved to pressDepot")
        pDepot._slots[1] = { name = "ftbmaterials:obsidian_plate", count = 1, nbt = nil }
        local rEarlyPoll = core:step()
        assert_eq(rEarlyPoll.action, "FINISHED", "Step 2 WAITING_PROCESS detected direct transition to ftbmaterials:obsidian_plate and finished!")
        assert_eq(ae2._slots[1].count, 3, "All 3x Obsidian Plate delivered to AE2!")
    end
end)

restoreGlobals()

if not okAll then
    error(errAll, 0)
end

print(">>> All Drunken Crafter v2 Sequenced Assembly tests passed successfully!")
