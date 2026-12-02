#!/bin/bash
# Системный стенд кита: чистая установка в песочнице → проверка → сценарии обновления → сторож.
# Живой Hammerspoon, launchd и настройки Мака не трогает (DICT_TEST=1, поддельный hs).
#   bash tests/test_system.sh          — всё (uv, Python и Hammerspoon качаются по-настоящему)
#   COMPAT=1 bash tests/test_system.sh — плюс сборка совместимого набора (onnxruntime 1.23.2)
# Модели берутся из кэша этого Мака (ссылкой), чтобы не качать 1 ГБ.
set -uo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
SB="$(mktemp -d /tmp/dict-sb.XXXXXX)"
export HOME="$SB/home"; mkdir -p "$HOME/.cache"
[ -d "/Users/$(id -un)/.cache/huggingface" ] && ln -s "/Users/$(id -un)/.cache/huggingface" "$HOME/.cache/huggingface"
export DICT_TEST=1 DICT_APPS_DIR="$SB/apps" DICT_HS="$SB/fake-hs" DICT_ALIVE_WAIT=2
DEST="$HOME/RASA/dictation"; ULOG="$HOME/.claude/logs/dictation-update.log"
PASS=0; FAIL=0
check() { if eval "$2"; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi; }

# поддельный hs: отвечает по файлам состояния
echo false > "$SB/hs-rec"; echo true > "$SB/hs-alive"
cat > "$SB/fake-hs" <<EOF
#!/bin/bash
q="\$*"
case "\$q" in
  *beginUpdate*) [ "\$(cat "$SB/hs-rec")" = true ] && echo busy || echo ok ;;
  *status*)      echo "режим=rec демон=\$(cat "$SB/hs-alive")" ;;
  *)             echo 1 ;;
esac
EOF
chmod +x "$SB/fake-hs"

echo "── 1. чистая установка (песочница $SB)"
t0=$(date +%s)
bash "$KIT/install.sh" > "$SB/install.log" 2>&1; rc=$?
echo "   установка: код $rc, $(( $(date +%s) - t0 )) с"
[ $rc = 0 ] || { echo "FAIL установка упала — дальше проверять нечего:"; tail -5 "$SB/install.log"; exit 1; }
check "установщик код 0"                 '[ $rc = 0 ]'
check "Hammerspoon скачан и подписан"     'codesign --verify --deep --strict "$SB/apps/Hammerspoon.app" 2>/dev/null'
check "свой uv"                          '[ -x "$DEST/.tools/uv" ]'
check "свой Python 3.12"                 '"$DEST/.venv/bin/python" -c "import sys; assert sys.version_info[:2]==(3,12)"'
check ".venv — ссылка на собранный набор" '[ -L "$DEST/.venv" ] && [ -f "$DEST/.venv/.ok" ]'
check "версия записана"                  '[ "$(cat "$DEST/VERSION")" = "$(cat "$KIT/VERSION")" ]'
check "самотест распознал фразу"         'grep -q "распознавание: «Проверка" "$SB/install.log"'
check "демон поднимался"                 'grep -q "демон поднимается" "$SB/install.log"'
check "сторож и обновлятор: plist валидны" 'plutil -lint "$HOME/Library/LaunchAgents/com.rasa.dictation.guard.plist" "$HOME/Library/LaunchAgents/com.rasa.dictation.update.plist" >/dev/null'
check "init.lua включает автозапуск"     'grep -q "hs.autoLaunch(true)" "$HOME/.hammerspoon/init.lua"'
check "lua подключён ссылками"           '[ -L "$HOME/.hammerspoon/dictation_rcmd.lua" ] && [ -f "$HOME/RASA/hammerspoon/dictation_rcmd.lua" ]'
check "адрес обновлений записан"         '[ -s "$DEST/update-url" ]'
check "dict check живёт рядом"           '[ -f "$DEST/install-check.sh" ]'

echo "── 2. повторная установка поверх (идемпотентность)"
echo '{"stop_after": 25}' > "$DEST/config.json"
bash "$KIT/install.sh" > "$SB/install2.log" 2>&1; rc=$?
check "повтор: код 0"                    '[ $rc = 0 ]'
check "повтор: свой config.json цел"     'grep -q "\"stop_after\": 25" "$DEST/config.json"'
check "повтор: окружение не пересобрано" 'grep -q "Python-окружение готово" "$SB/install2.log"'

echo "── 3. проверка состояния"
bash "$DEST/install-check.sh" --check > "$SB/check.log" 2>&1; rc=$?
check "--check код 0"                    '[ $rc = 0 ]'

