[English](README.en.md) | **Русский**

# Hermes Agent — изолированный стек: локально и на сервере

![License](https://img.shields.io/github/license/zeus/hermes-stack?style=flat-square)
![Docker Compose](https://img.shields.io/badge/docker%20compose-ready-2496ED?style=flat-square&logo=docker&logoColor=white)
![Hermes Agent](https://img.shields.io/badge/Hermes%20Agent-latest-6E56CF?style=flat-square)
![Caddy](https://img.shields.io/badge/TLS-Caddy-1F88C0?style=flat-square&logo=caddy&logoColor=white)
![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen?style=flat-square)

Один `docker compose` — два режима: **локальная песочница разработчика** и
**серверный web-доступ за Caddy**. Агент живёт в контейнере, видит только явно
смонтированные каталоги, не получает сокет Docker хоста и по умолчанию не
запускает привилегированных контейнеров.

## Зачем это (продающие пункты)

- **Изоляция от системы.** Терминал, файловые операции и браузер агента
  выполняются внутри контейнера. Системный Python, глобальный npm, `~/.bashrc`,
  системные пакеты и демон Docker хоста остаются нетронутыми.
- **Сложно «сломать» машину.** Агент видит только то, что вы смонтировали
  (`PROJECTS_DIR`, плюс явные read-only каталоги в `docker-compose.mounts.yaml`).
  Сокет `/var/run/docker.sock` не монтируется. По умолчанию в стеке **нет
  привилегированных контейнеров**.
- **Изоляция разработчиков.** У каждого свой compose-проект, своя сеть, свой
  каталог данных `./data` и свои порты. Второй стенд на одной машине — другой
  `STACK_NAME`, порты и `HERMES_SUBNET`. Файлы в проектах создаются с вашим
  `HERMES_UID:HERMES_GID`.
- **Зависимости — в контейнерах.** `pip`/`npm`/`apt` внутри контейнера агента
  не пачкают хост. Нужны контейнеры для сборок и сервисов — включается
  опциональный `--docker`: отдельный Docker-in-Docker демон со своими образами
  (не демон хоста).
- **Повторяемость.** Версия образа задаётся одной переменной (`HERMES_TAG`,
  по умолчанию `latest` — без фиксации на старой версии). Конфиг — overlay из
  репозитория, секретов в git нет. Удалить `./data` = начать с чистого листа.
- **Один вход для человека.** Браузер открывает webapp (Desktop-интерфейс) по
  логину/паролю; Hermes Desktop подключается к тому же инстансу как Remote
  machine. На сервере наружу смотрит только Caddy с автоматическим HTTPS.
- **Секреты — по желанию в Bitwarden.** Встроенный source для Bitwarden
  Secrets Manager и плагин `vaultwarden` для Bitwarden Password Manager /
  Vaultwarden — см. раздел ниже.
- **Доступ к компьютеру — по чатам.** Плагин
  [`hermes-device-chat-gate`](https://github.com/zeus/hermes-device-chat-gate)
  включает `device="user"` только в выбранных чатах (по умолчанию выключено).

**Честная граница.** Это изоляция от случайных поломок и от лишних данных, а
не песочница для злонамеренного кода: ядро общее. Опциональный `--docker`
поднимает `privileged`-контейнер (эквивалент root на хосте) — включайте только
осознанно. Нужна жёсткая граница — запускайте стек в отдельной ВМ.

## Что внутри

| Режим | Файл | Сервисы | Внешние порты |
|-------|------|---------|---------------|
| Локальный | `docker-compose.yaml` | `hermes`, `searxng`, опционально `dind` (`--docker`) | `9120` (webapp) |
| Серверный | `docker-compose.server.yaml` | `caddy`, `hermes`, `searxng`, опционально `dind` (`--docker`) | `443`/`80` (только Caddy) |

- **`hermes`** — официальный образ `nousresearch/hermes-agent` (`HERMES_TAG=latest`).
  Gateway отдаёт webapp (Desktop в браузере) и native `/api/ws` на порту 9120.
  Отдельный `hermes dashboard` не поднимается (`HERMES_DASHBOARD=0`) — один
  процесс на инстанс, без конфликта «сессия занята».
- **`searxng`** — локальный метапоиск для MCP-сервера `searxng` (порт наружу не
  публикуется). Отключается `--no-search`.
- **`dind`** — опциональный профиль `docker`: изолированный Docker-демон для
  `docker` CLI внутри агента. Образы: `./data/docker-dind` (локально),
  `./data/server/docker-dind` (серверный стек).
- **`caddy`** — только в серверном режиме: автоматический TLS для
  `HERMES_DOMAIN`, HTTP→HTTPS, проксирует webapp-listener `hermes:9120`.

## Быстрый старт: локально

Требования: Docker Engine 24+ / Docker Desktop с `docker compose`, bash, ~8 ГБ
RAM и ~15 ГБ диска, ключ любого LLM-провайдера.

```bash
cp .env.example .env        # или сразу ./run.sh — создаст .env и попросит заполнить
# заполните .env: MODEL_DEFAULT и ключ провайдера (OPENROUTER_API_KEY / DEEPSEEK_API_KEY / ...)
./run.sh
```

`run.sh` сгенерирует логин, пароль и секрет подписи сессий (допишет в `.env`),
поднимет контейнеры, дождётся healthcheck и напечатает адрес:

```
Webapp:  http://<ip-машины>:9120
    логин:  dev
    пароль: <сгенерирован>
```

Откройте адрес в браузере → страница входа → webapp. Остановить:
`./run.sh --down`.

Полезные флаги: `--docker` (включить DinD-песочницу), `--no-search` (без
SearXNG), `--pull` (обновить образ), `--logs`, `--status`, `--help`.

### Проекты и дополнительные каталоги

- `PROJECTS_DIR` — каталог на хосте (в `.env` или окружении). Если пусто,
  `run.sh` берёт `../projects` рядом с репозиторием; если его нет — просит
  задать путь явно. Монтируется в `/opt/data/projects` (read-write).
- `PROJECTS_TARGET` — точка монтирования в контейнере.
- Дополнительные каталоги:

```bash
cp docker-compose.mounts.example.yaml docker-compose.mounts.yaml
# отредактируйте пути (источник — абсолютный путь хоста, цель — /opt/data/mounts/<имя>)
./run.sh                    # обёртка сама добавит файл в compose
```

Рекомендуется монтировать лишние каталоги read-only (`:ro`), а `PROJECTS_DIR`
держать узким: это единственный read-write-каталог агента (помимо `./data`).

### Локальный стек без привилегированных контейнеров

По умолчанию `dind` **не запускается**: агенту доступен сам контейнер, но не
Docker. Нужны контейнеры для зависимостей и сборок —

```bash
./run.sh --docker
```

При этом внутри агента `docker` CLI ходит в отдельный демон `dind`
(`DOCKER_HOST=tcp://dind:2375`), а не в демон хоста. Ещё раз: `dind` —
`privileged`-контейнер; для жёсткой границы используйте ВМ.

## Серверный режим: Caddy + webapp

Назначение: сервер, открытый в интернет/корпоративную сеть; наружу смотрит
только Caddy (80/443) с валидным TLS, после входа по логину/паролю открывается
webapp. Порт 9120 наружу не публикуется.

```bash
cp .env.server.example .env.server
# заполните .env.server:
#   HERMES_DOMAIN=hermes.example.com   # голое имя хоста, без https://
#   MODEL_DEFAULT=... и ключ провайдера
#   PROJECTS_DIR=/srv/projects         # абсолютный путь
./server.sh
```

Что нужно заранее: A/AAAA-запись `HERMES_DOMAIN` на сервер, открытые 80/443,
свободные порты (по умолчанию). Caddy сам получит и продлит сертификат
Let's Encrypt. `./server.sh` сгенерирует логин/пароль, поднимет стек, дождётся
healthcheck и напечатает:

```
Webapp:  https://hermes.example.com
    логин:  admin
    пароль: <сгенерирован>
```

Откройте URL → `/login` → логин/пароль → webapp. Остановить: `./server.sh --down`.

- `--docker` — включить опциональный DinD; `--no-search` — без SearXNG;
  `--pull` — обновить образы; `--logs`, `--status`, `--help`.
- Данные: `./data/server` (агент) и `./data/caddy` (сертификаты Caddy).
- Для проверки на самом сервере до DNS: `HERMES_DOMAIN=localhost` (Caddy
  выпустит самоподписанный сертификат); нестандартные `HERMES_HTTP_PORT`/
  `HERMES_HTTPS_PORT` годятся для такой локальной проверки — для публичного
  домена Let's Encrypt требует 80/443.
- **Безопасность входа.** Basic-auth — один общий пароль без MFA; upstream
  рекомендует для интернета OIDC/OAuth (Nous Portal, Keycloak, Authentik) или
  VPN/Cloudflare Tunnel. Этот стек даёт рабочий логин/пароль «из коробки»;
  для публичного хоста ограничьте доступ (файрвол/фронтовый прокси) или
  настройте OIDC-провайдер по документации Hermes (`webapp-auth`).
- `HERMES_SESSION_TOKEN` (опционально) включает вход по deployment-токену
  (в контейнер уходит как `HERMES_DASHBOARD_SESSION_TOKEN`, рекомендуется ≥32
  случайных символов) — удобно для Hermes Desktop (Session token) и Mobile.
- За Caddy в `config.server.yaml` заданы `webapp.public_url` и
  `dashboard.trusted_proxies = HERMES_TRUSTED_PROXY_IP/32` (статический IP
  Caddy, по умолчанию `10.213.0.10`) — принимаются только `X-Forwarded-*` от
  самого Caddy, а не от любого контейнера сети.

## Hermes Desktop: установка и подключение

**Установка.** Скачайте приложение со страницы Hermes Desktop
(<https://hermesagent.com/desktop>) — macOS (Apple Silicon), Windows; на Linux
поставьте Hermes CLI и выполните `hermes desktop`. Либо, если Hermes уже
установлен локально, запустите `hermes desktop` — приложение поднимется на
вашем существующем конфиге.

**Первый запуск.** Экран выбора предлагает **Connect to existing Hermes**
(подключиться к существующему шлюзу) или установить Hermes локально.

**Подключение к инстансу из этого репозитория:**

1. **Settings → Machines** (в старых сборках — *Settings → Gateways* или
   *Settings → Connections*).
2. **Saved connections → Add connection** → вид **Remote machine**.
3. **Name** — уникальное имя (например, `Laptop`, `Prod`).
4. **Machine URL**:
   - локальный стек: `http://<ip-машины>:9120` (или `http://127.0.0.1:9120`);
   - серверный стек: `https://hermes.example.com`.
5. **Authentication**:
   - **Sign in** — приложение откроет `/login` бэкенда; введите логин/пароль
     из `.env` / `.env.server`;
   - **Session token** — вставьте значение `HERMES_SESSION_TOKEN`, если он задан.
6. **Save connection** → **Test** → должно показать *Reachable* (проверяются
   HTTP и WebSocket).

Альтернатива для одноразового подключения: **Primary machine → Connection
mode → Remote machine** → Machine URL → **Test remote** → **Save and reconnect**.

### Несколько инстансов в одном Desktop

- Каждый инстанс (локальный, сервер, ноутбук, SSH-хост) — отдельная запись в
  **Settings → Machines → Saved connections**. Все подключения живые
  одновременно; переключение — селектором машины в сайдбаре Sessions.
- **Primary** — машина по умолчанию для вызовов без явного имени; настройка
  *At startup, return to Sessions on the last-used gateway* позволяет
  возвращаться на последнюю использованную машину после перезапуска.
- Дубликаты URL отклоняются; **Test** проверяет HTTP и WebSocket; **Update all
  instances** рассылает обновление Hermes на все доступные машины.
- Быстрый переход: `Cmd/Ctrl+K` → *Machines*; кнопка-вилка в рейле агентов.
- Агенты и чаты остаются за своей машиной; `@профиль-машина` разводит
  одинаковые имена агентов.

## Плагин `hermes-device-chat-gate`

Тумблер Desktop **«Выполнение на этом компьютере»** действует на всё
пространство агента: включили — компьютер видят все чаты. Плагин
[`zeus/hermes-device-chat-gate`](https://github.com/zeus/hermes-device-chat-gate)
сужает это до allowlist по чатам: по умолчанию `device="user"` выключен в
каждом чате и включается точечно.

**Установка backend-половины** (в контейнере агента):

```bash
docker compose exec hermes /opt/hermes/.venv/bin/hermes \
  plugins install zeus/hermes-device-chat-gate --enable
# серверный стек:
# docker compose --env-file .env.server -f docker-compose.server.yaml exec hermes \
#   /opt/hermes/.venv/bin/hermes plugins install zeus/hermes-device-chat-gate --enable
```

**Desktop-половина:**

- в **Webapp** backend сам публикует плагин в `desktop-plugins` — включите его
  в *Hermes Market → Plugins → Installed* (тумблер);
- в нативном **Hermes Desktop** (Electron) скопируйте `plugin.js` в локальную
  папку Desktop-плагинов:

```bash
docker compose cp hermes:/opt/data/plugins/device-chat-gate/desktop/plugin.js /tmp/plugin.js
mkdir -p ~/.hermes/desktop-plugins/device-chat-gate
cp /tmp/plugin.js ~/.hermes/desktop-plugins/device-chat-gate/plugin.js
# затем: Hermes Market → Plugins → Local Files → Reload local plugins
```

**Использование:**

1. Включите общий выключатель: *Настройки агента → Доступ → Безопасность и
   разрешения → Ваш компьютер → Выполнение на этом компьютере* (классический
   интерфейс: *Настройки → Шлюзы → Ваш компьютер*).
2. Кнопка **«Компьютер»** над полем ввода (синяя — доступ в этом чате включён,
   серая — выключен), команда `⌘K` «Компьютер для этого чата» или слэш-команда
   в чате: `/devallow on|off|list`.
3. Allowlist хранится в `<HERMES_HOME>/user-device-chats.json`. Автосжатие
   чата доступ сохраняет; `/branch` создаёт новый `session_id` — доступ для
   ветки включается заново.

**Ограничения:** allowlist лежит внутри контейнера агента — это дисциплина для
нормальной работы, а не граница против скомпрометированного агента (жёсткая
граница — тумблер Desktop на вашей машине). Плагин рассчитан на один профиль
на процесс; REST-маршруты доступны любому вошедшему пользователю инстанса.

Подробности: [`README` плагина](https://github.com/zeus/hermes-device-chat-gate/blob/main/README.ru.md).

## Bitwarden / Vaultwarden (рекомендация)

Не держите ключи провайдеров в `.env` и тем более в git — отдайте их менеджеру
паролей.

**1) Bitwarden Secrets Manager (встроено в Hermes):**

```bash
docker compose exec -it hermes /opt/hermes/.venv/bin/hermes secrets bitwarden setup
# статус/обновление:
docker compose exec hermes /opt/hermes/.venv/bin/hermes secrets bitwarden status
docker compose exec hermes /opt/hermes/.venv/bin/hermes secrets bitwarden sync
```

Мастер установит `bws`, сохранит access-token в `/opt/data/.env` внутри
контейнера (не в `.env` репозитория) и привяжет проект; ключи подтягиваются
при старте процессов.

**2) Bitwarden Password Manager / self-hosted Vaultwarden** — плагин
[`vaultwarden`](https://github.com/hansipie/hermes-vaultwarden) (из каталога
Hermes):

```bash
docker compose exec hermes /opt/hermes/.venv/bin/hermes plugins install vaultwarden --enable
```

В контейнере нужен CLI `bw` (кладите в постоянный каталог, чтобы переживало
пересоздание контейнера):

```bash
docker compose exec hermes sh -c 'npm install -g --prefix /opt/data @bitwarden/cli'
docker compose exec -it hermes sh -c 'export PATH=/opt/data/bin:$PATH; bw config server https://bitwarden.example.com; bw login; export BW_SESSION=$(bw unlock --raw); /opt/hermes/.venv/bin/hermes vaultwarden setup'
```

Секреты — **custom fields одного vault-айтема**, имя поля = имя переменной
окружения (`OPENROUTER_API_KEY`, `DEEPSEEK_API_KEY`, ...). В `config.yaml`
(через `hermes config set`): `plugins.enabled` содержит `vaultwarden`,
`secrets.vaultwarden.enabled: true`, `item_id: <UUID айтема>` (в новых версиях
плагина; в старых — `item_name` с UUID или именем айтема),
`binary_path: /opt/data/bin/bw`. Значения применяются **один раз на процесс**:
после включения/ротации секретов перезапустите gateway/dashboard (`./run.sh
--down && ./run.sh`).

## Как это устроено

1. **Единый фронт.** `scripts/init-config.sh` готовит `/opt/data/config.yaml`
   при старте: шаблон образа → заполнение `model.*` из `MODEL_*` (только если
   не задано — правки из Desktop сохраняются) → overlay `config.yaml` →
   `config.d/*.yaml` → `HERMES_EXTRA_OVERLAY` (серверный `config.server.yaml`) →
   `exec hermes gateway run`. `HERMES_DASHBOARD=0`: webapp-listener `:9120` —
   единственный процесс UI.
2. **Sign-in gate.** Webapp не имеет своей авторизации: при non-loopback бинде
   включается gate провайдера `basic` (username/пароль/секрет из env). Пустой
   пароль = fail-closed.
3. **Overlay без секретов.** Ключи в `config.yaml` — только ссылки
   `${env:...}`; значения в `.env` (git-ignored).
4. **Сеть.** У каждого стека своя bridge-сеть: локальная `10.212.0.0/24`,
   серверная `10.213.0.0/24` (переопределяется `HERMES_SUBNET`); вложенный
   dockerd раздаёт сети из `10.200.0.0/16`.
5. **Данные.** `./data` (локально) и `./data/server` + `./data/caddy`
   (сервер) — весь стейт; `./data/docker-dind` или `./data/server/docker-dind` —
   образы DinD.

## Обновление

`HERMES_TAG=latest` по умолчанию (версия не запинена). Обновить осознанно:

```bash
./run.sh --pull      # или ./server.sh --pull
```

Нужна воспроизводимость — закрепите тег `HERMES_TAG=v1.1.2` в `.env` /
`.env.server`. Перед обновлением сделайте копию `./data`.

## Свой образ

Свои пакеты (VPN-клиент, корпоративные CA, редкие утилиты) — отдельным
`Dockerfile` на базе официального:

```dockerfile
FROM nousresearch/hermes-agent:latest
USER root
RUN apt-get update && apt-get install -y --no-install-recommends <пакеты> \
    && rm -rf /var/lib/apt/lists/*
```

```bash
docker build -t hermes-dev:local .
# в .env: HERMES_IMAGE=hermes-dev  HERMES_TAG=local
```

`init-config.sh`, `config.yaml` и `config.d/` монтируются из репозитория и
слоями не затрагиваются.

## Структура репозитория

```
hermes-stack/
├── docker-compose.yaml             локальный стек
├── docker-compose.server.yaml      серверный стек (Caddy + hermes + searxng)
├── docker-compose.mounts.example.yaml  пример доп. каталогов (override)
├── Caddyfile                       reverse proxy серверного стека
├── config.yaml                     overlay обязательных секций (base)
├── config.server.yaml              серверный overlay (public_url, trusted_proxies)
├── config.d/                       опциональные overlay-файлы (*.yaml)
├── scripts/init-config.sh          подготовка рантайм-конфига и запуск gateway
├── searxng/settings.yml            конфиг локального SearXNG
├── run.sh / server.sh              обёртки запуска/остановки/логов
├── .env.example / .env.server.example
└── data/                           состояние (git-ignored, создаётся запуском)
```

## Безопасность и модель угроз

- `.env`, `.env.server`, `data/` — в `.gitignore`; пароли gate генерируются
  случайно при первом запуске.
- **Никогда не публикуйте порт webapp (9120) напрямую в интернет.** В
  серверном режиме наружу смотрит только Caddy с TLS; сырой HTTP-порт не
  публикуется. Для удалённого доступа к локальному стеку — VPN/SSH-туннель
  (`ssh -L 9120:localhost:9120 user@host`).
- Basic-auth — общий пароль; для интернета предпочтительнее OIDC/OAuth
  (Nous Portal, Keycloak, Authentik) или Cloudflare Tunnel/Tailscale.
- `dind` (`--docker`) — `privileged`-контейнер: агент (и запущенный им код)
  получает права уровня root на хосте. Не включайте без необходимости; для
  жёсткой изоляции — отдельная ВМ.
- Каталог в `PROJECTS_DIR` агент видит read-write; не монтируйте туда `~`,
  `.ssh`, ключи и секреты. Дополнительные каталоги — лучше `:ro`.
- `./data` содержит сессии, память, `.env` и токены — бэкапьте и не коммитьте.

## Диагностика

| Симптом | Причина / действие |
|---------|--------------------|
| `webapp не стартует`, порт 9120 закрыт | пустые `HERMES_DASHBOARD_PASSWORD`/`HERMES_DASHBOARD_SECRET` — non-loopback бинд без auth закрыт намеренно. `./run.sh` допишет креды; смотрите `./run.sh --logs` |
| Вход `401 Invalid credentials` | пароль из `.env`/`.env.server` (`HERMES_DASHBOARD_PASSWORD`); после правки — `--down` и снова запуск |
| Ошибка провайдера / 401 | проверьте `MODEL_PROVIDER`, ключ и `MODEL_DEFAULT`: `docker compose exec hermes /opt/hermes/.venv/bin/hermes doctor`. `MODEL_DEFAULT`/`MODEL_PROVIDER`/`MODEL_BASE_URL` из `.env` применяются только если ещё не заданы в `data/config.yaml` — меняйте их в Desktop/Settings → Model или `hermes config set` |
| `Cannot connect to the Docker daemon at tcp://dind:2375` | `--docker` не включён либо `dind` ещё стартует: `./run.sh --docker`, `docker compose ps` |
| Caddy не выдаёт сертификат | DNS `HERMES_DOMAIN` не указывает на сервер или закрыты 80/443; `./server.sh --logs` / `docker logs <stack>-caddy` |
| Файлы в проектах от чужого UID | `HERMES_UID`/`HERMES_GID` не совпадают с хост-пользователем (`id -u`, `id -g`) |
| `bind: address already in use` | занят `HERMES_WEBAPP_PORT` (или 80/443) — поменяйте в env |
| Правки `config.yaml` не применились | overlay применяется при старте: `--down` и снова запуск |
| `PROJECTS_DIR=... не существует` | укажите путь явно в `.env`/`.env.server` |
| MCP `searxng` не отвечает | стек поднят с `--no-search` или `docker compose logs searxng` |

Полезные команды:

```bash
./run.sh --status
./run.sh --logs
docker compose exec hermes /opt/hermes/.venv/bin/hermes config
docker compose exec hermes /opt/hermes/.venv/bin/hermes doctor
```

## Ссылки

- Hermes Agent: <https://github.com/NousResearch/hermes-agent> · документация:
  <https://hermes-agent.nousresearch.com/docs/>
- Hermes Desktop и Webapp: раздел *Desktop & Webapp* в документации Hermes.
- Плагин `device-chat-gate`:
  <https://github.com/zeus/hermes-device-chat-gate>
- Плагин `vaultwarden`: <https://github.com/hansipie/hermes-vaultwarden>

Лицензия: MIT (см. `LICENSE`).
