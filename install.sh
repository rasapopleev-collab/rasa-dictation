#!/bin/bash
# Диктовка по тапу ПРАВОГО ⌥ (Option), вставка через буфер — установка на Mac.
# Кит «ноутбук» v4. Claude Code, Homebrew и права администратора не нужны.
# Локально: GigaAM v3 (русский) + silero-VAD. Интернет — только на установку и обновления.
#
#   bash install.sh            — поставить или доставить недостающее (повторять безопасно)
#   bash install.sh --check    — только проверить, что стоит и живёт
#   bash install.sh --update   — режим обновлятора: собрать, проверить, подменить, откатить при сбое
#
# Ничего чужого не удаляет: свои config.json и init.lua бэкапятся рядом (.bak-<стамп>).
# Переменные для стенда (обычному человеку не нужны):
#   DICT_TEST=1        — не трогать launchd, настройки Hammerspoon, окна и панели
#   DICT_APPS_DIR=…    — куда ставить Hammerspoon (по умолчанию /Applications)
#   DICT_HS=…          — путь к команде hs

set -uo pipefail

KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST="$HOME/RASA/dictation"
HSDIR="$HOME/RASA/hammerspoon"
HSCFG="$HOME/.hammerspoon"
BIN="$HOME/.local/bin"
LOGDIR="$HOME/.claude/logs"            # имя папки — наследство движка, Claude не нужен
TOOLS="$DEST/.tools"
PYDIR="$DEST/.python"
VENVS="$DEST/.venvs"
LADIR="$HOME/Library/LaunchAgents"
APPS="${DICT_APPS_DIR:-/Applications}"
TEST="${DICT_TEST:-0}"
PYVER="3.12"
STAMP="$(date +%Y%m%d-%H%M%S)"
GUARD_LABEL="com.rasa.dictation.guard"
UPDATE_LABEL="com.rasa.dictation.update"

ok()   { printf '  \033[32m✓\033[0m %s\n'  "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n'  "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n'  "$1"; }
step() { printf '\n\033[1m%s\033[0m\n' "$1"; }
die()  { bad "$1"; exit 1; }

MODE="install"
case "${1:-}" in
  --check)  MODE="check" ;;
  --update) MODE="update" ;;
  "") ;;
  *) echo "неизвестный ключ: $1"; exit 2 ;;
esac

export UV_PYTHON_INSTALL_DIR="$PYDIR"
export UV_PYTHON_PREFERENCE="only-managed"
export UV_NO_PROGRESS=1
UV="$TOOLS/uv"

# команда с пределом времени (в macOS нет timeout)
with_timeout() { local s="$1"; shift; perl -e 'alarm shift; exec @ARGV' "$s" "$@"; }

find_hs_app() {
  local dirs="/Applications $HOME/Applications"
  [ -n "${DICT_APPS_DIR:-}" ] && dirs="$DICT_APPS_DIR"     # стенд: искать только там
  for d in $dirs; do
    [ -d "$d/Hammerspoon.app" ] && { echo "$d/Hammerspoon.app"; return 0; }
  done
  return 1
}
HSAPP="$(find_hs_app || true)"
HS="${DICT_HS:-}"
[ -z "$HS" ] && [ -n "$HSAPP" ] && HS="$HSAPP/Contents/Frameworks/hs/hs"
# вопрос живому Hammerspoon; молчит дольше 8 с — считаем, что не ответил
# hs без запущенного Hammerspoon предлагает его запустить и ждёт ответа — не зовём
hsq() {
  [ -n "$HS" ] && [ -x "$HS" ] || return 1
  [ -n "${DICT_HS:-}" ] || pgrep -xq Hammerspoon || return 1
  with_timeout 8 "$HS" -c "$1" </dev/null 2>/dev/null
}
num() { case "$1" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }

# ── среда ───────────────────────────────────────────────────────────────────
OSV="$(sw_vers -productVersion)"; OSMAJ="${OSV%%.*}"
HWARM="$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)"
# M-чип и macOS 14+ — свежий onnxruntime; Intel и macOS 13 — совместимый набор
if [ -n "${DICT_REQ:-}" ]; then REQ="$DICT_REQ"
elif [ "$HWARM" = "1" ] && [ "$OSMAJ" -ge 14 ]; then REQ="$KIT/engine/requirements.txt"
else REQ="$KIT/engine/requirements-compat.txt"; fi