echo "── 4. обновления"
SRV="$SB/srv"; mkdir -p "$SRV"
# сервер обновлений — папка по file:// (curl обновлятора читает её тем же кодом,
# что и https; локальный порт песочница окна Claude не пускает)
export DICT_UPDATE_URL="file://$SRV/manifest.json"
# выпуск версии: $1 версия, $2 порча (none|syntax), $3 sha (auto|bad)
release() {
  local v="$1" d="$SB/rel/$1/rasa-dictation"
  rm -rf "$SB/rel/$1"; mkdir -p "$d"
  ( cd "$KIT" && tar --exclude=./tests --exclude=./tools --exclude=./dist -cf - . ) | tar -xf - -C "$d"
  echo "$v" > "$d/VERSION"; echo "маркер $v" >> "$d/engine/README.md"
  [ "$2" = syntax ] && echo "this is not python (" >> "$d/engine/dictated.py"
  [ "$2" = model ] && perl -0pi -e 's/(    def _load_models\(self\) -> None:\n)/$1        raise RuntimeError("стенд: модель не грузится")\n/' "$d/engine/dictated.py"
  ( cd "$SB/rel/$1" && rm -f "$SRV/kit-$v.zip" && zip -q -r -X "$SRV/kit-$v.zip" rasa-dictation )
  local sha; sha="$(shasum -a 256 "$SRV/kit-$v.zip" | awk '{print $1}')"
  [ "$3" = bad ] && sha="0000"
  printf '{"version":"%s","url":"file://%s/kit-%s.zip","sha256":"%s"}' "$v" "$SRV" "$v" "$sha" > "$SRV/manifest.json"
}
# как launchd: пустое окружение, локаль C, короткий PATH
# как launchd: локаль C и короткий PATH (env -i не годится: срезает сеть песочницы)
export DICT_NO_DELAY=1
upd() { LC_ALL=C LANG=C PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/bash "$DEST/update.sh" </dev/null >/dev/null 2>&1; }
cur() { cat "$DEST/VERSION"; }
V0="$(cur)"
check "версия до обновлений известна" '[ -n "$V0" ]'

release "2000.01.01-1" none auto; upd
check "старая версия на сервере — не ставим" '[ "$(cur)" = "$V0" ]'
release "$V0" none auto; upd
check "та же версия — ничего не делаем"      '[ "$(cur)" = "$V0" ]'
release "2099.01.01-1" none bad; upd
check "битая sha256 — не ставим"             '[ "$(cur)" = "$V0" ] && grep -q "контрольная сумма не сошлась" "$ULOG"'
release "2099.01.01-1" none auto; upd
check "новая версия встала"                  '[ "$(cur)" = "2099.01.01-1" ] && grep -q "маркер 2099.01.01-1" "$DEST/README.md"'
check "снимок для отката есть"               '[ "$(cat "$DEST/.rollback/engine/VERSION")" = "$V0" ]'
check "окружение переиспользовано"           '[ "$(ls "$DEST/.venvs" | wc -l | tr -d " ")" = 1 ]'
echo true > "$SB/hs-rec"; release "2099.01.02-1" none auto; upd
check "идёт запись — обновление отложено"    '[ "$(cur)" = "2099.01.01-1" ] && grep -q "идёт запись" "$ULOG"'
printf '#!/bin/bash\nsleep 30\n' > "$SB/hang-hs"; chmod +x "$SB/hang-hs"
DICT_HS="$SB/hang-hs" upd
check "Hammerspoon завис — обновление отложено" '[ "$(cur)" = "2099.01.01-1" ]'
echo false > "$SB/hs-rec"
release "2099.01.03-1" syntax auto
upd; upd; upd
check "сломанная версия не встала (3 попытки)" '[ "$(cur)" = "2099.01.01-1" ] && grep -q "2099.01.03-1 3" "$DEST/.update-failed"'
n1=$(grep -c "есть 2099.01.03-1" "$ULOG"); upd; n2=$(grep -c "есть 2099.01.03-1" "$ULOG")
check "после 3 провалов эту версию не трогаем" '[ "$n1" = "$n2" ]'
check "после провалов движок старой версии цел" '"$DEST/.venv/bin/python" -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$DEST/dictated.py"'
rm -f "$DEST/.update-failed"
release "2099.01.05-1" model auto; upd
check "модели не грузятся в новой версии — не ставим" '[ "$(cur)" = "2099.01.01-1" ] && grep -q "2099.01.05-1 1" "$DEST/.update-failed"'
echo false > "$SB/hs-alive"; release "2099.01.04-1" none auto; upd
check "демон не поднялся — откат на прошлую"  '[ "$(cur)" = "2099.01.01-1" ] && grep -q "маркер 2099.01.01-1" "$DEST/README.md"'
echo true > "$SB/hs-alive"
mv "$SRV" "$SRV.off"; upd; rc=$?
check "сервер лежит — тихо выходим, код 0"   '[ $rc = 0 ] && [ "$(cur)" = "2099.01.01-1" ]'
check "замок обновлятора снят"               '[ ! -d "$DEST/.update.lock" ]'
check "временная папка убрана"               '[ ! -d "$DEST/.staging" ]'

