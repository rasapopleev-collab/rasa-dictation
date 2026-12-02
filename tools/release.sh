#!/bin/bash
# Выпуск новой версии кита для автообновления ноутбуков. Запускает владелец кита.
#   bash tools/release.sh            — собрать архив и manifest.json в dist/ (ничего не публикует)
#   bash tools/release.sh --publish  — то же + GitHub Release (публикация: только по слову владельца)
# Перед выпуском: поднять VERSION, прогнать tests/run_all.sh.
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="rasapopleev-collab/rasa-dictation"
VER="$(cat "$KIT/VERSION")"
NAME="rasa-dictation-$VER.zip"
DIST="${DICT_DIST:-$KIT/dist}"; mkdir -p "$DIST"
BASE="${DICT_URL_BASE:-https://github.com/$REPO/releases/download/$VER}"
# В архив — только явный список: ни сессий, ни .git, ни бэкапов не утащит
FILES="install.sh START-HERE.md VERSION update-url.txt
engine/dictated.py engine/playback_gate.py engine/config.json engine/README.md engine/dict
engine/update.sh engine/guard.sh engine/free_keys.sh engine/selftest.wav engine/requirements.txt engine/requirements-compat.txt
hammerspoon/dictation_rcmd.lua hammerspoon/dict_history.lua hammerspoon/init-dictation.lua"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/rasa-dictation"
for f in $FILES; do
  [ -f "$KIT/$f" ] || { echo "нет файла $f"; exit 1; }
  mkdir -p "$TMP/rasa-dictation/$(dirname "$f")"; cp "$KIT/$f" "$TMP/rasa-dictation/$f"
done
( cd "$TMP" && zip -q -r -X "$DIST/$NAME" rasa-dictation )
SHA="$(shasum -a 256 "$DIST/$NAME" | awk '{print $1}')"
printf '{"version": "%s", "url": "%s/%s", "sha256": "%s"}\n' \
  "$VER" "$BASE" "$NAME" "$SHA" > "$DIST/manifest.json"
echo "собрано: $DIST/$NAME ($SHA)"
if [ "${1:-}" = "--publish" ]; then
  gh release create "$VER" "$DIST/$NAME" "$DIST/manifest.json" --repo "$REPO" --title "$VER" --notes "Диктовка $VER"
  echo "опубликовано: https://github.com/$REPO/releases/tag/$VER"
fi
