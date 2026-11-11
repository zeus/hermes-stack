#!/usr/bin/env bash
#
# run.sh — запуск локального стека Hermes Agent (docker-compose.yaml)
#
# Назначение: одна команда для подъёма локальной песочницы агента на машине
# разработчика — с доступом к каталогу проектов и с открытым портом dashboard
# для подключения Hermes Desktop.
#
# Что делает скрипт (по шагам):
#   1. проверяет Docker CLI и доступность демона;
#   2. создаёт .env из .env.example (и просит заполнить, если модели нет);
#   3. генерирует пароль/секрет dashboard, если они пусты;
#   4. находит каталог проектов (PROJECTS_DIR → ../projects → родитель);
#   5. готовит ./data и конфиг SearXNG;
#   6. поднимает контейнеры (образ скачивается автоматически, если его нет);
#   7. ждёт healthcheck dashboard и печатает адреса/креды для Hermes Desktop.
#
# Использование:
#   ./run.sh                 запуск
#   ./run.sh --pull          принудительно обновить образ из реестра
#   ./run.sh --no-search     без SearXNG (только агент)
#   ./run.sh --logs          логи агента в реальном времени
#   ./run.sh --status        состояние контейнеров стека
#   ./run.sh --down          остановить и удалить контейнеры
#   ./run.sh --help          эта справка
#
# Переменные окружения (перекрывают .env):
#   PROJECTS_DIR            каталог проектов хоста (по умолчанию ../projects)
#   PROJECTS_TARGET         точка монтирования в контейнере
#   HERMES_DASHBOARD_PORT   host-порт dashboard (по умолчанию 9119)
#   HERMES_WEBAPP_PORT      host-порт webapp (по умолчанию 9123)
#   DOCKER_BIN              путь к docker CLI (по умолчанию docker из PATH)

set -euo pipefail

# --- Константы ---------------------------------------------------------------
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="docker-compose.yaml"
ENV_FILE="$ROOT_DIR/.env"
DATA_DIR="$ROOT_DIR/data"
HEALTH_TIMEOUT=240

# --- Состояние, заполняется по ходу -----------------------------------------
ACTION="up"
FORCE_PULL=0
NO_SEARCH=0
DOCKER_BIN=""
COMPOSE=()
# Имя стека: от него зависят имя compose-проекта и имена контейнеров.
# Второй стенд на машине = другой STACK_NAME в .env (и свои порты/подсеть).
STACK_NAME=""
CONTAINER_NAME=""
PROJECT_NAME=""

# main — точка входа: разбирает флаги и выполняет выбранное действие.
main() {
    parse_args "$@"
    resolve_compose
    # .env нужен только для запуска: --down/--logs/--status работают и без него.
    if [ "$ACTION" = "up" ]; then
        ensure_env_file
    fi

    case "$ACTION" in
        up) run_up ;;
        down) run_down ;;
        logs) run_logs ;;
        status) run_status ;;
    esac
}

# parse_args — разбирает аргументы командной строки в переменные состояния.
parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --pull) FORCE_PULL=1 ;;
            --no-search) NO_SEARCH=1 ;;
            --down) ACTION="down" ;;
            --logs) ACTION="logs" ;;
            --status) ACTION="status" ;;
            --help|-h) usage; exit 0 ;;
            *) die "неизвестный аргумент: $1 (см. ./run.sh --help)" ;;
        esac
        shift
    done
}

# run_up — основной сценарий: подготовка и запуск стека.
run_up() {
    local dashboard_port

    # Признак «стек без SearXNG» для init-config.sh (убирает локальный MCP searxng).
    if [ "$NO_SEARCH" -eq 1 ]; then
        export HERMES_NO_SEARCH=1
    fi

    ensure_credentials
    dashboard_port="$(env_get HERMES_DASHBOARD_PORT 9119)"

    resolve_projects_dir
    check_projects_permissions
    ensure_data_dir
    warn_on_uid_mismatch
    check_model_config

    if [ "$FORCE_PULL" -eq 1 ]; then
        log "обновление образа из реестра"
        "${COMPOSE[@]}" pull hermes
    fi

    log "запуск стека (проекты: $PROJECTS_DIR_ABS → $(env_get PROJECTS_TARGET /opt/data/projects))"
    if [ "$NO_SEARCH" -eq 1 ]; then
        # Останавливаем ранее поднятый SearXNG: сервис не orphan, `up hermes`
        # его не тронет, а сводка сообщит, что поиск отключён.
        "${COMPOSE[@]}" rm -sf searxng >/dev/null 2>&1 || true
        "${COMPOSE[@]}" up -d --remove-orphans hermes
    else
        "${COMPOSE[@]}" up -d --remove-orphans
    fi

    if wait_for_dashboard "$dashboard_port"; then
        print_summary
    else
        warn "dashboard не поднялся за ${HEALTH_TIMEOUT}s — последние строки лога:"
        "${COMPOSE[@]}" logs --tail=40 hermes || true
        die "проверьте лог: ./run.sh --logs"
    fi
}

