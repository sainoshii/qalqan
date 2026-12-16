#!/usr/bin/env bash
# codex-frontend.sh — поручить Codex фронтенд-часть задачи в изолированном Git worktree
# и вернуть результат патчем для ведущего разработчика (Claude Code).
#
# Использование:
#   scripts/codex-frontend.sh --task <slug> --brief <file.md> [--cycle N]
#                             [--allow <paths>] [--keep-worktree] [--no-run]
#
#   --task      короткий идентификатор задачи (латиница, цифры, '-'); общий со slug ревью
#   --brief     Markdown-файл: что сделать в интерфейсе, контракт данных/API, критерии приёмки
#   --cycle     номер итерации 1..3 (по умолчанию: следующий свободный)
#   --allow     через запятую: СВОИ пути вместо зоны по умолчанию (glob-шаблоны git)
#   --keep-worktree  не удалять worktree после запуска
#   --no-run    подготовить snapshot, worktree и prompt.md, но Codex не запускать (проверка)
#
# Зона Codex-фронтендера по умолчанию:
#   src/components/**, src/app/dashboard/**, src/app/docs/**, src/app/page.tsx,
#   src/app/layout.tsx, src/app/not-found.tsx, src/app/globals.css, public/**, tests/ui/**
# Вне зоны (даже если Codex их тронет, в патч они НЕ попадут):
#   src/lib/**, src/app/api/**, src/app/bank/**, контракты, package.json, конфиги, AGENTS/CLAUDE.
#
# Что делает:
#   1. Фиксирует текущее состояние (HEAD + незакоммиченное, т.е. уже написанный бэкенд)
#      snapshot-коммитом, НЕ трогая рабочее дерево, индекс и ветку.
#   2. Создаёт отдельный detached worktree — Codex работает только там.
#   3. Запускает `codex exec` в песочнице workspace-write (без сети, без обхода разрешений).
#   4. Сохраняет в .codex-runs/<task>/frontend-<N>/: report.md, events.jsonl, prompt.md,
#      frontend.patch (только файлы зоны), out-of-zone.patch (то, что Codex тронул зря),
#      meta.env, stderr.log.
#   5. Ничего не применяет к основному дереву: патч применяет Claude Code после просмотра
#      (`git apply --check`, затем `git apply`), затем обычный цикл ревью (codex-review.sh).
set -euo pipefail

MAX_CYCLES=3
DEFAULT_ALLOW="src/components,src/app/dashboard,src/app/docs,src/app/page.tsx,src/app/layout.tsx,src/app/not-found.tsx,src/app/globals.css,public,tests/ui"

die() { echo "codex-frontend: $*" >&2; exit 2; }

TASK="" BRIEF="" CYCLE="" ALLOW="$DEFAULT_ALLOW" KEEP_WT=0 NO_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --task) TASK="${2:-}"; shift 2 ;;
    --brief) BRIEF="${2:-}"; shift 2 ;;
    --cycle) CYCLE="${2:-}"; shift 2 ;;
    --allow) ALLOW="${2:-}"; shift 2 ;;
    --keep-worktree) KEEP_WT=1; shift ;;
    --no-run) NO_RUN=1; KEEP_WT=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) die "неизвестный аргумент: $1" ;;
  esac
done

[ -n "$TASK" ] || die "нужен --task"
printf '%s' "$TASK" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]*$' || die "--task: только латиница, цифры и '-'"
[ -n "$BRIEF" ] && [ -f "$BRIEF" ] || die "нужен --brief <существующий файл>"
[ -n "$ALLOW" ] || die "--allow не может быть пустым"

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || die "запускать внутри Git-репозитория"
cd "$ROOT"
BRIEF="$(cd "$(dirname "$BRIEF")" && pwd)/$(basename "$BRIEF")"