check_env() {
  [ "$(uname)" = "Darwin" ] || die "Это только для macOS."
  [ "$OSMAJ" -ge 13 ] || die "Нужен macOS 13 или новее (сейчас $OSV)."
  ok "macOS $OSV, $([ "$HWARM" = 1 ] && echo 'Apple Silicon' || echo 'Intel')"
  if ! dseditgroup -o checkmember -m "$(id -un)" admin >/dev/null 2>&1; then
    warn "учётка без прав администратора: на двух галочках (Универсальный доступ,"
    warn "Мониторинг ввода) macOS спросит имя и пароль администратора этого Мака"
  fi
}

# ── uv и Python: свои, в папке диктовки, без Homebrew и пароля ─────────────
ensure_uv() {
  if [ -x "$UV" ] && "$UV" --version >/dev/null 2>&1; then ok "uv: $("$UV" --version)"; return 0; fi
  local a; a="$([ "$HWARM" = 1 ] && echo aarch64 || echo x86_64)"
  local name="uv-$a-apple-darwin" url="https://github.com/astral-sh/uv/releases/latest/download"
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL --retry 3 -o "$tmp/$name.tar.gz" "$url/$name.tar.gz" || die "uv не скачался — проверь интернет и запусти снова"
  curl -fsSL --retry 3 -o "$tmp/$name.tar.gz.sha256" "$url/$name.tar.gz.sha256" || die "контрольная сумма uv не скачалась"
  local want got
  want="$(awk '{print $1}' "$tmp/$name.tar.gz.sha256")"
  got="$(shasum -a 256 "$tmp/$name.tar.gz" | awk '{print $1}')"
  [ -n "$want" ] && [ "$want" = "$got" ] || die "uv: контрольная сумма не сошлась"
  tar -xzf "$tmp/$name.tar.gz" -C "$tmp" || die "uv не распаковался"
  mkdir -p "$TOOLS"
  cp "$tmp/$name/uv" "$UV.new" && chmod +x "$UV.new" && mv -f "$UV.new" "$UV"
  ok "uv: $("$UV" --version)"
}

ensure_python() {
  "$UV" python install "$PYVER" >/dev/null 2>&1 || die "Python $PYVER не встал — проверь интернет"
  ok "Python $PYVER (свой, в $PYDIR)"
}

# venv под каждый набор пакетов: обновление строит новый рядом, старый живёт до подмены
VENV=""
build_venv() {
  local h; h="$( { cat "$REQ"; echo "py$PYVER"; } | shasum -a 256 | cut -c1-12)"
  VENV="$VENVS/$h"
  if [ -f "$VENV/.ok" ] && [ -x "$VENV/bin/python" ]; then ok "Python-окружение готово ($h)"; return 0; fi
  [ -d "$VENV" ] && rm -rf "$VENV"
  mkdir -p "$VENVS"
  "$UV" venv --quiet --python "$PYVER" "$VENV" || die "окружение не собралось"
  if ! "$UV" pip install --quiet --python "$VENV/bin/python" -r "$REQ"; then
    warn "точные версии не встали — ставлю без жёстких версий"
    grep -v '^#' "$REQ" | sed 's/==.*//' | grep -v '^$' > "$VENV/req-loose.txt"
    "$UV" pip install --quiet --python "$VENV/bin/python" -r "$VENV/req-loose.txt" || die "пакеты не встали"
  fi
  touch "$VENV/.ok"
  ok "Python-окружение собрано ($h, $(basename "$REQ"))"
}

ensure_models() {
  local probe='import onnx_asr
from huggingface_hub import hf_hub_download
onnx_asr.load_model("gigaam-v3-e2e-rnnt", providers=["CPUExecutionProvider"])
hf_hub_download("istupakov/silero-vad-onnx", "silero_vad.onnx")'
  if HF_HUB_OFFLINE=1 "$VENV/bin/python" -c "$probe" >/dev/null 2>&1; then ok "модели на месте"; return 0; fi
  echo "  качаю GigaAM v3 + silero-VAD (~1 ГБ, один раз)…"
  HF_HUB_DISABLE_PROGRESS_BARS=1 "$VENV/bin/python" -c "$probe" >/dev/null 2>&1 \
    || die "модели не скачались — проверь интернет и запусти снова"
  ok "модели скачаны, дальше работают без интернета"
}