# run_down — останавливает и удаляет контейнеры стека.
run_down() {
    log "остановка стека"
    "${COMPOSE[@]}" down --remove-orphans
    log "данные (./data) и каталог проектов не тронуты"
}

# run_logs — показывает логи агента в реальном времени.
run_logs() {
    "${COMPOSE[@]}" logs -f --tail=200 hermes
}

# run_status — печатает состояние контейнеров и health dashboard.
run_status() {
    "${COMPOSE[@]}" ps
    printf '\nhealth dashboard: %s\n' \
        "$("$DOCKER_BIN" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}нет healthcheck{{end}}' "$CONTAINER_NAME" 2>/dev/null || echo 'контейнер не создан')"
}

# --- Подготовка окружения ----------------------------------------------------

# resolve_compose — находит docker CLI и compose, собирает команду compose.
# Ошибка на этом шаге означает, что Docker не установлен или демон не отвечает.
resolve_compose() {
    if [ -n "${DOCKER_BIN:-}" ]; then
        :
    elif command -v docker >/dev/null 2>&1; then
        DOCKER_BIN="$(command -v docker)"
    else
        die "docker CLI не найден (установите Docker Engine/Desktop или задайте DOCKER_BIN)"
    fi

    if ! "$DOCKER_BIN" compose version >/dev/null 2>&1; then
        die "docker compose недоступен (плагин compose не установлен); проверьте 'docker compose version'"
    fi

    STACK_NAME="$(env_get STACK_NAME hermes-dev)"
    PROJECT_NAME="$STACK_NAME"
    CONTAINER_NAME="$STACK_NAME"

    COMPOSE=("$DOCKER_BIN" compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME")

    cd "$ROOT_DIR"
    ensure_daemon
}

# ensure_daemon — проверяет, что Docker-демон отвечает, с понятной ошибкой.
ensure_daemon() {
    if ! "$DOCKER_BIN" info >/dev/null 2>&1; then
        die "Docker-демон недоступен (запустите Docker Desktop/Engine и повторите)"
    fi
}

# ensure_env_file — гарантирует наличие .env с настройками.
# Отсутствующий .env создаётся из шаблона, но запуск прерывается: без модели
# агент неработоспособен, а молча поднимать пустышку нельзя.
ensure_env_file() {
    if [ -f "$ENV_FILE" ]; then
        return 0
    fi
    cp "$ROOT_DIR/.env.example" "$ENV_FILE"
    warn "создан .env из .env.example"
    die "заполните .env (MODEL_DEFAULT + ключ провайдера) и запустите снова"
}

# ensure_credentials — гарантирует логин/пароль/секрет dashboard.
# Сгенерированные значения дописываются в .env (git-ignored), чтобы вход в
# Hermes Desktop переживал перезапуски и пересборки контейнера.
ensure_credentials() {
    local user pass secret missing=0

    user="$(env_get HERMES_DASHBOARD_USER dev)"
    pass="$(env_get HERMES_DASHBOARD_PASSWORD "")"
    secret="$(env_get HERMES_DASHBOARD_SECRET "")"

    [ -n "$user" ] || missing=1
    [ -n "$pass" ] || missing=1
    [ -n "$secret" ] || missing=1
    if [ "$missing" -eq 0 ]; then
        return 0
    fi

    log "генерация кредов dashboard в .env"
    {
        printf '\n# --- %s: сгенерировано run.sh ---\n' "$STACK_NAME"
        [ -n "$user" ] || printf 'HERMES_DASHBOARD_USER=dev\n'
        [ -n "$pass" ] || printf 'HERMES_DASHBOARD_PASSWORD=%s\n' "$(gen_secret 16)"
        [ -n "$secret" ] || printf 'HERMES_DASHBOARD_SECRET=%s\n' "$(gen_secret 32)"
    } >> "$ENV_FILE"
}

# resolve_projects_dir — определяет каталог проектов хоста и экспортирует его
# в PROJECTS_DIR (его читает docker-compose.yaml).
# Приоритет: PROJECTS_DIR (env или .env) → ../projects рядом с репозиторием.
# Родительский каталог НЕ монтируется автоматически: стенд отдаёт агенту
# read-write доступ к смонтированному каталогу, поэтому путь задаётся явно.
resolve_projects_dir() {
    local candidate=""
    candidate="$(env_get PROJECTS_DIR "")"

    if [ -n "$candidate" ]; then
        [ -d "$candidate" ] || die "PROJECTS_DIR=$candidate не существует или не каталог (относительный путь считается от каталога стека: $ROOT_DIR)"
    elif [ -d "$ROOT_DIR/../projects" ]; then
        candidate="$ROOT_DIR/../projects"
    else
        die "не найден каталог проектов: задайте PROJECTS_DIR=/путь/к/проектам в .env (по умолчанию ищется ../projects рядом с репозиторием)"
    fi

    PROJECTS_DIR_ABS="$(cd "$candidate" && pwd -P)"
    export PROJECTS_DIR="$PROJECTS_DIR_ABS"
}

# check_projects_permissions — предупреждает, если агент не сможет писать
# в смонтированный каталог проектов (права/владелец на хосте).
check_projects_permissions() {
    if [ -w "$PROJECTS_DIR_ABS" ]; then
        return 0
    fi
    warn "нет прав на запись в $PROJECTS_DIR_ABS — агент не сможет править проекты"
}

# warn_on_uid_mismatch — сверяет HERMES_UID/GID с хост-пользователем (Linux).
# При расхождении файлы в ./data и в проектах создаются от другого владельца.
warn_on_uid_mismatch() {
    [ "$(uname -s)" = "Linux" ] || return 0
    local hermes_uid hermes_gid host_uid host_gid
    hermes_uid="$(env_get HERMES_UID 1000)"
    hermes_gid="$(env_get HERMES_GID 1000)"
    host_uid="$(id -u)"
    host_gid="$(id -g)"
    if [ "$hermes_uid" != "$host_uid" ] || [ "$hermes_gid" != "$host_gid" ]; then
        warn "HERMES_UID:GID=${hermes_uid}:${hermes_gid} != хост ${host_uid}:${host_gid} — файлы могут создаваться от другого владельца"
    fi
}

# ensure_data_dir — создаёт каталог данных агента.
ensure_data_dir() {
    mkdir -p "$DATA_DIR"
}

# check_model_config — убеждается, что модель задана, иначе агент стартует
# неработоспособным (ошибка провайдера на первом же сообщении).
check_model_config() {
    local model
    model="$(env_get MODEL_DEFAULT "")"
    if [ -z "$model" ]; then
        die "MODEL_DEFAULT не задан в .env — укажите модель (например, anthropic/claude-opus-4.6 для OpenRouter) и ключ провайдера"
    fi
}

# --- Проверки после запуска --------------------------------------------------

# wait_for_dashboard — ждёт готовности dashboard по healthcheck контейнера.
# Health-статус none (нет healthcheck) трактуется как «порт уже отвечает».
wait_for_dashboard() {
    local port="$1" deadline=$((SECONDS + HEALTH_TIMEOUT)) status
    while [ "$SECONDS" -lt "$deadline" ]; do
        status="$("$DOCKER_BIN" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CONTAINER_NAME" 2>/dev/null || true)"
        case "$status" in
            healthy) return 0 ;;
            unhealthy) return 1 ;;
            none)
                if port_open "$port"; then
                    log "healthcheck отсутствует, но порт $port отвечает"
                    return 0
                fi
                ;;
        esac
        if ! container_running; then
            warn "контейнер $CONTAINER_NAME остановился"
            return 1
        fi
        sleep 3
    done
    return 1
}

