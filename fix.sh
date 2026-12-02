#!/bin/bash
# Диктовка: поставить или починить ОДНОЙ командой.
#   curl -fsSL https://raw.githubusercontent.com/rasapopleev-collab/rasa-dictation/main/fix.sh | bash
# Нет диктовки — скачает последнюю версию и поставит. Есть — проверит всё по шагам,
# откроет ровно ту панель настроек, где не хватает галочки, перезапустит и проверит клавишу.
# Галочки разрешений macOS ставит только человек — это защита системы.

set -uo pipefail
REPO="rasapopleev-collab/rasa-dictation"
DEST="$HOME/RASA/dictation"

G='\033[32m'; Y='\033[33m'; R='\033[31m'; B='\033[1m'; N='\033[0m'
ok()   { printf "  ${G}✓${N} %s\n" "$1"; }
todo() { printf "\n  ${Y}${B}👉 %s${N}\n" "$1"; }
bad()  { printf "  ${R}✗${N} %s\n" "$1"; }
say()  { printf "\n${B}%s${N}\n" "$1"; }
with_timeout() { local s="$1"; shift; perl -e 'alarm shift; exec @ARGV' "$s" "$@"; }

# всё тело — в функции: при «curl | bash» bash сначала дочитает скрипт целиком
install_fresh() {
  say "Диктовки ещё нет — ставлю последнюю версию (10–15 минут, нужен интернет)"
  T="$(mktemp -d)"
  M="$(curl -fsSL "https://github.com/$REPO/releases/latest/download/manifest.json")" || { bad "нет интернета или GitHub не отвечает"; exit 1; }
  U="$(printf '%s' "$M" | grep -o '"url": *"[^"]*"' | cut -d'"' -f4)"
  S="$(printf '%s' "$M" | grep -o '"sha256": *"[^"]*"' | cut -d'"' -f4)"
  curl -fsSL -o "$T/kit.zip" "$U" || { bad "архив не скачался"; exit 1; }
  [ "$(shasum -a 256 "$T/kit.zip" | awk '{print $1}')" = "$S" ] || { bad "архив битый — запусти ещё раз"; exit 1; }
  ditto -x -k "$T/kit.zip" "$T/x" && bash "$T/x/rasa-dictation/install.sh" </dev/tty
  exit $?
}

main() {
# ── 0. диктовки нет или установка не дошла до конца → поставить ────────────
[ -f "$DEST/VERSION" ] && [ -x "$DEST/.venv/bin/python" ] || install_fresh

# ── Hammerspoon ─────────────────────────────────────────────────────────────
HSAPP="$(cat "$DEST/hsapp" 2>/dev/null)"
[ -d "$HSAPP" ] || HSAPP="/Applications/Hammerspoon.app"
[ -d "$HSAPP" ] || HSAPP="$HOME/Applications/Hammerspoon.app"
[ -d "$HSAPP" ] || { bad "Hammerspoon не найден — ставлю заново"; install_fresh; }
HS="$HSAPP/Contents/Frameworks/hs/hs"
hsq() { pgrep -xq Hammerspoon || return 1; with_timeout 8 "$HS" -c "$1" </dev/null 2>/dev/null; }
num() { case "$1" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }

wait_hs() {  # поднять Hammerspoon и дождаться, что он отвечает
  pgrep -xq Hammerspoon || open -g -a "$HSAPP"
  local i; for i in $(seq 1 30); do [ "$(hsq 'return 1')" = "1" ] && return 0; sleep 1; done
  return 1
}

say "1/4 Hammerspoon"
if wait_hs; then ok "запущен и отвечает"; else
  killall Hammerspoon 2>/dev/null; sleep 2; open -g -a "$HSAPP"
  wait_hs && ok "перезапущен" || { bad "Hammerspoon не отвечает — перезагрузи Мак и запусти эту команду ещё раз"; exit 1; }
fi
[ "$(hsq 'return tostring(dictation ~= nil)')" = "true" ] || { hsq 'hs.timer.doAfter(0.2, hs.reload); return 1' >/dev/null; sleep 4; wait_hs; }

say "2/4 Универсальный доступ (вставка текста)"
if [ "$(hsq 'return tostring(hs.accessibilityState())')" = "true" ]; then ok "включён"; else
  hsq 'return tostring(hs.accessibilityState(true))' >/dev/null
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
  todo "Включи переключатель у Hammerspoon в открывшейся панели (спросит пароль от Мака). Нет в списке — «+» → Программы → Hammerspoon."
  for i in $(seq 1 150); do [ "$(hsq 'return tostring(hs.accessibilityState())')" = "true" ] && break; sleep 2; done
  [ "$(hsq 'return tostring(hs.accessibilityState())')" = "true" ] && ok "включён" || { bad "не включён — включи и запусти команду ещё раз"; exit 1; }
fi

say "3/4 Микрофон"
if [ "$(hsq 'return tostring(hs.microphoneState(false))')" = "true" ]; then ok "разрешён"; else
  hsq 'return tostring(hs.microphoneState(true))' >/dev/null
  todo "Нажми «Разрешить» в окне про микрофон. Окна нет — включи Hammerspoon в открывшейся панели «Микрофон»."
  sleep 3
  [ "$(hsq 'return tostring(hs.microphoneState(false))')" = "true" ] || open "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
  for i in $(seq 1 90); do [ "$(hsq 'return tostring(hs.microphoneState(false))')" = "true" ] && break; sleep 2; done
  [ "$(hsq 'return tostring(hs.microphoneState(false))')" = "true" ] && ok "разрешён" || { bad "микрофон не разрешён — разреши и запусти команду ещё раз"; exit 1; }
fi

say "4/4 Клавиша правый ⌘"
hsq 'hs.timer.doAfter(0.2, hs.reload); return 1' >/dev/null; sleep 4; wait_hs
before="$(num "$(hsq 'return dictation.taps')")"
todo "Тапни ПРАВЫЙ ⌘ (Command) два раза подряд, ничего не говоря."
got=0
for i in $(seq 1 15); do
  [ "$(num "$(hsq 'return dictation.taps')")" -ge $((before + 2)) ] && { got=1; break; }; sleep 1
done
if [ $got = 0 ]; then
  # клавиши не доходят → нужен «Мониторинг ввода»: вызываем запрос macOS и открываем панель
  hsq '_G.__imt = hs.eventtap.new({hs.eventtap.event.types.keyDown}, function() return false end)
       _G.__imt:start(); hs.timer.doAfter(5, function() if _G.__imt then _G.__imt:stop(); _G.__imt = nil end end)
       return 1' >/dev/null
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
  sleep 1; open -R "$HSAPP"
  todo "Нужен «Мониторинг ввода». В открывшейся панели включи Hammerspoon. Его нет в списке — ПЕРЕТАЩИ значок Hammerspoon из окна Finder в этот список (или «+» → Программы → Hammerspoon). Спросит «Выйти и открыть снова» — нажми."
  todo "Потом тапни ПРАВЫЙ ⌘ два раза подряд."
  for i in $(seq 1 300); do
    wait_hs >/dev/null 2>&1
    n="$(num "$(hsq 'return dictation.taps')")"
    [ "$n" -lt "$before" ] && before=0
    [ "$n" -ge $((before + 2)) ] && { got=1; break; }
    sleep 2
  done
fi
[ $got = 1 ] && ok "правый ⌘ ловится" || { bad "тапы не доходят — проверь «Мониторинг ввода» и запусти команду ещё раз"; exit 1; }

# движок распознавания
alive=0
for i in $(seq 1 30); do case "$(hsq 'return dictation.status()')" in *"демон=true"*) alive=1; break ;; esac; sleep 1; done
[ $alive = 1 ] || { hsq 'dictation.restart(); return 1' >/dev/null; sleep 8; case "$(hsq 'return dictation.status()')" in *"демон=true"*) alive=1 ;; esac; }
[ $alive = 1 ] && ok "распознавание готово" || { bad "движок не поднялся — перезагрузи Мак и запусти команду ещё раз"; exit 1; }

printf "\n${G}${B}✅ ДИКТОВКА РАБОТАЕТ.${N} Тапни правый ⌘, скажи фразу, тапни ещё раз — текст вставится и останется в буфере.\n\n"
}

main
