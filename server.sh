#!/usr/bin/env bash
#
# server.sh — серверный запуск Hermes Agent за Caddy (docker-compose.server.yaml):
# Caddy берёт TLS на HERMES_DOMAIN и проксирует webapp (9120) внутрь; наружу
# открыты только 80/443. Скрипт готовит .env.server (креды gate генерирует сам),
# проверяет домен и PROJECTS_DIR, поднимает стек и печатает URL и логин/пароль.
# Флаги: --docker | --pull | --no-search | --logs | --status | --down | --help.
# Env: HERMES_DOMAIN, PROJECTS_DIR, HERMES_HTTP_PORT, HERMES_HTTPS_PORT, DOCKER_BIN.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE_FILE="docker-compose.server.yaml"
MOUNTS_FILE="docker-compose.mounts.yaml"
ENV_FILE="$ROOT_DIR/.env.server"
DATA_DIR="$ROOT_DIR/data/server"
CADDY_DATA_DIR="$ROOT_DIR/data/caddy/data"
CADDY_CONFIG_DIR="$ROOT_DIR/data/caddy/config"
HEALTH_TIMEOUT=240

ACTION="up"
FORCE_PULL=0
NO_SEARCH=0
WITH_DOCKER=0
DOCKER_BIN=""
COMPOSE=()
COMPOSE_ENV_FILE="$ENV_FILE"
STACK_NAME=""
CONTAINER_NAME=""
PROJECT_NAME=""
PROJECTS_DIR_ABS=""

# main — точка входа: разбирает флаги, готовит окружение и выполняет действие.
main() {
    parse_args "$@"
    ensure_env_file
    resolve_compose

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
            *) die_server "неизвестный аргумент: $1 (см. ./server.sh --help)" ;;
        esac
        shift
    done
}

# ensure_env_file — готовит .env.server из примера; для управления допускает пример.
ensure_env_file() {
    if [ -f "$ENV_FILE" ]; then
        chmod 600 "$ENV_FILE" 2>/dev/null || true
        return 0
    fi
    if [ "$ACTION" != "up" ]; then
        # Управляющие команды работают и без .env.server: берём значения
        # примера (имя стека по умолчанию), чтобы compose мог отрисоваться.
        COMPOSE_ENV_FILE="$ROOT_DIR/.env.server.example"
        warn_server "нет $ENV_FILE — использую .env.server.example для управления"
        return 0
    fi
    cp "$ROOT_DIR/.env.server.example" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    warn_server "создан .env.server из .env.server.example"
    die_server "заполните .env.server (HERMES_DOMAIN, MODEL_DEFAULT + ключ провайдера, PROJECTS_DIR) и запустите снова"
}

# resolve_compose — находит docker/compose, собирает команду с env и mounts override.
resolve_compose() {
    if [ -n "${DOCKER_BIN:-}" ]; then
        :
    elif command -v docker >/dev/null 2>&1; then
        DOCKER_BIN="$(command -v docker)"
    else
        die_server "docker CLI не найден (установите Docker Engine или задайте DOCKER_BIN)"
    fi

    if ! "$DOCKER_BIN" compose version >/dev/null 2>&1; then
        die_server "docker compose недоступен (проверьте 'docker compose version')"
    fi

    STACK_NAME="$(env_get STACK_NAME hermes-server)"
    case "$STACK_NAME" in
        ''|*[!a-z0-9_-]*|[!a-z0-9]*)
            die_server "STACK_NAME=$STACK_NAME недопустим: строчные латинские буквы, цифры, «-», «_»; начинается с буквы/цифры" ;;
    esac
    PROJECT_NAME="$STACK_NAME"
    CONTAINER_NAME="$STACK_NAME"

    # Публичный URL собираем здесь с учётом HERMES_HTTPS_PORT (если не задан
    # явно в env/WEBAPP_PUBLIC_URL): public_url в конфиге — канонический origin.
    local domain https_port public_url
    public_url="$(env_get WEBAPP_PUBLIC_URL "")"
    if [ -z "$public_url" ]; then
        domain="$(env_get HERMES_DOMAIN "")"
        https_port="$(env_get HERMES_HTTPS_PORT 443)"
        if [ -n "$domain" ]; then
            public_url="https://${domain}"
            if [ "$https_port" != "443" ]; then
                public_url="${public_url}:${https_port}"
            fi
        fi
    fi
    if [ -n "$public_url" ]; then
        export WEBAPP_PUBLIC_URL="$public_url"
    fi

    COMPOSE=("$DOCKER_BIN" compose --env-file "$COMPOSE_ENV_FILE" -f "$COMPOSE_FILE")
    if [ -f "$ROOT_DIR/$MOUNTS_FILE" ]; then
        COMPOSE+=(-f "$MOUNTS_FILE")
    fi
    COMPOSE+=(-p "$PROJECT_NAME")

    if [ "$WITH_DOCKER" -eq 1 ]; then
        export HERMES_DOCKER_HOST="tcp://dind:2375"
        COMPOSE+=(--profile docker)
    else
        export HERMES_DOCKER_HOST=""
    fi

    cd "$ROOT_DIR"
    # Для --down/--logs/--status compose не должен падать на пустом PROJECTS_DIR.
    if [ "$ACTION" != "up" ] && [ -z "$(env_get PROJECTS_DIR "")" ]; then
        export PROJECTS_DIR="$ROOT_DIR"
    fi
    ensure_daemon
}

