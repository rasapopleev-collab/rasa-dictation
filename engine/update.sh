#!/bin/bash
# Обновлятор диктовки. launchd зовёт раз в 6 часов; вручную — `dict update`.
# Есть версия новее → скачать, сверить sha256, собрать и проверить РЯДОМ, подменить.
# Не прошла проверку — остаётся старая. Новая не подняла демон — откат (install.sh --update).
set -uo pipefail
DEST="$HOME/RASA/dictation"
LOG="$HOME/.claude/logs/dictation-update.log"
mkdir -p "$(dirname "$LOG")"
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; [ -t 1 ] && echo "$*"; return 0; }

URL="${DICT_UPDATE_URL:-$(head -1 "$DEST/update-url" 2>/dev/null)}"
[ -n "$URL" ] || exit 0
# launchd зовёт и сразу после входа в систему: дать Маку проснуться и поймать сеть
[ -t 1 ] || [ -n "${DICT_NO_DELAY:-}" ] || sleep 120

LOCK="$DEST/.update.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  # замок старше 3 часов — от упавшего прогона
  [ -n "$(find "$LOCK" -maxdepth 0 -mmin +180 2>/dev/null)" ] && rmdir "$LOCK" 2>/dev/null && mkdir "$LOCK" 2>/dev/null || exit 0
fi
STAGE="$DEST/.staging"
trap 'rm -rf "$STAGE"; rmdir "$LOCK" 2>/dev/null' EXIT

man="$(curl -fsSL --max-time 30 "$URL" 2>/dev/null)" || { log "сервер обновлений не ответил ($URL)"; exit 0; }
CUR="$(cat "$DEST/VERSION" 2>/dev/null || echo 0)"
# JSON и сравнение версий — через JavaScript macOS: он есть всегда, Python может быть сломан
parsed="$(osascript -l JavaScript -e '
function run(a) {
  var d = JSON.parse(a[0]);
  var n = function (v) { return (String(v).match(/\d+/g) || []).map(Number); };
  var x = n(d.version), y = n(a[1]), newer = false;
  for (var i = 0; i < Math.max(x.length, y.length); i++) {
    var p = x[i] || 0, q = y[i] || 0;
    if (p !== q) { newer = p > q; break; }
  }
  return [newer ? "1" : "0", d.version, d.url, d.sha256].join(" ");
}' "$man" "$CUR" 2>/dev/null)" || { log "манифест не читается"; exit 0; }
read -r NEWER VER ZIPURL SHA <<< "$parsed"
[ "$NEWER" = 1 ] || { [ -t 1 ] && echo "стоит последняя версия: $CUR"; exit 0; }

# одна и та же битая версия — не больше 3 попыток
FAILF="$DEST/.update-failed"
read -r FVER FCNT < "$FAILF" 2>/dev/null || true
[ "${FVER:-}" = "$VER" ] && [ "${FCNT:-0}" -ge 3 ] && exit 0

log "есть $VER (стоит $CUR) — качаю"
rm -rf "$STAGE"; mkdir -p "$STAGE"
curl -fsSL --retry 3 --max-time 600 -o "$STAGE/kit.zip" "$ZIPURL" || { log "архив не скачался"; exit 0; }
GOT="$(shasum -a 256 "$STAGE/kit.zip" | awk '{print $1}')"
if [ "$GOT" != "$SHA" ]; then log "контрольная сумма не сошлась — не ставлю"; exit 0; fi
ditto -x -k "$STAGE/kit.zip" "$STAGE/x" || { log "архив не распаковался"; exit 0; }
INST="$(find "$STAGE/x" -maxdepth 2 -name install.sh | head -1)"
[ -n "$INST" ] || { log "в архиве нет install.sh"; exit 0; }

perl -e 'alarm shift; exec @ARGV' 3600 /bin/bash "$INST" --update >> "$LOG" 2>&1
rc=$?
case $rc in
  0)  log "обновлено: $CUR → $VER"; rm -f "$FAILF" ;;
  75) log "идёт запись — обновлю позже" ;;
  *)  [ "${FVER:-}" = "$VER" ] && FCNT=$(( ${FCNT:-0} + 1 )) || FCNT=1
      echo "$VER $FCNT" > "$FAILF"
      log "обновление на $VER не встало (код $rc, попытка $FCNT из 3) — работает $CUR" ;;
esac
exit 0
