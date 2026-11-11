# Hermes Agent — локальный стенд разработчика

Один `docker compose`-стек, который поднимает на рабочей машине отдельный
Hermes Agent: с доступом к вашему каталогу проектов, веб-поиском и собственным
Docker-демоном внутри контейнера. Стек не пересекается с серверным контуром: своё
имя compose-проекта, своя сеть, свой каталог данных, свой демон Docker.

Собран на основе рабочего локального стенда (образ `nousresearch/hermes-agent`
v0.23.0, схема Docker-in-Docker, overlay конфига). Секретов в репозитории нет:
ключи и пароли живут только в `.env` (git-ignored).

## Что внутри

| Сервис | Образ | Назначение |
|--------|-------|------------|
| `hermes` | `nousresearch/hermes-agent` | агент: gateway + dashboard (Remote Gateway для Desktop) + webapp |
| `dind` | `docker:dind` | отдельный Docker-демон для `docker` CLI внутри агента |
| `searxng` | `searxng/searxng` | локальный метапоиск для MCP-сервера `searxng` |

Порты на хосте (по умолчанию):

| Порт | Что | Доступ |
|------|-----|--------|
| 9119 | dashboard — к нему подключается Hermes Desktop | логин/пароль (basic-auth) |
| 9123 | webapp («Desktop» в браузере) | тот же логин/пароль |

## Требования

- Docker Engine 24+ или Docker Desktop с плагином `compose` (`docker compose version`);
- bash (Linux, macOS, WSL2);
- 8 ГБ RAM и ~15 ГБ диска (образ агента ~4.5 ГБ, DinD — отдельно);
- ключ хотя бы одного LLM-провайдера (OpenRouter, DeepSeek, Z.AI, Anthropic, …).

## Быстрый старт

```bash
cd <каталог-репозитория>
./run.sh                 # первый запуск: создаст .env и попросит его заполнить
```

Первый запуск останавливается намеренно: без модели агент неработоспособен.
Заполните минимум:

```ini
MODEL_DEFAULT=anthropic/claude-opus-4.6   # модель в терминах вашего провайдера
MODEL_PROVIDER=auto                       # или openrouter / deepseek / zai / custom
OPENROUTER_API_KEY=sk-or-...              # ключ выбранного провайдера
```

и запустите снова:

```bash
./run.sh
```

Скрипт сгенерирует пароль и секрет dashboard (запишет их в `.env`), поднимет
контейнеры, дождётся healthcheck и напечатает адреса и креды.

### Подключение Hermes Desktop

1. Hermes Desktop → **Settings → Gateways → Add gateway**.
2. Адрес: `<ip-машины>:9119` (или `127.0.0.1:9119`, если Desktop на той же машине).
3. Логин и пароль — те, что напечатал `run.sh` (`HERMES_DASHBOARD_USER` /
   `HERMES_DASHBOARD_PASSWORD` в `.env`).

### Webapp в браузере

Откройте `http://<ip-машины>:9123` — это тот же интерфейс Desktop, который
отдаёт сам gateway. Вход по тем же логину и паролю.

## Проекты и права

Каталог проектов хоста монтируется внутрь контейнера:

- `PROJECTS_DIR` — путь на хосте (по умолчанию `../projects` рядом с
  репозиторием; если такого каталога нет — запуск останавливается и просит
  задать путь явно);
- `PROJECTS_TARGET` — точка монтирования (по умолчанию `/opt/data/projects`).

Родительский каталог репозитория автоматически **не** монтируется: агент
получает read-write доступ только к тому каталогу, который вы указали.

Агент видит и правит **реальные файлы** на хосте. Каталог только для чтения
монтировать нельзя — `run.sh` предупредит, если нет прав на запись.

Файлы внутри контейнера создаются от `HERMES_UID:HERMES_GID`, чтобы на хосте они
принадлежали вам:

```bash
id -u   # подставьте в HERMES_UID
id -g   # подставьте в HERMES_GID
```

На Linux несовпадение UID даёт файлы от чужого владельца (предупреждение
печатает `run.sh`). На Docker Desktop (macOS/Windows) оставьте `1000`.

## Модель и провайдеры

Модель задаётся в `.env` и один раз записывается в рантайм-конфиг при старте
контейнера:

```ini
MODEL_DEFAULT=deepseek-chat
MODEL_PROVIDER=deepseek
DEEPSEEK_API_KEY=sk-...
```

Смена модели через **Settings → Model** в Desktop сохраняется между перезапусками:
значения из env заполняются только если в конфиге их ещё нет.

