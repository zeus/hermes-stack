#!/usr/bin/env bash
#
# run.sh — локальный запуск Hermes Agent (docker-compose.yaml): проверяет Docker,
# готовит .env (креды webapp-gate генерирует сам), находит PROJECTS_DIR, поднимает
# стек (hermes + SearXNG; dind — только с --docker) и ждёт healthcheck webapp 9120.
# Флаги: --docker | --pull | --no-search | --logs | --status | --down | --help.
# Env: PROJECTS_DIR, PROJECTS_TARGET, HERMES_WEBAPP_PORT, DOCKER_BIN.

set -euo pipefail

# --- Константы ---------------------------------------------------------------
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="docker-compose.yaml"
MOUNTS_FILE="docker-compose.mounts.yaml"
ENV_FILE="$ROOT_DIR/.env"
DATA_DIR="$ROOT_DIR/data"
HEALTH_TIMEOUT=240

# --- Состояние, заполняется по ходу -----------------------------------------
ACTION="up"
FORCE_PULL=0
NO_SEARCH=0
WITH_DOCKER=0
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
            --docker) WITH_DOCKER=1 ;;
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
    local webapp_port

    # Признак «стек без SearXNG» для init-config.sh (убирает локальный MCP searxng).
    if [ "$NO_SEARCH" -eq 1 ]; then
        export HERMES_NO_SEARCH=1
    fi

    ensure_credentials
    webapp_port="$(env_get HERMES_WEBAPP_PORT 9120)"

    resolve_projects_dir
    check_projects_permissions
    ensure_data_dir
    warn_on_uid_mismatch
    check_model_config

    if [ "$FORCE_PULL" -eq 1 ]; then
        log "обновление образа из реестра"
        "${COMPOSE[@]}" pull hermes
    fi

    if [ "$NO_SEARCH" -eq 1 ]; then
        # Останавливаем ранее поднятый SearXNG: сервис не orphan, `up hermes его
        # не тронет, а сводка сообщит, что поиск отключён.
        "${COMPOSE[@]}" rm -sf searxng >/dev/null 2>&1 || true
    fi

    if [ "$WITH_DOCKER" -eq 0 ]; then
        # Профиль docker не активен: убираем ранее поднятый dind, чтобы он не
        # оставался висеть с privileged-правами без надобности.
        "${COMPOSE[@]}" --profile docker rm -sf dind >/dev/null 2>&1 || true
    fi

    log "запуск стека (проекты: $PROJECTS_DIR_ABS → $(env_get PROJECTS_TARGET /opt/data/projects))"
    if [ "$NO_SEARCH" -eq 1 ]; then
        local services=(hermes)
        if [ "$WITH_DOCKER" -eq 1 ]; then
            services+=(dind)
        fi
        "${COMPOSE[@]}" up -d --remove-orphans "${services[@]}"
    else
        "${COMPOSE[@]}" up -d --remove-orphans
    fi

    if wait_for_webapp "$webapp_port"; then
        print_summary
    else
        warn "webapp не поднялся за ${HEALTH_TIMEOUT}s — последние строки лога:"
        "${COMPOSE[@]}" logs --tail=40 hermes || true
        die "проверьте лог: ./run.sh --logs"
    fi
}

# compose_all — запускает compose с активным профилем docker, чтобы команды
# управления (down/status) видели и опциональный контейнер dind.
compose_all() {
    if [ "$WITH_DOCKER" -eq 1 ]; then
        "${COMPOSE[@]}" "$@"
    else
        "${COMPOSE[@]}" --profile docker "$@"
    fi
}

# run_down — останавливает и удаляет контейнеры стека (данные не трогаются).
run_down() {
    log "остановка стека"
    compose_all down --remove-orphans
    log "данные (./data) и каталог проектов не тронуты"
}

# run_logs — показывает логи агента в реальном времени.
run_logs() {
    "${COMPOSE[@]}" logs -f --tail=200 hermes
}