echo "── 4б. сбой записи при подмене → откат"
mv "$SRV.off" "$SRV"                                  # сервер снова «в сети»
chmod 555 "$HOME/.local/bin"
release "2099.02.01-1" none auto; upd
chmod 755 "$HOME/.local/bin"
check "4б: обновлятор дошёл до подмены"       'grep -q "подмена файлов не удалась" "$ULOG"'
check "4б: откат выполнен"                    'grep -q "откат на 2099.01.01-1" "$ULOG"'
check "не записался файл — версия и файлы прежние" '[ "$(cur)" = "2099.01.01-1" ] && grep -q "маркер 2099.01.01-1" "$DEST/README.md" && ! grep -q "маркер 2099.02.01-1" "$DEST/README.md"'
rm -f "$DEST/.update-failed"

echo "── 4в. настоящий архив из tools/release.sh"
mkdir -p "$SB/real"
DICT_DIST="$SB/real" DICT_URL_BASE="file://$SB/real" bash "$KIT/tools/release.sh" >/dev/null 2>&1; rc=$?
ZIP="$(ls "$SB"/real/*.zip 2>/dev/null | head -1)"
check "архив выпуска собран" '[ $rc = 0 ] && [ -f "$ZIP" ]'
check "в архиве нет сессий, .git, тестов" '! unzip -l "$ZIP" | grep -q -E "sessions|\.git|tests/|tools/|\.bak"'
check "в архиве все файлы кита" '[ "$(unzip -l "$ZIP" | grep -c "rasa-dictation/.*[^/]$")" = 17 ]'
echo "2000.01.01-0" > "$DEST/VERSION"
DICT_UPDATE_URL="file://$SB/real/manifest.json" upd
check "обновление до настоящего архива встало" '[ "$(cur)" = "$(cat "$KIT/VERSION")" ]'

echo "── 5. сторож"
STUB="$SB/stub"; mkdir -p "$STUB"
printf '#!/bin/bash\nexit 1\n' > "$STUB/pgrep"
printf '#!/bin/bash\necho "$@" >> "%s/opened"\n' "$SB" > "$STUB/open"
chmod +x "$STUB"/*
PATH="$STUB:$PATH" bash "$DEST/guard.sh" >/dev/null
check "Hammerspoon не запущен → сторож поднимает" 'grep -q "Hammerspoon.app" "$SB/opened"'
rm -f "$SB/opened"; printf '#!/bin/bash\nexit 0\n' > "$STUB/pgrep"
PATH="$STUB:$PATH" bash "$DEST/guard.sh" >/dev/null
check "Hammerspoon жив → сторож не трогает"     '[ ! -f "$SB/opened" ]'

if [ "${COMPAT:-0}" = 1 ]; then
  echo "── 6. совместимый набор (Intel / macOS 13): onnxruntime 1.23.2"
  DICT_REQ="$KIT/engine/requirements-compat.txt" bash "$KIT/install.sh" > "$SB/compat.log" 2>&1; rc=$?
  check "совместимый набор: установка и самотест" '[ $rc = 0 ] && grep -q "распознавание: «Проверка" "$SB/compat.log"'
  check "совместимый набор: onnxruntime 1.23.2"   '"$DEST/.venv/bin/python" -c "import onnxruntime as o; assert o.__version__==\"1.23.2\""'
fi

echo "── движок: стоп во время прогрева моделей"
HF_HUB_OFFLINE=1 perl -e 'alarm shift; exec @ARGV' 300 "$DEST/.venv/bin/python" "$KIT/tests/test_engine.py" "$KIT/engine" > "$SB/engine.log" 2>&1; rc=$?
check "движок: речь при прогреве не теряется, stop приходит" '[ $rc = 0 ]'

echo "── lua"
if command -v lua >/dev/null; then
  lua "$KIT/tests/test_rkey.lua" "$KIT/hammerspoon/dictation_rcmd.lua" | tail -1 | grep -q "ВСЕ ЗЕЛЁНЫЕ"; rc=$?
  check "стенд Lua зелёный" '[ $rc = 0 ]'
fi

echo
echo "ИТОГ: прошло $PASS, провалов $FAIL · песочница $SB"
[ $FAIL = 0 ]
