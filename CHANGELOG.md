# CHANGELOG

## 2026-12-28 — публичная упаковка: серверный режим с Caddy, единый webapp и безопасный локальный режим

Репозиторий подготовлен к публичному использованию: описана изоляция и модель
угроз, добавлен серверный деплой с HTTPS-фронтом, локальный DinD вынесен в
опциональный профиль, а документация закрывает Hermes Desktop, device-chat-gate
и Bitwarden.

- `docker-compose.server.yaml` + `server.sh` + `Caddyfile`: серверный стек
  `caddy` → `hermes` → webapp-listener; наружу публикуются только 80/443
  Caddy, TLS получается автоматически; вход — логин/пароль (basic-auth gate
  Hermes); порт 9120 наружу не публикуется. Caddy получает статический IP
  (`HERMES_TRUSTED_PROXY_IP`) и только он — доверенный прокси для
  `X-Forwarded-*`; healthcheck проверяет `/api/status` (не просто TCP-порт),
  Caddy стартует после healthy. `WEBAPP_PUBLIC_URL` собирается с учётом
  `HERMES_HTTPS_PORT`; `server.sh --down/--logs/--status` работают без
  `.env.server`.
- `config.server.yaml` + `HERMES_EXTRA_OVERLAY` в `scripts/init-config.sh`:
  серверный overlay задаёт `webapp.public_url` (https://<домен>) и
  `dashboard.trusted_proxies = HERMES_TRUSTED_PROXY_IP/32` (только Caddy);
  overlay грузятся без
  комментариев (иначе ruamel переносил комментарии в чужие ключи и ломал YAML
  при `--no-search`/пустом `mcp_servers`).
- `docker-compose.yaml`: единый фронт на 9120 — `HERMES_DASHBOARD=0`, webapp и
  `/api/ws` отдаёт gateway; убраны отдельные порты dashboard/webapp (9119/9123),
  healthcheck переведён на 9120; добавлен опциональный `HERMES_SESSION_TOKEN`.
- DinD по умолчанию выключен: сервис `dind` перенесён в профиль `docker`
  (`./run.sh --docker`, `./server.sh --docker`), без флага раннее поднятый
  контейнер dind удаляется; это убирает privileged-контейнер из режима по
  умолчанию.
- `HERMES_TAG` по умолчанию `latest` (версия больше не запинена на v0.23.0);
  для воспроизводимости тег можно зафиксировать в env.
- `PROJECTS_DIR` в compose обязателен (`:?...`), `docker-compose.mounts.example.yaml`
  + автоподхват `docker-compose.mounts.yaml` обёртками — дополнительные каталоги
  хоста без правки compose.
- `run.sh`/`server.sh`: новые сценарии (`--docker`, серверные обёртки), генерация
  кредов, проверки домена/каталогов/UID, ожидание healthcheck, сводка с URL и
  инструкцией для Hermes Desktop.
- Документация: `README.md` (русский) и `README.en.md` (English) — маркетинговые
  тезисы, локальный и серверный режимы, проекты и доп. каталоги, подключение
  Hermes Desktop и несколько инстансов, `hermes-device-chat-gate`, Bitwarden /
  Vaultwarden, безопасность и диагностика; `MARKETING.md` — формулы для анонсов;
  `LICENSE` (MIT); `config.d/` пример обезличен.

## 2026-11-15 — подсеть стека вынесена из-под сети соседнего compose-проекта

Локальный стек, поднятый внутри dind другого стенда, занимал подсеть
`10.211.0.0/24` — ту же, что сеть внешнего стека. В netns dind появлялись два
маршрута на одну подсеть, и связь «агент ↔ dind» умирала: `dockerd` жив,
порт 2375 из агента таймаутится, рестарт dind не помогал.

- `docker-compose.yaml`: дефолт `HERMES_SUBNET` — `10.212.0.0/24`;
- `.env.example`, `README.md`: дефолт и объяснение, почему `10.211.0.0/24`
  использовать нельзя;
- существующий стек с прежней подсетью нужно пересоздать (`docker compose down`
  + `up -d`), иначе маршрут вернётся.

## 2026-11-10 — стенд собран и прошёл ревью

Первая версия локального стенда для разработчиков.

- `docker-compose.yaml`: стек `hermes` (официальный образ `nousresearch/hermes-agent`),
  `dind` (Docker-in-Docker с пулом вложенных сетей вне дефолтных диапазонов) и
  `searxng` (локальный метапоиск для MCP). Порты dashboard 9119 и webapp 9123,
  basic-auth обязателен, сокет хостового Docker не монтируется.
- `config.yaml`: overlay обязательных секций рантайм-конфига (память, сжатие,
  webapp, MCP `searxng` с запиненной версией, лимит шагов агента). Секретов нет —
  только `${env:...}`.
- `scripts/init-config.sh`: подготовка рантайм-конфига — создание из шаблона
  образа, снятие placeholder-модели шаблона, заполнение `model.*` из `MODEL_*`
  без перезаписи пользовательских значений, глубокое слияние overlay, запуск
  `gateway run`.
- `run.sh`: обёртка (старт, `--pull`, `--no-search`, `--logs`, `--status`, `--down`),
  генерация кредов dashboard, автоопределение каталога проектов, проверки UID/GID
  и healthcheck.
- `searxng/settings.yml`: конфиг SearXNG в репозитории (JSON-формат ответов),
  чтобы стек поднимался и прямым `docker compose up`.
- `.env.example`: шаблон окружения без значений-секретов; `.gitignore` исключает
  `.env` и `data/`.
- `README.md`: запуск, подключение Hermes Desktop и webapp, модели и провайдеры,
  DinD, обновление образа, свой образ, безопасность, ограничения, диагностика.

### Правки по итогам независимого ревью (GLM-5.3-Flash, Qwen3.8)

- `init-config.sh`: YAML разбирается `ruamel.yaml` (round-trip) с фолбэком на
  PyYAML — в venv официального образа PyYAML нет, скрипт падал на `import yaml`.
  Ошибка подготовки конфига больше не блокирует старт агента.
- `init-config.sh`: placeholder-модель шаблона снимается по совпадению файла с
  `cli-config.yaml.example` — образ создаёт конфиг в cont-init до запуска CMD,
  поэтому признак «файла не было» не срабатывал и `MODEL_*` из `.env` игнорировались.
- `docker-compose.yaml`: `STACK_NAME` параметризует имя проекта и имена всех трёх
  контейнеров — второй стенд на машине больше не конфликтует по именам.
- `docker-compose.yaml`: каталог проектов смонтирован в `dind` как `/projects`
  (раньше подсказка агенту обещала `/opt/data/projects`, которого в dind не было);
  добавлен healthcheck `dind`.
- `docker-compose.yaml`: конфиг SearXNG монтируется из репозитория, а не из
  `./data` — прямой `docker compose up` больше не создаёт каталог на месте файла.
- `run.sh`: `.env` создаётся только для запуска (`--down/--logs/--status` работают
  без него); `--no-search` останавливает ранее поднятый SearXNG; значение
  `PROJECTS_TARGET` берётся из `.env` и в сводке; значения из `.env`
  нормализуются (CR, кавычки, inline-комментарии).
- `run.sh`: родительский каталог репозитория больше не монтируется по умолчанию —
  при отсутствии `../projects` запуск требует явный `PROJECTS_DIR`.
- `README.md`: модель угроз описана честно (`dind` привилегированный — агент
  способен получить root на машине; это не песочница для недоверенного кода).

### Поиск через корпоративный MCP-шлюз (опция)

- `config.d/` — каталог опциональных overlay-конфигов: `*.yaml` монтируются в
  контейнер и сливаются поверх базового `config.yaml` по алфавиту.
- `config.d/litellm-mcp.yaml.example` — готовый блок для внешнего MCP-шлюза
  (Streamable HTTP, Bearer-токен из env): поисковые инструменты в одном
  remote MCP-сервере `gateway-search`.
- `.env.example`: `MCP_GATEWAY_URL` / `MCP_GATEWAY_KEY`; compose прокидывает их в
  контейнер, пустые значения приводят к отказу Hermes от сервера (fail-closed,
  литерал `${...}` в Bearer не подставляется).
- `--no-search` теперь не только останавливает контейнер SearXNG, но и убирает
  локальный MCP `searxng` из рантайм-конфига (`HERMES_NO_SEARCH=1`), чтобы
  агент не ходил на остановленный сервис.