# Самопроверка движка: распознать фразу из файла и поднять демон до «ready».
# $1 — python, $2 — папка движка. Микрофон не трогает.
selftest() {
  local py="$1" eng="$2" out
  out="$(HF_HUB_OFFLINE=1 with_timeout 180 "$py" - "$KIT/engine/selftest.wav" <<'PYEOF' 2>/dev/null
import sys, wave, numpy as np, onnx_asr
m = onnx_asr.load_model("gigaam-v3-e2e-rnnt", providers=["CPUExecutionProvider"])
with wave.open(sys.argv[1], "rb") as w:
    a = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
    print(m.recognize(a, sample_rate=w.getframerate()))
PYEOF
)"
  # без tr: в локали C (так живёт launchd) кириллица не меняет регистр
  case "$out" in
    *роверк*) ok "распознавание: «${out}»" ;;
    *) bad "распознавание не сработало: «${out}»"; return 1 ;;
  esac
  local tmp; tmp="$(mktemp -d)"
  cp "$eng/dictated.py" "$eng/playback_gate.py" "$tmp/"
  [ -f "$eng/config.json" ] && cp "$eng/config.json" "$tmp/"
  # демон грузит модели, шлёт ready, читает quit и выходит
  out="$(HF_HUB_OFFLINE=1 with_timeout 120 "$py" -u "$tmp/dictated.py" --selftest </dev/null 2>/dev/null | head -1)"
  rm -rf "$tmp"
  case "$out" in
    *'"ready"'*) ok "демон поднимается" ;;
    *) bad "демон не поднялся: «${out}»"; return 1 ;;
  esac
}

# ── раскладка файлов ────────────────────────────────────────────────────────
ENGINE_FILES="dictated.py playback_gate.py README.md selftest.wav update.sh guard.sh"
LUA_FILES="dictation_rcmd.lua dict_history.lua"

# любой сбой копирования → код 1 (обновление откатывается, установка останавливается)
put() { cp "$1" "$2.new" && mv -f "$2.new" "$2"; }
place_files() {
  mkdir -p "$DEST/sessions" "$HSDIR" "$HSCFG" "$BIN" "$LOGDIR" || return 1
  for f in $ENGINE_FILES; do put "$KIT/engine/$f" "$DEST/$f" || return 1; done
  chmod +x "$DEST/update.sh" "$DEST/guard.sh" || return 1
  if [ -f "$DEST/config.json" ]; then
    cmp -s "$KIT/engine/config.json" "$DEST/config.json" || cp "$DEST/config.json" "$DEST/config.json.bak-$STAMP"
    # свои настройки не трогаем; новые ключи движок берёт из умолчаний
  else
    cp "$KIT/engine/config.json" "$DEST/config.json"
  fi
  for f in $LUA_FILES; do put "$KIT/hammerspoon/$f" "$HSDIR/$f" || return 1; done
  put "$KIT/engine/dict" "$BIN/dict" && chmod +x "$BIN/dict" || return 1
  put "$KIT/update-url.txt" "$DEST/update-url" || return 1
  put "$KIT/install.sh" "$DEST/install-check.sh" || return 1
  ln -sfn "$VENV" "$DEST/.venv.new" && mv -fh "$DEST/.venv.new" "$DEST/.venv" 2>/dev/null \
    || { rm -f "$DEST/.venv"; ln -s "$VENV" "$DEST/.venv"; }
  put "$KIT/VERSION" "$DEST/VERSION" || return 1      # версия — последней: только после всех файлов
}

# снимок текущей версии — для отката, если новая не поднимется
# неполный снимок (нет места) — не подменяем вовсе: откат с обрезанного снимка хуже, чем ничего
snapshot() {
  local rb="$DEST/.rollback" f
  rm -rf "$rb"; mkdir -p "$rb/engine" "$rb/lua" || return 1
  for f in $ENGINE_FILES VERSION; do
    [ -e "$DEST/$f" ] || continue
    cp "$DEST/$f" "$rb/engine/" && cmp -s "$DEST/$f" "$rb/engine/$f" || return 1
  done
  for f in $LUA_FILES; do
    [ -e "$HSDIR/$f" ] || continue
    cp "$HSDIR/$f" "$rb/lua/" && cmp -s "$HSDIR/$f" "$rb/lua/$f" || return 1
  done
  if [ -e "$BIN/dict" ]; then cp "$BIN/dict" "$rb/dict" && cmp -s "$BIN/dict" "$rb/dict" || return 1; fi
  if [ -L "$DEST/.venv" ]; then readlink "$DEST/.venv" > "$rb/venv" || return 1; fi
  touch "$rb/.complete"
}

