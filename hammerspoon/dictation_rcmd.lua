-- Правый Option, ОДИН тап → диктовка, которая НЕ зависит от окна (кит «ноутбук»).
-- Кит диктовки RASA (ноутбук, правый ⌥). Переписано 22.07.2026 под режим "rec".
--
-- Как устроено сейчас (режим "rec", основной):
--   тап правого Cmd → фоновый демон ~/RASA/dictation/dictated.py пишет микрофон,
--   режет речь по silero-VAD и распознаёт локально GigaAM v3 (русский).
--   Демон живёт своим процессом и про фокус окон ничего не знает — можно уйти
--   в Finder, ходить по папкам и комментировать вслух: запись продолжается.
--   Текст вставляется в поле ввода VS Code кусками (пока VS Code впереди) или
--   копится и вставляется, когда вернёшься. Молчишь дольше stop_after секунд
--   (по умолчанию 18) — диктовка выключается сама.
--   На экране всегда висит HUD: индикатор записи, полоска уровня, живой текст,
--   имя микрофона и обратный отсчёт до авто-стопа.
--
-- Страховка от потери текста (боль SuperWhisper): каждый распознанный кусок
-- демон СРАЗУ пишет на диск в ~/RASA/dictation/sessions/<стамп>.txt, а сырое
-- аудио — в .wav рядом. Даже если всё упадёт, надиктованное остаётся.
--
-- Старый режим "hold" (виртуально зажать Cmd+D и отдать диктовку webview VS Code)
-- оставлен ниже как запасной путь, но у него врождённая болезнь: пока идёт
-- запись, Cmd числится нажатым на весь Mac, поэтому уйти в другое окно нельзя.
-- Переключить на лету: hs -c 'dictation.mode = "hold"'
--
-- Откат раскладки диктовки macOS:
--   defaults import com.apple.symbolichotkeys ~/RASA/hammerspoon/backup/symbolichotkeys.backup.plist

local M = {}

-- Кит «ноутбук»: диктовка по тапу ПРАВОГО ⌥ или ПРАВОГО ⌘ (любой из двух).
-- Левые ⌥ и ⌘ остаются переключателю раскладки (RuSwitcher).
local RALT_MASK = 0x40   -- NX_DEVICERALTKEYMASK — правый Option
local LALT_MASK = 0x20   -- NX_DEVICELALTKEYMASK — левый Option
local RCMD_MASK = 0x10   -- NX_DEVICERCMDKEYMASK — правый Command
local LCMD_MASK = 0x08   -- NX_DEVICELCMDKEYMASK — левый Command
M.tapKeys = { ralt = false, rcmd = true }   -- как на основном Маке: ⌘ — диктовка, ⌥ — история   -- выключить одну: hs -c 'dictation.tapKeys.rcmd=false'
local TAP_MAX   = 0.40   -- сек: держал дольше — не тап, ничего не делаем
local HOTKEY    = "f18"
local DEBUG     = false  -- true → лог в /tmp/hs_dictation.log

local PY     = os.getenv("HOME") .. "/RASA/dictation/.venv/bin/python"
local SCRIPT = os.getenv("HOME") .. "/RASA/dictation/dictated.py"

-- Куда уезжает надиктованное, если на момент старта впереди было приложение,
-- в которое печатать небезопасно (Finder, монтажки — там буквы это команды).
M.targets = { "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.visualstudio.code.oss" }

-- ── Владение микрофоном: диктовка ↔ Голос-ОС ─────────────────────────────
-- Микрофон один, и слушать его должен кто-то один. Голос-ОС (Джарвис) держит
-- своё ухо открытым, пока открыт контакт на правом Shift, и про диктовку она
-- сама узнать не может: демон диктовки состояние наружу не публикует, он
-- говорит только с Hammerspoon через stdin/stdout. Значит арбитр — здесь.
-- Без этого оба распознавателя слышали одну речь: продиктованный текст
-- уезжал в поле И разбирался как голосовая команда (HIGH №5 ревизии Codex).
-- Датаграмма уходит на порт пульта; пульт не запущен — она просто пропадает.
local VOICEOS_PORT = 47653
local micSock, micOwned, micOwnedAt = nil, false, 0

local function micToVoiceOS(own)
    if own == micOwned then return end     -- шлём только смену владельца
    micOwned = own
    micOwnedAt = hs.timer.secondsSinceEpoch()
    if not micSock then micSock = hs.socket.udp.new() end
    micSock:send(own and "диктовка вкл" or "диктовка выкл", "127.0.0.1", VOICEOS_PORT)
end


-- Куда печатать НЕЛЬЗЯ: там буквы — это команды и горячие клавиши, а не ввод.
-- Всё остальное считается текстовым и получает диктовку прямо в окно.
-- Раньше логика была обратной (белый список typeInto) — и любое приложение вне
-- списка молча оставалось без текста: «то приезжает, то только буфер».
M.neverType = {
    ["com.apple.finder"] = true,
    ["com.blackmagic-design.DaVinciResolve"] = true,
    ["org.blenderfoundation.blender"] = true,
    ["com.apple.Preview"] = true,
    ["com.apple.QuickTimePlayerX"] = true,
    ["com.apple.Music"] = true,
    ["com.apple.Photos"] = true,
    ["com.apple.systempreferences"] = true,
    ["com.valvesoftware.steam"] = true,
    ["com.apple.loginwindow"] = true,
}

-- Целые семейства: DAW и Adobe — везде однобуквенные инструменты.
M.neverTypePrefix = { "com.steinberg.", "com.adobe.", "com.ableton.", "com.apple.logic" }