Для любого OpenAI-совместимого endpoint (vLLM, LM Studio, корпоративный шлюз):

```ini
MODEL_PROVIDER=custom
MODEL_BASE_URL=http://192.168.1.50:8000/v1
MODEL_API_KEY=<ключ, если нужен>
MODEL_DEFAULT=<имя модели на этом endpoint>
```

Ключ в конфиг не попадает — в `config.yaml` пишется ссылка `${env:MODEL_API_KEY}`.

Ключи провайдеров передаются в контейнер пачкой (`OPENROUTER_API_KEY`,
`ANTHROPIC_API_KEY`, `DEEPSEEK_API_KEY`, `GLM_API_KEY`, `ZAI_API_KEY`,
`MINIMAX_API_KEY`, `KIMI_API_KEY`, `DASHSCOPE_API_KEY`, `GOOGLE_API_KEY`,
`XAI_API_KEY`, `OPENAI_API_KEY`) — заполняйте только нужный.

## Docker внутри контейнера (DinD)

Хостовый `/var/run/docker.sock` **не** монтируется. Внутри агента `docker` CLI
ходит в свой демон:

```bash
docker compose exec hermes docker info       # демон стека, не хостовый
docker compose exec hermes docker run --rm hello-world
```

Демон `dind` монтирует `./data` как `/opt/data`, а каталог проектов — как
`/projects`. Вложенные контейнеры видят те же файлы, но по этим путям (внутри
вложенного контейнера каталог проектов называется `/projects`, а не
`/opt/data/projects`):

```bash
docker compose exec hermes docker run --rm -v /projects/myapp:/work -w /work python:3.12 python -V
```

Что важно помнить:

- образы/контейнеры хоста недоступны — свой демон, `./data/docker-dind`
  можно удалить (потеряются образы песочницы);
- подсеть вложенных сетей — `10.200.0.0/16`, сеть стека — `10.211.0.0/24`
  (переопределяется `HERMES_SUBNET`);
- `dind` требует `privileged: true`; в средах, где это запрещено, сервис `dind`
  и переменную `DOCKER_HOST` из compose нужно убрать (тогда `docker` внутри
  агента работать не будет);
- `docker` CLI может отвечать ошибкой первые секунды после старта стека —
  healthcheck `dind` виден в `docker compose ps`.

Если вложенному Docker не хватает DNS (не резолвятся имена пакетов), поправьте
`DIND_DNS_1` / `DIND_DNS_2` в `.env`.

## Веб-поиск

MCP-сервер `searxng` ходит на локальный SearXNG по внутренней сети
(`SEARXNG_URL=http://searxng:8080`), порт наружу не публикуется. Конфиг —
`./searxng/settings.yml` из репозитория (JSON-формат ответов включён, без него
MCP не работает; лимитер отключён для локальной сети). Версия MCP-сервера
запинена в `config.yaml` (`mcp-searxng@2.10.0`), чтобы `npx` не тянул latest
при каждом старте.

Не нужен поиск — запускайте `./run.sh --no-search` (сервис останавливается,
инструмент веб-поиска будет недоступен).

### Вариант: корпоративный MCP-шлюз вместо локального SearXNG

Если стенд работает в контуре archeon, поиск можно брать из шлюза litellm
кластера omega — тот же SearXNG (движок Yandex Search API) плюс поисковые
адаптеры neuraldeep, всё за виртуальным ключом litellm:

- endpoint: `https://ai.archeon.io/mcp` (Streamable HTTP);
- авторизация: `Authorization: Bearer <виртуальный ключ litellm>`; без ключа
  шлюз отвечает `401 authentication_required` (проверено);
- инструменты: `searxng_mcp` (веб-поиск), `neuraldeep_search_mcp`
  (веб/Telegram-поиск, краулинг, транскрибация), `neuraldeep_book_mcp`;
- доступ к каждому серверу выдаётся ключу явно (`mcp_permissions` в админ-UI
  litellm) — «ключа вообще» недостаточно.

Включение:

```ini
# .env
MCP_GATEWAY_URL=https://ai.archeon.io/mcp
MCP_GATEWAY_KEY=<виртуальный ключ litellm>
```

```bash
cp config.d/litellm-mcp.yaml.example config.d/20-litellm-mcp.yaml
./run.sh --no-search          # локальный SearXNG не нужен
```

