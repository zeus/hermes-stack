#!/bin/sh
# init-config.sh — подготовка рантайм-конфига и запуск Hermes Agent
#
# Назначение: перед стартом агента привести /opt/data/config.yaml к рабочему
# состоянию локального стека:
#   1. создать рантайм-конфиг, если его нет (обычно образ уже сидит
#      cli-config.yaml.example в cont-init — stage2-hook, см. Dockerfile образа);
#   2. снять placeholder-значения модели из шаблона (anthropic/claude-opus-4.6,
#      provider auto, openrouter base_url), если конфиг побайтово равен шаблону,
#      и заполнить model.* из env (MODEL_DEFAULT / MODEL_PROVIDER /
#      MODEL_BASE_URL / MODEL_API_KEY). Пользовательские значения НЕ
#      перезаписываются: смена модели через Hermes Desktop (Settings → Model)
#      сохраняется между перезапусками контейнера;
#   3. слить overlay /opt/hermes/config.yaml (смонтирован из репозитория) в
#      рантайм-конфиг, чтобы обязательные секции (webapp, memory, MCP searxng)
#      были на месте при каждом старте, даже если агент их перезапишет; затем
#      опциональные config.d/*.yaml и HERMES_EXTRA_OVERLAY (серверный overlay
#      с public_url и trusted_proxies);
#   4. запустить переданную команду (`gateway run`) от venv агента.
#
# YAML разбирается ruamel.yaml (round-trip: комментарии и порядок ключей
# сохраняются) — он есть в venv образа. PyYAML — фолбэк для своей сборки:
# в системном python3 образа PyYAML нет, а venv официального образа ставится
# по pyproject.toml (там ruamel.yaml, не PyYAML).
#
# Секретов здесь нет: MODEL_API_KEY пишется в конфиг как ссылка
# ${env:MODEL_API_KEY}, значение подставляет сам Hermes из окружения контейнера.

set -e

CONFIG_FILE="/opt/data/config.yaml"
TEMPLATE_FILE="/opt/hermes/cli-config.yaml.example"
OVERLAY_FILE="/opt/hermes/config.yaml"
# Дополнительные overlay-файлы (опциональные, монтируются из ./config.d).
OVERLAY_DIR="/opt/hermes/config.d"
PYTHON="/opt/hermes/.venv/bin/python3"

# Рантайм-конфига нет — создаём из шаблона образа (как это делает установщик).
if [ ! -f "$CONFIG_FILE" ]; then
  if [ -f "$TEMPLATE_FILE" ]; then
    cp "$TEMPLATE_FILE" "$CONFIG_FILE"
  else
    echo "[init-config] ВНИМАНИЕ: нет $CONFIG_FILE и шаблона $TEMPLATE_FILE — overlay не будет применён, агент стартует с дефолтами ядра" >&2
  fi
fi

# Заполнение model.* из env и слияние overlay.
# Ошибка подготовки конфига не должна мешать запуску агента: печатаем
# предупреждение и продолжаем (дефолты ядра работоспособны).
if [ -f "$CONFIG_FILE" ]; then
  "$PYTHON" - "$CONFIG_FILE" "$TEMPLATE_FILE" "$OVERLAY_FILE" "$OVERLAY_DIR" <<'PYEOF' || \
    echo "[init-config] ВНИМАНИЕ: не удалось подготовить $CONFIG_FILE (см. ошибку выше)" >&2
import glob
import hashlib
import os
import sys

config_path, template_path, overlay_path, overlay_dir = sys.argv[1:5]


def load_document(path: str):
    """Прочитать YAML: ruamel.yaml (round-trip) с фолбэком на PyYAML.

    Возвращает пару (документ, writer), где writer(doc, dest) пишет файл тем же
    движком: round-trip сохраняет комментарии и порядок ключей.
    """
    try:
        from ruamel.yaml import YAML
    except ImportError:
        import yaml as pyyaml

        with open(path) as handle:
            document = pyyaml.safe_load(handle) or {}

        def writer(doc: dict, dest: str) -> None:
            with open(dest, "w") as out:
                pyyaml.safe_dump(
                    doc,
                    out,
                    default_flow_style=False,
                    sort_keys=False,
                    allow_unicode=False,
                )

        return document, writer

    engine = YAML(typ="rt")
    engine.preserve_quotes = True
    with open(path) as handle:
        document = engine.load(handle) or {}

    def writer(doc: dict, dest: str) -> None:
        with open(dest, "w") as out:
            engine.dump(doc, out)

    return document, writer