# container_running — проверяет, что контейнер агента запущен.
container_running() {
    [ "$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" = "true" ]
}

# port_open — проверяет TCP-доступность порта на localhost.
port_open() {
    local port="$1"
    (echo > "/dev/tcp/127.0.0.1/$port") >/dev/null 2>&1
}

# --- Итоговая информация -----------------------------------------------------

# print_summary — печатает адреса, креды и куда смонтированы проекты.
print_summary() {
    local dashboard_port webapp_port host_ip dashboard_user dashboard_pass projects_target
    dashboard_port="$(env_get HERMES_DASHBOARD_PORT 9119)"
    webapp_port="$(env_get HERMES_WEBAPP_PORT 9123)"
    projects_target="$(env_get PROJECTS_TARGET /opt/data/projects)"
    host_ip="$(detect_host_ip)"
    dashboard_user="$(env_get HERMES_DASHBOARD_USER dev)"
    dashboard_pass="$(env_get HERMES_DASHBOARD_PASSWORD "")"

    cat <<EOF

Hermes Agent (локальный стек) запущен.

  Hermes Desktop — Settings → Gateways:
      адрес:  ${host_ip}:${dashboard_port}   (или 127.0.0.1:${dashboard_port})
      логин:  ${dashboard_user}
      пароль: ${dashboard_pass:-(не задан — dashboard не стартует)}

  Webapp (Desktop в браузере): http://${host_ip}:${webapp_port}
      логин/пароль те же, что у dashboard

  Проекты:        ${PROJECTS_DIR_ABS}  →  ${projects_target}
  Данные агента:  ./data

EOF

    if ! port_open "$dashboard_port"; then
        warn "порт $dashboard_port не отвечает из этой оболочки (healthcheck при этом пройден); при запуске стека внутри другого Docker проверяйте порт на хосте Docker-демона"
    fi

    if [ "$NO_SEARCH" -eq 1 ]; then
        printf '  SearXNG:        отключён (--no-search), инструмент веб-поиска не работает\n'
    else
        printf '  SearXNG:        http://%s-searxng:8080 (внутри сети стека)\n' "$STACK_NAME"
    fi

    cat <<EOF

  Логи:  ./run.sh --logs
  Стоп:  ./run.sh --down

EOF
}