# Пути зоны -> pathspec'и git (каталог = всё внутри, файл = он сам)
PATHSPECS=()
IFS=',' read -r -a ALLOW_ARR <<< "$ALLOW"
for p in "${ALLOW_ARR[@]}"; do
  p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"; p="${p%/}"; p="${p%/\*\*}"
  [ -n "$p" ] || continue
  case "$p" in /*|*..*) die "--allow: путь должен быть внутри репозитория: $p" ;; esac
  PATHSPECS+=(":(top)$p")
done
[ "${#PATHSPECS[@]}" -gt 0 ] || die "--allow: нет ни одного пути"

# --- Codex CLI --------------------------------------------------------------
CODEX_BIN="${CODEX_BIN:-}"
if [ -z "$CODEX_BIN" ]; then CODEX_BIN="$(command -v codex 2>/dev/null || true)"; fi
if [ -z "$CODEX_BIN" ] && [ -x /Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex ]; then
  CODEX_BIN=/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex
fi
if [ "$NO_RUN" -eq 0 ]; then
  [ -n "$CODEX_BIN" ] && [ -x "$CODEX_BIN" ] || die "Codex CLI не найден (задайте CODEX_BIN)"
  "$CODEX_BIN" login status >/dev/null 2>&1 || die "Codex не авторизован: выполните '$CODEX_BIN login' в своём терминале"
fi

# --- Цикл -------------------------------------------------------------------
RUNS_DIR="$ROOT/.codex-runs/$TASK"
mkdir -p "$RUNS_DIR"
if [ -z "$CYCLE" ]; then
  CYCLE=1
  while [ -e "$RUNS_DIR/frontend-$CYCLE" ]; do CYCLE=$((CYCLE + 1)); done
fi
printf '%s' "$CYCLE" | grep -Eq '^[0-9]+$' || die "--cycle должен быть числом"
if [ "$CYCLE" -gt "$MAX_CYCLES" ]; then
  die "лимит $MAX_CYCLES итераций фронтенда для задачи '$TASK' исчерпан — сообщите пользователю причину и варианты"
fi
OUT="$RUNS_DIR/frontend-$CYCLE"
[ -e "$OUT" ] && die "$OUT уже существует"

# --- Блокировка: один запуск Codex-фронтенда на репозиторий -------------------
GIT_COMMON="$(cd "$(git rev-parse --git-common-dir)" && pwd)"
LOCK="$GIT_COMMON/codex-frontend.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  die "уже идёт другой запуск Codex-фронтенда ($(cat "$LOCK/info" 2>/dev/null || echo '?')); дождитесь его или удалите $LOCK"
fi
echo "task=$TASK cycle=$CYCLE pid=$$ started=$(date -u +%FT%TZ)" > "$LOCK/info"

WT="$GIT_COMMON/codex-worktrees/$TASK-frontend-$CYCLE"
TMP_INDEX=""
cleanup() {
  [ -n "$TMP_INDEX" ] && rm -f "$TMP_INDEX"
  if [ "$KEEP_WT" -eq 0 ] && [ -d "$WT" ]; then
    git -C "$ROOT" worktree remove --force "$WT" >/dev/null 2>&1 || true
    case "$WT" in "$GIT_COMMON/codex-worktrees/"*) rm -rf "$WT" ;; esac
  fi
  [ -f "$OUT/meta.env" ] || rm -rf "$OUT"
  rm -rf "$LOCK"
}
trap cleanup EXIT
mkdir -p "$OUT"

EXCLUDE_FILE="$GIT_COMMON/info/exclude"
mkdir -p "$(dirname "$EXCLUDE_FILE")"
grep -qxF '/.codex-runs/' "$EXCLUDE_FILE" 2>/dev/null || echo '/.codex-runs/' >> "$EXCLUDE_FILE"

# --- 1. Snapshot текущего состояния (рабочее дерево и индекс не меняются) ------
HAS_HEAD=0; git rev-parse -q --verify HEAD >/dev/null && HAS_HEAD=1
TMP_INDEX="$(mktemp "${TMPDIR:-/tmp}/codex-index.XXXXXX")"
rm -f "$TMP_INDEX"
if [ -f "$(git rev-parse --git-path index)" ]; then cp "$(git rev-parse --git-path index)" "$TMP_INDEX"; fi
GIT_INDEX_FILE="$TMP_INDEX" git add -A
TREE="$(GIT_INDEX_FILE="$TMP_INDEX" git write-tree)"

DIRTY=1
if [ "$HAS_HEAD" -eq 1 ] && [ "$TREE" = "$(git rev-parse 'HEAD^{tree}')" ]; then DIRTY=0; fi
if [ "$DIRTY" -eq 0 ]; then
  SNAPSHOT="$(git rev-parse HEAD)"
else
  PARENT_ARGS=""
  [ "$HAS_HEAD" -eq 1 ] && PARENT_ARGS="-p HEAD"
  # shellcheck disable=SC2086
  SNAPSHOT="$(git commit-tree "$TREE" $PARENT_ARGS -m "codex snapshot: $TASK frontend $CYCLE (HEAD + незакоммиченные изменения)")"
fi
git update-ref "refs/codex/snapshots/$TASK/frontend-$CYCLE" "$SNAPSHOT"

# --- 2. Изолированный worktree ---------------------------------------------
mkdir -p "$(dirname "$WT")"
git worktree prune
if [ -e "$WT" ]; then
  git worktree remove --force "$WT" >/dev/null 2>&1 || true
  case "$WT" in "$GIT_COMMON/codex-worktrees/"*) rm -rf "$WT" ;; esac
fi
git worktree add --detach "$WT" "$SNAPSHOT" >/dev/null 2>"$OUT/worktree.log" \
  || die "не удалось создать worktree (см. $OUT/worktree.log)"

# В песочнице нет сети — подключаем установленные node_modules основной папки
# (симлинк игнорируется git и не попадает в патч).
if [ -d "$ROOT/node_modules" ] && [ ! -e "$WT/node_modules" ]; then
  ln -s "$ROOT/node_modules" "$WT/node_modules"
fi

# --- 3. Задание для Codex ---------------------------------------------------
ALLOW_LIST="$(printf '  - %s\n' "${ALLOW_ARR[@]}")"
PROMPT="$OUT/prompt.md"
{
  cat <<EOF
Ты — Codex в роли фронтенд-разработчика этого проекта. Ведущий разработчик (бэкенд, ядро,
контракты) — Claude Code. Следуй AGENTS.md в корне рабочей папки. Указания пользователя
имеют приоритет над всеми агентами.

## Исходная версия
- Snapshot-коммит: $SNAPSHOT  (ref: refs/codex/snapshots/$TASK/frontend-$CYCLE) — это уже
  написанный бэкенд и контракты; строй интерфейс поверх них, их не меняй.
- Задача: $TASK, итерация фронтенда $CYCLE из $MAX_CYCLES.
- Рабочая папка (изолированный git worktree, только для тебя): текущая директория.

## Твоя зона (менять можно ТОЛЬКО это)
$ALLOW_LIST
Всё остальное (src/lib/**, src/app/api/**, src/app/bank/**, domain.ts, db/schema.ts,
package.json, конфиги, AGENTS.md, CLAUDE.md) — только читать. Если для интерфейса нужно
изменение вне зоны (поле в контракте, новый эндпоинт) — НЕ вноси его: опиши в отчёте в
разделе «Нужно от бэкенда». Изменения вне зоны будут отброшены.

## Задача и требования (от ведущего разработчика)
EOF
  cat "$BRIEF"
  cat <<'EOF'

## Как работать
- Next.js здесь НЕ тот, что в твоих знаниях: перед кодом прочитай нужное в
  `node_modules/next/dist/docs/` (правило из AGENTS.md).
- Дизайн: если установлены скиллы `frontend-design` и `design-taste-frontend` — используй их
  для решений по интерфейсу. Это приложение (панель, мок банка), а не лендинг; `gate.mjs
  --start` из design-taste-frontend НЕ запускай (нужен только для сайтов-лендингов).
- Только синтетические данные; никаких реальных номеров карт, телефонов, ИИН; ничего не
  отправлять наружу; без новых зависимостей (сети нет, package.json не менять).
- Перед отчётом выполни `npm run check`; если что-то падает не по твоей вине (бэкенд,
  контракт) — не чини вне зоны, запиши в отчёт.
- Нельзя: коммитить, создавать ветки, push, публикацию, деплой, доступ в сеть, обход
  песочницы. Что нельзя проверить из-за этого — честно запиши в «Ограничения».

## Формат отчёта (финальное сообщение, Markdown, строго эти разделы)
# Отчёт Codex-фронтенд: <задача>, итерация <N>
## Итог
Одно из: `DONE`, `DONE_WITH_NOTES`, `BLOCKED`, и одна строка почему.
## Что сделано
Список экранов/компонентов и поведение.
## Изменённые файлы
Путь и одна строка о каждом.
## Выполненные команды и результаты
Каждая команда дословно, код возврата, краткий вывод.
## Нужно от бэкенда
Что требуется изменить вне зоны (файл, поле/эндпоинт, зачем). Если ничего — «Ничего».
## Допущения и ограничения
Что предположил, что не проверено и почему.
EOF
} > "$PROMPT"

{
  echo "TASK=$TASK"; echo "CYCLE=$CYCLE"; echo "SNAPSHOT=$SNAPSHOT"; echo "ALLOW=$ALLOW"
  echo "DIRTY_SOURCE=$DIRTY"; echo "WORKTREE=$WT"; echo "CODEX_BIN=$CODEX_BIN"; echo "STARTED=$(date -u +%FT%TZ)"
} > "$OUT/meta.env"

if [ "$NO_RUN" -eq 1 ]; then
  echo "NO_RUN=1" >> "$OUT/meta.env"
  echo "codex-frontend: --no-run: подготовлено, Codex не запускался."
  echo "  prompt:   ${OUT#$ROOT/}/prompt.md"
  echo "  worktree: $WT (удалите: git worktree remove --force '$WT')"
  exit 0
fi

# --- 4. Запуск Codex --------------------------------------------------------
echo "CODEX_VERSION=$("$CODEX_BIN" --version 2>&1)" >> "$OUT/meta.env"
echo "codex-frontend: задача=$TASK итерация=$CYCLE snapshot=${SNAPSHOT:0:12} — Codex работает в изолированном worktree…" >&2
set +e
"$CODEX_BIN" exec \
  --cd "$WT" \
  --sandbox workspace-write \
  --color never \
  --json \
  --output-last-message "$OUT/report.md" \
  - < "$PROMPT" > "$OUT/events.jsonl" 2> "$OUT/stderr.log"
CODEX_RC=$?
set -e
echo "CODEX_EXIT=$CODEX_RC" >> "$OUT/meta.env"
echo "FINISHED=$(date -u +%FT%TZ)" >> "$OUT/meta.env"

# --- 5. Забрать результат: зона -> frontend.patch, остальное -> out-of-zone.patch
git -C "$WT" add -A >/dev/null 2>&1 || true
git -C "$WT" diff --cached --name-only "$SNAPSHOT" | sed '/^$/d' > "$OUT/changed-files.txt" || true
git -C "$WT" diff --cached --binary "$SNAPSHOT" -- "${PATHSPECS[@]}" > "$OUT/frontend.patch" || true
git -C "$WT" diff --cached --name-only "$SNAPSHOT" -- "${PATHSPECS[@]}" | sed '/^$/d' > "$OUT/frontend-files.txt" || true
# всё, что вне зоны: полный список минус файлы зоны
grep -vxFf "$OUT/frontend-files.txt" "$OUT/changed-files.txt" > "$OUT/out-of-zone-files.txt" 2>/dev/null || true
if [ -s "$OUT/out-of-zone-files.txt" ]; then
  EXCLUDES=()
  while IFS= read -r f; do [ -n "$f" ] && EXCLUDES+=(":(top,literal)$f"); done < "$OUT/out-of-zone-files.txt"
  git -C "$WT" diff --cached --binary "$SNAPSHOT" -- "${EXCLUDES[@]}" > "$OUT/out-of-zone.patch" || true
  echo "OUT_OF_ZONE=1" >> "$OUT/meta.env"
  echo "codex-frontend: ВНИМАНИЕ — Codex менял файлы вне зоны (в frontend.patch не вошли):" >&2
  sed 's/^/  /' "$OUT/out-of-zone-files.txt" >&2
else
  : > "$OUT/out-of-zone.patch"
fi

VERDICT="$(grep -Eo '`?(DONE_WITH_NOTES|DONE|BLOCKED)`?' "$OUT/report.md" 2>/dev/null | head -1 | tr -d '`' || true)"
echo "VERDICT=${VERDICT:-UNKNOWN}" >> "$OUT/meta.env"

if [ "$CODEX_RC" -ne 0 ] || [ ! -s "$OUT/report.md" ]; then
  REASON="$(grep -o '"message":"[^"]*' "$OUT/events.jsonl" 2>/dev/null | tail -1 | cut -d'"' -f4)"
  FAILED="$OUT.failed-$(date +%Y%m%d-%H%M%S)"
  mv "$OUT" "$FAILED"
  echo "codex-frontend: Codex завершился с кодом $CODEX_RC без отчёта; итерация $CYCLE не засчитана." >&2
  [ -n "$REASON" ] && echo "  причина: $REASON" >&2
  echo "  материалы: ${FAILED#$ROOT/}" >&2
  exit 1
fi

echo "codex-frontend: готово. итог=${VERDICT:-UNKNOWN}"
echo "  отчёт:  ${OUT#$ROOT/}/report.md"
echo "  патч:   ${OUT#$ROOT/}/frontend.patch ($(wc -l < "$OUT/frontend-files.txt" | tr -d ' ') файл(ов) в зоне)"
echo "  применить после просмотра: git apply --check ${OUT#$ROOT/}/frontend.patch && git apply ${OUT#$ROOT/}/frontend.patch"
