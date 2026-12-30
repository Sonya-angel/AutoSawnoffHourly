-- AutoSawnoffHourly 3.0
-- Автоматически использует надетый обрез (ID 5822) раз в час.
-- Поддерживает мобильный протокол Arizona (MonetLoader, iOS) и ПК-клиент.
-- Разработчик: Sonya-angel (https://github.com/Sonya-angel)
-- Команды: /sahour, /sahnow, /sahwin, /sahstatus, /sahset, /sahslot, /sahlog

script_name('AutoSawnoffHourly')
script_version('3.0')
script_author('Sonya-angel (https://github.com/Sonya-angel)')
script_description('Автоматическое использование надетого обреза (ID 5822) раз в час')

local imgui = require 'mimgui'
local encoding = require 'encoding'
local inicfg = require 'inicfg'
local sampev = require 'samp.events'

encoding.default = 'CP1251'
local u8 = encoding.UTF8

local ITEM_ID = 5822
local AMMO_ID = 5829
local CONFIG_FILE = 'autosawnoff_hourly.ini'
local LOG_FILE = 'autosawnoff_hourly.log'
local DEFAULT_SLOT = 3
local DEFAULT_INTERVAL = 3600
local MIN_INTERVAL = 60
local MAX_INTERVAL = 86400
local USE_BUFFER = 10
local SERVER_COOLDOWN = 3600

local SUCCESS_PHRASE = 'Вы использовали запас обрезов'
local COOLDOWN_PHRASE = 'Для использования этого аксессуара должно пройти ещё'
local FAST_PHRASE = 'Нельзя так быстро открывать инвентарь'
local ZONE_PHRASE = 'Запрещено использовать аксессуары в зоне'
local SUCCESS_U8 = u8(SUCCESS_PHRASE)
local COOLDOWN_U8 = u8(COOLDOWN_PHRASE)

local cfg = inicfg.load({
    settings = {
        enabled = 'true',
        interval = DEFAULT_INTERVAL,
        lastUse = 0,
        notBefore = 0,
        autoEquip = 'true',
        showWindow = 'false',
        slotIndex = DEFAULT_SLOT,
        allowKnownSlot = 'false'
    }
}, CONFIG_FILE)

local function asBool(value, default)
    if value == nil then return default end
    if type(value) == 'boolean' then return value end
    local s = tostring(value):lower()
    if s == 'true' or s == '1' then return true end
    if s == 'false' or s == '0' then return false end
    return default
end

local enabled = asBool(cfg.settings.enabled, true)
local autoEquip = asBool(cfg.settings.autoEquip, true)
local allowKnownSlot = asBool(cfg.settings.allowKnownSlot, false)
local showWindow = asBool(cfg.settings.showWindow, false)
local interval = tonumber(cfg.settings.interval) or DEFAULT_INTERVAL
if interval < MIN_INTERVAL then interval = MIN_INTERVAL end
if interval > MAX_INTERVAL then interval = MAX_INTERVAL end
local lastUse = tonumber(cfg.settings.lastUse) or 0
local notBefore = tonumber(cfg.settings.notBefore) or 0
local slotIndex = tonumber(cfg.settings.slotIndex) or DEFAULT_SLOT
slotIndex = math.max(0, math.min(26, math.floor(slotIndex)))

local function saveCfg()
    cfg.settings.enabled = enabled
    cfg.settings.interval = interval
    cfg.settings.lastUse = lastUse
    cfg.settings.notBefore = notBefore
    cfg.settings.autoEquip = autoEquip
    cfg.settings.showWindow = showWindow
    cfg.settings.slotIndex = slotIndex
    cfg.settings.allowKnownSlot = allowKnownSlot
    pcall(inicfg.save, cfg, CONFIG_FILE)
end

local function computeNext()
    local now = os.time()
    local byHour = 0
    if lastUse > 0 then
        byHour = lastUse + interval + USE_BUFFER
    end
    local t = math.max(byHour, notBefore or 0)
    if t <= now then t = now + 3 end
    return t
end

local function cooldownLeft()
    if lastUse <= 0 then return 0 end
    local untilTime = lastUse + SERVER_COOLDOWN + USE_BUFFER
    local left = untilTime - os.time()
    if left < 0 then left = 0 end
    return left
end

local nextUse = computeNext()

local busy = false
local busySince = 0
local wantNow = false
local status = 'Ожидание'
local lastResult = ''
local lastError = ''
local attemptCounter = 0
local lastSuccessAt = -1000
local lastCooldownAt = -1000

local inv = { blocks = {} }
local accPage = 1
local accPageTotal = 3
local sawInventoryMain = false
local sawInventoryData = false
local inventoryClosedAt = 0
local useAck = nil
local useAckText = ''
local awaitingResult = false
local useDetected = nil
local useActionAt = 0
local menuWait = nil
local lastMenu = nil
local mobileMode = (MONET_VERSION ~= nil)

local LOG_RING = {}
local LOG_MAX = 80

local function logPath()
    local ok, wd = pcall(getWorkingDirectory)
    local dir = ok and tostring(wd or '') or ''
    dir = dir:gsub('[\\/]+$', '')
    if dir == '' then dir = '.' end
    local sep = dir:find('\\', 1, true) and '\\' or '/'
    return dir .. sep .. LOG_FILE
end

local LOG_PATH = logPath()

local function logLine(message)
    local line = os.date('%H:%M:%S') .. ' ' .. tostring(message)
    LOG_RING[#LOG_RING + 1] = line
    if #LOG_RING > LOG_MAX then table.remove(LOG_RING, 1) end
    print('[AutoSawnoffHourly] ' .. tostring(message))
    local f = io.open(LOG_PATH, 'a')
    if f then
        f:write(u8(line), '\n')
        f:close()
    end
end

local function chat(text, color)
    pcall(sampAddChatMessage, '[AutoSawnoffHourly] ' .. text, color or 0xFFe69f35)
end

local function cooldownBlocked()
    local left = cooldownLeft()
    if left <= 0 then return false end
    local untilTime = lastUse + SERVER_COOLDOWN + USE_BUFFER
    chat(string.format('КД ещё %d мин %d сек, следующий запуск в %s.',
        math.floor(left / 60), left % 60, os.date('%H:%M:%S', untilTime)), 0xFFFFcc00)
    return true
end

local COL_OK = imgui.ImVec4(0.35, 0.90, 0.45, 1.00)
local COL_WARN = imgui.ImVec4(1.00, 0.75, 0.25, 1.00)
local COL_ERR = imgui.ImVec4(1.00, 0.35, 0.35, 1.00)

local function plainText(text)
    return (tostring(text or ''):gsub('{%x+}', ''))
end

local function markSuccess(source)
    local nowClock = os.clock()
    if nowClock - lastSuccessAt < 5.0 then return end
    lastSuccessAt = nowClock
    local now = os.time()
    lastUse = now
    notBefore = 0
    nextUse = lastUse + interval + USE_BUFFER
    lastResult = 'Использовано в ' .. os.date('%H:%M:%S', now)
    status = 'Обрез использован'
    saveCfg()
    logLine('УСПЕХ (' .. tostring(source or '') .. '), следующий запуск в ' .. os.date('%H:%M:%S', nextUse))
end

local function markCooldown(minutes, source)
    local nowClock = os.clock()
    if nowClock - lastCooldownAt < 5.0 then return end
    lastCooldownAt = nowClock
    minutes = math.max(1, math.floor(tonumber(minutes) or 1))
    notBefore = os.time() + minutes * 60 + USE_BUFFER
    nextUse = computeNext()
    lastResult = string.format('КД сервера: ещё %d мин', minutes)
    status = string.format('КД сервера: %d мин', minutes)
    saveCfg()
    logLine(string.format('КД (%s): ещё %d мин, следующий запуск в %s',
        tostring(source or ''), minutes, os.date('%H:%M:%S', nextUse)))
end

local function markRetry(seconds, message)
    local t = os.time() + math.max(1, math.floor(tonumber(seconds) or 60))
    if t > (notBefore or 0) then notBefore = t end
    nextUse = computeNext()
    if message then status = message end
    saveCfg()
    logLine('Повтор через ' .. tostring(seconds) .. ' сек, в ' .. os.date('%H:%M:%S', nextUse))
end

local function sendCEF(text)
    local bs = raknetNewBitStream()
    raknetBitStreamWriteInt8(bs, 220)
    raknetBitStreamWriteInt8(bs, 18)
    raknetBitStreamWriteInt16(bs, #text)
    raknetBitStreamWriteString(bs, text)
    raknetBitStreamWriteInt32(bs, 0)
    raknetSendBitStream(bs)
    raknetDeleteBitStream(bs)
end

local function emulNum(bytes)
    local bs = raknetNewBitStream()
    for _, b in ipairs(bytes) do
        raknetBitStreamWriteInt8(bs, b)
    end
    raknetSendBitStream(bs)
    raknetDeleteBitStream(bs)
end

local function sendMobile(iface, id, subid, json)
    json = json or ''
    local bs = raknetNewBitStream()
    raknetBitStreamWriteInt8(bs, 220)
    raknetBitStreamWriteInt8(bs, 63)
    raknetBitStreamWriteInt8(bs, iface)
    raknetBitStreamWriteInt32(bs, id)
    raknetBitStreamWriteInt32(bs, subid)
    raknetBitStreamWriteInt16(bs, #json)
    raknetBitStreamWriteString(bs, json)
    if type(raknetSendBitStreamEx) == 'function' then
        pcall(raknetSendBitStreamEx, bs, 1, 7, 1)
    else
        raknetSendBitStream(bs)
    end
    raknetDeleteBitStream(bs)
    logLine(string.format('SEND mobile iface=%d id=%d sub=%d json=%s',
        iface, id, subid, tostring(json):sub(1, 120)))
end

local function hasBit(bits, bit)
    bits = tonumber(bits) or 0
    bit = tonumber(bit) or 0
    if bit <= 0 then return false end
    return math.floor(bits / bit) % 2 == 1
end

local function decodeBody(body)
    local ok, v = pcall(decodeJson, body)
    if not ok then return nil end
    for _ = 1, 3 do
        if type(v) == 'string' then
            local ok2, v2 = pcall(decodeJson, v)
            if not ok2 then break end
            v = v2
        elseif type(v) == 'table' and v.action == nil and type(v[1]) == 'table' then
            v = v[1]
        else
            break
        end
    end
    if type(v) ~= 'table' then return nil end
    return v
end

local function getBlock(t)
    local b = inv.blocks[t]
    if not b then
        b = { slots = {}, got = {}, at = 0 }
        inv.blocks[t] = b
    end
    return b
end

local function applyRows(b, rows)
    if type(rows) ~= 'table' then return end
    for _, row in pairs(rows) do
        if type(row) == 'table' then
            local slot = tonumber(row.slot)
            if slot then
                local item = tonumber(row.item)
                if item and item > 0 then
                    b.slots[slot] = item
                else
                    b.slots[slot] = nil
                end
            end
        end
    end
end

local function checkAmmoChange(t, action, rows)
    if t ~= 1 or action ~= 2 then return end
    if useActionAt <= 0 or os.clock() < useActionAt then return end
    if useDetected then return end
    if type(rows) ~= 'table' then return end
    for _, row in pairs(rows) do
        if type(row) == 'table' and tonumber(row.item) == AMMO_ID then
            useDetected = 'ammo'
            awaitingResult = false
            markSuccess('ammo')
            logLine('Изменение запаса обрезов (5829), использование подтверждено')
            break
        end
    end
end

local function applyBlockEvent(t, action, rows)
    if not t then return end
    local b = getBlock(t)
    local now = os.clock()

    if action == 0 then
        local newList = false
        if not next(b.got) then
            newList = true
        else
            for _, row in pairs(rows or {}) do
                local slot = type(row) == 'table' and tonumber(row.slot)
                if slot and b.got[slot] then
                    newList = true
                    break
                end
            end
        end
        if newList then
            b.slots = {}
            b.got = {}
        end
        applyRows(b, rows)
        if type(rows) == 'table' then
            for _, row in pairs(rows) do
                local slot = type(row) == 'table' and tonumber(row.slot)
                if slot then b.got[slot] = true end
            end
        end
    elseif action == 2 then
        applyRows(b, rows)
        if type(rows) == 'table' then
            for _, row in pairs(rows) do
                local slot = type(row) == 'table' and tonumber(row.slot)
                if slot then b.got[slot] = true end
            end
        end
    end

    b.at = now
    checkAmmoChange(t, action, rows)
end

local function findSlot(t, itemId)
    local b = inv.blocks[t]
    if not b then return nil end
    local fallback
    for slot, item in pairs(b.slots) do
        if tonumber(item) == itemId then
            if t == 2 and accPage then
                local from = (accPage - 1) * 9
                if slot >= from and slot < from + 9 then
                    return slot
                end
            end
            fallback = fallback or slot
        end
    end
    return fallback
end

local function handlePcInventoryJson(body)
    local v = decodeBody(body)
    if not v then return end

    local events = {}
    if v.action ~= nil then
        events[1] = v
    else
        for _, e in ipairs(v) do
            if type(e) == 'table' then events[#events + 1] = e end
        end
    end

    for _, e in ipairs(events) do
        local action = tonumber(e.action)
        local d = e.data
        if action and type(d) == 'table' then
            if type(d.accsPages) == 'table' then
                accPageTotal = tonumber(d.accsPages.total) or accPageTotal
                accPage = tonumber(d.accsPages.page) or accPage
            end
            local t = tonumber(d.type)
            if (action == 0 or action == 2) and t and type(d.items) == 'table' then
                applyBlockEvent(t, action, d.items)
                sawInventoryData = true
                if busy then
                    logLine(string.format('PC data type=%d action=%d items=%d', t, action, #d.items))
                end
            end
        end
    end
end

local function handlePcText(text)
    if text:find('event.setActiveView', 1, true) then
        if text:find('"Inventory"', 1, true) then
            sawInventoryMain = true
        end
    end
    if text:find('playerInventory', 1, true) then
        for body in text:gmatch("playerInventory['\"]%s*,%s*`(.-)`") do
            local ok, err = pcall(handlePcInventoryJson, body)
            if not ok then
                lastError = tostring(err)
                logLine('Ошибка разбора playerInventory: ' .. tostring(err))
            end
        end
    end
end

local function detectTextPhrases(text, source)
    if type(text) ~= 'string' then return false end
    local found = false
    local success = text:find(SUCCESS_PHRASE, 1, true) or text:find(SUCCESS_U8, 1, true)
    if success then
        found = true
        logLine('В ' .. tostring(source) .. ' найден текст успешного использования')
        if useAck == nil then useAck = 'success' end
        useAckText = 'текст сервера'
        awaitingResult = false
        markSuccess(source)
    end
    local pos = text:find(COOLDOWN_PHRASE, 1, true)
    if not pos then pos = text:find(COOLDOWN_U8, 1, true) end
    if pos then
        found = true
        local tail = text:sub(pos, pos + 200)
        local mins = tail:match('(%d+)')
        if mins then
            logLine('В ' .. tostring(source) .. ' найден КД: ' .. mins .. ' мин')
            if useAck == nil then useAck = 'cooldown' end
            useAckText = 'КД ещё ' .. mins .. ' мин'
            awaitingResult = false
            markCooldown(mins, source)
        end
    end
    return found
end

local function findPhraseString(t, depth)
    if type(t) ~= 'table' or depth > 6 then return nil end
    for _, v in pairs(t) do
        if type(v) == 'string' then
            if v:find(SUCCESS_PHRASE, 1, true) or v:find(SUCCESS_U8, 1, true)
                or v:find(COOLDOWN_PHRASE, 1, true) or v:find(COOLDOWN_U8, 1, true) then
                return v
            end
        elseif type(v) == 'table' then
            local s = findPhraseString(v, depth + 1)
            if s then return s end
        end
    end
    return nil
end

local function handleMobilePacket(iface, subid, json)
    json = json or ''
    if busy then
        local hint = ''
        if json:find('"text"', 1, true) then hint = hint .. ' text' end
        if json:find('"message"', 1, true) then hint = hint .. ' message' end
        if json:find('"title"', 1, true) then hint = hint .. ' title' end
        logLine(string.format('RECV mobile iface=%d sub=%d len=%d%s', iface, subid, #json, hint))
    end

    if busy or awaitingResult then
        local found = detectTextPhrases(json, 'пакет 220')
        if not found and #json > 0 and #json < 4000 then
            local v = decodeBody(json)
            if type(v) == 'table' then
                local s = findPhraseString(v, 1)
                if s then detectTextPhrases(s, 'пакет 220 (json)') end
            end
        end
    end

    if iface ~= 52 then return end

    if subid == 1 then
        sawInventoryMain = true
        local v = decodeBody(json)
        if type(v) == 'table' then
            if type(v.accsPages) == 'table' then
                accPageTotal = tonumber(v.accsPages.total) or accPageTotal
                accPage = tonumber(v.accsPages.page) or accPage
            end
        end
        logLine('Инвентарь показан (52/1), образ ' .. tostring(accPage) .. ' из ' .. tostring(accPageTotal))
    elseif subid == 5 then
        inventoryClosedAt = os.clock()
        logLine('Инвентарь закрыт (52/5)')
    elseif subid == 0 or subid == 2 then
        sawInventoryData = true
        local v = decodeBody(json)
        if type(v) == 'table' then
            if type(v.accsPages) == 'table' then
                accPageTotal = tonumber(v.accsPages.total) or accPageTotal
                accPage = tonumber(v.accsPages.page) or accPage
            end
            local t = tonumber(v.type)
            if t and type(v.items) == 'table' then
                applyBlockEvent(t, subid == 0 and 0 or 2, v.items)
                if busy then
                    local parts = {}
                    for _, row in pairs(v.items) do
                        if type(row) == 'table' and tonumber(row.item) then
                            parts[#parts + 1] = string.format('%s:%d', tostring(row.slot), tonumber(row.item))
                        end
                    end
                    logLine(string.format('DATA 52/%d type=%d items=%s',
                        subid, t, table.concat(parts, ' '):sub(1, 140)))
                end
            end
        end
    elseif subid == 3 then
        local v = decodeBody(json)
        if type(v) == 'table' and v.bits ~= nil then
            local t = tonumber(v.type)
            local s = tonumber(v.slot)
            local bits = tonumber(v.bits)
            lastMenu = { type = t, slot = s, bits = bits, at = os.clock() }
            logLine(string.format('MENU type=%s slot=%s bits=%s',
                tostring(t), tostring(s), tostring(bits)))
            if menuWait and menuWait.type == t and menuWait.slot == s
                and os.clock() - menuWait.at < 2.0 then
                menuWait.bits = bits
            end
        end
    end
end

local function handlePacket220(bs)
    local ok, marker = pcall(function()
        raknetBitStreamResetReadPointer(bs)
        raknetBitStreamIgnoreBits(bs, 8)
        return tonumber(raknetBitStreamReadInt8(bs))
    end)
    if not ok or not marker then return end

    if marker == 84 then
        if not mobileMode then
            mobileMode = true
            logLine('Определён мобильный протокол (marker 84)')
        end
        local ok2, iface, subid, json = pcall(function()
            local iface = tonumber(raknetBitStreamReadInt8(bs))
            local subid = tonumber(raknetBitStreamReadInt8(bs))
            local len = tonumber(raknetBitStreamReadInt16(bs)) or 0
            local enc = tonumber(raknetBitStreamReadInt8(bs)) or 0
            if len < 0 then len = len + 65536 end
            if enc < 0 then enc = enc + 256 end
            if len <= 0 then return iface, subid, '' end
            local text
            if enc ~= 0 then
                text = raknetBitStreamDecodeString(bs, len + enc)
            else
                text = raknetBitStreamReadString(bs, len)
            end
            return iface, subid, text or ''
        end)
        if ok2 then
            handleMobilePacket(iface, subid, json)
        end
    elseif marker == 17 then
        if mobileMode then
            mobileMode = false
            logLine('Определён ПК-протокол (marker 17)')
        end
        local ok2, text = pcall(function()
            raknetBitStreamIgnoreBits(bs, 32)
            local len = tonumber(raknetBitStreamReadInt16(bs)) or 0
            local enc = tonumber(raknetBitStreamReadInt8(bs)) or 0
            if len < 0 then len = len + 65536 end
            if enc < 0 then enc = enc + 256 end
            if len <= 0 then return '' end
            if enc ~= 0 then
                return raknetBitStreamDecodeString(bs, len + enc)
            end
            return raknetBitStreamReadString(bs, len)
        end)
        if ok2 and type(text) == 'string' then
            handlePcText(text)
            if busy or awaitingResult then detectTextPhrases(text, 'PC CEF') end
        end
    end
    pcall(raknetBitStreamResetReadPointer, bs)
end

addEventHandler('onReceivePacket', function(id, bs)
    if id ~= 220 then return end
    pcall(handlePacket220, bs)
    pcall(raknetBitStreamResetReadPointer, bs)
end)

local prevOnServerMessage = sampev.onServerMessage

function sampev.onServerMessage(color, text)
    if type(text) ~= 'string' then
        if prevOnServerMessage then return prevOnServerMessage(color, text) end
        return
    end
    local plain = plainText(text)

    if plain:find('обрез', 1, true) or plain:find('аксессуар', 1, true)
        or plain:find('использовали', 1, true) or plain:find('минут', 1, true)
        or plain:find('Ошибка', 1, true) then
        logLine('CHAT: ' .. plain)
    end

    if plain:find(SUCCESS_PHRASE, 1, true) then
        if useAck == nil then useAck = 'success' end
        useAckText = 'чат сервера'
        awaitingResult = false
        markSuccess('чат')
    end

    local minutes = plain:match('Для использования этого аксессуара должно пройти ещё%s*(%d+)%s*мин')
    if minutes then
        if useAck == nil then useAck = 'cooldown' end
        useAckText = 'КД ещё ' .. minutes .. ' мин'
        awaitingResult = false
        markCooldown(minutes, 'чат')
    end

    if plain:find(FAST_PHRASE, 1, true) then
        markRetry(15, 'Защита от быстрого открытия инвентаря')
        if useAck == nil then useAck = 'error' end
        useAckText = plain
        awaitingResult = false
    end

    if plain:find(ZONE_PHRASE, 1, true) then
        markRetry(600, 'Запрет в зоне мероприятия')
        if useAck == nil then useAck = 'error' end
        useAckText = plain
        awaitingResult = false
    end

    if awaitingResult and plain:find('Ошибка', 1, true) then
        useAck = 'error'
        useAckText = plain
        awaitingResult = false
        status = 'Ошибка сервера'
        lastError = plain
    end

    if prevOnServerMessage then
        return prevOnServerMessage(color, text)
    end
end

local function waitFor(cond, timeout)
    local deadline = os.clock() + timeout
    while os.clock() < deadline do
        if cond() then return true end
        wait(30)
    end
    return cond()
end

local function alive()
    return sampIsLocalPlayerSpawned()
end

local function sendCloseNow(success)
    if mobileMode then
        logLine('Закрываю инвентарь: host_ui_close(52)')
        if type(host_ui_close) == 'function' then
            local ok, err = pcall(host_ui_close, 52)
            logLine('host_ui_close(52): ' .. tostring(ok) .. (err and (' ' .. tostring(err)) or ''))
        else
            logLine('host_ui_close недоступна')
        end
    else
        logLine('Закрываю инвентарь (PC)')
        sendCEF('inventoryClose')
    end
end

local function closeInventory(success)
    wait(600)
    sendCloseNow(success == true)
    wait(300)
end

local function performAction(slot, itemType, actionBit)
    awaitingResult = true
    useAck = nil
    useAckText = ''

    if mobileMode then
        local mw = { slot = slot, type = itemType, at = os.clock(), bits = nil }
        menuWait = mw
        logLine(string.format('Меню предмета: type=%d slot=%d', itemType, slot))
        sendMobile(52, -1, 2, string.format('{"slot":%d,"type":%d}', slot, itemType))

        local got = waitFor(function()
            return mw.bits ~= nil or useAck == 'error'
        end, 1.5)
        menuWait = nil

        if useAck == 'error' then
            logLine('Ошибка до меню: ' .. tostring(useAckText))
            return false
        end
        if got and mw.bits then
            logLine(string.format('Меню получено: bits=%s, нужно действие %d', tostring(mw.bits), actionBit))
            if not hasBit(mw.bits, actionBit) then
                logLine('Действие ' .. tostring(actionBit) .. ' недоступно')
                useAck = 'error'
                useAckText = 'действие ' .. tostring(actionBit) .. ' недоступно, bits=' .. tostring(mw.bits)
                return false
            end
            wait(150)
        else
            logLine('Ответ меню не пришёл за 1.5 сек, отправляю действие')
            wait(150)
        end

        logLine(string.format('Действие: type=%d slot=%d action=%d', itemType, slot, actionBit))
        sendMobile(52, -1, 3, string.format('{"action":%d,"id":0,"slot":%d,"type":%d}',
            actionBit, slot, itemType))
        if actionBit == 1 then
            useActionAt = os.clock()
            useDetected = nil
        end
        return true
    end

    logLine(string.format('Действие PC: type=%d slot=%d action=%d', itemType, slot, actionBit))
    sendCEF(string.format('clickOnButton|{"type":%d,"slot":%d,"action":%d}', itemType, slot, actionBit))
    if actionBit == 1 then
        useActionAt = os.clock()
        useDetected = nil
    end
    return true
end

local function reportResult(fromInventory)
    if useAck == 'success' or useDetected then
        status = fromInventory and 'Обрез надет и использован' or 'Обрез использован'
        lastResult = 'Использовано в ' .. os.date('%H:%M:%S')
        local text = fromInventory
            and 'Обрез был в инвентаре, надел и использовал.'
            or 'Обрез использован.'
        chat(text .. ' Следующий раз в ' .. os.date('%H:%M:%S', nextUse) .. '.', 0xFF00FF00)
    elseif useAck == 'cooldown' then
        status = 'КД сервера'
        lastError = ''
        chat('Сервер: ' .. useAckText, 0xFFFFcc00)
    elseif useAck == 'error' then
        status = 'Ошибка использования'
        lastError = useAckText
        if notBefore <= os.time() then markRetry(300, status) end
        chat('Не удалось использовать: ' .. useAckText, 0xFFFF5555)
    else
        status = 'Нет ответа сервера'
        lastError = 'Сервер не подтвердил использование'
        markRetry(300, status)
        chat('Сервер не подтвердил использование, повтор через 5 минут.', 0xFFFF5555)
    end
    logLine(string.format('ИТОГ: ack=%s detected=%s status=%s',
        tostring(useAck), tostring(useDetected), status))
end

local function attemptBody()
    status = 'Открываю инвентарь...'
    lastError = ''
    awaitingResult = false
    useAck = nil
    useAckText = ''
    useDetected = nil
    useActionAt = 0
    menuWait = nil
    lastMenu = nil
    sawInventoryMain = false
    sawInventoryData = false
    inventoryClosedAt = 0

    logLine('=== Попытка: мобильный=' .. tostring(mobileMode) .. ' ===')

    local hadItemData = findSlot(2, ITEM_ID) or findSlot(1, ITEM_ID)
    if not hadItemData and not allowKnownSlot then
        logLine('Обрез ID 5822 не найден в данных до открытия. Инвентарь не открываю.')
        status = 'Обрез не найден в данных'
        lastError = 'Нужен полный список инвентаря. Перезайди на сервер после загрузки скрипта.'
        chat('Обрез не найден в списке инвентаря. Перезайди на сервер, чтобы скрипт получил список.', 0xFFFF5555)
        markRetry(60, status)
        return
    end

    if mobileMode then
        logLine('Открываю инвентарь: 52/-1/0')
        sendMobile(52, -1, 0, '""')
        local opened = waitFor(function()
            return sawInventoryMain or sawInventoryData
        end, 2.5)
        if not opened then
            logLine('Мобильный запрос не ответил, отправляю /invent')
            sampSendChat('/invent')
            opened = waitFor(function()
                return sawInventoryMain or sawInventoryData
            end, 3.0)
        end
        if opened then logLine('Инвентарь открыт') end
    else
        emulNum({ 220, 0, 27, 64 })
        wait(120)
        sampSendChat('/invent')
        local opened = waitFor(function()
            return sawInventoryMain or sawInventoryData
        end, 3.0)
        if opened then logLine('Инвентарь открыт (PC)') end
    end

    if not alive() then
        logLine('Персонаж вышел, попытка прекращена')
        return
    end

    if not (sawInventoryMain or sawInventoryData) then
        logLine('Инвентарь не открылся: нет ответа')
        closeInventory(false)
        status = 'Инвентарь не открылся'
        markRetry(60, status)
        return
    end

    if not mobileMode then
        sendCEF('requestShowingInventory|27')
        waitFor(function() return sawInventoryData end, 2.0)
        wait(200)
    else
        wait(400)
    end

    local slot2 = findSlot(2, ITEM_ID)
    local slot1 = findSlot(1, ITEM_ID)
    local useSlot, useType, fromInventory

    if slot2 then
        useSlot, useType = slot2, 2
        logLine(string.format('Обрез найден в аксессуарах: slot=%d (слот %d)', slot2, slot2 + 1))
    elseif slot1 then
        useSlot, useType = slot1, 1
        logLine('Обрез найден в инвентаре: slot=' .. tostring(slot1))
    elseif allowKnownSlot then
        useSlot, useType = slotIndex, 2
        logLine('Данных нет, включён резервный слот ' .. tostring(slotIndex) .. ' (type 2)')
    else
        logLine('Обрез ID 5822 не найден в данных (type 2/1). Слот не нажимаю.')
        closeInventory(false)
        status = 'Обрез не найден в данных'
        lastError = 'Нужен полный список инвентаря. Перезайди на сервер после загрузки скрипта.'
        chat('Обрез не найден в списке инвентаря. Перезайди на сервер, чтобы скрипт получил список.', 0xFFFF5555)
        markRetry(60, status)
        return
    end

    if useType == 1 then
        if not autoEquip then
            closeInventory(false)
            status = 'Обрез в инвентаре, надевание выключено'
            chat('Обрез найден в инвентаре, но он не надет. Включи надевание в окне.', 0xFFFFcc00)
            markRetry(interval, status)
            return
        end

        logLine('Надеваю обрез из инвентаря')
        local ok = performAction(useSlot, 1, 2)
        if not ok then
            closeInventory(false)
            status = 'Не удалось надеть'
            lastError = useAckText
            if notBefore <= os.time() then markRetry(300, status) end
            chat('Не удалось надеть обрез: ' .. tostring(useAckText), 0xFFFF5555)
            return
        end

        waitFor(function()
            local s = findSlot(2, ITEM_ID)
            if s then
                useSlot, useType = s, 2
                return true
            end
            return useAck == 'error'
        end, 2.0)

        if useAck == 'error' then
            closeInventory(false)
            status = 'Ошибка при надевании'
            lastError = useAckText
            if notBefore <= os.time() then markRetry(300, status) end
            chat('Ошибка при надевании: ' .. tostring(useAckText), 0xFFFF5555)
            return
        end

        if not findSlot(2, ITEM_ID) then
            if allowKnownSlot then
                useSlot, useType = slotIndex, 2
                logLine('После надевания данных нет, резервный слот ' .. tostring(slotIndex))
            else
                closeInventory(false)
                status = 'После надевания не вижу обрез'
                lastError = 'Нет данных о новом слоте. Перезайди на сервер после загрузки скрипта.'
                markRetry(300, status)
                chat('Не вижу, куда надеть обрез. Перезайди на сервер, чтобы скрипт получил список.', 0xFFFF5555)
                return
            end
        end
        fromInventory = true
        wait(200)
    end

    logLine(string.format('Использую обрез: type=%d slot=%d', useType, useSlot))
    local ok = performAction(useSlot, useType, 1)
    if not ok then
        closeInventory(false)
        status = 'Меню предмета не открылось'
        lastError = useAckText
        markRetry(300, status)
        chat('Не удалось нажать «Использовать»: ' .. tostring(useAckText), 0xFFFF5555)
        return
    end

    waitFor(function()
        return useAck ~= nil or useDetected ~= nil
    end, 4.0)

    local success = (useAck == 'success') or (useDetected ~= nil)
    closeInventory(success)
    reportResult(fromInventory)
end

local function startAttempt()
    if busy then return false end
    busy = true
    busySince = os.time()
    attemptCounter = attemptCounter + 1
    status = 'Запуск...'

    lua_thread.create(function()
        attemptBody()
        awaitingResult = false
        busy = false
    end)
    return true
end

local function canStartNow()
    if not alive() then return false end

    if type(sampIsChatInputActive) == 'function' then
        local ok, active = pcall(sampIsChatInputActive)
        if ok and active then return false end
    end

    if type(sampIsDialogActive) == 'function' then
        local ok, active = pcall(sampIsDialogActive)
        if ok and active then return false end
    end

    if type(isPauseMenuActive) == 'function' then
        local ok, active = pcall(isPauseMenuActive)
        if ok and active then return false end
    end

    return true
end

local uiEnabled = imgui.new.bool(enabled)
local uiAutoEquip = imgui.new.bool(autoEquip)
local uiAllowKnownSlot = imgui.new.bool(allowKnownSlot)
local uiInterval = imgui.new.int(math.floor(interval / 60 + 0.5))
local uiSlot = imgui.new.int(slotIndex + 1)
local windowOpen = imgui.new.bool(showWindow)

imgui.OnInitialize(function()
    local imio = imgui.GetIO()
    imio.IniFilename = nil
    local ranges = imio.Fonts:GetGlyphRangesCyrillic()
    local paths = {
        'C:/Windows/Fonts/segoeui.ttf',
        'C:/Windows/Fonts/arial.ttf',
        'C:/Windows/Fonts/tahoma.ttf'
    }
    for _, path in ipairs(paths) do
        local f = io.open(path, 'r')
        if f then
            f:close()
            local ok, font = pcall(imio.Fonts.AddFontFromFileTTF, imio.Fonts, path, 17.0, nil, ranges)
            if ok and font then
                imio.FontDefault = font
                break
            end
        end
    end
end)

local frame = imgui.OnFrame(
    function() return showWindow end,
    function()
        uiEnabled[0] = enabled
        uiAutoEquip[0] = autoEquip
        uiAllowKnownSlot[0] = allowKnownSlot
        uiInterval[0] = math.floor(interval / 60 + 0.5)
        uiSlot[0] = slotIndex + 1
        windowOpen[0] = true

        local resX, resY = getScreenResolution()
        imgui.SetNextWindowPos(imgui.ImVec2(resX / 2, resY / 2), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
        if imgui.Begin('AutoSawnoffHourly', windowOpen,
            imgui.WindowFlags.AlwaysAutoResize + imgui.WindowFlags.NoResize + imgui.WindowFlags.NoCollapse) then

            local changed = false

            if imgui.Checkbox(u8'Включено', uiEnabled) then
                enabled = uiEnabled[0]
                changed = true
                if enabled and nextUse <= os.time() then nextUse = os.time() + 2 end
            end

            if imgui.Checkbox(u8'Надевать обрез, если он лежит в инвентаре', uiAutoEquip) then
                autoEquip = uiAutoEquip[0]
                changed = true
            end

            if imgui.Checkbox(u8'Резервный слот, если данных нет (риск)', uiAllowKnownSlot) then
                allowKnownSlot = uiAllowKnownSlot[0]
                changed = true
            end

            if imgui.SliderInt(u8'Интервал, мин', uiInterval, 1, 1440) then
                local newInterval = math.floor(uiInterval[0]) * 60
                if newInterval < MIN_INTERVAL then newInterval = MIN_INTERVAL end
                if newInterval > MAX_INTERVAL then newInterval = MAX_INTERVAL end
                if newInterval ~= interval then
                    interval = newInterval
                    changed = true
                    nextUse = computeNext()
                end
            end

            if imgui.SliderInt(u8'Слот обреза (1-27)', uiSlot, 1, 27) then
                local newSlot = math.max(0, math.min(26, math.floor(uiSlot[0]) - 1))
                if newSlot ~= slotIndex then
                    slotIndex = newSlot
                    changed = true
                end
            end

            if imgui.Button(u8'Использовать сейчас') then
                if not busy and not cooldownBlocked() then wantNow = true end
            end
            imgui.SameLine()
            if imgui.Button(u8'Скрыть') then
                showWindow = false
                changed = true
            end

            imgui.Separator()

            local nextText = nextUse > 0 and os.date('%H:%M:%S', nextUse) or '-'
            local left = math.max(0, (nextUse or 0) - os.time())
            local cd = string.format('%02d:%02d:%02d',
                math.floor(left / 3600),
                math.floor((left % 3600) / 60),
                left % 60)
            imgui.Text(u8('Следующее: ' .. nextText .. '  (через ' .. cd .. ')'))

            local lastText = lastUse > 0 and os.date('%H:%M:%S', lastUse) or 'нет'
            imgui.Text(u8('Последнее использование: ' .. lastText))
            imgui.Text(u8('Платформа: ' .. (mobileMode and 'mobile' or 'PC')
                .. ' | слот ' .. tostring(slotIndex + 1)))
            imgui.TextWrapped(u8('Разработчик: Sonya-angel | https://github.com/Sonya-angel'))

            if busy then
                imgui.TextColored(COL_WARN, u8('Статус: ' .. status))
            elseif not enabled then
                imgui.TextColored(COL_ERR, u8('Статус: ' .. status))
            else
                imgui.TextColored(COL_OK, u8('Статус: ' .. status))
            end

            if lastError ~= '' then
                imgui.TextWrapped(u8('Последняя ошибка: ' .. lastError))
            end

            imgui.Separator()
            imgui.TextWrapped(u8('Лог: ' .. LOG_PATH))
            imgui.BeginChild('sah_log', imgui.ImVec2(0, 170), true)
            local from = math.max(1, #LOG_RING - 11)
            for i = from, #LOG_RING do
                imgui.TextWrapped(u8(LOG_RING[i]))
            end
            imgui.EndChild()

            imgui.Text(u8'Команды: /sahour /sahnow /sahwin /sahstatus /sahset /sahslot /sahlog')

            if changed then saveCfg() end
        end
        imgui.End()

        if not windowOpen[0] then
            showWindow = false
            saveCfg()
        end
    end
)

function main()
    while not isSampAvailable() do wait(100) end

    logLine('Загрузка 3.0. mobileMode=' .. tostring(mobileMode)
        .. ' MONET_VERSION=' .. tostring(MONET_VERSION)
        .. ' slot=' .. tostring(slotIndex)
        .. ' allowKnownSlot=' .. tostring(allowKnownSlot))

    sampRegisterChatCommand('sahour', function()
        enabled = not enabled
        if enabled then
            if nextUse <= os.time() then nextUse = os.time() + 2 end
            chat('Включено.', 0xFF00FF00)
        else
            chat('Выключено.', 0xFFFF5555)
        end
        saveCfg()
    end)

    sampRegisterChatCommand('sahnow', function()
        if busy then
            chat('Уже выполняется.', 0xFFFFcc00)
            return
        end
        if not alive() then
            chat('Персонаж не в игре.', 0xFFFF5555)
            return
        end
        if cooldownBlocked() then return end
        wantNow = true
        chat('Запускаю сейчас.', 0xFFe69f35)
    end)

    sampRegisterChatCommand('sahwin', function()
        showWindow = not showWindow
        saveCfg()
    end)

    sampRegisterChatCommand('sahstatus', function()
        local s = string.format('Вкл: %s | Интервал: %d мин | Слот: %d | Следующее: %s | Статус: %s',
            enabled and 'да' or 'нет',
            math.floor(interval / 60 + 0.5),
            slotIndex + 1,
            nextUse > 0 and os.date('%H:%M:%S', nextUse) or '-',
            status)
        chat(s, 0xFFe69f35)
    end)

    sampRegisterChatCommand('sahset', function(arg)
        local minutes = tonumber(((arg or ''):gsub(',', '.')))
        if not minutes or minutes < 1 or minutes > 1440 then
            chat('Использование: /sahset <минуты>, от 1 до 1440.', 0xFFFF5555)
            return
        end
        interval = math.floor(minutes * 60)
        if interval < MIN_INTERVAL then interval = MIN_INTERVAL end
        if interval > MAX_INTERVAL then interval = MAX_INTERVAL end
        saveCfg()
        nextUse = computeNext()
        chat(string.format('Интервал: %d мин.', math.floor(interval / 60 + 0.5)), 0xFF00FF00)
    end)

    sampRegisterChatCommand('sahslot', function(arg)
        local n = tonumber((arg or ''):match('%d+'))
        if not n or n < 1 or n > 27 then
            chat('Использование: /sahslot <1-27>. Четвертый слот = /sahslot 4.', 0xFFFF5555)
            return
        end
        slotIndex = n - 1
        saveCfg()
        chat(string.format('Слот обреза: %d (в данных slot=%d).', n, slotIndex), 0xFF00FF00)
    end)

    sampRegisterChatCommand('sahlog', function()
        chat('Лог: ' .. LOG_PATH, 0xFFe69f35)
        local from = math.max(1, #LOG_RING - 5)
        for i = from, #LOG_RING do
            chat(LOG_RING[i], 0xFFe69f35)
        end
    end)

    chat('Загружен. /sahwin - окно, /sahlog - лог, /sahstatus - статус.', 0xFFe69f35)

    local prevSpawned = false
    local dataHintShown = false
    local dataHintAt = os.time() + 8
    while true do
        wait(200)
        if busy and os.time() - busySince > 35 then
            busy = false
            awaitingResult = false
            status = 'Попытка прервана'
            logLine('Сторожевой таймер: попытка прервана')
            pcall(sendCloseNow, false)
            markRetry(60, status)
        end

        local spawned = alive()
        if spawned then
            if not dataHintShown and os.time() >= dataHintAt then
                local b1 = inv.blocks[1]
                local b2 = inv.blocks[2]
                local hasAny = (b1 and next(b1.slots)) or (b2 and next(b2.slots))
                if not hasAny then
                    dataHintShown = true
                    logLine('Список инвентаря не получен. Нужен перезаход на сервер.')
                    chat('Списка инвентаря нет. Перезайди на сервер, чтобы скрипт увидел обрез.', 0xFFFFcc00)
                end
            end

            if not prevSpawned then
                prevSpawned = true
                if nextUse <= os.time() then
                    nextUse = os.time() + 5
                end
            end

            if wantNow and not busy then
                if cooldownBlocked() then
                    wantNow = false
                elseif canStartNow() then
                    wantNow = false
                    startAttempt()
                end
            end

            if enabled and not busy and os.time() >= nextUse and canStartNow() then
                if cooldownLeft() > 0 then
                    nextUse = lastUse + SERVER_COOLDOWN + USE_BUFFER
                else
                    startAttempt()
                end
            end
        else
            prevSpawned = false
        end
    end
end
