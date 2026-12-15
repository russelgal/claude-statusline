#!/bin/sh
# Установка строки состояния для Claude Code одной командой:
#
#   curl -fsSL https://raw.githubusercontent.com/russelgal/claude-statusline/main/install.sh | sh
#
# Кладёт statusline-command.sh в ~/.claude и прописывает statusLine в
# ~/.claude/settings.json. Повторный запуск безопасен: обновит скрипт,
# settings.json не задублирует. Запущенный из клона репозитория — берёт файл
# рядом, а не из сети.
set -e

REPO_RAW="https://raw.githubusercontent.com/russelgal/claude-statusline/main"
DEST="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
SETTINGS="$DEST/settings.json"
FILES="statusline-command.sh"
CMD="bash $DEST/statusline-command.sh"

say() { printf '%s\n' "$*"; }
die() { printf 'ошибка: %s\n' "$*" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || die "нужен jq: brew install jq (Linux: apt install jq)"
mkdir -p "$DEST"

# Откуда брать файлы: из каталога скрипта, если он клон, иначе с GitHub.
SRC=""
case "$0" in
  */install.sh|install.sh) SRC=$(cd "$(dirname "$0")" 2>/dev/null && pwd) ;;
esac
[ -n "$SRC" ] && [ -f "$SRC/statusline-command.sh" ] || SRC=""

for f in $FILES; do
  if [ -n "$SRC" ]; then
    cp "$SRC/$f" "$DEST/$f.tmp"
  else
    curl -fsSL "$REPO_RAW/$f" -o "$DEST/$f.tmp" || die "не скачался $f"
  fi
  mv "$DEST/$f.tmp" "$DEST/$f"
  chmod +x "$DEST/$f"
  say "→ $DEST/$f"
done

# usage-fetch.sh из прежних версий больше не нужен — его работу делает
# statusline-command.sh --fetch-usage.
rm -f "$DEST/usage-fetch.sh"

# settings.json: правим через jq, остальные настройки не трогаем.
if [ -f "$SETTINGS" ]; then
  jq empty "$SETTINGS" 2>/dev/null || die "$SETTINGS — не валидный JSON, поправьте руками"
  cur=$(jq -r '.statusLine.command // empty' "$SETTINGS")
  if [ "$cur" = "$CMD" ]; then
    say "settings.json уже настроен"
  else
    if [ -n "$cur" ]; then
      say "statusLine был: $cur"
    fi
    bak="$SETTINGS.bak-$(date +%Y%m%d-%H%M%S)"
    cp "$SETTINGS" "$bak"
    jq --arg c "$CMD" '.statusLine = {type: "command", command: $c}' "$bak" > "$SETTINGS"
    say "settings.json обновлён, копия — $bak"
  fi
else
  jq -n --arg c "$CMD" '{statusLine: {type: "command", command: $c}}' > "$SETTINGS"
  say "создан $SETTINGS"
fi

say ""
say "Готово. Строка появится со следующей перерисовки в Claude Code."
