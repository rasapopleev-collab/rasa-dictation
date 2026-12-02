-- Стенд: dictation_rcmd.lua кита «ноутбук» на заглушке Hammerspoon.
-- Запуск: lua tests/test_rkey.lua hammerspoon/dictation_rcmd.lua  (нужен lua: brew install lua)
local MOD = arg[1]
local any; any = setmetatable({}, {
  __index = function() return any end, __call = function() return any end, __newindex = function() end,
  __bor = function() return 0 end, __band = function() return 0 end,
  __concat = function(a, b) return tostring(a) .. tostring(b) end, __tostring = function() return "any" end })
local now, timers, posted, clip, stdin = 100.0, {}, {}, nil, {}
local onOut, flagsCb
-- таймеры с виртуальным временем: flush() крутит короткие (до 10 с), advance(n) — двигает часы
local clock = 0
local function timer(delay, fn) local t = { fn = fn, on = true, due = clock + (delay or 0) }
  function t:stop() self.on = false end; timers[#timers + 1] = t; return t end
local function runDue(limit) for _ = 1, 8 do local ts, keep = timers, {}; timers = {}
  for _, t in ipairs(ts) do
    if t.on and t.due <= limit then t.on = false; t.fn() elseif t.on then keep[#keep + 1] = t end
  end
  for _, t in ipairs(timers) do keep[#keep + 1] = t end; timers = keep end end
local function flush() runDue(clock + 10) end
local function advance(n) clock = clock + n; runDue(clock) end
local front = "com.apple.Notes"
local winId = 1
hs = setmetatable({
  timer = { doAfter = function(d, fn) return timer(d, fn) end, doEvery = function() return { stop = function() end } end,
            secondsSinceEpoch = function() return now end, usleep = function() end },
  eventtap = setmetatable({
    new = function(evtypes, fn) local tap = { on = false, fn = fn }
      function tap:start() self.on = true end; function tap:stop() self.on = false end
      function tap:isEnabled() return self.on end
      if #evtypes == 1 then flagsCb = tap end; return tap end,
    isSecureInputEnabled = function() return false end,
    keyStrokes = function(s) posted[#posted + 1] = { typed = s } end,
    event = { types = setmetatable({}, { __index = function(_, k) return k end }),
      newKeyEvent = function(mods, code, down) return { post = function()
        posted[#posted + 1] = { mods = table.concat(mods, "+"), code = code, down = down, clip = clip } end } end },
  }, { __index = function() return any end }),
  pasteboard = { setContents = function(s) clip = s end },
  window = { focusedWindow = function() return { id = function() return winId end,
    application = function() return { bundleID = function() return front end } end } end },
  application = setmetatable({ frontmostApplication = function() return { bundleID = function() return front end } end,
    get = function() return nil end,
    watcher = { new = function(fn) watchFn = fn; return { start = function() end } end, activated = 1, deactivated = 2 } },
    { __index = function() return any end }),
  fs = { attributes = function() return {} end },
  task = { new = function(_, _, out) onOut = out; tasksMade = (tasksMade or 0) + 1
    return { terminate = function() terminated = (terminated or 0) + 1 end, setEnvironment = function() end, start = function() return true end,
    isRunning = function() return true end, setInput = function(_, s) stdin[#stdin + 1] = s end } end },
  json = { decode = function(s) return load("return " .. s)() end },
  canvas = setmetatable({ new = function(fr) local c = setmetatable({}, { __index = function() return any end })
      c.frame = function() return fr end
      c[3] = {}; c[4] = {}; c[5] = {}; c[6] = {}; c[2] = {}; c[1] = {}
      return c end, windowBehaviors = { canJoinAllSpaces = 1, stationary = 2, transient = 4 } }, { __index = function() return any end }),
  screen = { primaryScreen = function() return { frame = function() return { x = 0, y = 0, w = 1440, h = 900 } end } end },
  drawing = { getTextDrawingSize = function() return { w = 10, h = 10 } end },
  caffeinate = { watcher = { systemDidWake = 7, new = function(fn) wakeFn = fn
    return { start = function() end, stop = function() end } end } },
  hotkey = { new = function() return { enable = function() end, disable = function() end } end },
}, { __index = function() return any end })

local M = dofile(MOD)
local defaultsOk = M.tapKeys.rcmd == true and M.tapKeys.ralt == false
M.tapKeys.ralt = true      -- стенд гоняет логику тапа на обеих правых клавишах
M.start(); flush()
local function flags(raw, f) return { rawFlags = function() return raw end, getFlags = function() return f or {} end } end
local function tap(raw, f) flagsCb.fn(flags(raw, f)); now = now + 0.1; flagsCb.fn(flags(0, {})); flush() end
local function emit(t) onOut(nil, t .. "\n"); flush() end
local fails = 0
local function check(name, ok) print((ok and "OK   " or "FAIL ") .. name); if not ok then fails = fails + 1 end end

-- 1. левый ⌘ (0x08) — не включает (он у переключателя раскладки)
tap(0x08, { cmd = true }); check("левый ⌘ не включает", #stdin == 0)
-- 2. правый ⌥ + левый ⌥ — сочетание, не включает
tap(0x40 | 0x20, { alt = true }); check("правый+левый ⌥ не включает", #stdin == 0)
-- 3. правый ⌥ + ⌘ — не включает
tap(0x40, { alt = true, cmd = true }); check("⌥+⌘ не включает", #stdin == 0)
-- 4. чистый тап правого ⌥ — старт
tap(0x40, { alt = true }); check("тап правого ⌥ → start", stdin[#stdin] == "start\n")
emit('{ev="start", device="MacBook"}')
-- 5. промежуточный текст в окно не идёт
emit('{ev="partial", text="Привет мир"}'); check("partial не вставляется", #posted == 0)
-- 6. тап правого ⌥ — стоп
tap(0x40, { alt = true }); check("второй тап → stop", stdin[#stdin] == "stop\n")
emit('{ev="stop", text="Привет мир. Проверка."}')
local dn, up = posted[1], posted[2]
check("буфер = весь текст", clip == "Привет мир. Проверка.")
check("⌘V: keycode 9, флаг cmd, вниз+вверх", dn and dn.code == 9 and dn.mods == "cmd" and dn.down == true and up and up.down == false)
check("в момент ⌘V буфер уже с текстом", dn and dn.clip == "Привет мир. Проверка.")
check("вставка одна, без печати", #posted == 2 and not posted[1].typed)
-- 7. стоп, когда впереди Finder — нет ⌘V, текст в буфере
posted = {}; front = "com.apple.finder"
watchFn(nil, 1, { bundleID = function() return front end }); flush()
tap(0x40, { alt = true }); emit('{ev="start"}'); tap(0x40, { alt = true }); emit('{ev="stop", text="Второй текст"}')
check("Finder: ⌘V не шлём", #posted == 0); check("Finder: текст в буфере", clip == "Второй текст")
-- 8. счётчик тапов: каждый чистый тап правого ⌥ считается
check("счётчик тапов = 4", M.taps == 4)
-- 9. проснулся, записи нет → демон перезапущен
local made, term = tasksMade, terminated or 0
wakeFn(7); flush()
check("после сна демон перезапущен", (terminated or 0) == term + 1 and tasksMade == made + 1)
-- 10. проснулся посреди записи → не трогаем
front = "com.apple.Notes"; watchFn(nil, 1, { bundleID = function() return front end })
tap(0x40, { alt = true }); emit('{ev="start"}')
made, term = tasksMade, terminated or 0
wakeFn(7); flush()
check("сон во время записи — демон не трогаем", (terminated or 0) == term and tasksMade == made)
check("isRecording() = true во время записи", M.isRecording() == true)
-- 11. стоп ушёл, демон молчит 120 с → снимаем «запись», перезапуск
made, term = tasksMade, terminated or 0
tap(0x40, { alt = true })                     -- стоп (запись шла с шага 10)
check("стоп отправлен", stdin[#stdin] == "stop\n")
advance(119); check("до 120 с ждём ответа демона", M.isRecording() == true)
advance(2)
check("120 с без stop → запись снята", M.isRecording() == false)
flush()
check("120 с без stop → демон перезапущен", (terminated or 0) == term + 1 and tasksMade == made + 1)
-- 12. ответ stop пришёл вовремя → страховка не срабатывает
tap(0x40, { alt = true }); emit('{ev="start"}'); tap(0x40, { alt = true })
made, term = tasksMade, terminated or 0
emit('{ev="stop", text="ок"}'); advance(200)
check("stop пришёл → страховка молчит", (terminated or 0) == term and tasksMade == made)
-- 13. замок обновления
tap(0x40, { alt = true }); emit('{ev="start"}')
check("во время записи замок не даём", M.beginUpdate() == "busy")
tap(0x40, { alt = true }); emit('{ev="stop", text="ок"}')
check("без записи замок даём", M.beginUpdate() == "ok")
local n = #stdin
tap(0x40, { alt = true })
check("под замком запись не начинается", #stdin == n and M.isRecording() == false)
advance(301)
tap(0x40, { alt = true })
check("через 5 мин замок снят сам", stdin[#stdin] == "start\n")
emit('{ev="start"}'); tap(0x40, { alt = true }); emit('{ev="stop", text="x"}')
-- 14. режим буфера: стоп в чужом окне → только буфер; вернулся — второй вставки нет
posted = {}
tap(0x40, { alt = true }); emit('{ev="start"}')
front = "com.apple.Safari"; watchFn(nil, 1, { bundleID = function() return front end })
tap(0x40, { alt = true }); emit('{ev="stop", text="Только буфер"}')
check("стоп в чужом окне: в буфере", clip == "Только буфер" and #posted == 0)
front = "com.apple.Notes"; watchFn(nil, 1, { bundleID = function() return front end }); flush()
check("вернулся в окно: повторной вставки нет", #posted == 0)
-- 15. второй тап до события start от демона (демон ещё грузится) — это стоп, не второй старт
local n0 = #stdin
tap(0x40, { alt = true }); tap(0x40, { alt = true })
check("тап-тап до ответа демона: start, затем stop", stdin[n0 + 1] == "start\n" and stdin[n0 + 2] == "stop\n")
emit('{ev="start"}'); emit('{ev="stop", text=""}')
-- 16. режим буфера: другое окно того же приложения — не цель
posted = {}; winId = 1
tap(0x40, { alt = true }); emit('{ev="start"}')
winId = 2
tap(0x40, { alt = true }); emit('{ev="stop", text="Окно два"}')
check("другое окно того же приложения: ⌘V не шлём", #posted == 0 and clip == "Окно два")
winId = 1
tap(0x40, { alt = true }); emit('{ev="start"}'); tap(0x40, { alt = true }); emit('{ev="stop", text="Окно один"}')
check("то же окно: ⌘V есть", #posted == 2)
-- 17. ошибка посреди записи — запись не сброшена, следующий тап = стоп
tap(0x40, { alt = true }); emit('{ev="start"}')
emit('{ev="error", msg="распознавание упало"}')
local n1 = #stdin
tap(0x40, { alt = true })
check("ошибка посреди записи: тап шлёт stop", stdin[n1 + 1] == "stop\n")
emit('{ev="stop", text="ок"}')
-- 18. тап правого ⌘ тоже включает и выключает
posted = {}; local n2 = #stdin
tap(0x10, { cmd = true })
check("тап правого ⌘ → start", stdin[n2 + 1] == "start\n")
emit('{ev="start"}'); tap(0x10, { cmd = true })
check("второй тап правого ⌘ → stop", stdin[n2 + 2] == "stop\n")
emit('{ev="stop", text="Правый команд"}')
-- 19. правый ⌘ + правый ⌥ разом — сочетание, не тап
local n3 = #stdin
tap(0x10 | 0x40, { cmd = true, alt = true })
check("правые ⌘+⌥ разом не включают", #stdin == n3)
check("по умолчанию: правый ⌘ — диктовка, правый ⌥ — истории", defaultsOk)
print(fails == 0 and "ВСЕ ЗЕЛЁНЫЕ" or ("ПРОВАЛОВ: " .. fails)); os.exit(fails == 0 and 0 or 1)
