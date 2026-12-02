#!/bin/bash
# Сторож диктовки: Hammerspoon должен жить. launchd зовёт при входе в систему и раз в 2 минуты.
# Демон распознавания поднимает сам Hammerspoon (свой сторож внутри, раз в 30 с).
HSAPP="$(cat "$HOME/RASA/dictation/hsapp" 2>/dev/null)"
[ -d "$HSAPP" ] || HSAPP="/Applications/Hammerspoon.app"
[ -d "$HSAPP" ] || exit 0
if ! pgrep -xq Hammerspoon; then
  echo "[$(date '+%F %T')] Hammerspoon не запущен → поднимаю"
  open -g -a "$HSAPP"
fi
exit 0