local function canType(bid)
    if not bid or M.neverType[bid] then return false end
    for _, p in ipairs(M.neverTypePrefix) do
        if bid:sub(1, #p) == p then return false end
    end
    return true
end

-- Оставлено для справки и совместимости: явно проверенные текстовые приложения.
M.typeInto = {
    ["com.microsoft.VSCode"] = true, ["com.microsoft.VSCodeInsiders"] = true,
    ["com.visualstudio.code.oss"] = true, ["com.todesktop.230313mzl4w4u92"] = true,
    ["ru.keepcoder.Telegram"] = true, ["com.tdesktop.Telegram"] = true,
    ["net.whatsapp.WhatsApp"] = true, ["com.apple.MobileSMS"] = true,
    ["com.tinyspeck.slackmacgap"] = true, ["com.hnc.Discord"] = true,
    ["com.apple.mail"] = true, ["com.readdle.SparkDesktop"] = true,
    ["com.apple.Notes"] = true, ["md.obsidian"] = true, ["notion.id"] = true,
    ["com.apple.TextEdit"] = true, ["com.microsoft.Word"] = true,
    ["com.google.Chrome"] = true, ["com.apple.Safari"] = true,
    ["ru.yandex.desktop.yandex-browser"] = true, ["org.mozilla.firefox"] = true,
    ["company.thebrowser.Browser"] = true,
    ["com.apple.Terminal"] = true, ["com.googlecode.iterm2"] = true,
    ["com.openai.chat"] = true, ["com.anthropic.claudefordesktop"] = true,
}

-- В режиме "hold" тап работает только в этих приложениях (нужен их webview).
-- В режиме "rec" тап работает везде — иначе диктовку не выключить из Finder.
M.apps = {
    ["com.microsoft.VSCode"]         = true,
    ["com.microsoft.VSCodeInsiders"] = true,
    ["com.visualstudio.code.oss"]    = true,
}

M.mode = "rec"

-- Как текст попадает в окно:
--   "paste" — после стопа весь текст кладётся в буфер и вставляется ⌘V
--             (⌘V шлём числовым keycode 9 — раскладке безразличен);
--   "type"  — печатать по ходу диктовки Unicode-событиями (как на основном Маке).
-- В обоих режимах текст в конце лежит в буфере обмена.
M.insert = "paste"

local HOLD_MAX = 180
local holding  = false
local holdTimer = nil

local types  = hs.eventtap.event.types
local downAt = nil
local dirty  = false
local synth  = false

-- состояние режима "rec"
local task       = nil    -- hs.task с демоном
local recording  = false
local fullText   = ""     -- весь текст прогона (истина от демона)
local sentText   = ""     -- та его часть, что уже вставлена в поле
local wdTick     = 0
local pasting    = false  -- вставка в процессе — вторую не начинаем
local pastingAt  = nil    -- когда началась: сторож снимает залипший флаг
local pasteTimer = nil
local buf        = ""     -- недочитанный хвост stdout
local hud        = nil
local hudHide    = nil
local lastText   = ""
local lastDevice = ""
local sessionTarget = nil  -- окно, в котором начали диктовку: туда и печатаем
local awaiting   = nil     -- текст не доехал — ждём возвращения в то окно
local stopGuard  = nil     -- таймер: демон обязан ответить stop (см. M.stopRec)
local starting   = false   -- start ушёл, а события start от демона ещё нет
local startingTimer = nil
local sessionWin = nil     -- окно, где начали: режим буфера вставляет только в него
local fails      = 0     -- подряд неудачных стартов демона (страховка от циклов)
local enrollment = false
local enrollmentStartTimer = nil
local enrollmentStopTimer = nil
M.lastEnrollmentFile = nil
M.lastEnrollmentText = nil

local function log(msg)
    if not DEBUG then return end
    local f = io.open("/tmp/hs_dictation.log", "a")
    if f then
        f:write(string.format("[%s] %s\n", os.date("%H:%M:%S"), msg))
        f:close()
    end
end

-- Журнал доставки текста — пишется ВСЕГДА, не зависит от DEBUG и не чистится
-- вместе с /tmp. Нужен, чтобы «не залетело в окно» перестало быть догадкой:
-- в файле видно, что решил модуль и что ответила система.
local JLOG = os.getenv("HOME") .. "/.claude/logs/dictation-delivery.log"

local function jlog(msg)
    local f = io.open(JLOG, "a")
    if f then
        f:write(string.format("[%s] %s\n", os.date("%Y-%m-%d %H:%M:%S"), msg))
        f:close()
    end
end

-- Secure Input: пока он включён, macOS не пропускает НИ ОДНО синтетическое
-- нажатие — текст не приедет никуда, хоть в VS Code, хоть в Telegram, а буфер
-- при этом работает. Включает его чужое приложение (поле пароля, Electron,
-- терминал) и часто забывает выключить — поэтому «после перезапуска VS Code
-- всё ок». Виновника ищем по PID из ioreg, чтобы не гадать.
local function secureInputHolder()
    local out = hs.execute(
        "ioreg -l -w 0 | grep -m1 kCGSSessionSecureInputPID | sed 's/.*= //'")
    local pid = tonumber((out or ""):match("%d+"))
    if not pid then return nil end
    local app = hs.application.applicationForPID(pid)
    return string.format("pid=%d %s", pid, app and (app:name() or "?") or "?")
end

--------------------------------------------------------------------------
-- HUD: видно, что система жива и текст реально набирается
--------------------------------------------------------------------------

-- Компактная полоска внизу по центру: точка записи, текст, уровень, отсчёт.
local HUD_H = 38

local function hudFrame()
    local scr = hs.screen.primaryScreen():frame()
    local w = math.min(560, math.floor(scr.w * 0.42))
    return { x = scr.x + (scr.w - w) / 2, y = scr.y + scr.h - HUD_H - 42, w = w, h = HUD_H }
end

local TEXT_STYLE = {
    font = { name = "Helvetica Neue", size = 12.5 },
    color = { white = 0.96, alpha = 1 },
    paragraphStyle = { lineBreak = "clip" },
}

-- Хвост строки, подогнанный под реальную ширину поля: последние слова должны
-- быть видны ЦЕЛИКОМ. Считаем по факту отрисовки, а не по числу символов —
-- иначе кириллица не влезает и конец фразы срезается.
local function fitTail(s, maxW)
    local n = utf8.len(s)
    if not n or n == 0 then return s end
    local take = n
    for _ = 1, 4 do
        local t = (take < n) and ("…" .. s:sub(utf8.offset(s, n - take + 1))) or s
        local size = hs.drawing.getTextDrawingSize(hs.styledtext.new(t, TEXT_STYLE))
        if not size or size.w <= maxW then return t end
        take = math.max(4, math.floor(take * maxW / size.w) - 2)
    end
    return "…" .. s:sub(utf8.offset(s, math.max(1, n - take + 1)))
end

local function buildHud()
    if hud then return hud end
    local f = hudFrame()
    hud = hs.canvas.new(f)
    hud:appendElements(
        -- 1: фон
        { type = "rectangle", action = "fill", roundedRectRadii = { xRadius = 9, yRadius = 9 },
          fillColor = { red = 0.06, green = 0.06, blue = 0.08, alpha = 0.82 } },
        -- 2: точка записи
        { type = "circle", action = "fill", center = { x = 15, y = 15 }, radius = 4.5,
          fillColor = { red = 0.95, green = 0.2, blue = 0.2, alpha = 1 } },
        -- 3: живой текст
        { type = "text", frame = { x = 26, y = 6, w = f.w - 26 - 44, h = 18 },
          text = "", textSize = 12.5,
          textColor = { white = 0.96, alpha = 1 }, textFont = "Helvetica Neue" },
        -- 4: справа — отсчёт до авто-стопа / короткий статус
        { type = "text", frame = { x = f.w - 42, y = 6, w = 32, h = 18 },
          text = "", textSize = 11,
          textColor = { white = 0.55, alpha = 1 }, textFont = "Helvetica Neue" },
        -- 5: подложка уровня
        { type = "rectangle", action = "fill", frame = { x = 10, y = HUD_H - 7, w = f.w - 20, h = 2 },
          roundedRectRadii = { xRadius = 1, yRadius = 1 },
          fillColor = { white = 0.22, alpha = 1 } },
        -- 6: уровень
        { type = "rectangle", action = "fill", frame = { x = 10, y = HUD_H - 7, w = 0, h = 2 },
          roundedRectRadii = { xRadius = 1, yRadius = 1 },
          fillColor = { red = 0.3, green = 0.85, blue = 0.4, alpha = 1 } }
    )
    hud:level(hs.canvas.windowLevels.overlay)
    hud:behavior(hs.canvas.windowBehaviors.canJoinAllSpaces
        | hs.canvas.windowBehaviors.stationary
        | hs.canvas.windowBehaviors.transient)
    hud:clickActivating(false)
    hud:canvasMouseEvents(false, false, false, false)  -- мышь проходит сквозь
    return hud
end

-- text — живая строка, right — короткая метка справа, level — 0..1
local function hudShow(text, right, level, dot)
    local h = buildHud()
    local f = h:frame()
    if f.w ~= hudFrame().w then h:frame(hudFrame()); f = h:frame() end
    if text then
        h[3].text = hs.styledtext.new(fitTail(text, f.w - 26 - 46), TEXT_STYLE)
    end
    if right ~= nil then
        h[4].text = hs.styledtext.new(right, {
            font = { name = "Helvetica Neue", size = 11 },
            color = { white = 0.55, alpha = 1 },
            paragraphStyle = { alignment = "right" },
        })
    end
    if level then
        h[6].frame = { x = 10, y = HUD_H - 7,
                       w = math.max(1, math.min(1, level * 3.5) * (f.w - 20)), h = 2 }
    end
    if dot then h[2].fillColor = dot end
    h:show()
    if hudHide then hudHide:stop(); hudHide = nil end
end

-- Новая диктовка = чистая полоска. Прошлый текст не должен висеть ни кадра.
local function hudReset(label)
    local h = buildHud()
    h:frame(hudFrame())
    h[3].text = hs.styledtext.new(label or "", TEXT_STYLE)
    h[4].text = ""
    h[6].frame = { x = 10, y = HUD_H - 7, w = 0, h = 2 }
    h[2].fillColor = { red = 0.95, green = 0.2, blue = 0.2, alpha = 1 }
    h:show()
    if hudHide then hudHide:stop(); hudHide = nil end
end

local function hudFade(after)
    if hudHide then hudHide:stop() end
    hudHide = hs.timer.doAfter(after or 4, function()
        if hud and not recording then hud:hide() end
    end)
end

--------------------------------------------------------------------------
-- вставка текста в поле ввода
--------------------------------------------------------------------------

-- ВНИМАНИЕ: hs.application.frontmostApplication() на этой машине периодически
-- врёт — отдаёт com.apple.loginwindow, хотя активен обычный апп. Именно отсюда
-- «то печатает в окно, то только буфер»: цель сессии выбиралась по ложному
-- ответу. Истина — сфокусированное окно; ответ держим в кэше, кэш обновляет
-- appWatcher.
local frontCache = nil

local function probeFront()
    local w   = hs.window.focusedWindow()
    local app = w and w:application()
    local bid = app and app:bundleID()
    if bid and bid ~= "com.apple.loginwindow" then return bid end
    app = hs.application.frontmostApplication()
    bid = app and app:bundleID()
    if bid == "com.apple.loginwindow" then return nil end
    return bid
end

local function frontBundle()
    if frontCache then return frontCache end
    frontCache = probeFront()
    return frontCache
end

-- Цель диктовки — окно, в котором ты её начал. Если печатать туда небезопасно
-- (Finder и прочее), целью становится VS Code, а не приезжает — значит буфер.
local function pickTarget()
    local bid = frontBundle()
    if canType(bid) then return bid end
    for _, t in ipairs(M.targets) do
        if hs.application.get(t) then return t end
    end
    return nil
end

local function focusedWinId()
    local ok, id = pcall(function()
        local w = hs.window.focusedWindow()
        return w and w:id() or nil
    end)
    return ok and id or nil
end

local function frontIsTarget()
    if sessionTarget == nil or frontBundle() ~= sessionTarget then return false end
    -- режим буфера: другое окно того же приложения — не цель (вставка ушла бы не туда)
    if M.insert == "paste" and sessionWin and focusedWinId() ~= sessionWin then return false end
    return true
end

-- Вставка текста. Cmd+V здесь НЕ годится: при русской раскладке Hammerspoon
-- не находит клавишу 'v' в активной раскладке, а VS Code такой хоткей глотает —
-- текст просто не приезжает. Поэтому печатаем строку напрямую (Unicode-события,
-- раскладке безразличны), кусками, чтобы Electron ничего не потерял.
-- Копию всегда кладём в буфер обмена: если что-то пойдёт не так — ⌘V руками.
local CHUNK = 180

local function typeText(text, done)
    if not text or text == "" then if done then done() end return end
    local pos = 1
    local function step()
        if pos > #text then if done then done() end return end
        local last = math.min(pos + CHUNK, #text)
        while last < #text and text:byte(last + 1) >= 0x80 and text:byte(last + 1) < 0xC0 do
            last = last + 1          -- не разрезать UTF-8 символ пополам
        end
        -- pcall обязателен: ошибка внутри таймера обрывает цепочку молча, done()
        -- не зовётся и флаг pasting залипает навсегда — доставка мертва до
        -- перезапуска Hammerspoon, а снаружи это выглядит «текст не приходит».
        local ok, err = pcall(hs.eventtap.keyStrokes, text:sub(pos, last))
        if not ok then
            jlog("ОШИБКА печати: " .. tostring(err))
            if done then done() end
            return
        end
        pos = last + 1
        hs.timer.doAfter(0.03, step)
    end
    step()
end

-- Что из полного текста прогона ещё НЕ вставлено.
-- Истина — fullText от демона (он присылает весь текст целиком), а sentText —
-- то, что уже ушло в поле. Отсюда: ни дублей, ни пропусков.
-- Вставка через буфер: кладём текст и жмём ⌘V. Клавиша V — числовой keycode 9:
-- по букве при русской раскладке Hammerspoon её не находит (закон З-02).
-- Флаги события задаём сами — зажатые руками модификаторы на вставку не влияют.
local KC_V = 9
local function pasteText(text, done)
    if not text or text == "" then if done then done() end return end
    local ok, err = pcall(function()
        hs.pasteboard.setContents(text)
        hs.eventtap.event.newKeyEvent({ "cmd" }, KC_V, true):post()
        hs.eventtap.event.newKeyEvent({ "cmd" }, KC_V, false):post()
    end)
    if not ok then jlog("ОШИБКА вставки: " .. tostring(err)) end
    if done then done() end
end

local function notSentYet()
    if #fullText <= #sentText then return "" end
    if fullText:sub(1, #sentText) == sentText then
        return fullText:sub(#sentText + 1)
    end
    -- страховка от рассинхрона: отдаём всё после общего префикса
    local i = 0
    local lim = math.min(#fullText, #sentText)
    while i < lim and fullText:byte(i + 1) == sentText:byte(i + 1) do i = i + 1 end
    return fullText:sub(i + 1)
end

-- Отдать текст в окно, где диктовка начиналась. Чужие окна не трогаем и фокус
-- не крадём: не доехало — значит лежит в буфере обмена, вставишь сам.
local function deliver()
    if pasting then return end
    if not frontIsTarget() then
        -- не спамим: пишем только когда есть что отдавать
        if notSentYet() ~= "" then
            jlog(string.format("не отдал: фронт=%s, цель=%s, ждёт %d симв",
                tostring(frontBundle()), tostring(sessionTarget), #notSentYet()))
        end
        return
    end
    -- режим буфера: пока идёт запись, в окно ничего не шлём — вставка одна, по стопу
    if M.insert == "paste" and recording then return end
    local rest = notSentYet()
    if rest == "" then return end

    if hs.eventtap.isSecureInputEnabled() then
        jlog("SECURE INPUT включён (" .. tostring(secureInputHolder()) ..
             ") — печать заблокирована системой, текст остаётся в буфере")
        return   -- не помечать отданным: HUD покажет «⌘V», текст в буфере
    end

    pasting   = true
    pastingAt = hs.timer.secondsSinceEpoch()
    local upto = fullText                      -- фиксируем момент: до сюда отдали
    local target = sessionTarget
    local put = (M.insert == "paste") and pasteText or typeText
    put(rest, function()
        sentText  = upto
        pasting   = false
        pastingAt = nil
        jlog(string.format("отдал %d симв → %s", #rest, tostring(target)))
        if notSentYet() ~= "" then deliver() end   -- пока печатали — доросло
    end)
end

-- Пачками: пока сыплются куски, не дёргаем печать на каждый.
local function scheduleDeliver(fast)
    if pasteTimer then pasteTimer:stop() end
    pasteTimer = hs.timer.doAfter(fast and 0.05 or 0.3, function() deliver() end)
end

-- Конец сессии. Весь наговоренный текст ВСЕГДА уходит в буфер обмена — это
-- страховка на случай, когда в окно он не приехал (ушёл в другое приложение,
-- поле не то, окно закрылось). Дальше просто ⌘V куда надо.
local function finishSession(text)
    if text == "" then return end
    hs.pasteboard.setContents(text)
    if notSentYet() == "" then return "" end          -- всё уже в окне
    -- режим буфера: человек вставит сам (подсказка ⌘V); отложенная вставка дала бы дубль
    if M.insert == "paste" then return "буфер" end
    -- не доехало: подождём возвращения в то окно и допечатаем сами
    awaiting = hs.timer.doAfter(90, function() awaiting = nil end)
    return "буфер"
end

--------------------------------------------------------------------------
-- демон
--------------------------------------------------------------------------

local function handleEvent(ev)
    local kind = ev.ev
    local RED   = { red = 0.95, green = 0.2,  blue = 0.2,  alpha = 1 }
    local GREEN = { red = 0.25, green = 0.9,  blue = 0.4,  alpha = 1 }
    local AMBER = { red = 1,    green = 0.65, blue = 0.1,  alpha = 1 }
    local GREY  = { white = 0.5, alpha = 1 }

    if kind == "ready" then
        fails = 0
        log("демон готов")
    elseif kind == "start" then
        starting = false
        recording = true
        fullText, sentText, lastText = "", "", ""
        lastDevice = ev.device or ""
        hudReset("Слушаю…")
    elseif kind == "warming" then
        hudShow("Слушаю… (поднимаю распознавание)", "", 0, AMBER)
    elseif kind == "level" then
        hudShow(nil, nil, ev.peak or 0, ev.voice and GREEN or RED)
    elseif kind == "interim" then
        -- черновик текущей фразы: показываем, но в поле не отправляем
        hudShow(ev.text or lastText, nil, nil, GREEN)
    elseif kind == "partial" then
        lastText = ev.text or lastText
        fullText = ev.text or fullText
        hudShow(lastText, nil, nil, GREEN)
        if not enrollment then
            scheduleDeliver(false)   -- VS Code впереди → текст доезжает сразу
        end
    elseif kind == "silence" then
        hudShow(nil, string.format("%.0fс", ev.left or 0), 0, ev.warn and AMBER or RED)
    elseif kind == "mic_switch" then
        hudShow("Вход «" .. (ev["from"] or "?") .. "» молчал → " .. (ev.to or "?"), "", 0, AMBER)
        hs.notify.new({ title = "Диктовка: сменил микрофон",
            informativeText = (ev["from"] or "?") .. " → " .. (ev.to or "?") }):send()
    elseif kind == "stop" then
        recording = false
        starting = false
        if stopGuard then stopGuard:stop(); stopGuard = nil end
        micToVoiceOS(false)   -- диктовка отпустила микрофон, Голос-ОС может слушать
        local text = ev.text or ""
        if text ~= "" then fullText = text end   -- финал от демона — истина
        if enrollment then
            enrollment = false
            if enrollmentStopTimer then enrollmentStopTimer:stop(); enrollmentStopTimer = nil end
            M.lastEnrollmentFile = ev.file
            M.lastEnrollmentText = fullText
            fullText, sentText, lastText = "", "", ""
            hudShow("Enrollment: образец записан", "✓", 0, GREEN)
            hudFade(3)
            return
        end
        deliver()                                -- в своём окне — допечатать хвост
        local where = finishSession(fullText)    -- и в буфер обмена целиком
        if text == "" then
            hudShow("речи не было", "", 0, GREY)
        elseif where == "буфер" then
            hudShow(text, "⌘V", 0, AMBER)
        else
            hudShow(text, "✓", 0, GREEN)
        end
        hudFade(5)
    elseif kind == "error" then
        -- ошибка не всегда конец записи (демон может писать дальше): конец — только событие stop;
        -- зависание страхует stopGuard
        starting = false
        enrollment = false
        hudShow(ev.msg or "ошибка", "✕", 0, AMBER)
        hs.notify.new({ title = "Диктовка: ошибка", informativeText = ev.msg or "" }):send()
        hudFade(8)
        log("error: " .. tostring(ev.msg))
    end
end

local function onStdout(_, stdout, _)
    buf = buf .. (stdout or "")
    while true do
        local line, rest = buf:match("^(.-)\n(.*)$")
        if not line then break end
        buf = rest
        if line ~= "" then
            local ok, ev = pcall(hs.json.decode, line)
            if ok and type(ev) == "table" and ev.ev then
                handleEvent(ev)
            else
                log("нераспознанная строка: " .. line)
            end
        end
    end
    return true
end

local function daemonAlive()
    return task ~= nil and task:isRunning()
end

local function startDaemon()
    if daemonAlive() then return true end
    if not hs.fs.attributes(PY) then
        hudShow("Нет " .. PY .. " — см. ~/RASA/dictation/README.md", "✕", 0,
            { red = 1, green = 0.4, blue = 0.2, alpha = 1 })
        hudFade(10)
        return false
    end
    buf = ""
    task = hs.task.new(PY, function(code, _, _)
        recording = false
        micToVoiceOS(false)
        log("демон завершился, code=" .. tostring(code))
    end, onStdout, { "-u", SCRIPT })
    task:setEnvironment({
        HOME = os.getenv("HOME"),
        PATH = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
        HF_HUB_OFFLINE = "1",          -- модели лежат локально, в сеть не ходим
        TOKENIZERS_PARALLELISM = "false",
    })
    if not task:start() then
        task = nil
        fails = fails + 1
        hudShow("Демон диктовки не запустился", "✕", 0,
            { red = 1, green = 0.4, blue = 0.2, alpha = 1 })
        hudFade(8)
        return false
    end
    log("демон запущен")
    return true
end

local function send(cmd)
    if not startDaemon() then return end
    task:setInput(cmd .. "\n")
end

-- Обновлятор берёт замок перед подменой файлов: запись не начнётся, пока
-- Hammerspoon не перезагрузится (перезагрузка снимает замок сама; страховка — 5 мин).
M.updating = false
function M.beginUpdate()
    if recording or starting then return "busy" end
    M.updating = true
    hs.timer.doAfter(300, function() M.updating = false end)
    return "ok"
end

function M.startRec()
    if recording then return end
    if M.updating then
        hudShow("Обновляюсь — через минуту", "…", 0, { red = 1, green = 0.65, blue = 0.1, alpha = 1 })
        hudFade(3)
        return
    end
    fullText, sentText, lastText = "", "", ""
    if awaiting then awaiting:stop(); awaiting = nil end
    sessionTarget = pickTarget()
    sessionWin = (sessionTarget ~= nil and sessionTarget == frontBundle()) and focusedWinId() or nil
    jlog(string.format("старт: фронт=%s цель=%s secureInput=%s",
        tostring(frontBundle()), tostring(sessionTarget),
        hs.eventtap.isSecureInputEnabled()
            and ("ДА, держит " .. tostring(secureInputHolder())) or "нет"))
    micToVoiceOS(true)   -- микрофон наш: Голос-ОС уходит с него сейчас же
    hudReset("включаю…")
    -- до события start от демона второй тап — это стоп, а не второй старт
    starting = true
    if startingTimer then startingTimer:stop() end
    startingTimer = hs.timer.doAfter(20, function()
        startingTimer = nil
        if starting then starting = false; hudFade(0) end
    end)
    send("start")
end

function M.stopRec()
    if not recording and not starting then return end
    send("stop")
    -- демон обязан ответить событием stop; молчит 120 с — снимаем «запись»
    -- и перезапускаем его, иначе каждый следующий тап шлёт бесполезный stop
    if stopGuard then stopGuard:stop() end
    stopGuard = hs.timer.doAfter(120, function()
        stopGuard = nil
        if recording or starting then
            starting = false
            recording = false
            jlog("демон не ответил на stop за 120 с — перезапуск")
            hudShow("Диктовка перезапущена — текст в dict", "!", 0, { red = 1, green = 0.65, blue = 0.1, alpha = 1 })
            hudFade(6)
            micToVoiceOS(false)
            M.restart()
        end
    end)
end

function M.toggleRec()
    if recording or starting then M.stopRec() else M.startRec() end
end

function M.enrollStart(delay)
    if recording or enrollment then return "busy" end
    enrollment = true
    M.lastEnrollmentFile = nil
    M.lastEnrollmentText = nil
    if enrollmentStartTimer then enrollmentStartTimer:stop() end
    enrollmentStartTimer = hs.timer.doAfter(delay or 4, function()
        enrollmentStartTimer = nil
        M.startRec()
        enrollmentStopTimer = hs.timer.doAfter(4.5, function()
            enrollmentStopTimer = nil
            M.stopRec()
        end)
    end)
    return "armed"
end

function M.enrollStop()
    if not enrollment then return "not-enrolling" end
    if enrollmentStartTimer then
        enrollmentStartTimer:stop()
        enrollmentStartTimer = nil
        enrollment = false
        return "cancelled"
    end
    M.stopRec()
    return "stopping"
end

function M.enrollStatus()
    return string.format(
        "enrollment=%s recording=%s file=%s text=%s",
        tostring(enrollment), tostring(recording),
        tostring(M.lastEnrollmentFile), tostring(M.lastEnrollmentText)
    )
end

-- полный перезапуск демона (после смены аудио-железа или сбоя)
function M.restart()
    if task then task:terminate(); task = nil end
    recording = false
    starting = false
    hs.timer.doAfter(0.5, function() startDaemon() end)
    return "restarted"
end

--------------------------------------------------------------------------
-- старый режим "hold" — запасной путь через встроенную диктовку VS Code
--------------------------------------------------------------------------

local KC_D = 2
local LCMD_RAW = 0x100008

local function cmdFlags(down)
    local e = hs.eventtap.event.newKeyEvent({}, 55, down)
    e:setType(types.flagsChanged)
    e:rawFlags(down and LCMD_RAW or 0x000000)
    e:post()
end

local function pressHold()
    synth = true
    cmdFlags(true)
    hs.timer.usleep(15000)
    hs.eventtap.event.newKeyEvent({ "cmd" }, KC_D, true):post()
    holding = true
    hs.timer.doAfter(0.15, function() synth = false end)
    if holdTimer then holdTimer:stop() end
    holdTimer = hs.timer.doAfter(HOLD_MAX, function()
        if holding then log("hold timeout → release"); M.release() end
    end)
    log("hold pressed")
end

local function releaseHold()
    synth = true
    hs.eventtap.event.newKeyEvent({ "cmd" }, KC_D, false):post()
    hs.timer.usleep(15000)
    cmdFlags(false)
    holding = false
    if holdTimer then holdTimer:stop(); holdTimer = nil end
    hs.timer.doAfter(0.15, function() synth = false end)
    log("hold released")
end

function M.release()
    if holding then releaseHold() end
    return "released"
end

local function appAllowed()
    if not M.apps then return true end
    local app = hs.application.frontmostApplication()
    local bid = app and app:bundleID()
    local ok  = bid ~= nil and M.apps[bid] == true
    if not ok then log("skip, front=" .. tostring(bid)) end
    return ok
end

--------------------------------------------------------------------------
-- тап правого Command
--------------------------------------------------------------------------

local function fireDictation()
    if M.mode == "rec" then
        M.toggleRec()   -- работает в любом приложении: иначе не выключить из Finder
        return
    end
    if not appAllowed() then
        if holding then releaseHold() end
        return
    end
    if M.mode == "hold" then
        if holding then releaseHold() else pressHold() end
    elseif M.mode == "double" then
        synth = true
        local function rcmd(down)
            local e = hs.eventtap.event.newKeyEvent({}, 54, down)
            e:setType(types.flagsChanged)
            e:rawFlags(down and 0x100010 or 0x000000)
            e:post()
        end
        rcmd(true);  hs.timer.usleep(40000); rcmd(false)
        hs.timer.usleep(90000)
        rcmd(true);  hs.timer.usleep(40000); rcmd(false)
        hs.timer.doAfter(0.15, function() synth = false end)
    elseif M.mode == "cmdd" then
        synth = true
        hs.eventtap.keyStroke({ "cmd" }, "d", 20000)
        hs.timer.doAfter(0.15, function() synth = false end)
    else
        hs.eventtap.keyStroke({}, HOTKEY, 30000)
    end
    log("dictation toggle sent, mode=" .. tostring(M.mode))
end

--------------------------------------------------------------------------
-- Второй вход: внешняя кнопка (Logi Options+, Stream Deck, MIDI-педаль).
-- Правый ⌘ туда назначить НЕЛЬЗЯ: сторонние драйверы шлют обобщённый
-- Command и одиночный модификатор как действие не умеют. Поэтому свободная
-- комбинация → та же fireDictation, поведение один в один как у тапа ⌘.
-- Поменять сочетание: M.EXTRA_MODS / M.EXTRA_KEY ниже, затем hs.reload().
--------------------------------------------------------------------------
-- Клавиша задаётся ЧИСЛОВЫМ keycode, а не буквой: при русской раскладке
-- hs.keycodes не находит "d" и молча падает в ANSI-фолбэк (см. закон №2).
-- 2 = клавиша D на US-раскладке — ровно тот код, который шлёт Logi Options+.
M.EXTRA_MODS = { "ctrl", "alt", "cmd" }
M.EXTRA_KEY  = 2

-- Счётчик срабатываний: проверить, доходит ли нажатие внешней кнопки до
-- Hammerspoon вообще — hs -c 'return dictation.extraFired'
M.extraFired = 0

local extraHotkey = hs.hotkey.new(M.EXTRA_MODS, M.EXTRA_KEY, function()
    M.extraFired = M.extraFired + 1
    -- Гасим flagsTap на время отпускания ⌃⌥⌘: иначе снятие модификаторов
    -- читается как чистый тап правого ⌘ и диктовка тут же выключается обратно.
    synth = true
    hs.timer.doAfter(0.3, function() synth = false end)
    log("dictation fired from extra hotkey")
    fireDictation()
end)

-- Любая клавиша/мышь/скролл, пока правый Cmd зажат → это сочетание, не тап.
-- Тап включается ТОЛЬКО на время, пока правый ⌘ зажат (29.09.2026). Раньше он
-- висел всегда, и каждое нажатие, клик и скролл всей системы ходили через
-- главный поток Hammerspoon: стоило ему занять поток — залипал ввод везде
-- (macOS мерила у этого тапа в среднем 745 мс на событие).
local dirtyTap = hs.eventtap.new({
    types.keyDown,
    types.leftMouseDown,
    types.rightMouseDown,
    types.otherMouseDown,
    types.scrollWheel,
}, function()
    if downAt then dirty = true end
    return false
end)

-- dirtyTap живёт не дольше TAP_MAX: держал дольше — это уже не тап, ловить
-- сочетание незачем. Так тап не повиснет на весь ввод даже при потерянном
-- отпускании (ревизия Codex 29.09.2026).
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
    -- тап отвалился посреди зажатия — сочетание могли пропустить
    if not dirtyTap:isEnabled() then dirty = true end
    dirtyTap:stop()
end

local flagsTap = hs.eventtap.new({ types.flagsChanged }, function(e)
    if synth then return false end
    local raw    = e:rawFlags()
    local ralt   = M.tapKeys.ralt and (raw & RALT_MASK) ~= 0
    local rc     = M.tapKeys.rcmd and (raw & RCMD_MASK) ~= 0
    local rcmd   = ralt or rc                       -- нажата одна из наших правых клавиш
    local f      = e:getFlags()
    -- любая другая клавиша-модификатор, левые ⌥/⌘, или обе правые разом = сочетание, не тап
    local others = f.ctrl or f.shift or f.fn
        or (raw & LALT_MASK) ~= 0 or (raw & LCMD_MASK) ~= 0
        or (ralt and f.cmd) or (rc and f.alt)

    if rcmd and not downAt then
        downAt = hs.timer.secondsSinceEpoch()
        dirty  = others and true or false
        armDirty()
    elseif (not rcmd) and downAt then
        disarmDirty()
        local held  = hs.timer.secondsSinceEpoch() - downAt
        local clean = not dirty
        downAt = nil
        if clean and held <= TAP_MAX then
            M.taps = M.taps + 1      -- установщик проверяет по нему «Мониторинг ввода»
            hs.timer.doAfter(0.01, fireDictation)
        end
    elseif downAt and others then
        dirty = true
    end
    return false
end)

-- Сколько чистых тапов правого ⌥ дошло: hs -c 'return dictation.taps'
M.taps = 0

function M.isRecording() return recording end

function M.start()
    -- После сна звук мог смениться (наушники, док): свежий демон заново
    -- открывает аудиосистему. Во время записи не трогаем.
    M.wakeWatcher = hs.caffeinate.watcher.new(function(ev)
        if ev == hs.caffeinate.watcher.systemDidWake then
            hs.timer.doAfter(3, function()
                if not recording and not starting then
                    log("проснулся → перезапуск демона")
                    M.restart()
                end
            end)
        end
    end)
    M.wakeWatcher:start()
    flagsTap:start()             -- dirtyTap поднимает сам flagsTap на время зажатия
    extraHotkey:enable()
    M.appWatcher = hs.application.watcher.new(function(_, ev, app)
        -- кэш активного приложения: дорогие вызовы наружу не дёргаем
        if ev == hs.application.watcher.activated then
            frontCache = (app and app:bundleID()) or probeFront()
        elseif ev == hs.application.watcher.deactivated then
            frontCache = nil
        end
        if ev == hs.application.watcher.deactivated and holding then
            M.release()   -- режим "hold": не залипать при уходе из VS Code
        end
        if ev == hs.application.watcher.activated and notSentYet() ~= ""
           and frontIsTarget() and (recording or awaiting) then
            hs.timer.doAfter(0.25, function()   -- вернулся в своё окно → долить
                deliver()
                if awaiting and notSentYet() == "" then awaiting:stop(); awaiting = nil end
            end)
        end
    end)
    M.appWatcher:start()
    M.watchdog = hs.timer.doEvery(3, function()
        if not flagsTap:isEnabled() then flagsTap:start() end
        -- dirtyTap сам гаснет через TAP_MAX; вне зажатия подстраховка
        if not downAt and dirtyTap:isEnabled() then disarmDirty() end
        -- залипший флаг вставки = доставка мертва до перезапуска Hammerspoon;
        -- снимаем сами и оставляем след, чтобы причина не терялась
        if pasting and pastingAt and (hs.timer.secondsSinceEpoch() - pastingAt) > 5 then
            jlog("СБРОС залипшего pasting после " ..
                 string.format("%.0f", hs.timer.secondsSinceEpoch() - pastingAt) .. " с")
            pasting   = false
            pastingAt = nil
            if notSentYet() ~= "" then deliver() end
        end
        -- Микрофон отдан, а записи нет → вернуть владение Голос-ОС. Ждём 10 с:
        -- между нашей командой и событием `start` от демона recording ещё false,
        -- и без выдержки сторож забирал микрофон обратно прямо под начавшуюся
        -- запись — оба распознавателя слушали разом, то есть ровно та болезнь,
        -- ради которой владение и заводилось.
        if micOwned and not recording
           and (hs.timer.secondsSinceEpoch() - micOwnedAt) > 10 then
            micToVoiceOS(false)
        end
        -- демон должен быть поднят заранее: тогда тап включает микрофон мгновенно
        wdTick = (wdTick or 0) + 1
        if wdTick % 10 == 0            -- раз в 30 с, как было
           and M.mode == "rec" and not recording and not daemonAlive() and fails < 3 then
            startDaemon()
        end
    end)
    if M.mode == "rec" then hs.timer.doAfter(5, startDaemon) end
    return M
end

function M.stop()
    micToVoiceOS(false)
    flagsTap:stop()
    disarmDirty()
    downAt, dirty = nil, false
    extraHotkey:disable()
    if M.watchdog then M.watchdog:stop() end
    if M.wakeWatcher then M.wakeWatcher:stop() end
    if task then task:terminate(); task = nil end
    return M
end

-- диагностика: hs -c "dictation.status()"
function M.status()
    local f   = frontBundle()
    local sec = hs.eventtap.isSecureInputEnabled()
    return string.format(
        "режим=%s запись=%s демон=%s устройство=%s символов=%d фронт=%s печатать=%s цель=%s вставка=%s secureInput=%s%s",
        tostring(M.mode), tostring(recording), tostring(daemonAlive()),
        lastDevice ~= "" and lastDevice or "—", #lastText,
        tostring(f), tostring(canType(f)), tostring(sessionTarget),
        tostring(pasting), tostring(sec),
        sec and (" держит " .. tostring(secureInputHolder())) or "")
end

function M.test()
    fireDictation()
    return "sent, mode=" .. tostring(M.mode)
end

return M