Файлы `config.d/*.yaml` монтируются в контейнер и сливаются поверх базового
overlay при каждом старте (см. `config.d/README.md`). Если URL или ключ не
заданы, Hermes отвергает такой сервер с явной ошибкой — литерал `${...}` в
Bearer-токен не подставляется.

Локальный SearXNG и шлюз можно держать одновременно (файл `config.d/` включён,
`--no-search` не используется): тогда в конфиге два источника поиска.

## Обновление образа

Тег зафиксирован в `.env` (`HERMES_TAG`, по умолчанию `v0.23.0`) — обновление
осознанное:

```bash
# 1. поменять HERMES_TAG в .env
# 2. обновить образ и перезапустить
./run.sh --pull
```

Перед обновлением полезно сделать копию `./data` — там сессии, память, скиллы и
рантайм-конфиг.

## Свой образ

Стек не собирает образ: используется официальный. Если нужны дополнительные
пакеты (свой Python/Node-стек, VPN-клиент, корпоративные CA), соберите образ на
базе официального:

```dockerfile
FROM nousresearch/hermes-agent:v0.23.0
USER root
RUN apt-get update && apt-get install -y --no-install-recommends <пакеты> \
    && rm -rf /var/lib/apt/lists/*
```

```bash
docker build -t hermes-dev:local .
# в .env:
#   HERMES_IMAGE=hermes-dev
#   HERMES_TAG=local
./run.sh
```

Интерфейс `/opt/hermes/init-config.sh` (монтируется из репозитория) и
`/opt/hermes/config.yaml` (overlay) сохраняются — свои Dockerfile-слои их не
затрагивают.

## Структура каталогов

```
hermes-dev/
├── docker-compose.yaml     стек: hermes + dind + searxng
├── config.yaml             overlay обязательных секций конфига (без секретов)
├── scripts/init-config.sh  подготовка рантайм-конфига и запуск агента
├── config.d/               опциональные overlay-конфиги (*.yaml мержатся при старте)
├── searxng/settings.yml    конфиг локального SearXNG (JSON-ответы включены)
├── run.sh                  обёртка: старт, логи, статус, остановка
├── .env.example            шаблон окружения (копируется в .env)
└── data/                   создаётся при запуске (git-ignored)
    ├── config.yaml         рантайм-конфиг агента (правится Desktop'ом)
    ├── .env                ключи, добавленные из UI
    ├── sessions/, skills/, state.db, logs/
    └── docker-dind/        образы и контейнеры вложенного демона
```

`data/` — это весь стейт агента. Удалить каталог = начать с чистого листа
(проекты не затрагиваются). Перенести стенд на другую машину = скопировать
репозиторий вместе с `data/`.

## Безопасность

- `.env` не попадает в git (`.gitignore`), пароли dashboard генерируются
  случайно при первом запуске;
- dashboard и webapp слушают `0.0.0.0`, но требуют basic-auth; без пароля
  dashboard не стартует (fail-closed);
- **не публикуйте порты 9119/9123 в интернет**: это полноценный агент с
  терминалом и файловым доступом. Для удалённого доступа — SSH-туннель
  (`ssh -L 9119:localhost:9119 user@host`) или VPN;
- ключи провайдеров видны процессу агента (это его рабочий инструмент), но не
  попадают в файлы конфига — только ссылками `${env:...}`.

**Модель угроз — честно.** Сокет Docker хоста не монтируется, но сервис `dind`
запущен как `privileged` и отдаёт неаутентифицированный API на `tcp://dind:2375`
внутри сети стека. Контейнер с такими правами может смонтировать файловую
систему хоста, то есть **агент (и любой код, который он запускает) способен
получить root на машине**. Это инструмент для разработчика, а не песочница для
недоверенного кода:

- запускайте стенд только на своей машине и только со своим кодом;
- не давайте доступ к портам 9119/9123 посторонним;
- не нужен Docker внутри агента — уберите сервис `dind` и переменную
  `DOCKER_HOST` из compose: это заметно уменьшает поверхность;
- нужна настоящая изоляция — запускайте стек в отдельной ВМ, а не на рабочей
  системе.

## Ограничения

- Один стенд на машину по умолчанию: имя compose-проекта и имена контейнеров
  фиксированы. Второй стенд — копия репозитория со своим `STACK_NAME` в `.env`,
  другими `HERMES_DASHBOARD_PORT`/`HERMES_WEBAPP_PORT`, своим `HERMES_SUBNET` и
  своим каталогом `data/` (он создаётся рядом с копией).