restore() {
  local rb="$DEST/.rollback" f fails=0
  [ -f "$rb/.complete" ] || { bad "снимка для отката нет"; return 1; }
  for f in "$rb"/engine/*; do [ -e "$f" ] && { cp "$f" "$DEST/" || fails=1; }; done
  for f in "$rb"/lua/*; do [ -e "$f" ] && { cp "$f" "$HSDIR/" || fails=1; }; done
  if [ -e "$rb/dict" ]; then cp "$rb/dict" "$BIN/dict" || fails=1; fi
  if [ -s "$rb/venv" ]; then ln -sfn "$(cat "$rb/venv")" "$DEST/.venv" || fails=1; fi
  [ $fails = 0 ] && ok "откат на $(cat "$DEST/VERSION" 2>/dev/null)" || bad "откат прошёл не полностью"
  return $fails
}

# старый установщик клал настоящий .venv — переносим его в .venvs, чтобы стал ссылкой
adopt_old_venv() {
  if [ -d "$DEST/.venv" ] && [ ! -L "$DEST/.venv" ]; then
    mkdir -p "$VENVS"; mv "$DEST/.venv" "$VENVS/legacy-$STAMP"
  fi
}

prune_venvs() {
  local keep_a keep_b
  keep_a="$(readlink "$DEST/.venv" 2>/dev/null)"; keep_b="$(cat "$DEST/.rollback/venv" 2>/dev/null)"
  for v in "$VENVS"/*; do
    [ -d "$v" ] || continue
    [ "$v" = "$keep_a" ] || [ "$v" = "$keep_b" ] || rm -rf "$v"
  done
}

link_hammerspoon() {
  for f in $LUA_FILES; do ln -sfn "$HSDIR/$f" "$HSCFG/$f"; done
  if [ ! -e "$HSCFG/init.lua" ]; then
    cp "$KIT/hammerspoon/init-dictation.lua" "$HSCFG/init.lua"
    ok "создал $HSCFG/init.lua"
  else
    local need_dict=0 need_hist=0
    grep -q "dictation_rcmd" "$HSCFG/init.lua" || need_dict=1
    grep -q "dict_history"   "$HSCFG/init.lua" || need_hist=1
    if [ $need_dict = 1 ] || [ $need_hist = 1 ]; then
      cp "$HSCFG/init.lua" "$HSCFG/init.lua.bak-$STAMP"
      {
        echo ""
        echo "-- Диктовка (добавлено установщиком $STAMP)"
        grep -q 'require("hs.ipc")' "$HSCFG/init.lua" || echo 'require("hs.ipc")'
        grep -q 'hs.autoLaunch'     "$HSCFG/init.lua" || echo 'hs.autoLaunch(true)'
        [ $need_dict = 1 ] && echo 'dictation = require("dictation_rcmd").start()     -- тап правого ⌘ / ⌃⌥⌘D'
        [ $need_hist = 1 ] && echo 'dictHistory = require("dict_history").start()      -- история: тап правого ⌥ / ⌃⌥⌘H'
      } >> "$HSCFG/init.lua"
      warn "дописал строки в твой init.lua (копия: init.lua.bak-$STAMP)"
    else
      ok "init.lua уже подключает диктовку"
    fi
  fi
}

# ── Hammerspoon: скачать с GitHub, проверить подпись Apple ─────────────────
ensure_hammerspoon() {
  if [ -n "$HSAPP" ]; then ok "Hammerspoon: $HSAPP"; return 0; fi
  local tmp url; tmp="$(mktemp -d)"
  url="$(curl -fsSL https://api.github.com/repos/Hammerspoon/hammerspoon/releases/latest 2>/dev/null \
        | grep -o '"browser_download_url": *"[^"]*\.zip"' | head -1 | cut -d'"' -f4)"   # без python: на чистом Маке он — заглушка CLT
  [ -z "$url" ] && url="https://github.com/Hammerspoon/hammerspoon/releases/download/1.1.1/Hammerspoon-1.1.1.zip"
  curl -fsSL --retry 3 -o "$tmp/hs.zip" "$url" || die "Hammerspoon не скачался — проверь интернет"
  ditto -x -k "$tmp/hs.zip" "$tmp/x" || die "Hammerspoon не распаковался"
  codesign --verify --deep --strict "$tmp/x/Hammerspoon.app" 2>/dev/null || die "подпись Hammerspoon не прошла проверку"
  local target="$APPS"
  if ! mkdir -p "$target" 2>/dev/null || ! [ -w "$target" ]; then target="$HOME/Applications"; mkdir -p "$target"; fi
  ditto "$tmp/x/Hammerspoon.app" "$target/Hammerspoon.app" || die "Hammerspoon не скопировался в $target"
  rm -rf "$tmp"
  HSAPP="$target/Hammerspoon.app"
  [ -z "${DICT_HS:-}" ] && HS="$HSAPP/Contents/Frameworks/hs/hs"
  ok "Hammerspoon $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$HSAPP/Contents/Info.plist") → $HSAPP"
}

hammerspoon_prefs() {
  [ "$TEST" = 1 ] && return 0
  # сам обновляется (Sparkle), без окна в доке
  defaults write org.hammerspoon.Hammerspoon SUEnableAutomaticChecks -bool true
  defaults write org.hammerspoon.Hammerspoon SUAutomaticallyUpdate -bool true
  defaults write org.hammerspoon.Hammerspoon MJShowDockIconKey -bool false
  ok "Hammerspoon обновляется сам"
}

# ── фоновые службы: сторож и обновлятор ────────────────────────────────────
write_agent() {  # $1 метка, $2 скрипт, $3 ключ расписания (xml)
  cat > "$LADIR/$1.plist" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$1</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$2</string></array>
  $3
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
  <key>Nice</key><integer>10</integer>
  <key>StandardOutPath</key><string>$LOGDIR/$1.log</string>
  <key>StandardErrorPath</key><string>$LOGDIR/$1.log</string>
</dict>
</plist>
XML
  plutil -lint "$LADIR/$1.plist" >/dev/null || die "plist $1 с ошибкой"
}

install_agents() {
  mkdir -p "$LADIR" "$LOGDIR"
  echo "$HSAPP" > "$DEST/hsapp"
  write_agent "$GUARD_LABEL"  "$DEST/guard.sh" \
    '<key>RunAtLoad</key><true/><key>StartInterval</key><integer>120</integer>'
  write_agent "$UPDATE_LABEL" "$DEST/update.sh" \
    '<key>RunAtLoad</key><true/><key>StartInterval</key><integer>21600</integer>'
  [ "$TEST" = 1 ] && { ok "службы записаны (стенд: launchd не трогаю)"; return 0; }
  local uid; uid="$(id -u)"
  for l in "$GUARD_LABEL" "$UPDATE_LABEL"; do
    launchctl bootout "gui/$uid/$l" 2>/dev/null
    launchctl bootstrap "gui/$uid" "$LADIR/$l.plist" 2>/dev/null || launchctl load -w "$LADIR/$l.plist" 2>/dev/null
    launchctl print "gui/$uid/$l" >/dev/null 2>&1 && ok "служба $l" || bad "служба $l не встала"
  done
}

ensure_path() {
  [ -n "$HSAPP" ] && ln -sfn "$HSAPP/Contents/Frameworks/hs/hs" "$BIN/hs"
  case ":$PATH:" in
    *":$BIN:"*) ;;
    *) grep -qs '.local/bin' "$HOME/.zshrc" || echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.zshrc" ;;
  esac
}

# ── живой Hammerspoon ───────────────────────────────────────────────────────
start_hammerspoon() {
  [ "$TEST" = 1 ] && return 0
  pgrep -xq Hammerspoon || open -g -a "$HSAPP"
  for i in $(seq 1 20); do hsq 'return 1' >/dev/null && return 0; sleep 1; done
  return 1
}

reload_hammerspoon() {
  hsq 'hs.timer.doAfter(0.2, hs.reload); return 1' >/dev/null
  sleep 3
}

# демон поднялся в новом Hammerspoon? (стартует через 5 с после загрузки)
daemon_alive() {
  local i
  for i in $(seq 1 "${DICT_ALIVE_WAIT:-30}"); do
    [ -n "${DICT_HS:-}" ] || pgrep -xq Hammerspoon || return 1
    case "$(hsq 'return dictation and dictation.status() or "нет"')" in *"демон=true"*) return 0 ;; esac
    sleep 1
  done
  return 1
}

# Замок перед подменой: Hammerspoon перестаёт начинать записи до перезагрузки.
# 0 — можно подменять; 1 — идёт запись или Hammerspoon жив, но не ответил (отложить).
take_update_lock() {
  local r
  r="$(hsq 'if not dictation then return "nodict" end
            if dictation.beginUpdate then return dictation.beginUpdate() end
            return dictation.isRecording and dictation.isRecording() and "busy" or "ok"')"
  case "$r" in
    ok|nodict) return 0 ;;
    busy) return 1 ;;
  esac
  # не ответил: Hammerspoon не запущен — подменяем (подхватит при старте); запущен — откладываем
  if [ -z "${DICT_HS:-}" ] && ! pgrep -xq Hammerspoon; then return 0; fi
  return 1
}

# ── разрешения: ведём человека за руку ─────────────────────────────────────
permissions() {
  [ "$TEST" = 1 ] && return 0
  step "Разрешения macOS — три галочки руками (macOS не даёт поставить их программе)"
  echo "  Открою панель — включи там Hammerspoon. Я жду и сам увижу, когда готово."
  if [ "$(hsq 'return tostring(hs.accessibilityState())')" != "true" ]; then
    echo "  1) Универсальный доступ — чтобы вставлять текст"
    hsq 'return tostring(hs.accessibilityState(true))' >/dev/null
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    for i in $(seq 1 300); do [ "$(hsq 'return tostring(hs.accessibilityState())')" = "true" ] && break; sleep 2; done
  fi
  [ "$(hsq 'return tostring(hs.accessibilityState())')" = "true" ] && ok "Универсальный доступ" || warn "Универсальный доступ ещё не включён"

  echo "  2) Микрофон — нажми «Разрешить» в окне, которое появится"
  hsq 'return tostring(hs.microphoneState(true))' >/dev/null
  for i in $(seq 1 90); do [ "$(hsq 'return tostring(hs.microphoneState(false))')" = "true" ] && break; sleep 2; done
  [ "$(hsq 'return tostring(hs.microphoneState(false))')" = "true" ] && ok "Микрофон" || {
    warn "Микрофон не разрешён — открываю панель"
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"; }

  echo "  3) Мониторинг ввода — чтобы ловить правые ⌘ и ⌥"
  open "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
  reload_hammerspoon
  local before; before="$(num "$(hsq 'return dictation.taps')")"
  echo "     Включи Hammerspoon в списке, потом тапни ПРАВЫЙ ⌘ два раза подряд, ничего не говоря."
  echo "     macOS попросит «Выйти и открыть снова» — нажми."
  local i n
  for i in $(seq 1 300); do
    n="$(num "$(hsq 'return dictation.taps')")"
    # Hammerspoon перезапустился — счётчик начался с нуля
    [ "$n" -lt "$before" ] && before=0
    [ "$n" -ge $(( before + 2 )) ] && break
    sleep 2
  done
  n="$(num "$(hsq 'return dictation.taps')")"
  [ "$n" -ge 1 ] && ok "правый ⌘ ловится" || warn "тапы правого ⌘ не дошли — проверь «Мониторинг ввода» и перезапусти Hammerspoon"
}

# ── проверка состояния ──────────────────────────────────────────────────────
check() {
  step "Состояние"
  local fails=0
  t() { if eval "$2"; then ok "$1"; else bad "$1"; fails=$((fails+1)); fi; }
  t "версия $(cat "$DEST/VERSION" 2>/dev/null || echo '?')" '[ -f "$DEST/VERSION" ]'
  t "движок" '[ -f "$DEST/dictated.py" ]'
  t "Python-окружение" '[ -x "$DEST/.venv/bin/python" ] && [ -f "$DEST/.venv/.ok" ]'
  t "Hammerspoon установлен" '[ -n "$HSAPP" ]'
  t "Hammerspoon-часть подключена" '[ -e "$HSCFG/dictation_rcmd.lua" ] && grep -q dictation_rcmd "$HSCFG/init.lua"'
  t "утилита dict" '[ -x "$BIN/dict" ]'
  t "модель GigaAM скачана" 'ls -d "$HOME/.cache/huggingface/hub/models--istupakov--gigaam-v3-onnx" >/dev/null 2>&1'
  t "сторож и обновлятор записаны" '[ -f "$LADIR/$GUARD_LABEL.plist" ] && [ -f "$LADIR/$UPDATE_LABEL.plist" ]'
  if [ "$TEST" != 1 ]; then
    t "сторож работает" 'launchctl print "gui/$(id -u)/$GUARD_LABEL" >/dev/null 2>&1'
    t "обновлятор работает" 'launchctl print "gui/$(id -u)/$UPDATE_LABEL" >/dev/null 2>&1'
    t "Hammerspoon запущен" 'pgrep -xq Hammerspoon'
    t "Универсальный доступ" '[ "$(hsq "return tostring(hs.accessibilityState())")" = "true" ]'
    t "Микрофон" '[ "$(hsq "return tostring(hs.microphoneState(false))")" = "true" ]'
    t "демон диктовки жив" 'daemon_alive'
  fi
  [ $fails = 0 ] && ok "всё в порядке" || bad "проблем: $fails"
  return $fails
}

# ════════════════════════════════════════════════════════════════════════════
case "$MODE" in
check)
  check; exit $? ;;

update)
  # Обновление: всё новое собирается рядом и проверяется ДО подмены.
  # Сбой на любом шаге до подмены — старая версия не тронута.
  # Сбой после подмены (Hammerspoon не поднял демон) — откат на снимок.
  echo "[$STAMP] обновление → $(cat "$KIT/VERSION")"
  check_env
  [ -f "$DEST/VERSION" ] || die "диктовка не установлена — обновлять нечего"
  ensure_uv; ensure_python; build_venv; ensure_models
  selftest "$VENV/bin/python" "$KIT/engine" || die "самопроверка новой версии не прошла — остаюсь на старой"
  if ! take_update_lock; then echo "идёт запись или Hammerspoon занят — обновлю в следующий раз"; exit 75; fi
  adopt_old_venv
  snapshot || die "снимок для отката не записался (мало места?) — ничего не меняю"
  if ! place_files; then
    bad "подмена файлов не удалась — откат"; restore; exit 1
  fi
  link_hammerspoon >/dev/null; ensure_path
  [ "$TEST" = 1 ] || { echo "$HSAPP" > "$DEST/hsapp"; }
  # Hammerspoon отвечает — перечитать код и убедиться, что демон поднялся;
  # не отвечает (выключен) — новая версия подхватится при его старте
  if hsq 'return 1' >/dev/null; then
    reload_hammerspoon
    if ! daemon_alive; then
      bad "новая версия не подняла демон — откат"
      restore; reload_hammerspoon
      daemon_alive && warn "откатился на $(cat "$DEST/VERSION")" || bad "после отката демон тоже не жив"
      exit 1
    fi
  fi
  prune_venvs
  ok "обновлено до $(cat "$DEST/VERSION")"
  exit 0 ;;

install)
  step "1. Проверка Мака";           check_env
  step "2. Hammerspoon";             ensure_hammerspoon; hammerspoon_prefs
  step "3. Python (свой, ~400 МБ)";  ensure_uv; ensure_python; build_venv
  step "4. Модели распознавания";    ensure_models
  step "5. Самопроверка движка";     selftest "$VENV/bin/python" "$KIT/engine" || die "движок не прошёл самопроверку"
  step "6. Раскладка файлов";        adopt_old_venv; place_files || die "файлы не разложились (нет места или прав?)"; ensure_path; link_hammerspoon; ok "файлы на месте"
  step "7. Автозапуск, сторож, автообновление"; install_agents
  if [ "$TEST" != 1 ]; then
    start_hammerspoon || warn "Hammerspoon не ответил — открой его из Программ"
    reload_hammerspoon
  fi
  permissions
  check
  step "Готово"
  cat <<TXT
  Тапни ПРАВЫЙ ⌘ (Command), скажи фразу, тапни ещё раз — текст ляжет в буфер
  и вставится туда, где стоит курсор. Полоска внизу экрана показывает запись.

  После перезагрузки всё поднимается само. Обновления ставятся сами,
  с проверкой; если новая версия не заработает — вернётся старая.

  Все прошлые диктовки — ⌃⌥⌘H. Пульт в новом Терминале: dict, dict copy, dict status.
TXT
  ;;
esac