def load_plain(path: str):
    """Прочитать overlay без комментариев (только данные).

    Комментарии overlay-файлов не переносятся в рантайм-конфиг: ruamel при
    слиянии прикрепляет их к чужим ключам и может испортить отступы (а пустой
    dict с комментариями выгружается невалидно). Рантайм-конфиг читается и
    пишется round-trip — его собственные комментарии сохраняются.
    """
    try:
        from ruamel.yaml import YAML as RuamelYAML

        engine = RuamelYAML(typ="safe")
        with open(path) as handle:
            return engine.load(handle) or {}
    except ImportError:
        import yaml as pyyaml

        with open(path) as handle:
            return pyyaml.safe_load(handle) or {}


def digest(path: str) -> str:
    """sha256 файла — по нему отличаем нетронутый шаблон от правок пользователя."""
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def fill_if_unset(cfg: dict, section: str, key: str, value: str) -> None:
    """Записать значение в секцию, только если ключ отсутствует или пуст."""
    if not value:
        return
    node = cfg.setdefault(section, {})
    if not isinstance(node, dict):
        return  # list-форма секции (например, fallback-цепочка) — не трогаем
    if not str(node.get(key) or "").strip():
        node[key] = value


def merge_in_place(base: dict, overlay: dict) -> None:
    """Слить overlay в base: dict — рекурсивно, остальное — заменой."""
    for key, value in overlay.items():
        if isinstance(base.get(key), dict) and isinstance(value, dict):
            merge_in_place(base[key], value)
        else:
            base[key] = value


def drop_dotted_key(cfg: dict, dotted: str) -> None:
    """Удалить ключ по dotted-пути (a.b.c), если он есть."""
    parts = str(dotted).split(".")
    node = cfg
    for part in parts[:-1]:
        if not isinstance(node, dict) or part not in node:
            return
        node = node[part]
    if isinstance(node, dict):
        node.pop(parts[-1], None)


cfg, write_cfg = load_document(config_path)

# Конфиг побайтово равен шаблону образа -> это первый запуск, а не выбор
# пользователя: значения модели в шаблоне — примеры, их надо снять.
if os.path.isfile(template_path) and digest(config_path) == digest(template_path):
    model = cfg.get("model")
    if isinstance(model, dict):
        for key in ("default", "provider", "base_url", "api_key"):
            model.pop(key, None)

fill_if_unset(cfg, "model", "default", os.environ.get("MODEL_DEFAULT", "").strip())
fill_if_unset(cfg, "model", "provider", os.environ.get("MODEL_PROVIDER", "").strip())
fill_if_unset(cfg, "model", "base_url", os.environ.get("MODEL_BASE_URL", "").strip())
# api_key хранится в конфиге только ссылкой на env — значение остаётся в .env.
if os.environ.get("MODEL_API_KEY", "").strip():
    fill_if_unset(cfg, "model", "api_key", "${env:MODEL_API_KEY}")

# Overlay: обязательные секции поверх рантайм-конфига. init_drop_keys удаляются
# до слияния (deep-merge не умеет удалять) и в итоговый конфиг не попадают.
# Порядок: базовый overlay репозитория, затем опциональные файлы ./config.d/*.yaml
# по алфавиту, затем дополнительный overlay режима (HERMES_EXTRA_OVERLAY —
# серверный config.server.yaml) последним, чтобы его секции были приоритетнее.
overlay_files = [overlay_path] + sorted(glob.glob(os.path.join(overlay_dir, "*.yaml")))
extra_overlay = os.environ.get("HERMES_EXTRA_OVERLAY", "").strip()
if extra_overlay:
    if os.path.isfile(extra_overlay):
        overlay_files.append(extra_overlay)
    else:
        print(
            f"[init-config] ВНИМАНИЕ: HERMES_EXTRA_OVERLAY={extra_overlay} не найден",
            file=sys.stderr,
        )
for path in overlay_files:
    if not os.path.isfile(path):
        continue
    overlay = load_plain(path)
    for dotted in overlay.pop("init_drop_keys", None) or []:
        drop_dotted_key(cfg, dotted)
    merge_in_place(cfg, overlay)

# Стенд запущен без SearXNG (./run.sh --no-search): убираем локальный MCP-сервер,
# иначе агент ходит на остановленный сервис и логи наполняются ошибками
# подключения. Поиск при этом может приходить из другого MCP (config.d/).
if os.environ.get("HERMES_NO_SEARCH", "").strip() == "1":
    drop_dotted_key(cfg, "mcp_servers.searxng")

write_cfg(cfg, config_path)
PYEOF
fi

# Передаём управление Hermes (gateway run / другая команда из compose).
exec /opt/hermes/.venv/bin/hermes "$@"