- Мессенджеры (Telegram, MAX и т.д.) не настроены: стенд предназначен для
  работы из Desktop/webapp.
- Стек рассчитан на x86_64: `dind` и браузерный стек образа на ARM не гарантированы.
- Стенд рассчитан на запуск на хосте с Docker Engine/Desktop. Запуск внутри
  другого контейнера (DinD-в-DinD) не проверялся: вложенный привилегированный
  демон может конфликтовать с внешним.
- Windows без WSL2: `run.sh` — bash-скрипт; используйте WSL2 либо запускайте
  `docker compose up -d` вручную, предварительно создав `.env` (файл
  `searxng/settings.yml` уже есть в репозитории).

## Диагностика

| Симптом | Причина / действие |
|---------|--------------------|
| `dashboard не стартует`, порт 9119 закрыт | пустые `HERMES_DASHBOARD_PASSWORD`/`HERMES_DASHBOARD_SECRET` — non-loopback бинд без auth закрыт намеренно. `./run.sh` допишет креды; смотрите `./run.sh --logs` |
| Desktop подключается, но «unauthorized» | пароль из `.env` (`HERMES_DASHBOARD_PASSWORD`) — тот, что напечатал `run.sh`; после правки `.env` нужен `./run.sh --down && ./run.sh` |
| Агент отвечает ошибкой провайдера / 401 | неверный ключ или `MODEL_PROVIDER`; проверьте `docker compose exec hermes /opt/hermes/.venv/bin/hermes doctor` |
| `Cannot connect to the Docker daemon at tcp://dind:2375` | `dind` ещё стартует или упал: `docker compose ps`, `docker compose logs dind` |
| Вложенный Docker не качает пакеты | DNS: задайте `DIND_DNS_1`/`DIND_DNS_2` в `.env` и перезапустите |
| Файлы в проектах от `root`/чужого UID | `HERMES_UID`/`HERMES_GID` не совпадают с хост-пользователем |
| `bind: address already in use` | занят 9119/9123 — поменяйте `HERMES_DASHBOARD_PORT`/`HERMES_WEBAPP_PORT` |
| Правки `config.yaml` не применились | overlay применяется при старте контейнера: `./run.sh --down && ./run.sh` |
| MCP `searxng` не отвечает | стек поднят с `--no-search` либо `docker compose logs searxng`; конфиг `./searxng/settings.yml` должен существовать (идёт из репозитория) |
| `permission denied` при записи в `data/` | каталог принадлежит другому пользователю: `sudo chown -R $(id -u):$(id -g) data` |
| `PROJECTS_DIR=... не существует` | укажите путь явно в `.env`: рядом с репозиторием нет `../projects` |

Полезные команды:

```bash
./run.sh --status                                # состояние контейнеров
./run.sh --logs                                  # логи агента
docker compose exec hermes /opt/hermes/.venv/bin/hermes config   # рантайм-конфиг
docker compose exec hermes /opt/hermes/.venv/bin/hermes doctor   # проверка окружения
```

## Как это устроено

1. **Образ без сборки.** `docker-compose.yaml` берёт `nousresearch/hermes-agent`
   с тегом из `HERMES_TAG`; свои слои — отдельным Dockerfile (раздел «Свой образ»).
2. **Overlay конфига.** `config.yaml` репозитория монтируется в
   `/opt/hermes/config.yaml`. При старте `scripts/init-config.sh`:
   - создаёт рантайм-конфиг `/opt/data/config.yaml` из шаблона образа, если его нет
     (обычно образ уже создал его в cont-init — тогда placeholder-значения модели
     снимаются по совпадению файла с шаблоном);
   - заполняет `model.*` из `MODEL_*`, только если значения ещё не заданы
     (правки из Desktop не затираются);
   - глубоко сливает overlay поверх рантайм-конфига — обязательные секции
     (`webapp`, `memory`, MCP `searxng`) есть при каждом старте, остальное
     (сессии, ключи, добавленные из UI) не затрагивается; комментарии в конфиге
     сохраняются (round-trip через ruamel.yaml);
   - запускает `hermes gateway run` из venv агента.
3. **Dashboard и webapp** — supervised-процессы внутри того же контейнера
   (`HERMES_DASHBOARD=1`), поэтому отдельных сервисов для UI нет.
4. **DinD** — `docker:dind` с пулом вложенных сетей вне дефолтных диапазонов и
   явным DNS; `data/` смонтирован как `/opt/data`, каталог проектов — как
   `/projects`, чтобы вложенные контейнеры видели те же файлы.