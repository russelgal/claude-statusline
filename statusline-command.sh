#!/bin/sh
# Claude Code statusLine — полная информация
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# Фоновый режим: `statusline-command.sh --fetch-usage` забирает лимиты из
# /api/oauth/usage — того же эндпоинта, что у команды /usage. Во вход
# statusLine приходят только five_hour («Current session») и seven_day
# («All models»), ПО-МОДЕЛЬНОГО ведра (Fable) там нет — проверено дампом
# входа; в ответе эндпоинта оно лежит в limits[] с kind="weekly_scoped".
# Запускается фоном из основного режима ниже: статус перерисовывается
# постоянно, и сетевой запрос на этом пути повесил бы всю строку.
if [ "$1" = "--fetch-usage" ]; then
  DIR="$HOME/.claude/cache"
  mkdir -p "$DIR"
  # mkdir атомарен: пока идёт запрос, второй экземпляр просто выходит, а не
  # лезет в сеть параллельно. Статус успевает дёрнуть нас десяток раз.
  mkdir "$DIR/usage.lock" 2>/dev/null || exit 0
  trap 'rmdir "$DIR/usage.lock" 2>/dev/null' EXIT INT TERM
  # Отметку ставим СРАЗУ, до запроса: иначе неудачная попытка оставила бы
  # кэш протухшим, и статус ломился бы в сеть на каждой перерисовке.
  touch "$DIR/usage.stamp"
  TOKEN=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null \
    | jq -r '.claudeAiOauth.accessToken // empty' 2>/dev/null)
  [ -z "$TOKEN" ] && exit 0
  BODY=$(curl -s -m 10 \
    -H "Authorization: Bearer $TOKEN" \
    -H "anthropic-beta: oauth-2025-04-20" \
    https://api.anthropic.com/api/oauth/usage 2>/dev/null)
  # В кэш — только ответ с limits: пустой или ошибочный затёр бы прошлые
  # цифры, и статус показал бы прочерк вместо последних известных значений.
  printf '%s' "$BODY" | jq -e '.limits' >/dev/null 2>&1 || exit 0
  printf '%s' "$BODY" > "$DIR/usage.json.tmp" && mv "$DIR/usage.json.tmp" "$DIR/usage.json"
  exit 0
fi

input=$(cat)

# Ширина окна. В самом входе statusLine её нет, но процессу она достаётся
# через COLUMNS и tput — проверено дампом окружения. /dev/tty тут недоступен
# («Device not configured»), так что stty size не годится.
cols=${COLUMNS:-0}
[ "$cols" -le 0 ] 2>/dev/null && cols=$(tput cols 2>/dev/null || echo 0)
[ "$cols" -le 0 ] 2>/dev/null && cols=120

# Видимая длина строки: без ANSI-кодов и в СИМВОЛАХ, а не байтах — в псевдо-
# графике и кириллице символ занимает 2-3 байта, и по байтам ширина завышается
# втрое.
ESC=$(printf '\033')
vislen() {
  printf '%s' "$1" | sed "s/${ESC}\[[0-9;]*m//g" | wc -m | tr -d ' '
}

# Все поля входа — ОДНИМ вызовом jq: раньше их было девять, и каждая
# перерисовка статуса платила девять запусков процесса. @sh экранирует
# значения, eval раскладывает их по переменным.
eval "$(printf '%s' "$input" | jq -r '@sh "
model=\(.model.display_name // .model.id // "—")
cwd=\(.cwd // "")
used_pct=\(.context_window.used_percentage // "")
remaining_pct=\(.context_window.remaining_percentage // "")
input_tokens=\(.context_window.current_usage.input_tokens // "")
five_pct=\(.rate_limits.five_hour.used_percentage // "")
seven_pct=\(.rate_limits.seven_day.used_percentage // "")
version=\(.version // "")
vim_mode=\(.vim.mode // "")
agent_name=\(.agent.name // "")
session_id=\(.session_id // "")
session_name=\(.session_name // "")
transcript=\(.transcript_path // "")"' 2>/dev/null)"

# Рабочая директория (сокращаем HOME до ~)
home="$HOME"
short_cwd="${cwd/#$home/\~}"

# Git-ветка и версия проекта — по текущей директории
git_branch=""
proj_ver=""
if [ -n "$cwd" ] && [ -d "$cwd" ]; then
  git_branch=$(git -C "$cwd" --no-optional-locks branch --show-current 2>/dev/null)
  if [ -n "$git_branch" ] && [ -n "$(git -C "$cwd" --no-optional-locks status --porcelain 2>/dev/null | head -1)" ]; then
    git_branch="${git_branch}*"
  fi
  for pj in "$cwd/app/package.json" "$cwd/package.json"; do
    if [ -f "$pj" ]; then
      proj_ver=$(jq -r '.version // empty' "$pj" 2>/dev/null)
      [ -n "$proj_ver" ] && proj_ver="v${proj_ver}" && break
    fi
  done
fi

# Недельное ведро Fable. Во входе statusLine его нет — только five_hour
# («Current session») и seven_day («All models»), поэтому берём из кэша,
# который наполняет этот же скрипт фоном (--fetch-usage, см. начало).
# Здесь только чтение файла: сеть на пути перерисовки статуса недопустима.
usage_cache="$HOME/.claude/cache/usage.json"
usage_stamp="$HOME/.claude/cache/usage.stamp"
usage_ttl=120
now=$(date +%s)
stamp_age=$(( now - $(stat -f %m "$usage_stamp" 2>/dev/null || echo 0) ))
if [ "$stamp_age" -gt "$usage_ttl" ]; then
  ( bash "$0" --fetch-usage >/dev/null 2>&1 & ) 2>/dev/null
fi
fable_pct=""
if [ -f "$usage_cache" ]; then
  fable_pct=$(jq -r '[.limits[]? | select(.kind=="weekly_scoped")
                      | select(.scope.model.display_name=="Fable") | .percent]
                     | first // empty' "$usage_cache" 2>/dev/null)
fi

# Текущая задача — последняя реплика пользователя из транскрипта.
# В самом входе statusLine её нет, зато есть transcript_path. Читаем ХВОСТ
# файла (он растёт до десятков мегабайт, а статус перерисовывается постоянно),
# отбрасываем служебное: tool_result (не строка и не text-блок), isMeta,
# слэш-команды и <system-reminder> — они начинаются с угловой скобки.
# Обрезаем длину через jq, а не cut: cut на macOS режет БАЙТЫ, и кириллица
# разваливается на середине символа.
task=""
if [ -n "$transcript" ] && [ -f "$transcript" ]; then
  # Хвост ~3 МБ, только строки пользователя, base64 картинок вырезан до jq:
  # tail -n 400 тащил в jq до 10 МБ скриншотов, 66 с на каждое обновление
  # статуса, jq висел в топе на 100% (15.12.2026). Дальше один jq: разбор,
  # отсев служебного, последняя реплика и обрезка. gsub — только по
  # последней реплике и по первой 1000 символов: регулярки jq медленные
  # (gsub на длинном тексте почти квадратичен), по всему хвосту — 110 мс. Первая строка после
  # tail -c обрезана — её глотает fromjson?.
  # Хвост читаем dd блоками по 64 КБ: BSD tail -c на 3 МБ тратил 160 мс —
  # больше, чем весь остальной скрипт.
  t_size=$(stat -f %z "$transcript" 2>/dev/null || echo 0)
  t_skip=$(( t_size > 3145728 ? t_size / 65536 - 48 : 0 ))
  task=$(dd if="$transcript" bs=65536 skip="$t_skip" 2>/dev/null \
    | grep '"type":"user"' | grep -v '"tool_result"' \
    | sed -E 's/"data":"[^"]{200,}"/"data":""/g' \
    | jq -Rnr '[inputs | fromjson? | select(.type=="user" and (.isMeta // false | not))
               | .message.content
               | (if type=="string" then .
                  else (map(select(.type?=="text") | .text) | join(" ")) end)
               | select(test("^\\s*(\\[Image #\\d+\\]\\s*)*$|^\\s*<") | not)]
              | last // empty
              | .[0:1000]
              | gsub("\\[Image #\\d+\\]"; "") | gsub("\\s+"; " ") | sub("^ "; "")
              | if length > 120 then .[0:120] + "…" else . end' 2>/dev/null)
fi

# Везде показываем ОСТАТОК, а не расход: вопрос всегда «сколько ещё есть»,
# и полоска при выгорании пустеет, а не наполняется.

# Горизонтальная полоска остатка. Рисуется ЛИНИЕЙ ━, а не блоком █: блок занимает
# всю высоту клетки и выглядит плашкой, а нужна тонкая шкала.
#
# Дорожка — ТОТ ЖЕ символ ━, только бледным тоном. Именно так устроен бар в
# референсе: заполнение и дорожка одной толщины, отличаются только цветом.
# Разной толщиной (━ против ─) шкала распадалась на две разные линии.
#   $1 — остаток в процентах, $2 — ширина в клетках
gauge() {
  g_pct=$1
  g_w=$2
  # +50 перед делением — округление к ближайшему, иначе 99% не докрашивает клетку
  g_fill=$(( (g_pct * g_w + 50) / 100 ))
  [ "$g_fill" -gt "$g_w" ] && g_fill=$g_w
  [ "$g_fill" -lt 0 ] && g_fill=0
  # Пока остаток не ноль, горит хотя бы одна клетка: иначе на 5% полоска
  # обнулялась целиком и сигнал пропадал ровно там, где он нужнее всего.
  [ "$g_fill" -eq 0 ] && [ "$g_pct" -gt 0 ] && g_fill=1

  g_bar=""
  g_i=0
  while [ "$g_i" -lt "$g_fill" ]; do g_bar="${g_bar}━"; g_i=$((g_i + 1)); done
  g_track=""
  while [ "$g_i" -lt "$g_w" ]; do g_track="${g_track}━"; g_i=$((g_i + 1)); done

  # Дорожка — приглушённый серо-синий. Бледно-голубой 152 бил по глазам, а
  # тёмно-серый (238 и ниже) проваливался в фон и шкалы было не видно;
  # 240 читается спокойно и на тёмной теме, и на светлой.
  printf '%s%s\033[38;5;240m%s\033[0m' "$(lvl_color "$g_pct")" "$g_bar" "$g_track"
}

# Цвет-светофор по остатку. Им красится и столбик, и его цифра в подписи —
# так столбик и подпись связываются глазом без разглядывания порядка.
# Тона взяты приглушённые: чистые 33/214/203 светили как неон и били по глазам
# в строке, которая висит перед носом постоянно. Сигнальную роль они сохраняют —
# различаются по тону, а не по яркости.
lvl_color() {
  if [ "$1" -le 20 ]; then
    printf '\033[38;5;131m'   # приглушённый красный: почти всё сожжено
  elif [ "$1" -le 50 ]; then
    printf '\033[38;5;137m'   # песочный: перевалило за половину
  else
    printf '\033[38;5;67m'    # серо-синий: запас есть
  fi
}

# Сборка строки
parts=""

# Директория
if [ -n "$short_cwd" ]; then
  parts="${parts}${ESC}[0;36m${short_cwd}${ESC}[0m"
fi

# Ветка и версия проекта
if [ -n "$git_branch" ]; then
  parts="${parts} ${ESC}[38;5;108m${git_branch}${ESC}[0m"
fi
if [ -n "$proj_ver" ]; then
  parts="${parts} ${ESC}[38;5;245m${proj_ver}${ESC}[0m"
fi

# Модель
if [ -n "$model" ] && [ "$model" != "—" ]; then
  [ -n "$parts" ] && parts="${parts} ${ESC}[0;37m│${ESC}[0m "
  parts="${parts}${ESC}[0;33m${model}${ESC}[0m"
fi

# Версия Claude Code
if [ -n "$version" ]; then
  parts="${parts} ${ESC}[0;90mv${version}${ESC}[0m"
fi

# Названия ведёр — как в окне Usage: ctx — контекст сессии, 5h — Current
# session, all — All models (это seven_day из входа), fable — ведро Fable.
lbl="${ESC}[38;5;245m"   # названия — спокойным серым, но читаемым
off="${ESC}[0m"
# Ширина шкалы — 10 клеток: клетка = ровно 10%, полоска сходится с цифрой без
# пересчёта. При некратной десяти ширине округление врёт до половины клетки.
gauge_w=10
bars=""

# Добавляет ведро: подпись, полоска, процент.
#   $1 — название, $2 — остаток в процентах
add_metric() {
  [ -n "$bars" ] && bars="${bars}  "
  bars="${bars}${lbl}$1${off} $(gauge "$2" "$gauge_w") ${lbl}$2%${off}"
}

if [ -n "$remaining_pct" ]; then
  add_metric ctx "$(printf '%.0f' "$remaining_pct")"
fi
if [ -n "$five_pct" ]; then
  add_metric 5h "$((100 - $(printf '%.0f' "$five_pct")))"
fi
if [ -n "$seven_pct" ]; then
  add_metric all "$((100 - $(printf '%.0f' "$seven_pct")))"
fi
if [ -n "$fable_pct" ]; then
  add_metric fable "$((100 - $(printf '%.0f' "$fable_pct")))"
fi

# Токены текущего запроса
if [ -n "$input_tokens" ]; then
  parts="${parts} ${ESC}[38;5;240m(${input_tokens}t)${ESC}[0m"
fi

# Имя сессии — то, под которым её видят соседние сессии (project-80 и т. п.).
# Во вход оно попадает не всегда, поэтому сначала берём из ~/.claude/sessions.
if [ -n "$session_id" ]; then
  s_file=$(grep -ls "\"sessionId\":\"$session_id\"" "$HOME"/.claude/sessions/*.json 2>/dev/null | tail -1)
  s_name=""
  [ -n "$s_file" ] && s_name=$(jq -r '.name // empty' "$s_file" 2>/dev/null)
  [ -n "$s_name" ] && session_name=$s_name
fi

# Агент
if [ -n "$agent_name" ]; then
  [ -n "$parts" ] && parts="${parts} ${ESC}[0;37m│${ESC}[0m "
  parts="${parts}${ESC}[0;95magent:${agent_name}${ESC}[0m"
fi

# Vim режим
if [ -n "$vim_mode" ]; then
  [ -n "$parts" ] && parts="${parts} ${ESC}[0;37m│${ESC}[0m "
  if [ "$vim_mode" = "INSERT" ]; then
    vim_color="${ESC}[0;32m"
  else
    vim_color="${ESC}[0;33m"
  fi
  parts="${parts}${vim_color}${vim_mode}${ESC}[0m"
fi

# Шкалы просятся СПРАВА в той же строке, но лезут туда только если помещаются
# целиком: иначе терминал переносит их посреди полоски, и шкала разваливается
# на две половины. Не влезли — уходят на свою строку целиком.
if [ -n "$bars" ]; then
  sep=" ${ESC}[38;5;240m│${ESC}[0m "
  if [ "$(( $(vislen "$parts") + 3 + $(vislen "$bars") ))" -le "$cols" ]; then
    parts="${parts}${sep}${bars}"
    bars=""
  fi
fi

printf '%s' "$parts"
[ -n "$bars" ] && printf '\n%s' "$bars"
# Последняя строка: имя сессии и текущая задача
if [ -n "$session_name$task" ]; then
  printf '\n'
  [ -n "$session_name" ] && printf '%s%s%s ' "${ESC}[1;36m" "$session_name" "${ESC}[0m"
  [ -n "$task" ] && printf '%s❯ %s%s' "${ESC}[0;97m" "$task" "${ESC}[0m"
fi
exit 0