# run_status — печатает состояние контейнеров и health webapp.
run_status() {
    compose_all ps
    printf '\nhealth webapp: %s\n' \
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
    case "$STACK_NAME" in
        ''|*[!a-z0-9_-]*|[!a-z0-9]*)
            die "STACK_NAME=$STACK_NAME недопустим: строчные латинские буквы, цифры, «-», «_»; начинается с буквы/цифры" ;;
    esac
    PROJECT_NAME="$STACK_NAME"
    CONTAINER_NAME="$STACK_NAME"

    COMPOSE=("$DOCKER_BIN" compose -f "$COMPOSE_FILE")
    # Дополнительные каталоги хоста (опция): override-файл подхватывается сам.
    if [ -f "$ROOT_DIR/$MOUNTS_FILE" ]; then
        COMPOSE+=(-f "$MOUNTS_FILE")
    fi
    COMPOSE+=(-p "$PROJECT_NAME")

    # Профиль docker (DinD) включается только флагом --docker; DOCKER_HOST
    # внутри агента при этом указывает на сервис dind, а не на демон хоста.
    if [ "$WITH_DOCKER" -eq 1 ]; then
        export HERMES_DOCKER_HOST="tcp://dind:2375"
        COMPOSE+=(--profile docker)
    else
        export HERMES_DOCKER_HOST=""
    fi

    cd "$ROOT_DIR"
    # Управляющие команды (--down/--logs/--status) не должны требовать PROJECTS_DIR:
    # compose интерполирует все сервисы, поэтому подставляем безопасный дефолт.
    if [ "$ACTION" != "up" ] && [ -z "$(env_get PROJECTS_DIR "")" ]; then
        export PROJECTS_DIR="$ROOT_DIR"
    fi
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
        chmod 600 "$ENV_FILE" 2>/dev/null || true
        return 0
    fi
    cp "$ROOT_DIR/.env.example" "$ENV_FILE"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
    warn "создан .env из .env.example"
    die "заполните .env (MODEL_DEFAULT + ключ провайдера) и запустите снова"
}

# ensure_credentials — гарантирует логин/пароль/секрет webapp-gate.
# Сгенерированные значения дописываются в .env (git-ignored), чтобы вход в
# Hermes Desktop и браузер переживал перезапуски и пересборки контейнера.
ensure_credentials() {
    local user pass secret missing=0

    user="$(env_get HERMES_DASHBOARD_USER "")"
    pass="$(env_get HERMES_DASHBOARD_PASSWORD "")"
    secret="$(env_get HERMES_DASHBOARD_SECRET "")"

    [ -n "$user" ] || missing=1
    [ -n "$pass" ] || missing=1
    [ -n "$secret" ] || missing=1
    if [ "$missing" -eq 0 ]; then
        return 0
    fi

    log "генерация кредов webapp-gate в .env"
    {
        printf '\n# --- %s: сгенерировано run.sh ---\n' "$STACK_NAME"
        [ -n "$user" ] || printf 'HERMES_DASHBOARD_USER=dev\n'
        [ -n "$pass" ] || printf 'HERMES_DASHBOARD_PASSWORD=%s\n' "$(gen_secret 16)"
        [ -n "$secret" ] || printf 'HERMES_DASHBOARD_SECRET=%s\n' "$(gen_secret 32)"
    } >> "$ENV_FILE"
    chmod 600 "$ENV_FILE" 2>/dev/null || true
}

# resolve_projects_dir — определяет каталог проектов хоста и экспортирует его
# в PROJECTS_DIR (его читает docker-compose.yaml).
# Приоритет: PROJECTS_DIR (env или .env) → ../projects рядом с репозиторием.
# Родительский каталог НЕ монтируется автоматически: стенд отдаёт агенту
# read-write доступ к смонтированному каталогу, поэтому путь задаётся явно.
resolve_projects_dir() {
    local candidate=""
    candidate="$(env_get PROJECTS_DIR "")"
    case "$candidate" in
        "~") candidate="$HOME" ;;
        "~/"*) candidate="${HOME}${candidate#\~}" ;;
    esac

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
    chmod 700 "$DATA_DIR" 2>/dev/null || true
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

