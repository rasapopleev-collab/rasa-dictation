-- История диктовок по горячей клавише. Дополнение к dictation_rcmd.lua.
-- Кит диктовки RASA (ноутбук, правый ⌥), 15.08.2026.
--
-- Зачем: буфер обмена хранит ОДНУ последнюю диктовку. Надиктовал следом ещё —
-- предыдущая из буфера ушла навсегда, хотя на диске лежит вся история
-- (~/RASA/dictation/sessions/*.txt, их сотни). Этот модуль даёт её достать.
--
-- Вызов:
--   • тап правого Option (⌥) — симметрия с диктовкой на правом ⌘;
--   • ⌃⌥⌘H — дублёр для внешних кнопок (Logi Options+, Stream Deck): туда
--     правый ⌥ не назначить, драйверы не различают сторону модификатора.
--     Парная комбинация диктовки — ⌃⌥⌘D в dictation_rcmd.lua;
--   • из терминала: hs -c "dictHistory.show()" / "dictHistory.last(2)".
--
-- Окно: список последних диктовок, свежие сверху. Ввод в строке поиска ищет
-- по ПОЛНОМУ тексту всех сессий (не только по видимому куску) — можно набрать
-- «блюр» и найти надиктовку недельной давности. Enter → текст в буфер обмена
-- и печатается в то окно, откуда позвали (если туда печатать безопасно).

local M = {}

local SESS      = os.getenv("HOME") .. "/RASA/dictation/sessions"
local RALT_MASK = 0x40    -- NX_DEVICERALTKEYMASK — правый Option
local LALT_MASK = 0x20    -- NX_DEVICELALTKEYMASK — левый: правый+левый ⌥ = сочетание
local TAP_MAX   = 0.40    -- держал дольше — не тап, это модификатор в аккорде
local MAX_ITEMS = 300     -- сколько последних сессий держим в списке
local KC_H      = 4       -- keycode 'h': по имени клавиши биндить нельзя,
                          -- на русской раскладке Hammerspoon её не находит

M.tapRightAlt = true                                  -- тап правого ⌥ (буферная история Whisper)
M.hotkeyMods  = { "ctrl", "alt", "cmd" }              -- дублёр ⌃⌥⌘H (History)
M.hotkeyKey   = KC_H
M.autoType    = true      -- печатать выбранное в окно, а не только класть в буфер

--------------------------------------------------------------------------
-- вспомогательное
--------------------------------------------------------------------------

-- string.lower знает только латиницу. Диктовки русские — приводим к нижнему
-- регистру и кириллицу, иначе поиск «Блюр» не найдёт «блюр».
local function lowerRu(s)
    s = s:lower()
    local out, i, n = {}, 1, #s
    while i <= n do
        local b1 = s:byte(i)
        local b2 = (i < n) and s:byte(i + 1) or nil
        if b1 == 0xD0 and b2 then
            if b2 >= 0x90 and b2 <= 0x9F then          -- А-П → а-п
                out[#out + 1] = string.char(0xD0, b2 + 0x20); i = i + 2
            elseif b2 >= 0xA0 and b2 <= 0xAF then      -- Р-Я → р-я
                out[#out + 1] = string.char(0xD1, b2 - 0x20); i = i + 2
            elseif b2 == 0x81 then                     -- Ё → ё
                out[#out + 1] = string.char(0xD1, 0x91); i = i + 2
            else
                out[#out + 1] = string.char(b1); i = i + 1
            end
        else
            out[#out + 1] = string.char(b1); i = i + 1
        end
    end
    return table.concat(out)
end

-- Обрезка по символам, а не по байтам: иначе кириллица рвётся пополам
-- и в списке вылезают крякозябры.
local function cut(s, maxChars)
    s = s:gsub("%s+", " "):gsub("^%s+", "")
    local n = utf8.len(s)
    if not n then return s end
    if n <= maxChars then return s end
    return s:sub(1, utf8.offset(s, maxChars + 1) - 1) .. "…"
end

local MONTHS = { "янв", "фев", "мар", "апр", "мая", "июн",
                 "июл", "авг", "сен", "окт", "ноя", "дек" }

-- Из имени файла 2026-08-15_195303 — человеческое «сегодня 19:53 · 4 мин назад»
local function fmtWhen(stamp)
    local y, mo, d, h, mi, s = stamp:match("(%d+)-(%d+)-(%d+)_(%d%d)(%d%d)(%d%d)")
    if not y then return stamp, 0 end
    local t = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
                        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) })
    local now  = os.time()
    local diff = now - t
    local today     = os.date("%Y-%m-%d", now)
    local yesterday = os.date("%Y-%m-%d", now - 86400)
    local day = string.format("%s-%s-%s", y, mo, d)

    local when
    if day == today then          when = "сегодня " .. h .. ":" .. mi
    elseif day == yesterday then  when = "вчера "   .. h .. ":" .. mi
    else when = string.format("%d %s %s:%s", tonumber(d), MONTHS[tonumber(mo)] or mo, h, mi) end

    local ago
    if diff < 90 then           ago = "только что"
    elseif diff < 3600 then     ago = math.floor(diff / 60) .. " мин назад"
    elseif diff < 86400 then    ago = math.floor(diff / 3600) .. " ч назад"
    else                        ago = math.floor(diff / 86400) .. " дн назад" end

    return when .. " · " .. ago, t
end

--------------------------------------------------------------------------
-- индекс сессий
--------------------------------------------------------------------------

local index = {}       -- { {stamp=, path=, text=, when=} … } свежие первыми

local function loadIndex()
    local names = {}
    local ok, iter, dirObj = pcall(hs.fs.dir, SESS)
    if not ok then return {} end
    for f in iter, dirObj do
        if f:sub(-4) == ".txt" then names[#names + 1] = f end
    end
    table.sort(names, function(a, b) return a > b end)     -- стамп сортируется как строка

    local out = {}
    for i = 1, math.min(#names, MAX_ITEMS) do
        local path = SESS .. "/" .. names[i]
        local fh = io.open(path, "r")
        if fh then
            local text = fh:read("*a") or ""
            fh:close()
            text = text:gsub("^%s+", ""):gsub("%s+$", "")
            if text ~= "" then
                local stamp = names[i]:sub(1, -5)
                local when  = fmtWhen(stamp)
                out[#out + 1] = {
                    stamp = stamp, path = path, text = text, when = when,
                    hay = lowerRu(text),                    -- по чему ищем
                }
            end
        end
    end
    index = out
    return out
end

-- Кусок текста вокруг найденного слова — чтобы в списке было видно, за что зацепило
local function context(item, q)
    local at = item.hay:find(q, 1, true)
    if not at then return cut(item.text, 90) end
    local from = math.max(1, at - 40)
    -- не начинать с середины UTF-8 символа
    while from > 1 and item.text:byte(from) >= 0x80 and item.text:byte(from) < 0xC0 do
        from = from - 1
    end
    local frag = item.text:sub(from, from + 200)
    return (from > 1 and "…" or "") .. cut(frag, 90)
end

local function buildChoices(q)
    q = q and lowerRu(q:gsub("^%s+", ""):gsub("%s+$", "")) or ""
    local out = {}
    for i = 1, #index do
        local it = index[i]
        if q == "" or it.hay:find(q, 1, true) then
            out[#out + 1] = {
                text    = cut(it.text, 78),
                subText = it.when .. "  ·  " .. (utf8.len(it.text) or #it.text) .. " симв."
                          .. (q ~= "" and ("  ·  " .. context(it, q)) or ""),
                idx     = i,
            }
        end
    end
    if #out == 0 then
        out[1] = { text = "ничего не нашлось", subText = "поиск идёт по полному тексту "
                   .. #index .. " диктовок", idx = 0 }
    end
    return out
end

--------------------------------------------------------------------------
-- доставка выбранного
--------------------------------------------------------------------------

-- Печатаем Unicode-событиями кусками: ⌘V здесь не работает (русская раскладка),
-- а Electron теряет символы, если валить строку целиком. То же решение, что и
-- в dictation_rcmd.lua — см. комментарий там.
local CHUNK = 180

local function typeText(text)
    local pos = 1
    local function step()
        if pos > #text then return end
        local last = math.min(pos + CHUNK, #text)
        while last < #text and text:byte(last + 1) >= 0x80 and text:byte(last + 1) < 0xC0 do
            last = last + 1
        end
        hs.eventtap.keyStrokes(text:sub(pos, last))
        pos = last + 1
        hs.timer.doAfter(0.03, step)
    end
    step()
end

-- Белый список «куда безопасно печатать» берём у диктовки: там он уже выверен.
-- В Finder / DaVinci / Cubase буквы — это команды, туда только буфер обмена.
local function canType(bid)
    if not bid then return false end
    local ok, dict = pcall(require, "dictation_rcmd")
    if ok and dict and dict.typeInto then return dict.typeInto[bid] == true end
    return false
end

local function deliver(item, target)
    hs.pasteboard.setContents(item.text)
    local bid = target and target:bundleID()

    if M.autoType and canType(bid) then
        if target then target:activate() end
        hs.timer.doAfter(0.25, function()
            local front = hs.application.frontmostApplication()
            if front and front:bundleID() == bid then
                typeText(item.text)
                hs.alert.show("📋 " .. item.when, 1.2)
            else
                hs.alert.show("📋 " .. item.when .. " — в буфере, вставь ⌘V", 1.6)
            end
        end)
    else
        hs.alert.show("📋 " .. item.when .. " — в буфере, вставь ⌘V", 1.6)
    end
end

--------------------------------------------------------------------------
-- окно выбора
--------------------------------------------------------------------------

local chooser = nil

function M.show()
    local target = hs.application.frontmostApplication()   -- куда вернуть текст
    loadIndex()
    if #index == 0 then hs.alert.show("Диктовок пока нет", 1.5); return end

    if not chooser then
        chooser = hs.chooser.new(function(choice)
            if not choice or not choice.idx or choice.idx == 0 then return end
            local item = index[choice.idx]
            if item then deliver(item, M._target) end
        end)
        chooser:rows(10)
        chooser:width(48)
        chooser:searchSubText(false)     -- фильтруем сами, по полному тексту
        chooser:queryChangedCallback(function(q) chooser:choices(buildChoices(q)) end)
        chooser:placeholderText("поиск по всем диктовкам…")
    end

    M._target = target
    chooser:query("")
    chooser:choices(buildChoices(""))
    chooser:show()
    return "ok"
end

-- Достать N-ю с конца без окна: last() — последняя, last(2) — предыдущая.
function M.last(n)
    n = tonumber(n) or 1
    loadIndex()
    local item = index[n]
    if not item then return "нет такой (всего " .. #index .. ")" end
    hs.pasteboard.setContents(item.text)
    hs.alert.show("📋 " .. item.when, 1.4)
    return item.stamp .. "\n" .. item.text
end

-- Поиск без окна: hs -c 'dictHistory.find("блюр")' — что где лежит.
function M.find(q, limit)
    loadIndex()
    q = lowerRu(tostring(q or ""))
    if q == "" then return "нужно слово для поиска" end
    local out, shown = {}, 0
    for i = 1, #index do
        local it = index[i]
        if it.hay:find(q, 1, true) then
            shown = shown + 1
            out[#out + 1] = string.format("%d. %s  %s\n   %s", i, it.stamp, it.when, context(it, q))
            if shown >= (tonumber(limit) or 15) then break end
        end
    end
    if shown == 0 then return "не нашлось в " .. #index .. " диктовках" end
    return table.concat(out, "\n")
end

--------------------------------------------------------------------------
-- тап правого Option
--------------------------------------------------------------------------

local types  = hs.eventtap.event.types
local downAt = nil
local dirty  = false

-- Любая клавиша/мышь, пока правый ⌥ зажат → это сочетание (⌥+буква = символ),
-- а не тап. Иначе история лезла бы при каждом вводе спецсимвола.
-- Включается только пока правый ⌥ зажат (29.09.2026): постоянный тап гнал
-- через Hammerspoon весь ввод системы — см. dictation_rcmd.lua.
local dirtyTap = hs.eventtap.new({
    types.keyDown, types.leftMouseDown, types.rightMouseDown,
    types.otherMouseDown, types.scrollWheel,
}, function()
    if downAt then dirty = true end
    return false
end)

-- dirtyTap живёт не дольше TAP_MAX: дольше держал — уже не тап (ревизия
-- Codex 29.09.2026). Тап не повиснет на весь ввод даже без отпускания.
local dirtyTimer = nil
local function armDirty()
    dirtyTap:start()
    if not dirtyTap:isEnabled() then dirty = true end  -- не поднялся — не рискуем
    if dirtyTimer then dirtyTimer:stop() end
    dirtyTimer = hs.timer.doAfter(TAP_MAX, function()
        dirtyTimer = nil
        dirtyTap:stop()
        dirty = true                                     -- окно тапа вышло
    end)
end
local function disarmDirty()
    if dirtyTimer then dirtyTimer:stop(); dirtyTimer = nil end
    if not dirtyTap:isEnabled() then dirty = true end  -- отвалился — сочетание могли пропустить
    dirtyTap:stop()
end

local flagsTap = hs.eventtap.new({ types.flagsChanged }, function(e)
    if not M.tapRightAlt then
        -- режим выключили посреди зажатия — не оставлять висящий dirtyTap
        if downAt then downAt, dirty = nil, false; disarmDirty() end
        return false
    end
    local raw    = e:rawFlags()
    local ralt   = (raw & RALT_MASK) ~= 0
    local f      = e:getFlags()
    local others = f.cmd or f.ctrl or f.shift or f.fn or (raw & LALT_MASK) ~= 0

    if ralt and not downAt then
        downAt = hs.timer.secondsSinceEpoch()
        dirty  = others and true or false
        armDirty()
    elseif (not ralt) and downAt then
        disarmDirty()
        local held  = hs.timer.secondsSinceEpoch() - downAt
        local clean = not dirty
        downAt = nil
        if clean and held <= TAP_MAX then
            hs.timer.doAfter(0.01, function() M.show() end)
        end
    elseif downAt and others then
        dirty = true
    end
    return false
end)

function M.start()
    flagsTap:start()             -- dirtyTap поднимает сам flagsTap на время зажатия
    -- Счётчик: доходит ли нажатие внешней кнопки — hs -c 'return dictHistory.extraFired'
    M.extraFired = 0
    M.hotkey = hs.hotkey.bind(M.hotkeyMods, M.hotkeyKey, function()
        M.extraFired = M.extraFired + 1
        M.show()
    end)
    -- eventtap засыпает после сна системы и смены прав доступа — поднимаем обратно
    M.watchdog = hs.timer.doEvery(30, function()
        if not flagsTap:isEnabled() then flagsTap:start() end
        if not downAt and dirtyTap:isEnabled() then disarmDirty() end
    end)
    return M
end

function M.stop()
    flagsTap:stop()
    disarmDirty()
    downAt, dirty = nil, false
    if M.hotkey then M.hotkey:delete(); M.hotkey = nil end
    if M.watchdog then M.watchdog:stop() end
    return M
end

-- Проверка без окна: hs -c "dictHistory.status()"
function M.status()
    loadIndex()
    return string.format("диктовок в индексе: %d, свежая: %s, тап правого ⌥: %s",
        #index, index[1] and index[1].when or "—", tostring(M.tapRightAlt))
end

return M
