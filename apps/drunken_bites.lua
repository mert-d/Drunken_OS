--[[
    Drunken Bites - Client Ordering App (v2.0)
    Smooth double-buffered Pocket & Desktop ordering client for Drunken_Restaurant_v1.
    Supports category jump ([Left/Right]), dish search ([F]), dynamic pricing/cart UI,
    Pickup Barrel (tables == 0) & Table delivery, and clean [Q/Tab] exit.
]]

local bites = {}
bites._VERSION = 2.0
local PROTOCOL = "Drunken_Restaurant_v1"

local function getParent(ctx) return (ctx and ctx.parent) or ctx or {} end

local function padRight(s, len)
    s = tostring(s or "")
    if #s >= len then return s:sub(1, len) end
    return s .. string.rep(" ", len - #s)
end

local function cleanExit(origTerm)
    if origTerm and term and term.redirect then
        pcall(term.redirect, origTerm)
    end
    pcall(function()
        term.setBackgroundColor(colors.black)
        term.setTextColor(colors.white)
        term.clear()
        term.setCursorPos(1, 1)
    end)
end

--- Discover server and fetch menu.
local function fetchMenu(ctx)
    ctx.drawWindow("Drunken Bites")
    term.setCursorPos(2, 4); term.write("Restoran araniyor...")
    local sid = nil
    for _ = 1, 3 do
        sid = rednet.lookup(PROTOCOL, "restaurant.server")
        if sid then break end
        sleep(0.5)
    end
    if not sid then
        ctx.showMessage("Hata", "Restoran sunucusu bulunamadi.")
        return nil
    end

    term.setCursorPos(2, 6); term.write("Menu yukleniyor...")
    rednet.send(sid, { type = "get_menu" }, PROTOCOL)
    local _, resp = rednet.receive(PROTOCOL, 10)
    if not resp or resp.type ~= "menu_response" then
        ctx.showMessage("Hata", "Restoran yanit vermedi.")
        return nil
    end
    return sid, resp.menu or {}, resp.restaurant_name, resp.tables
end

function bites.run(ctx)
    local sid, menu, restName, tblCount = fetchMenu(ctx)
    if not sid then return end

    local allLines = {}
    local curCat = "Menu"
    for _, e in ipairs(menu) do
        if e.type == "category" then
            curCat = e.name or "Diger"
            table.insert(allLines, { isCat = true, name = curCat, text = "--- " .. curCat .. " ---" })
        elseif e.type == "item" then
            table.insert(allLines, {
                isCat = false,
                id    = e.id,
                name  = e.name or tostring(e.id),
                price = tonumber(e.price) or 0,
                cat   = curCat
            })
        end
    end
    if #allLines == 0 then
        ctx.showMessage("Bos Menu", "Menude aktif yemek yok.")
        return
    end

    local cart, cartTotal, cartCount = {}, 0, 0
    local filterStr = ""
    local lines = {}
    local sel, scroll = 1, 0

    local function rebuildLines()
        lines = {}
        local q = filterStr:lower()
        if q == "" then
            for _, ln in ipairs(allLines) do table.insert(lines, ln) end
        else
            table.insert(lines, { isCat = true, name = "Arama: " .. filterStr, text = "Ara: " .. filterStr })
            for _, ln in ipairs(allLines) do
                if not ln.isCat and ln.name:lower():find(q, 1, true) then
                    table.insert(lines, ln)
                end
            end
        end
        sel = 1; scroll = 0
        for i, l in ipairs(lines) do
            if not l.isCat then sel = i; break end
        end
    end
    rebuildLines()

    local function moveSel(dir)
        local n = #lines
        if n <= 1 then return end
        local tries = 0
        repeat
            sel = sel + dir
            if sel < 1 then sel = n elseif sel > n then sel = 1 end
            tries = tries + 1
        until (not lines[sel].isCat) or tries >= n
    end

    local function jumpCategory(dir)
        local catIndices = {}
        for i, l in ipairs(lines) do
            if l.isCat and i < #lines and not lines[i + 1].isCat then
                table.insert(catIndices, i + 1)
            end
        end
        if #catIndices <= 1 then return end
        local curCatPos = 1
        for k, idx in ipairs(catIndices) do
            if sel >= idx then curCatPos = k end
        end
        local nxt = ((curCatPos - 1 + dir) % #catIndices) + 1
        sel = catIndices[nxt]
    end

    local function cartQty(id)
        for _, c in ipairs(cart) do if c.id == id then return c.qty end end
        return 0
    end
    local function addItem(item)
        if not item or item.isCat then return end
        for _, c in ipairs(cart) do
            if c.id == item.id then
                c.qty = c.qty + 1
                cartTotal = cartTotal + item.price
                cartCount = cartCount + 1
                return
            end
        end
        table.insert(cart, { id = item.id, name = item.name, price = item.price, qty = 1 })
        cartTotal = cartTotal + item.price
        cartCount = cartCount + 1
    end
    local function removeItem(id)
        for i, c in ipairs(cart) do
            if c.id == id then
                c.qty = c.qty - 1
                cartTotal = math.max(0, cartTotal - c.price)
                cartCount = math.max(0, cartCount - 1)
                if c.qty <= 0 then table.remove(cart, i) end
                return
            end
        end
    end

    local origTerm = (term.current and term.current()) or nil
    local buf, bw, bh = nil, 0, 0
    local mStart, mEnd = 3, 10

    local function renderMenu()
        local w, h = ctx.getSafeSize()
        local useBuf = (window and window.create and origTerm ~= nil)
        if useBuf then
            if not buf or bw ~= w or bh ~= h then
                buf = window.create(origTerm, 1, 1, w, h, false)
                bw, bh = w, h
            end
            buf.setVisible(false)
            term.redirect(buf)
        end

        ctx.drawWindow(restName or "Drunken Bites")

        -- Cart Summary Bar (Row 2)
        term.setBackgroundColor(ctx.theme.highlightBg or colors.cyan)
        term.setTextColor(ctx.theme.highlightText or colors.black)
        term.setCursorPos(1, 2)
        local cs = (w <= 30)
            and string.format(" Sepet:%d | Top:$%d", cartCount, cartTotal)
            or  string.format(" Sepet: %d urun | Toplam: $%d", cartCount, cartTotal)
        if filterStr ~= "" and w > #cs + 6 then
            cs = cs .. " [" .. filterStr:sub(1, 6) .. "]"
        end
        term.write(padRight(cs, w))

        mStart, mEnd = 3, h - 2
        local vis = math.max(1, mEnd - mStart + 1)
        if sel - scroll > vis then scroll = sel - vis end
        if sel - scroll < 1 then scroll = math.max(0, sel - 1) end
        -- Show category header above first item when scrolled cleanly
        if sel > 1 and lines[sel - 1] and lines[sel - 1].isCat and (sel - 1) == scroll then
            scroll = math.max(0, scroll - 1)
        end

        for i = 1, vis do
            local idx = i + scroll
            local y = mStart + i - 1
            term.setCursorPos(1, y)
            local ln = lines[idx]
            if not ln then
                term.setBackgroundColor(ctx.theme.bg or colors.black)
                term.write(string.rep(" ", w))
            elseif ln.isCat then
                term.setBackgroundColor(ctx.theme.bg or colors.black)
                term.setTextColor(ctx.theme.prompt or colors.yellow)
                term.write(padRight(" " .. ln.text, w))
            else
                local isSel = (idx == sel)
                term.setBackgroundColor(isSel and (ctx.theme.highlightBg or colors.cyan) or (ctx.theme.bg or colors.black))
                term.write(string.rep(" ", w))

                local q = cartQty(ln.id)
                local rightStr, rightCol
                if q > 0 then
                    rightStr = (w >= 34 and ln.price > 0) and string.format("$%d x%d", ln.price, q) or ("x" .. q)
                    rightCol = isSel and colors.black or colors.lime
                elseif ln.price == 0 then
                    rightStr = (w >= 32) and "FREE" or ""
                    rightCol = isSel and colors.black or colors.lightGray
                else
                    rightStr = "$" .. tostring(ln.price)
                    rightCol = isSel and (ctx.theme.highlightText or colors.black) or colors.yellow
                end

                local rightW = (#rightStr > 0) and (#rightStr + 1) or 0
                local nameMax = math.max(6, w - rightW - 3)
                term.setCursorPos(2, y)
                term.setTextColor(isSel and (ctx.theme.highlightText or colors.black) or (ctx.theme.text or colors.white))
                term.write(ln.name:sub(1, nameMax))

                if #rightStr > 0 then
                    term.setCursorPos(w - #rightStr, y)
                    term.setTextColor(rightCol)
                    term.write(rightStr)
                end
            end
        end

        -- Clean Full-Width Footers (Rows h-1 and h)
        term.setCursorPos(1, h - 1)
        term.setBackgroundColor(colors.gray)
        term.setTextColor(colors.yellow)
        local row1 = (w <= 30) and " [Ent]+ [-]- [C]Sip [F]Ara" or " [Enter]Ekle [-]Cikar [C]Siparis [F]Ara"
        term.write(padRight(row1, w))

        term.setCursorPos(1, h)
        term.setBackgroundColor(colors.blue)
        term.setTextColor(colors.white)
        local row2 = (w <= 30) and " [</>]:Kat  [Q/Tab]:Cik" or " [Sol/Sag]:Kategori  [Q/Tab]:Cikis"
        term.write(padRight(row2, w))

        term.setBackgroundColor(ctx.theme.bg or colors.black)
        term.setTextColor(ctx.theme.text or colors.white)

        if useBuf then
            term.redirect(origTerm)
            buf.setVisible(true)
        end
    end

    -- Menu Browsing Loop
    while true do
        renderMenu()
        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "key" then
            local key = p1
            if key == keys.up then
                moveSel(-1)
            elseif key == keys.down then
                moveSel(1)
            elseif key == keys.left then
                jumpCategory(-1)
            elseif key == keys.right then
                jumpCategory(1)
            elseif key == keys.enter or key == keys.space then
                addItem(lines[sel])
            elseif key == keys.minus or key == keys.numPadSubtract or key == keys.backspace then
                local it = lines[sel]
                if it and not it.isCat then removeItem(it.id) end
            elseif key == keys.f then
                local w, h = ctx.getSafeSize()
                filterStr = ctx.readInput("Ara (Bos=Tum): ", h - 2) or ""
                rebuildLines()
            elseif key == keys.c then
                if #cart == 0 then
                    ctx.showMessage("Sepet Bos", "Once yemek ekleyin.")
                else
                    break
                end
            elseif key == keys.q or key == keys.tab then
                cleanExit(origTerm)
                return
            end
        elseif ev == "mouse_click" then
            local btn, _, clickY = p1, p2, p3
            local _, h = ctx.getSafeSize()
            if clickY >= mStart and clickY <= mEnd then
                local idx = scroll + (clickY - mStart + 1)
                if lines[idx] and not lines[idx].isCat then
                    sel = idx
                    if btn == 2 then removeItem(lines[idx].id) else addItem(lines[idx]) end
                end
            elseif clickY == h - 1 then
                if #cart > 0 then break end
            elseif clickY == h then
                cleanExit(origTerm)
                return
            end
        elseif ev == "mouse_scroll" then
            moveSel(p1 < 0 and -1 or 1)
        end
    end

    -- === Checkout ===
    local w, h = ctx.getSafeSize()
    ctx.drawWindow("Siparis Onayi | $" .. cartTotal)
    term.setCursorPos(2, 3); term.setTextColor(ctx.theme.prompt or colors.yellow)
    term.write("Sepetiniz:"); term.setTextColor(ctx.theme.text or colors.white)
    local y = 4
    for _, ci in ipairs(cart) do
        if y > h - 6 then break end
        term.setCursorPos(3, y)
        term.write(string.format("%dx %s ($%d)", ci.qty, ci.name:sub(1, math.max(8, w - 12)), ci.price * ci.qty))
        y = y + 1
    end
    term.setCursorPos(2, y + 1); term.setTextColor(ctx.theme.prompt or colors.yellow)
    term.write("TOPLAM: $" .. cartTotal)
    term.setTextColor(ctx.theme.text or colors.white)

    local tblNum = 0
    if (tblCount or 0) > 0 then
        local promptMsg = (w <= 30) and string.format("Masa (1-%d): ", tblCount) or string.format("Teslimat Masasi # (1-%d): ", tblCount)
        tblNum = tonumber(ctx.readInput(promptMsg, y + 3))
        if not tblNum or tblNum < 1 or tblNum > tblCount then
            ctx.showMessage("Gecersiz Masa", string.format("1 ile %d arasi masa girin.", tblCount))
            cleanExit(origTerm)
            return
        end
    end

    local destLbl = (tblNum > 0) and ("Masa: " .. tblNum) or "Teslim: Fici"
    term.setCursorPos(2, math.min(h - 3, y + 3))
    term.write(string.format("Toplam: $%d | %s", cartTotal, destLbl))
    term.setCursorPos(1, h - 1); term.setBackgroundColor(colors.gray); term.setTextColor(colors.yellow)
    term.write(padRight(" [Enter] Onayla   [Q/Tab] Iptal", w))
    term.setBackgroundColor(ctx.theme.bg or colors.black)

    while true do
        local ev, p1, _, p3 = os.pullEvent()
        if ev == "key" then
            if p1 == keys.enter then
                break
            elseif p1 == keys.q or p1 == keys.tab then
                cleanExit(origTerm)
                return
            end
        elseif ev == "mouse_click" and p3 == h - 1 then
            break
        end
    end

    -- === Submit Order ===
    ctx.drawWindow("Siparis Gonderiliyor...")
    term.setCursorPos(2, 4); term.write("Mutfaga iletiliyor...")
    local items = {}
    for _, ci in ipairs(cart) do table.insert(items, { id = ci.id, qty = ci.qty }) end

    rednet.send(sid, {
        type = "place_order", items = items, table_num = tblNum,
        user = getParent(ctx).username, session_token = getParent(ctx).session_token,
    }, PROTOCOL)

    local _, resp = rednet.receive(PROTOCOL, 15)
    if not resp then ctx.showMessage("Hata", "Sunucu yanit vermedi."); cleanExit(origTerm); return end
    if resp.type == "order_rejected" then
        ctx.showMessage("Reddedildi", resp.reason or "Bilinmeyen hata."); cleanExit(origTerm); return
    end

    if resp.type == "order_status" and resp.status == "processing_payment" then
        term.setCursorPos(2, 6); term.write("Odeme islendi...")
        _, resp = rednet.receive(PROTOCOL, 15)
        if not resp then ctx.showMessage("Hata", "Baglanti koptu."); cleanExit(origTerm); return end
        if resp.type == "order_rejected" then
            ctx.showMessage("Odeme Hatasi", resp.reason or "Basarisiz."); cleanExit(origTerm); return
        end
    end

    if resp.type ~= "order_accepted" then
        ctx.showMessage("Hata", "Beklenmeyen sunucu yaniti."); cleanExit(origTerm); return
    end

    -- === Order Tracking ===
    local orderId = resp.order_id
    local function drawTracking(statusLine, statusCol, subMsg)
        ctx.drawWindow("Siparis: " .. tostring(orderId):sub(1, 12))
        term.setCursorPos(2, 4); term.setTextColor(statusCol)
        term.write(statusLine)
        if subMsg then
            term.setCursorPos(2, 6); term.setTextColor(ctx.theme.text or colors.white)
            term.write(subMsg:sub(1, w - 3))
        end
        term.setCursorPos(1, h); term.setBackgroundColor(colors.blue); term.setTextColor(colors.white)
        term.write(padRight(" [Q/Tab]: Masaustune Don", w))
        term.setBackgroundColor(ctx.theme.bg or colors.black)
    end

    drawTracking("Onaylandi! #" .. tostring(orderId):sub(5, 12), colors.lime, "Yemeginiz hazirlaniyor...")

    while true do
        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "rednet_message" then
            local msg, proto = p2, p3
            if proto == PROTOCOL and type(msg) == "table" and msg.order_id == orderId then
                if msg.type == "order_status" then
                    if msg.status == "delivered" then
                        drawTracking("TESLIM EDILDI! Afiyet olsun", colors.lime, msg.message or "Teslimat Ficisinda hazir!")
                        repeat local wev = os.pullEvent() until wev == "key" or wev == "mouse_click"
                        cleanExit(origTerm)
                        return
                    elseif msg.status == "ready_for_delivery" then
                        drawTracking("Hazir! Teslim ediliyor...", colors.orange, "")
                    else
                        drawTracking("Durum: " .. tostring(msg.status or "..."), colors.white, "")
                    end
                elseif msg.type == "order_cancelled" then
                    ctx.showMessage("Iptal Edildi", msg.reason or "Siparis iptal edildi.")
                    cleanExit(origTerm)
                    return
                end
            end
        elseif ev == "key" and (p1 == keys.q or p1 == keys.tab) then
            cleanExit(origTerm)
            return
        elseif ev == "mouse_click" and p3 == h then
            cleanExit(origTerm)
            return
        end
    end
end

return bites
