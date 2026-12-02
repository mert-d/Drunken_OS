--[[
    Unit Test: Drunken Bites v2 — Dual-Flow Automated Kitchen Engine & Server
    Verifies:
      1. Real FTB Skies 2 kitchen DB loading (120 recipes) & Farmer's Delight implicit containers
      2. Spontaneous AE2 Autocraft flow (Input Barrel -> Sided Cooking Pot Top+Side -> AE2 Pattern Provider)
      3. Customer Order flow via ME Bridge + multi-step recursive sub-recipes (Beef + Dough + Tomato -> Pasta With Meatballs -> Customer Pickup Barrel) + single-knife reuse & surplus return to ME
      4. Simultaneous Dual-Flow Isolation (Customer Beef Patty via Cutting+SmokeDepot alongside AE2 Mushroom Stew)
      5. Syntax & manifest verification for Restaurant_Queue_Manager.lua and drunken_bites.lua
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

print("=== Running Drunken Bites v2 Automated Kitchen Tests ===")

local orig_fs = _G.fs
local orig_textutils = _G.textutils
local orig_peripheral = _G.peripheral
local orig_rednet = _G.rednet
local orig_os = _G.os
local orig_loaded_kitchen = package.loaded["lib.kitchen_core"]

local function restoreGlobals()
    _G.fs = orig_fs
    _G.textutils = orig_textutils
    _G.peripheral = orig_peripheral
    _G.rednet = orig_rednet
    _G.os = orig_os
    package.loaded["lib.kitchen_core"] = orig_loaded_kitchen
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

local realDbRaw = nil
do
    local f = assert(io.open("data/kitchen_recipes_default.db", "rb"))
    realDbRaw = f:read("*a")
    f:close()
end

local function createKitchenEnv()
    local state = {
        files = {
            ["data/kitchen_recipes_default.db"] = realDbRaw,
            ["/data/kitchen_recipes_default.db"] = realDbRaw,
        },
        invs = {
            ["minecraft:barrel_input"]    = { slots = {}, maxSlots = 27 },
            ["minecraft:barrel_customer"] = { slots = {}, maxSlots = 27 },
            ["ae2:pattern_provider_0"]    = { slots = {}, maxSlots = 27 },
            ["farmersdelight:cooking_pot_top"]  = { slots = {}, maxSlots = 6 },
            -- Sided CookingPotItemHandler: side exposes slot 8 (container in) and slot 9 (meal out)
            ["farmersdelight:cooking_pot_side"] = { slots = {}, maxSlots = 9, sidedPot = true },
            ["farmersdelight:cutting_board_0"]  = { slots = {}, maxSlots = 1 },
            ["create:deployer_knife"]           = { slots = {}, maxSlots = 2 },
            ["create:depot_smoke"]              = { slots = {}, maxSlots = 1 },
            ["turtle_0"]                        = { slots = {}, maxSlots = 16 },
        },
        meStock = {},
        meCraftable = {},
        meCraftRequests = {},
        rednetMessages = {},
        clockSec = 100.0,
        epochMs = 1700000000000,
    }

    local function insertIntoInv(invName, itemName, count, preferredSlot)
        local inv = state.invs[invName]
        if not inv or count <= 0 then return 0 end
        if inv.sidedPot then
            -- Side of Farmer's Delight Cooking Pot ONLY accepts container into slot 8!
            local targetSlot = preferredSlot or 8
            if targetSlot ~= 8 then return 0 end
            local cur = inv.slots[8]
            if not cur then
                inv.slots[8] = { name = itemName, count = count }
                return count
            elseif cur.name == itemName then
                cur.count = cur.count + count
                return count
            end
            return 0
        end

        local rem = count
        if preferredSlot and preferredSlot >= 1 and preferredSlot <= inv.maxSlots then
            local cur = inv.slots[preferredSlot]
            if not cur then
                inv.slots[preferredSlot] = { name = itemName, count = rem }
                return rem
            elseif cur.name == itemName then
                cur.count = cur.count + rem
                return rem
            end
        end
        for s = 1, inv.maxSlots do
            local cur = inv.slots[s]
            if cur and cur.name == itemName then
                cur.count = cur.count + rem
                return count
            end
        end
        for s = 1, inv.maxSlots do
            if not inv.slots[s] then
                inv.slots[s] = { name = itemName, count = rem }
                return count
            end
        end
        return 0
    end

    local function transferSlots(srcName, dstName, fromSlot, limit, toSlot)
        local src = state.invs[srcName]
        local dst = state.invs[dstName]
        if not src or not dst then return 0 end
        local stack = src.slots[fromSlot]
        if not stack or stack.count <= 0 then return 0 end
        local ask = math.min(stack.count, limit or stack.count)
        local moved = insertIntoInv(dstName, stack.name, ask, toSlot)
        if moved > 0 then
            stack.count = stack.count - moved
            if stack.count <= 0 then src.slots[fromSlot] = nil end
        end
        return moved
    end

    _G.fs = {
        exists = function(p) return state.files[p] ~= nil end,
        getDir = function(p) return p:match("^(.*)/[^/]+$") or "" end,
        makeDir = function() end,
        copy = function(a, b) state.files[b] = state.files[a] end,
        open = function(p, mode)
            if mode == "r" then
                local c = state.files[p]
                if not c then return nil end
                return { readAll = function() return c end, close = function() end }
            elseif mode == "w" then
                local buf = ""
                return {
                    write = function(s) buf = buf .. tostring(s) end,
                    close = function() state.files[p] = buf end
                }
            end
            return nil
        end
    }

    _G.textutils = {
        serialize = function(t) return serializeLuaVal(t) end,
        unserialize = function(s)
            local fn = load("return " .. s)
            return fn and fn() or nil
        end
    }

    _G.os = {
        clock = function() return state.clockSec end,
        epoch = function() return state.epochMs end,
        getComputerID = function() return 21 end,
    }

    _G.rednet = {
        send = function(id, msg, proto)
            table.insert(state.rednetMessages, { id = id, msg = msg, proto = proto })
            return true
        end,
        broadcast = function(msg, proto)
            table.insert(state.rednetMessages, { msg = msg, proto = proto })
            return true
        end,
    }

    _G.peripheral = {
        getNames = function()
            local out = { "meBridge_0" }
            for k in pairs(state.invs) do table.insert(out, k) end
            table.sort(out)
            return out
        end,
        isPresent = function(name)
            return name == "meBridge_0" or state.invs[name] ~= nil
        end,
        getType = function(name)
            if name == "meBridge_0" then return "meBridge" end
            if state.invs[name] then return name:match("^([^_]+_%w+)") or "inventory", "inventory" end
            return nil
        end,
        hasType = function(name, t)
            if name == "meBridge_0" then return t == "meBridge" or t == "me_bridge" end
            if name == "turtle_0" and t == "turtle" then return true end
            if state.invs[name] and t == "inventory" then return true end
            return false
        end,
        call = function(name, method, ...)
            local args = { ... }
            if name == "meBridge_0" then
                if method == "listItems" then
                    local out = {}
                    for id, cnt in pairs(state.meStock) do
                        if cnt > 0 then table.insert(out, { name = id, amount = cnt }) end
                    end
                    return out
                elseif method == "exportItemToPeripheral" or method == "exportItem" then
                    local filter, target = args[1], args[2]
                    local want = math.min(filter.count or 1, state.meStock[filter.name] or 0)
                    if want <= 0 then return 0 end
                    local dst = state.invs[target] and target or "minecraft:barrel_input"
                    local mv = insertIntoInv(dst, filter.name, want)
                    state.meStock[filter.name] = (state.meStock[filter.name] or 0) - mv
                    return mv
                elseif method == "importItemFromPeripheral" or method == "importItem" then
                    local filter, src = args[1], args[2]
                    local srcName = state.invs[src] and src or "minecraft:barrel_input"
                    local inv = state.invs[srcName]
                    if not inv then return 0 end
                    local rem = filter.count or 1
                    local got = 0
                    for s = 1, inv.maxSlots do
                        local st = inv.slots[s]
                        if st and st.name == filter.name and rem > 0 then
                            local take = math.min(st.count, rem)
                            st.count = st.count - take
                            if st.count <= 0 then inv.slots[s] = nil end
                            rem = rem - take
                            got = got + take
                        end
                    end
                    state.meStock[filter.name] = (state.meStock[filter.name] or 0) + got
                    return got
                elseif method == "listCraftableItems" then
                    local out = {}
                    for id, ok in pairs(state.meCraftable) do
                        if ok then table.insert(out, { name = id }) end
                    end
                    return out
                elseif method == "craftItem" then
                    table.insert(state.meCraftRequests, args[1])
                    return true
                end
            end

            local inv = state.invs[name]
            if not inv then error("Unknown peripheral: " .. tostring(name)) end
            if method == "list" then
                local cp = {}
                for s, it in pairs(inv.slots) do
                    cp[s] = { name = it.name, count = it.count }
                end
                return cp
            elseif method == "getItemDetail" then
                local st = inv.slots[args[1]]
                return st and { name = st.name, count = st.count, tags = {} } or nil
            elseif method == "pushItems" then
                return transferSlots(name, args[1], args[2], args[3], args[4])
            elseif method == "pullItems" then
                return transferSlots(args[1], name, args[2], args[3], args[4])
            end
            return nil
        end
    }

    state.insertIntoInv = insertIntoInv
    state.countInInv = function(invName, itemName)
        local tot = 0
        for _, st in pairs(state.invs[invName].slots) do
            if st.name == itemName then tot = tot + st.count end
        end
        return tot
    end

    package.loaded["lib.kitchen_core"] = nil
    local KitchenCore = require("lib.kitchen_core")
    local kitchen = KitchenCore.new({
        config = {
            inputName      = "minecraft:barrel_input",
            customerBarrel = "minecraft:barrel_customer",
            ae2Name        = "ae2:pattern_provider_0",
            meBridgeName   = "meBridge_0",
            meExportTarget = "minecraft:barrel_input",
            stations = {
                potTop        = "farmersdelight:cooking_pot_top",
                potSide       = "farmersdelight:cooking_pot_side",
                cuttingBoard  = "farmersdelight:cutting_board_0",
                knifeDeployer = "create:deployer_knife",
                smokeDepot    = "create:depot_smoke",
            }
        }
    })
    return state, kitchen
end

local okAll, errAll = pcall(function()
    -- 1. Database & Implicit Container Checks + Syntax Verification
    do
        local _, kitchen = createKitchenEnv()
        local sorted = kitchen:getSortedRecipes()
        assert_true(#sorted >= 100, "Loaded >= 100 culinary recipes from FTB Skies 2 DB (got " .. #sorted .. ")")
        assert_eq(kitchen.recipes["farmersdelight:apple_cider"].container, "minecraft:glass_bottle", "Apple Cider uses implicit glass_bottle")
        assert_eq(kitchen.recipes["farmersdelight:beef_stew"].container, "minecraft:bowl", "Beef Stew uses implicit bowl")
        assert_eq(kitchen.recipes["farmersdelight:minced_beef"].station, "cutting_board", "Minced Beef is cutting_board")
        assert_eq(kitchen.recipes["farmersdelight:beef_patty"].station, "smoking", "Beef Patty is smoking")

        local srvChunk, srvErr = loadfile("servers/Restaurant_Queue_Manager.lua")
        assert_true(srvChunk ~= nil, "Restaurant_Queue_Manager.lua compiles cleanly: " .. tostring(srvErr))
        local appChunk, appErr = loadfile("apps/drunken_bites.lua")
        assert_true(appChunk ~= nil, "apps/drunken_bites.lua compiles cleanly: " .. tostring(appErr))

        kitchen.cfg.kitchenMonitor = "monitor_1"
        kitchen.cfg.customerMonitor = "monitor_2"
        kitchen:saveConfig()
        kitchen.cfg.kitchenMonitor = nil
        kitchen.cfg.customerMonitor = nil
        kitchen:loadConfig()
        assert_eq(kitchen.cfg.kitchenMonitor, "monitor_1", "kitchenMonitor persisted through save/loadConfig")
        assert_eq(kitchen.cfg.customerMonitor, "monitor_2", "customerMonitor persisted through save/loadConfig")
    end

    -- 2. Spontaneous AE2 Autocraft Flow (Cooking Pot -> AE2 Pattern Provider)
    do
        local env, kitchen = createKitchenEnv()
        env.insertIntoInv("minecraft:barrel_input", "minecraft:carrot", 1)
        env.insertIntoInv("minecraft:barrel_input", "minecraft:potato", 1)
        env.insertIntoInv("minecraft:barrel_input", "minecraft:beef", 1)
        env.insertIntoInv("minecraft:barrel_input", "minecraft:bowl", 1)

        kitchen:step()
        assert_true(kitchen.stationJobs.cooking_pot ~= nil, "Cooking Pot job started for AE2 Beef Stew")
        assert_eq(kitchen.stationJobs.cooking_pot.dest, "AE2", "Job destination is AE2")
        assert_eq(env.countInInv("farmersdelight:cooking_pot_side", "minecraft:bowl"), 1, "Bowl inserted into potSide slot 8")

        -- Simulate Farmer's Delight Cooking Pot finishing meal into slot 9
        env.invs["farmersdelight:cooking_pot_top"].slots = {}
        env.invs["farmersdelight:cooking_pot_side"].slots[8] = nil
        env.invs["farmersdelight:cooking_pot_side"].slots[9] = { name = "farmersdelight:beef_stew", count = 1 }

        kitchen:step()
        assert_eq(env.countInInv("ae2:pattern_provider_0", "farmersdelight:beef_stew"), 1, "Finished Beef Stew pushed to AE2 Pattern Provider")
        assert_eq(env.countInInv("minecraft:barrel_customer", "farmersdelight:beef_stew"), 0, "Customer barrel untouched during AE2 Autocraft")
        assert_eq(kitchen.totalAutocraftDishes, 1, "totalAutocraftDishes incremented")
    end

    -- 3. Customer Order with ME Bridge + Recursive Sub-Recipes + Single Knife Reuse
    do
        local env, kitchen = createKitchenEnv()
        local deliveredOrderId = nil
        kitchen.onOrderDelivered = function(ord) deliveredOrderId = ord.id end

        -- ME only has raw ingredients and ONE single knife!
        env.meStock = {
            ["minecraft:beef"]              = 1,
            ["farmersdelight:wheat_dough"]  = 1,
            ["farmersdelight:tomato"]       = 2,
            ["minecraft:bowl"]              = 2,
            ["farmersdelight:iron_knife"]   = 1,
        }

        local okEnq, ordOrErr = kitchen:enqueueCustomerOrder({
            id       = "ORD-PASTA-1",
            customer = "MuhendizBey",
            items    = { { id = "farmersdelight:pasta_with_meatballs", qty = 1 } }
        })
        assert_true(okEnq, "Recursive Pasta With Meatballs order planned & accepted: " .. tostring(ordOrErr))

        -- Tick 1: starts cutting_board (raw_pasta) AND cooking_pot (tomato_sauce) in parallel!
        kitchen:step()
        assert_true(kitchen.stationJobs.cutting_board ~= nil, "Cutting Board started sub-recipe #1")
        assert_true(kitchen.stationJobs.cooking_pot ~= nil, "Cooking Pot started Tomato Sauce in parallel")
        assert_eq(env.countInInv("create:deployer_knife", "farmersdelight:iron_knife"), 1, "Single Iron Knife loaded into Knife Deployer")

        -- Finish first cut on Cutting Board (drops into input barrel via magnet) & Tomato Sauce in Pot
        local firstCutRec = kitchen.stationJobs.cutting_board.recipe
        env.invs["farmersdelight:cutting_board_0"].slots = {}
        env.insertIntoInv("minecraft:barrel_input", firstCutRec.result, firstCutRec.resultCount)

        env.invs["farmersdelight:cooking_pot_top"].slots = {}
        env.invs["farmersdelight:cooking_pot_side"].slots[8] = nil
        env.invs["farmersdelight:cooking_pot_side"].slots[9] = { name = "farmersdelight:tomato_sauce", count = 1 }

        -- Tick 2: collects first cut + Tomato Sauce, immediately dispatches second cut!
        kitchen:step()
        assert_true(kitchen.stationJobs.cutting_board ~= nil, "Cutting Board started sub-recipe #2")
        local secondCutRec = kitchen.stationJobs.cutting_board.recipe
        env.invs["farmersdelight:cutting_board_0"].slots = {}
        env.insertIntoInv("minecraft:barrel_input", secondCutRec.result, secondCutRec.resultCount)

        -- Tick 3: collects second cut, dispatches final Pasta With Meatballs in Cooking Pot!
        kitchen:step()
        assert_true(kitchen.stationJobs.cooking_pot ~= nil, "Cooking Pot started final Pasta With Meatballs")
        assert_eq(kitchen.stationJobs.cooking_pot.recipe.result, "farmersdelight:pasta_with_meatballs", "Final recipe is Pasta With Meatballs")

        -- Simulate Cooking Pot finishing Pasta With Meatballs + leaving empty bowl remainder from Tomato Sauce in potTop slot 1
        env.invs["farmersdelight:cooking_pot_top"].slots = { [1] = { name = "minecraft:bowl", count = 1 } }
        env.invs["farmersdelight:cooking_pot_side"].slots[8] = nil
        env.invs["farmersdelight:cooking_pot_side"].slots[9] = { name = "farmersdelight:pasta_with_meatballs", count = 1 }

        -- Tick 4: delivers Pasta With Meatballs to Customer Barrel & returns surplus minced_beef + empty bowl to ME!
        kitchen:step()
        assert_eq(deliveredOrderId, "ORD-PASTA-1", "onOrderDelivered fired for ORD-PASTA-1")
        assert_eq(env.countInInv("minecraft:barrel_customer", "farmersdelight:pasta_with_meatballs"), 1, "Pasta With Meatballs delivered to Customer Barrel")
        assert_eq(env.countInInv("ae2:pattern_provider_0", "farmersdelight:pasta_with_meatballs"), 0, "AE2 Provider did NOT receive customer meal")
        assert_eq(env.meStock["farmersdelight:minced_beef"], 1, "Surplus 1x Minced Beef returned cleanly to ME Bridge")
        assert_eq(env.meStock["minecraft:bowl"], 1, "Empty craft-remainder bowl returned cleanly to ME Bridge")
        assert_true(kitchen.stationJobs.smoking == nil, "Surplus Minced Beef did NOT trigger unwanted Beef Patty autocraft")
    end

    -- 4. Simultaneous Dual-Flow Isolation (Customer Beef Patty + AE2 Mushroom Stew)
    do
        local env, kitchen = createKitchenEnv()
        env.meStock = {
            ["minecraft:beef"]            = 1,
            ["farmersdelight:iron_knife"] = 1,
        }
        -- Customer orders 1x Beef Patty (Beef -> Minced Beef -> Smoke Depot -> Customer Barrel)
        local okC = kitchen:enqueueCustomerOrder({
            id = "ORD-PATTY-1", customer = "Mert", items = { { id = "farmersdelight:beef_patty", qty = 1 } }
        })
        assert_true(okC, "Customer Beef Patty order accepted")

        -- At the exact same moment, AE2 Pattern Provider drops Mushroom Stew ingredients into input barrel!
        env.insertIntoInv("minecraft:barrel_input", "minecraft:brown_mushroom", 1)
        env.insertIntoInv("minecraft:barrel_input", "minecraft:red_mushroom", 1)
        env.insertIntoInv("minecraft:barrel_input", "minecraft:bowl", 1)

        -- Tick 1: Customer Cutting Board (Minced Beef) AND AE2 Cooking Pot (Mushroom Stew) start simultaneously!
        kitchen:step()
        assert_eq(kitchen.stationJobs.cutting_board.dest, "INTERNAL", "Cutting Board running INTERNAL sub-task for Customer")
        assert_eq(kitchen.stationJobs.cooking_pot.dest, "AE2", "Cooking Pot running Mushroom Stew for AE2")

        -- Complete Cutting Board + Cooking Pot
        env.invs["farmersdelight:cutting_board_0"].slots = {}
        env.insertIntoInv("minecraft:barrel_input", "farmersdelight:minced_beef", 2)
        env.invs["farmersdelight:cooking_pot_top"].slots = {}
        env.invs["farmersdelight:cooking_pot_side"].slots[8] = nil
        env.invs["farmersdelight:cooking_pot_side"].slots[9] = { name = "minecraft:mushroom_stew", count = 1 }

        -- Tick 2: Mushroom Stew routes to AE2 Provider; Minced Beef moves to Smoke Depot for Customer!
        kitchen:step()
        assert_eq(env.countInInv("ae2:pattern_provider_0", "minecraft:mushroom_stew"), 1, "AE2 Mushroom Stew routed to AE2 Provider")
        assert_true(kitchen.stationJobs.smoking ~= nil, "Smoke Depot started Beef Patty for Customer")
        assert_eq(kitchen.stationJobs.smoking.dest, "CUSTOMER", "Smoke Depot destination is CUSTOMER")

        -- Complete Smoke Depot cooking Minced Beef -> Beef Patty
        env.invs["create:depot_smoke"].slots[1] = { name = "farmersdelight:beef_patty", count = 1 }
        kitchen:step()

        assert_eq(env.countInInv("minecraft:barrel_customer", "farmersdelight:beef_patty"), 1, "Customer Beef Patty routed to Customer Barrel")
        assert_eq(env.countInInv("minecraft:barrel_customer", "minecraft:mushroom_stew"), 0, "No AE2 items leaked into Customer Barrel")
        assert_eq(env.countInInv("ae2:pattern_provider_0", "farmersdelight:beef_patty"), 0, "No Customer items leaked into AE2 Provider")
    end

    -- 5. Availability Pass, Recursive Craftability, Missing Ingredients & Menu Filtering
    do
        local env, kitchen = createKitchenEnv()
        env.meStock = {
            ["minecraft:brown_mushroom"]  = 1,
            ["minecraft:red_mushroom"]    = 1,
            ["minecraft:bowl"]            = 2,
            ["minecraft:beef"]            = 1,
            ["farmersdelight:wheat_dough"] = 1,
            ["farmersdelight:tomato"]     = 2,
            ["farmersdelight:iron_knife"] = 1,
        }
        kitchen:refreshAvailability(true)
        assert_true(kitchen.availabilityKnown == true, "Availability pass marked availabilityKnown=true")
        assert_eq(kitchen:isRecipeAvailable("minecraft:mushroom_stew"), true, "Mushroom Stew available from ME stock")
        assert_eq(kitchen:isRecipeAvailable("farmersdelight:pasta_with_meatballs"), true, "Pasta With Meatballs available via recursive sub-recipes")
        assert_eq(kitchen:isRecipeAvailable("farmersdelight:beef_stew"), false, "Beef Stew unavailable when carrot/potato missing")

        local missStr = table.concat((kitchen.availability["farmersdelight:beef_stew"] and kitchen.availability["farmersdelight:beef_stew"].missing) or {}, ",")
        assert_true(missStr:find("carrot", 1, true) ~= nil, "Beef Stew missing list includes carrot (got: " .. missStr .. ")")
        assert_true(missStr:find("potato", 1, true) ~= nil, "Beef Stew missing list includes potato (got: " .. missStr .. ")")

        local filteredMenu = kitchen:getMenuItems({ onlyAvailable = true })
        local foundBeefStewFiltered, foundMushroomFiltered = false, false
        for _, e in ipairs(filteredMenu) do
            if e.type == "item" then
                if e.id == "farmersdelight:beef_stew" then foundBeefStewFiltered = true end
                if e.id == "minecraft:mushroom_stew" then foundMushroomFiltered = true end
            end
        end
        assert_eq(foundBeefStewFiltered, false, "Unavailable Beef Stew hidden from filtered customer menu")
        assert_eq(foundMushroomFiltered, true, "Craftable Mushroom Stew shown in filtered customer menu")

        local fullMenu = kitchen:getMenuItems()
        local foundBeefStewFull = false
        for _, e in ipairs(fullMenu) do
            if e.type == "item" and e.id == "farmersdelight:beef_stew" then foundBeefStewFull = true end
        end
        assert_eq(foundBeefStewFull, true, "Unfiltered menu still contains Beef Stew for admin editor")
        assert_eq(kitchen._availKnife, nil, "_availKnife reset cleanly after refreshAvailability")
    end

    -- 6. Crafty Turtle Mystical Agriculture Essence Chain (Beef + Carrot + Potato from Essence -> Beef Stew)
    do
        local chefChunk, chefErr = loadfile("turtles/Chef_Turtle.lua")
        assert_true(chefChunk ~= nil, "turtles/Chef_Turtle.lua compiles cleanly: " .. tostring(chefErr))

        local env, kitchen = createKitchenEnv()
        kitchen.cfg.stations.craftTurtle = "turtle_0"
        kitchen:handleChefMessage(42, { type = "chef_hello", turtle_id = 42 })
        assert_eq(kitchen.cfg.chefTurtleId, 42, "handleChefMessage paired Crafty Turtle ID #42")

        env.meStock = {
            ["mysticalagriculture:cow_essence"]    = 3,
            ["mysticalagriculture:nature_essence"] = 6,
            ["minecraft:bowl"]                     = 1,
        }

        kitchen:refreshAvailability(true)
        assert_eq(kitchen:isRecipeAvailable("farmersdelight:beef_stew"), true, "Beef Stew available via Mystical Agriculture essence + Crafty Turtle")
        assert_eq(kitchen.availability["farmersdelight:beef_stew"].viaCraft, true, "Marked viaCraft=true for essence-backed dish")

        local okOrd, ordRes = kitchen:enqueueCustomerOrder({
            id       = "ORD-ESSENCE-1",
            customer = "MuhendizBey",
            items    = { { id = "farmersdelight:beef_stew", qty = 1 } }
        })
        assert_true(okOrd, "Customer Beef Stew order planned using only essence + bowl: " .. tostring(ordRes))

        -- Helper to simulate Crafty Turtle completing the current craft_turtle job into output slot 4
        local function finishCurrentTurtleCraft(expectedItemCount, expectedYield, expectedGridSlots)
            local job = kitchen.stationJobs.craft_turtle
            assert_true(job ~= nil, "craft_turtle job active")
            local tSlots = env.invs["turtle_0"].slots
            local placed = 0
            for _, s in ipairs(expectedGridSlots) do
                assert_true(tSlots[s] ~= nil and tSlots[s].count == 1, "Turtle grid slot " .. s .. " loaded accurately")
                placed = placed + 1
            end
            assert_eq(placed, expectedItemCount, "Exact essence count loaded into turtle 3x3 grid")
            env.invs["turtle_0"].slots = { [4] = { name = job.recipe.result, count = expectedYield } }
            kitchen:handleChefMessage(42, { type = "craft_done", job_id = job.jobId, ok = true })
        end

        -- Craft all 3 raw ingredients (Beef x6, Carrot x8, Potato x8) across ticks
        for stepNum = 1, 3 do
            kitchen:step()
            local job = kitchen.stationJobs.craft_turtle
            assert_true(job ~= nil, "Crafty Turtle started sub-craft #" .. stepNum)
            if job.recipe.result == "minecraft:beef" then
                finishCurrentTurtleCraft(3, 6, { 1, 2, 3 })
            elseif job.recipe.result == "minecraft:carrot" then
                finishCurrentTurtleCraft(3, 8, { 3, 5, 6 })
            elseif job.recipe.result == "minecraft:potato" then
                finishCurrentTurtleCraft(3, 8, { 5, 6, 7 })
            else
                error("Unexpected turtle sub-craft: " .. tostring(job.recipe.result))
            end
        end

        -- Next tick collects last turtle output and immediately loads Cooking Pot for Beef Stew!
        kitchen:step()
        assert_true(kitchen.stationJobs.cooking_pot ~= nil, "Cooking Pot started final Beef Stew from essence-crafted ingredients")
        assert_eq(kitchen.stationJobs.cooking_pot.recipe.result, "farmersdelight:beef_stew", "Cooking Pot is cooking Beef Stew")

        -- Finish Cooking Pot -> Customer Barrel + surplus return to ME
        env.invs["farmersdelight:cooking_pot_top"].slots = {}
        env.invs["farmersdelight:cooking_pot_side"].slots[8] = nil
        env.invs["farmersdelight:cooking_pot_side"].slots[9] = { name = "farmersdelight:beef_stew", count = 1 }
        kitchen:step()

        assert_eq(env.countInInv("minecraft:barrel_customer", "farmersdelight:beef_stew"), 1, "Essence Beef Stew delivered to Customer Barrel")
        assert_eq(env.meStock["minecraft:beef"], 5, "Surplus 5x raw beef returned cleanly to ME")
        assert_eq(env.meStock["minecraft:carrot"], 7, "Surplus 7x carrot returned cleanly to ME")
        assert_eq(env.meStock["minecraft:potato"], 7, "Surplus 7x potato returned cleanly to ME")
    end

    -- 7. AE2 meBridge.craftItem Fallback (No Crafty Turtle Connected)
    do
        local env, kitchen = createKitchenEnv()
        kitchen.cfg.stations.craftTurtle = nil -- No Crafty Turtle connected
        kitchen.cfg.useMeAutocraft = true
        env.meStock = {
            ["minecraft:brown_mushroom"] = 1,
            ["minecraft:red_mushroom"]   = 1,
        }
        env.meCraftable = {
            ["minecraft:bowl"] = true, -- Missing bowl is AE2-autocraftable!
        }

        kitchen:refreshAvailability(true)
        assert_eq(kitchen:isRecipeAvailable("minecraft:mushroom_stew"), true, "Mushroom Stew available via AE2 autocraft fallback for bowl")
        assert_eq(kitchen.availability["minecraft:mushroom_stew"].viaMeCraft, true, "Marked viaMeCraft=true")

        local okOrd, ordRes = kitchen:enqueueCustomerOrder({
            id       = "ORD-AE2-CRAFT-1",
            customer = "MuhendizBey",
            items    = { { id = "minecraft:mushroom_stew", qty = 1 } }
        })
        assert_true(okOrd, "Customer order accepted while bowl is AE2-autocrafted: " .. tostring(ordRes))
        assert_eq(#env.meCraftRequests, 1, "meBridge.craftItem called for missing bowl")
        assert_eq(env.meCraftRequests[1].name, "minecraft:bowl", "craftItem requested minecraft:bowl")
        assert_eq(#kitchen.pendingMeExports, 1, "Waiting non-blockingly in pendingMeExports for bowl")

        -- Step while bowl is not finished yet -> Cooking Pot does not start prematurely
        env.clockSec = 102.0
        kitchen:step()
        assert_true(kitchen.stationJobs.cooking_pot == nil, "Cooking Pot waits patiently until AE2 finishes bowl")

        -- Simulate AE2 finishing crafting 1x bowl into ME stock
        env.meStock["minecraft:bowl"] = 1
        env.clockSec = 104.0
        kitchen:step()
        assert_eq(#kitchen.pendingMeExports, 0, "pendingMeExports cleared once bowl exported from ME")
        assert_true(kitchen.stationJobs.cooking_pot ~= nil, "Cooking Pot started Mushroom Stew immediately after AE2 delivered bowl")

        -- Finish Cooking Pot -> Customer Barrel
        env.invs["farmersdelight:cooking_pot_top"].slots = {}
        env.invs["farmersdelight:cooking_pot_side"].slots[8] = nil
        env.invs["farmersdelight:cooking_pot_side"].slots[9] = { name = "minecraft:mushroom_stew", count = 1 }
        kitchen:step()
        assert_eq(env.countInInv("minecraft:barrel_customer", "minecraft:mushroom_stew"), 1, "AE2-assisted Mushroom Stew delivered to Customer Barrel")
    end

    -- 8. 2-Computer Kitchen IPC & Restaurant Manager Verification
    do
        local ipcChunk, ipcErr = loadfile("lib/kitchen_ipc.lua")
        assert_true(ipcChunk ~= nil, "lib/kitchen_ipc.lua compiles cleanly: " .. tostring(ipcErr))
        local mgrChunk, mgrErr = loadfile("servers/Restaurant_Manager.lua")
        assert_true(mgrChunk ~= nil, "servers/Restaurant_Manager.lua compiles cleanly: " .. tostring(mgrErr))

        local KitchenIPC = require("lib.kitchen_ipc")
        local env, kitchen = createKitchenEnv()
        env.meStock = {
            ["minecraft:brown_mushroom"] = 1,
            ["minecraft:red_mushroom"]   = 1,
            ["minecraft:bowl"]           = 1,
        }
        kitchen.cfg.freeMode = false
        kitchen.recipes["minecraft:mushroom_stew"].price = 25
        kitchen:refreshAvailability(true)

        local snap = KitchenIPC.buildMenuSnapshot(kitchen)
        assert_true(type(snap) == "table" and type(snap.items) == "table" and #snap.items >= 100, "buildMenuSnapshot exports all recipes")
        assert_eq(snap.availabilityKnown, true, "Snapshot preserves availabilityKnown")

        local paidMenu = KitchenIPC.buildClientMenu(snap, { onlyAvailable = true, freeMode = false })
        local foundStew = nil
        for _, e in ipairs(paidMenu) do
            if e.type == "item" and e.id == "minecraft:mushroom_stew" then foundStew = e; break end
        end
        assert_true(foundStew ~= nil, "buildClientMenu includes available Mushroom Stew")
        assert_eq(foundStew.price, 25, "buildClientMenu preserves paid price")

        local freeMenu = KitchenIPC.buildClientMenu(snap, { onlyAvailable = true, freeMode = true })
        for _, e in ipairs(freeMenu) do
            if e.type == "item" and e.id == "minecraft:mushroom_stew" then
                assert_eq(e.price, 0, "buildClientMenu zeroes price in freeMode")
            end
        end

        local idx = KitchenIPC.indexSnapshot(snap)
        local okOrd, totalOrd, summaryOrd = KitchenIPC.validateOrderItems(idx, {
            { id = "minecraft:mushroom_stew", qty = 2 }
        }, { hideUnavailable = true, freeMode = false })
        assert_true(okOrd, "validateOrderItems accepts available dish")
        assert_eq(totalOrd, 50, "validateOrderItems computes 2x25=50 total")
        assert_true(type(summaryOrd) == "string" and summaryOrd:find("Mushroom Stew", 1, true) ~= nil, "validateOrderItems builds summary")

        local okMiss, errMiss = KitchenIPC.validateOrderItems(idx, {
            { id = "farmersdelight:beef_stew", qty = 1 }
        }, { hideUnavailable = true, freeMode = false })
        assert_eq(okMiss, false, "validateOrderItems rejects unavailable dish when hideUnavailable=true: " .. tostring(errMiss))

        local manifest = dofile("manifest.lua")
        assert_true(manifest and manifest.packages and manifest.packages.restaurant_manager ~= nil, "manifest.lua contains restaurant_manager package")
    end

    -- 9. Real CC:Tweaked TurtlePeripheral (no .list(), no .pushItems()) Sweep & Craft Extraction
    do
        local env, kitchen = createKitchenEnv()
        kitchen.cfg.stations.craftTurtle = "turtle_0"
        kitchen:handleChefMessage(19, { type = "chef_hello", turtle_id = 19 })

        -- Wrap peripheral.call so turtle_0 strictly forbids .list() and .pushItems()
        local origCall = _G.peripheral.call
        _G.peripheral.call = function(name, method, ...)
            if name == "turtle_0" and (method == "list" or method == "pushItems") then
                error("No such method: " .. tostring(method))
            end
            return origCall(name, method, ...)
        end

        -- Seed stray leftover items in turtle_0 (slot 4 & slot 9) that caused "No matching recipes"
        env.invs["turtle_0"].slots[4] = { name = "minecraft:milk_bucket", count = 1 }
        env.invs["turtle_0"].slots[9] = { name = "mysticalagriculture:cow_essence", count = 1 }

        -- Stock ingredients for Milk Bucket (cow_essence x4 + bucket x1) in ME
        env.meStock = {
            ["mysticalagriculture:cow_essence"] = 4,
            ["minecraft:bucket"]                = 1,
        }
        kitchen:refreshAvailability(true)
        assert_eq(kitchen:isRecipeAvailable("craft:minecraft:milk_bucket"), true, "Milk Bucket recipe available via Crafty Turtle")

        local okOrd, errOrd = kitchen:enqueueCustomerOrder({
            id       = "ORD-TURTLE-NO-LIST",
            customer = "MuhendizBey",
            items    = { { id = "craft:minecraft:milk_bucket", qty = 1 } }
        })
        assert_true(okOrd, "Order accepted for TurtlePeripheral without .list(): " .. tostring(errOrd))

        kitchen:step()
        local job = kitchen.stationJobs.craft_turtle
        assert_true(job ~= nil, "Crafty Turtle job started")
        -- Verify stray slots were swept to input barrel BEFORE loading pattern
        assert_eq(env.countInInv("minecraft:barrel_input", "minecraft:milk_bucket"), 1, "Leftover milk_bucket swept from turtle slot 4 via pullItems")
        assert_eq(env.countInInv("turtle_0", "mysticalagriculture:cow_essence"), 4, "Exactly 4x cow_essence loaded into empty turtle")
        assert_eq(env.countInInv("turtle_0", "minecraft:bucket"), 1, "Exactly 1x bucket loaded into turtle")

        -- Simulate Chef_Turtle crafting -> slot 4 becomes milk_bucket, grid cleared, craft_done sends slots
        for s = 1, 16 do env.invs["turtle_0"].slots[s] = nil end
        env.invs["turtle_0"].slots[4] = { name = "minecraft:milk_bucket", count = 1 }
        kitchen:handleChefMessage(19, {
            type        = "craft_done",
            job_id      = job.jobId,
            ok          = true,
            output_slot = 4,
            slots       = { [4] = { name = "minecraft:milk_bucket", count = 1 } }
        })

        kitchen:step()
        assert_true(kitchen.stationJobs.craft_turtle == nil, "Crafty Turtle job completed via reportedSlots")
        assert_eq(env.countInInv("minecraft:barrel_customer", "minecraft:milk_bucket"), 1, "Milk Bucket delivered to Customer Barrel via pullItems")
        assert_eq(env.countInInv("turtle_0", "minecraft:milk_bucket"), 0, "Turtle slot 4 emptied after delivery")

        _G.peripheral.call = origCall
    end

    -- 10. Hopper-Incompatible Multi-Duplicate Cooking Pot Recipe Exclusion
    do
        local env, kitchen = createKitchenEnv()
        env.invs["minecraft:hopper_0"] = { slots = {}, maxSlots = 5 }
        kitchen.cfg.stations.potTop = "minecraft:hopper_0"
        env.meStock = {
            ["minecraft:beetroot"] = 3,
            ["farmersdelight:rice"] = 1,
            ["minecraft:bowl"] = 2,
        }
        kitchen:refreshAvailability(true)

        assert_eq(kitchen:isRecipeAvailable("minecraft:beetroot_soup"), false, "Beetroot Soup excluded when potTop is Hopper")
        assert_eq(kitchen.availability["minecraft:beetroot_soup"].hopperExcluded, true, "Marked hopperExcluded=true")
        assert_eq(kitchen:isRecipeAvailable("farmersdelight:cooked_rice"), true, "Cooked Rice remains available with Hopper")

        local clientMenu = kitchen:getMenuItems({ onlyAvailable = true })
        local sawBeet, sawRice = false, false
        for _, entry in ipairs(clientMenu) do
            if entry.id == "minecraft:beetroot_soup" then sawBeet = true end
            if entry.id == "farmersdelight:cooked_rice" then sawRice = true end
        end
        assert_eq(sawBeet, false, "Beetroot Soup hidden from customer menu with Hopper")
        assert_eq(sawRice, true, "Cooked Rice visible in customer menu with Hopper")

        local okBeet, errBeet = kitchen:enqueueCustomerOrder({
            id       = "ORD-HOPPER-EXCL",
            customer = "MuhendizBey",
            items    = { { id = "minecraft:beetroot_soup", qty = 1 } }
        })
        assert_eq(okBeet, false, "Order rejected for Hopper-incompatible Beetroot Soup: " .. tostring(errBeet))
    end

    -- 11. Cutting Board Redstone Relay Lock / Unlock Lifecycle
    do
        local env, kitchen = createKitchenEnv()
        local relayOutputs = {}
        local origGetNames = _G.peripheral.getNames
        local origIsPresent = _G.peripheral.isPresent
        local origHasType = _G.peripheral.hasType
        local origCall = _G.peripheral.call

        _G.peripheral.getNames = function()
            local list = origGetNames()
            table.insert(list, "redstone_relay_0")
            return list
        end
        _G.peripheral.isPresent = function(name)
            return name == "redstone_relay_0" or origIsPresent(name)
        end
        _G.peripheral.hasType = function(name, t)
            if name == "redstone_relay_0" then return t == "redstone_relay" end
            return origHasType(name, t)
        end
        _G.peripheral.call = function(name, method, ...)
            if name == "redstone_relay_0" and method == "setOutput" then
                local side, val = ...
                relayOutputs[side] = val
                return true
            end
            return origCall(name, method, ...)
        end

        kitchen.cfg.stations.cuttingRelay = "redstone_relay_0"
        kitchen:setCuttingRedstone(true, true)
        assert_eq(relayOutputs.front, true, "Redstone Relay locked (ON=stop) at idle")

        -- Discover peripherals sees redstone_relay_0
        local disc = kitchen:discoverPeripherals()
        assert_eq(disc.redstoneRelays[1], "redstone_relay_0", "discoverPeripherals detects redstone_relay_0")

        -- Enqueue Minced Beef (cutting_board)
        env.invs["create:deployer_knife"].slots[1] = { name = "farmersdelight:iron_knife", count = 1 }
        env.meStock = { ["minecraft:beef"] = 1 }
        local okCut = kitchen:enqueueCustomerOrder({
            id       = "ORD-RELAY-1",
            customer = "MuhendizBey",
            items    = { { id = "farmersdelight:minced_beef", qty = 1 } }
        })
        assert_true(okCut, "Cutting order accepted with Redstone Relay")

        -- Step 1: beef placed onto cutting_board_0 -> relay unlocks (false)
        kitchen:step()
        assert_true(kitchen.stationJobs.cutting_board ~= nil, "Cutting Board job active")
        assert_eq(relayOutputs.front, false, "Redstone Relay unlocked (OFF=run) while board has item")

        -- Step 2: cutting_board_0 becomes empty BEFORE minced_beef lands in collector -> relay locks immediately!
        env.invs["farmersdelight:cutting_board_0"].slots[1] = nil
        kitchen:step()
        assert_eq(relayOutputs.front, true, "Redstone Relay immediately re-locked (ON=stop) as soon as board empties")

        -- Step 3: minced_beef arrives in collector -> finishes cleanly
        env.invs["minecraft:barrel_input"].slots[10] = { name = "farmersdelight:minced_beef", count = 2 }
        kitchen:step()
        assert_true(kitchen.stationJobs.cutting_board == nil, "Cutting Board job finished cleanly")
        assert_eq(env.countInInv("minecraft:barrel_customer", "farmersdelight:minced_beef"), 2, "Minced Beef delivered to Customer Barrel")

        -- Inverted mode check
        kitchen.cfg.cuttingRelayInvert = true
        kitchen:setCuttingRedstone(true, true)
        assert_eq(relayOutputs.front, false, "Inverted mode: lockStop=true sets Redstone OFF")

        _G.peripheral.getNames = origGetNames
        _G.peripheral.isPresent = origIsPresent
        _G.peripheral.hasType = origHasType
        _G.peripheral.call = origCall
    end
end)

restoreGlobals()

if not okAll then
    error(errAll, 0)
end

print("=== All Drunken Bites v2 Kitchen Tests Passed! ===")
return true