# detect_host_ip — определяет IP хоста для адреса Desktop (fallback 127.0.0.1).
detect_host_ip() {
    local ip=""
    if command -v hostname >/dev/null 2>&1; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    fi
    if [ -z "$ip" ] && command -v ipconfig >/dev/null 2>&1; then
        ip="$(ipconfig getifaddr en0 2>/dev/null || true)"
    fi
    printf '%s' "${ip:-127.0.0.1}"
}

# --- Утилиты -----------------------------------------------------------------

# env_get — читает переменную: окружение приоритетнее .env (как в compose),
# затем значение из .env, затем fallback.
# Значение из .env нормализуется как в compose: снимаются CR (файл, сохранённый
# в Windows), обрамляющие кавычки и inline-комментарий после « #».
env_get() {
    local name="$1" fallback="${2:-}" value
    value="$(printenv "$name" 2>/dev/null || true)"
    if [ -z "$value" ] && [ -f "$ENV_FILE" ]; then
        value="$(grep -E "^${name}=" "$ENV_FILE" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
        value="${value%$'\r'}"
        case "$value" in
            \"*\") value="${value#\"}"; value="${value%\"}" ;;
            \'*\') value="${value#\'}"; value="${value%\'}" ;;
        esac
        value="${value%% #*}"
    fi
    printf '%s' "${value:-$fallback}"
}

# gen_secret — генерирует секрет в hex (безопасно для .env и URL).
gen_secret() {
    local bytes="$1"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$bytes"
    else
        head -c "$bytes" /dev/urandom | od -An -tx1 | tr -d ' \n'
    fi
}

# log — информационное сообщение в stderr.
log() {
    printf '[run] %s\n' "$*" >&2
}

# warn — предупреждение в stderr.
warn() {
    printf '[run] ВНИМАНИЕ: %s\n' "$*" >&2
}

# die — завершает скрипт с сообщением об ошибке.
die() {
    printf '[run] ОШИБКА: %s\n' "$*" >&2
    exit 1
}

# usage — справка по использованию скрипта.
usage() {
    cat <<'EOF'
run.sh — локальный запуск Hermes Agent (docker-compose.yaml)

Использование:
  ./run.sh                 запуск
  ./run.sh --pull          принудительно обновить образ из реестра
  ./run.sh --no-search     без SearXNG (только агент)
  ./run.sh --logs          логи агента в реальном времени
  ./run.sh --status        состояние контейнеров стека
  ./run.sh --down          остановить и удалить контейнеры
  ./run.sh --help          эта справка

Переменные окружения:
  PROJECTS_DIR            каталог проектов хоста (по умолчанию ../projects)
  PROJECTS_TARGET         точка монтирования в контейнере
  HERMES_DASHBOARD_PORT   host-порт dashboard (по умолчанию 9119)
  HERMES_WEBAPP_PORT      host-порт webapp (по умолчанию 9123)
  DOCKER_BIN              путь к docker CLI (по умолчанию docker из PATH)
EOF
}

main "$@"