# wait_for_webapp — ждёт готовности webapp-listener'а по healthcheck контейнера.
# Health-статус none (нет healthcheck) трактуется как «порт уже отвечает».
wait_for_webapp() {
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

# print_summary — печатает адрес, креды, проекты и состояние Docker-песочницы.
print_summary() {
    local webapp_port host_ip dashboard_user dashboard_pass projects_target
    webapp_port="$(env_get HERMES_WEBAPP_PORT 9120)"
    projects_target="$(env_get PROJECTS_TARGET /opt/data/projects)"
    host_ip="$(detect_host_ip)"
    dashboard_user="$(env_get HERMES_DASHBOARD_USER dev)"
    dashboard_pass="$(env_get HERMES_DASHBOARD_PASSWORD "")"

    cat <<EOF

Hermes Agent (локальный стек) запущен.

  Webapp:  http://${host_ip}:${webapp_port}
           http://127.0.0.1:${webapp_port}
      логин:  ${dashboard_user}
      пароль: ${dashboard_pass:-(не задан — webapp не стартует)}

  Hermes Desktop — Settings → Machines → Saved connections → Add connection:
      вид:      Remote machine
      Machine URL: ${host_ip}:${webapp_port}
      вход:     Sign in (логин/пароль выше) или Session token (HERMES_SESSION_TOKEN)

  Проекты:        ${PROJECTS_DIR_ABS}  →  ${projects_target}
  Данные агента:  ./data

EOF

    if ! port_open "$webapp_port"; then
        warn "порт $webapp_port не отвечает из этой оболочки (healthcheck при этом пройден); при запуске стека внутри другого Docker проверяйте порт на хосте Docker-демона"
    fi

    if [ "$NO_SEARCH" -eq 1 ]; then
        printf '  SearXNG:        отключён (--no-search), инструмент веб-поиска не работает\n'
    else
        printf '  SearXNG:        http://%s-searxng:8080 (внутри сети стека)\n' "$STACK_NAME"
    fi

    if [ "$WITH_DOCKER" -eq 1 ]; then
        printf '  Docker:         включён (--docker): изолированный dind, тома в ./data/docker-dind\n'
    else
        printf '  Docker:         выключен (безопасный режим); включить: ./run.sh --docker\n'
    fi

    if [ -f "$ROOT_DIR/$MOUNTS_FILE" ]; then
        printf '  Доп. каталоги:  %s\n' "$MOUNTS_FILE"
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

# env_get — читает переменную: окружение приоритетнее .env (как в compose,
# пустая переменная окружения тоже считается заданной), затем .env, затем fallback.
# Значение из .env: снимаются CR (Windows), кавычки; inline « #» режется только
# у некавыченного значения (в кавычках это часть значения, как в compose).
env_get() {
    local name="$1" fallback="${2:-}" value quoted=0
    if value="$(printenv "$name" 2>/dev/null)"; then
        printf '%s' "$value"
        return 0
    fi
    if [ -f "$ENV_FILE" ]; then
        value="$(grep -E "^${name}=" "$ENV_FILE" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
        value="${value%$'\r'}"
        case "$value" in
            \"*\") quoted=1; value="${value#\"}"; value="${value%\"}" ;;
            \'*\') quoted=1; value="${value#\'}"; value="${value%\'}" ;;
        esac
        if [ "$quoted" -eq 0 ]; then
            value="${value%% #*}"
        fi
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
  ./run.sh                 запуск (без привилегированного DinD)
  ./run.sh --docker        + опциональный Docker-in-Docker демон
  ./run.sh --pull          принудительно обновить образ из реестра
  ./run.sh --no-search     без SearXNG (только агент)
  ./run.sh --logs          логи агента в реальном времени
  ./run.sh --status        состояние контейнеров стека
  ./run.sh --down          остановить и удалить контейнеры
  ./run.sh --help          эта справка

Переменные окружения:
  PROJECTS_DIR            каталог проектов хоста (по умолчанию ../projects)
  PROJECTS_TARGET         точка монтирования в контейнере
  HERMES_WEBAPP_PORT      host-порт webapp (по умолчанию 9120)
  DOCKER_BIN              путь к docker CLI (по умолчанию docker из PATH)
EOF
}

main "$@"
