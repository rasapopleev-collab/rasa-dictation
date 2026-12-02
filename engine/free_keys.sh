#!/bin/bash
# Освободить ПРАВЫЕ ⌘ и ⌥ под диктовку.
#   Punto Switcher — закрыть, убрать из автозапуска, отправить в Корзину (вернуть можно из Корзины).
#   RuSwitcher     — все его клавиши только ЛЕВОЙ стороной (как пункт «Только левая клавиша» в его настройках).
#   ChatGPT        — снять сочетания ⌥+Пробел (быстрый чат) и ⌥⇧1 (снимок окна).
# Старые настройки RuSwitcher и ChatGPT сохраняются в ~/.claude/logs/free-keys-<время>/ — вернуть: defaults import.
set -uo pipefail
G='\033[32m'; Y='\033[33m'; N='\033[0m'
ok()   { printf "  ${G}✓${N} %s\n" "$1"; }
note() { printf "  ${Y}!${N} %s\n" "$1"; }
BK="$HOME/.claude/logs/free-keys-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$BK"

quit_app() {  # $1 — имя процесса
  pgrep -xq "$1" || return 0
  osascript -e "tell application \"$1\" to quit" >/dev/null 2>&1
  for _i in 1 2 3 4 5; do pgrep -xq "$1" || return 0; sleep 1; done
  pkill -x "$1" 2>/dev/null; sleep 1
}

printf "\nОсвобождаю правые ⌘ и ⌥ под диктовку\n"

# ── Punto Switcher ──────────────────────────────────────────────────────────
found=0
for a in /Applications/*[Pp]unto*.app "$HOME/Applications/"*[Pp]unto*.app; do
  [ -d "$a" ] || continue; found=1
  name="$(basename "$a" .app)"
  quit_app "$name"
  osascript -e "tell application \"System Events\" to delete (every login item whose name contains \"unto\")" >/dev/null 2>&1
  for la in "$HOME/Library/LaunchAgents/"*[Pp]unto*.plist; do
    [ -f "$la" ] || continue
    launchctl bootout "gui/$(id -u)" "$la" 2>/dev/null
    mv "$la" "$HOME/.Trash/" 2>/dev/null
  done
  if osascript -e "tell application \"Finder\" to delete (POSIX file \"$a\" as alias)" >/dev/null 2>&1 \
     || mv "$a" "$HOME/.Trash/" 2>/dev/null; then
    ok "Punto Switcher — в Корзине и не запускается сам"
  else
    note "Punto Switcher не удалился сам: перетащи «$a» в Корзину (спросит пароль)"
  fi
done
[ $found = 0 ] && ok "Punto Switcher не установлен"

# ── RuSwitcher: только левые клавиши ────────────────────────────────────────
RS="com.ruswitcher.app"
if [ -d /Applications/RuSwitcher.app ] || [ -d "$HOME/Applications/RuSwitcher.app" ]; then
  defaults export "$RS" "$BK/ruswitcher.plist" 2>/dev/null
  for k in trigger switch case; do
    defaults write "$RS" "com.ruswitcher.${k}LeftOnly"  -bool true
    defaults write "$RS" "com.ruswitcher.${k}RightOnly" -bool false
  done
  if pgrep -xq RuSwitcher; then quit_app RuSwitcher; open -g -a RuSwitcher; fi
  ok "RuSwitcher — только левые ⌘ и ⌥ (правые свободны)"
  note "Если в RuSwitcher → «Хоткеи» стоит «Всегда раскладка» на ПРАВОМ ⌘ — поставь там левый"
else
  ok "RuSwitcher не установлен"
fi

# ── ChatGPT: снять ⌥-сочетания ──────────────────────────────────────────────
CG="com.openai.chat"
if [ -d /Applications/ChatGPT.app ] || [ -d "$HOME/Applications/ChatGPT.app" ]; then
  defaults export "$CG" "$BK/chatgpt.plist" 2>/dev/null
  was=0; pgrep -xq ChatGPT && was=1
  quit_app ChatGPT
  # KeyboardShortcuts: значение false = сочетание выключено (так делает кнопка «очистить» в настройках)
  defaults write "$CG" KeyboardShortcuts_toggleLauncher -bool false
  defaults write "$CG" KeyboardShortcuts_toggleAttachedLauncher -bool false
  [ $was = 1 ] && open -g -a ChatGPT
  ok "ChatGPT — сочетания ⌥+Пробел и ⌥⇧1 сняты"
else
  ok "ChatGPT не установлен"
fi
printf "  копия прежних настроек: %s\n" "$BK"