# ensure_daemon — проверяет, что Docker-демон отвечает, с понятной ошибкой.
ensure_daemon() {
    if ! "$DOCKER_BIN" info >/dev/null 2>&1; then
        die_server "Docker-демон недоступен (проверьте, что Docker Engine запущен)"
    fi
}

# run_up — основной сценарий серверного запуска.
run_up() {
    local https_port url

    if [ "$NO_SEARCH" -eq 1 ]; then
        export HERMES_NO_SEARCH=1
    fi

    validate_domain
    resolve_projects_dir
    check_projects_permissions
    warn_on_uid_mismatch
    check_model_config
    ensure_credentials
    ensure_data_dirs

    if [ "$FORCE_PULL" -eq 1 ]; then
        log_server "обновление образов из реестра"
        "${COMPOSE[@]}" pull
    fi

    if [ "$NO_SEARCH" -eq 1 ]; then
        "${COMPOSE[@]}" rm -sf searxng >/dev/null 2>&1 || true
    fi

    if [ "$WITH_DOCKER" -eq 0 ]; then
        # Профиль docker не активен: убираем ранее поднятый dind.
        "${COMPOSE[@]}" --profile docker rm -sf dind >/dev/null 2>&1 || true
    fi

    log_server "запуск серверного стека (домен: $(env_get HERMES_DOMAIN '?'), проекты: $PROJECTS_DIR_ABS → $(env_get PROJECTS_TARGET /opt/data/projects))"
    if [ "$NO_SEARCH" -eq 1 ]; then
        local services=(hermes caddy)
        if [ "$WITH_DOCKER" -eq 1 ]; then
            services+=(dind)
        fi
        "${COMPOSE[@]}" up -d --remove-orphans "${services[@]}"
    else
        "${COMPOSE[@]}" up -d --remove-orphans
    fi

    if wait_for_hermes; then
        print_summary
    else
        warn_server "webapp не поднялся за ${HEALTH_TIMEOUT}s — последние строки лога:"
        "${COMPOSE[@]}" logs --tail=40 hermes || true
        die_server "проверьте лог: ./server.sh --logs"
    fi

    https_port="$(env_get HERMES_HTTPS_PORT 443)"
    url="https://$(env_get HERMES_DOMAIN)"
    if [ "$https_port" != "443" ]; then
        url="${url}:${https_port}"
    fi
    log_server "проверьте вход: $url (Caddy выпускает сертификат для домена; для localhost — самоподписанный)"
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

# run_down — останавливает и удаляет контейнеры серверного стека.
run_down() {
    log_server "остановка серверного стека"
    compose_all down --remove-orphans
    log_server "данные (./data/server) и каталог проектов не тронуты"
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

# validate_domain — проверяет, что HERMES_DOMAIN задан и это голое имя хоста.
validate_domain() {
    local domain
    domain="$(env_get HERMES_DOMAIN "")"
    if [ -z "$domain" ]; then
        die_server "HERMES_DOMAIN не задан в .env.server (например hermes.example.com)"
    fi
    if [ "$domain" = "hermes.example.com" ]; then
        die_server "HERMES_DOMAIN всё ещё пример из .env.server.example — укажите свой домен"
    fi
    case "$domain" in
        *[!A-Za-z0-9.-]*|.*|*.|*..*)
            die_server "HERMES_DOMAIN — только латинские буквы, цифры, точки и дефис (без схемы, порта и пути): $domain"
            ;;
    esac
}

# resolve_projects_dir — проверяет и экспортирует абсолютный PROJECTS_DIR.
resolve_projects_dir() {
    local candidate=""
    candidate="$(env_get PROJECTS_DIR "")"
    case "$candidate" in
        "~") candidate="$HOME" ;;
        "~/"*) candidate="${HOME}${candidate#\~}" ;;
    esac
    if [ -z "$candidate" ]; then
        die_server "PROJECTS_DIR не задан в .env.server (нужен абсолютный путь к каталогу проектов)"
    fi
    case "$candidate" in
        /*) ;;
        *) candidate="$ROOT_DIR/$candidate" ;;
    esac
    if [ ! -d "$candidate" ]; then
        die_server "PROJECTS_DIR=$candidate не существует или не каталог"
    fi

    PROJECTS_DIR_ABS="$(cd "$candidate" && pwd -P)"
    if [ "$PROJECTS_DIR_ABS" = "/" ] || [ "$PROJECTS_DIR_ABS" = "${HOME:-/nonexistent}" ]; then
        warn_server "PROJECTS_DIR=$PROJECTS_DIR_ABS — слишком широкий каталог для read-write доступа агента"
    fi
    export PROJECTS_DIR="$PROJECTS_DIR_ABS"
}

# check_projects_permissions — предупреждает, если каталог проектов не writable.
check_projects_permissions() {
    if [ -w "$PROJECTS_DIR_ABS" ]; then
        return 0
    fi
    warn_server "нет прав на запись в $PROJECTS_DIR_ABS — агент не сможет править проекты"
}

# warn_on_uid_mismatch — сверяет HERMES_UID/GID с хост-пользователем (Linux).
warn_on_uid_mismatch() {
    [ "$(uname -s)" = "Linux" ] || return 0
    local hermes_uid hermes_gid host_uid host_gid
    hermes_uid="$(env_get HERMES_UID 1000)"
    hermes_gid="$(env_get HERMES_GID 1000)"
    host_uid="$(id -u)"
    host_gid="$(id -g)"
    if [ "$hermes_uid" != "$host_uid" ] || [ "$hermes_gid" != "$host_gid" ]; then
        warn_server "HERMES_UID:GID=${hermes_uid}:${hermes_gid} != хост ${host_uid}:${host_gid} — файлы могут создаваться от другого владельца"
    fi
}

# check_model_config — убеждается, что модель задана.
check_model_config() {
    local model
    model="$(env_get MODEL_DEFAULT "")"
    if [ -z "$model" ]; then
        die_server "MODEL_DEFAULT не задан в .env.server — укажите модель и ключ провайдера"
    fi
}

# ensure_credentials — гарантирует логин/пароль/секрет webapp-gate (пишет в .env.server).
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

    log_server "генерация кредов webapp-gate в .env.server"
    {
        printf '\n# --- %s: сгенерировано server.sh ---\n' "$STACK_NAME"
        [ -n "$user" ] || printf 'HERMES_DASHBOARD_USER=admin\n'
        [ -n "$pass" ] || printf 'HERMES_DASHBOARD_PASSWORD=%s\n' "$(gen_secret 16)"
        [ -n "$secret" ] || printf 'HERMES_DASHBOARD_SECRET=%s\n' "$(gen_secret 32)"
    } >> "$ENV_FILE"
    chmod 600 "$ENV_FILE"
}

# ensure_data_dirs — создаёт каталоги данных агента и Caddy (права 700).
ensure_data_dirs() {
    mkdir -p "$DATA_DIR" "$CADDY_DATA_DIR" "$CADDY_CONFIG_DIR"
    chmod 700 "$DATA_DIR" "$CADDY_DATA_DIR" "$CADDY_CONFIG_DIR" 2>/dev/null || true
}

# wait_for_hermes — ждёт healthcheck контейнера агента (webapp 9120).
wait_for_hermes() {
    local deadline=$((SECONDS + HEALTH_TIMEOUT)) status
    while [ "$SECONDS" -lt "$deadline" ]; do
        status="$("$DOCKER_BIN" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$CONTAINER_NAME" 2>/dev/null || true)"
        if [ "$status" = "healthy" ]; then
            return 0
        fi
        if [ "$status" = "unhealthy" ]; then
            return 1
        fi
        if ! container_running; then
            warn_server "контейнер $CONTAINER_NAME остановился"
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

# print_summary — печатает URL, креды, пути и состояние опций.
print_summary() {
    local https_port http_port url default_user default_pass domain projects_target
    https_port="$(env_get HERMES_HTTPS_PORT 443)"
    http_port="$(env_get HERMES_HTTP_PORT 80)"
    domain="$(env_get HERMES_DOMAIN)"
    url="https://${domain}"
    if [ "$https_port" != "443" ]; then
        url="${url}:${https_port}"
    fi
    default_user="$(env_get HERMES_DASHBOARD_USER admin)"
    default_pass="$(env_get HERMES_DASHBOARD_PASSWORD "")"
    projects_target="$(env_get PROJECTS_TARGET /opt/data/projects)"

    cat <<EOF

Hermes Agent (серверный стек) запущен.

  Webapp:  ${url}
      логин:  ${default_user}
      пароль: ${default_pass:-(не задан — webapp не стартует)}
      Вход:   страница /login (basic-auth), затем webapp.

  Hermes Desktop — Settings → Machines → Saved connections → Add connection:
      вид:         Remote machine
      Machine URL: ${url}
      вход:        Sign in (логин/пароль) или Session token (HERMES_SESSION_TOKEN)

  Проекты:        ${PROJECTS_DIR_ABS}  →  ${projects_target}
  Данные агента:  ./data/server
  Caddy:          порты ${https_port} (HTTPS) / ${http_port} (HTTP)

EOF

    if [ "$NO_SEARCH" -eq 1 ]; then
        printf '  SearXNG:        отключён (--no-search)\n'
    else
        printf '  SearXNG:        http://%s-searxng:8080 (внутри сети стека)\n' "$STACK_NAME"
    fi

    if [ "$WITH_DOCKER" -eq 1 ]; then
        printf '  Docker:         включён (--docker): изолированный dind, тома в ./data/server/docker-dind\n'
    else
        printf '  Docker:         выключен (безопасный режим); включить: ./server.sh --docker\n'
    fi

    if [ -f "$ROOT_DIR/$MOUNTS_FILE" ]; then
        printf '  Доп. каталоги:  %s\n' "$MOUNTS_FILE"
    fi

    cat <<EOF

  Логи:  ./server.sh --logs
  Стоп:  ./server.sh --down

EOF
}

# env_get — читает переменную: окружение приоритетнее .env.server (как в
# compose, пустая переменная окружения тоже считается заданной), затем файл,
# затем fallback. Inline « #» режется только у некавыченного значения.
env_get() {
    local name="$1" fallback="${2:-}" value quoted=0 env_path="$ENV_FILE"
    if value="$(printenv "$name" 2>/dev/null)"; then
        printf '%s' "$value"
        return 0
    fi
    if [ ! -f "$env_path" ] && [ -f "$COMPOSE_ENV_FILE" ]; then
        env_path="$COMPOSE_ENV_FILE"
    fi
    if [ -f "$env_path" ]; then
        value="$(grep -E "^${name}=" "$env_path" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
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

# log_server — информационное сообщение в stderr.
log_server() {
    printf '[server] %s\n' "$*" >&2
}

# warn_server — предупреждение в stderr.
warn_server() {
    printf '[server] ВНИМАНИЕ: %s\n' "$*" >&2
}

# die_server — завершает скрипт с сообщением об ошибке.
die_server() {
    printf '[server] ОШИБКА: %s\n' "$*" >&2
    exit 1
}

# usage — справка по использованию скрипта.
usage() {
    cat <<'EOF'
server.sh — серверный запуск Hermes Agent за Caddy (docker-compose.server.yaml)

Использование:
  ./server.sh              запуск (hermes + caddy + searxng, без DinD)
  ./server.sh --docker     + опциональный Docker-in-Docker демон
  ./server.sh --pull       принудительно обновить образы из реестра
  ./server.sh --no-search  без SearXNG
  ./server.sh --logs       логи агента в реальном времени
  ./server.sh --status     состояние контейнеров стека
  ./server.sh --down       остановить и удалить контейнеры
  ./server.sh --help       эта справка

Переменные окружения:
  HERMES_DOMAIN            домен для Caddy и webapp.public_url
  PROJECTS_DIR             каталог проектов на сервере (абсолютный путь)
  HERMES_HTTP_PORT         внешний HTTP-порт Caddy (по умолчанию 80)
  HERMES_HTTPS_PORT        внешний HTTPS-порт Caddy (по умолчанию 443)
  DOCKER_BIN               путь к docker CLI (по умолчанию docker из PATH)
EOF
}

main "$@"
