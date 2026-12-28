**English** | [Русский](README.md)

# Hermes Agent — isolated stack: local sandbox & server deployment

![License](https://img.shields.io/github/license/zeus/hermes-stack?style=flat-square)
![Docker Compose](https://img.shields.io/badge/docker%20compose-ready-2496ED?style=flat-square&logo=docker&logoColor=white)
![Hermes Agent](https://img.shields.io/badge/Hermes%20Agent-latest-6E56CF?style=flat-square)
![Caddy](https://img.shields.io/badge/TLS-Caddy-1F88C0?style=flat-square&logo=caddy&logoColor=white)
![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen?style=flat-square)

One `docker compose` setup, two modes: a **local developer sandbox** and a
**server deployment behind Caddy**. The agent lives in a container, sees only
explicitly mounted directories, never gets the host Docker socket, and runs no
privileged containers by default.

## Why this stack

- **Isolated from your system.** The agent's terminal, file operations and
  browser run inside a container. Your host Python, global npm packages,
  `~/.bashrc`, system packages and the host Docker daemon stay untouched.
- **Hard to break your machine.** The agent only sees what you mount
  (`PROJECTS_DIR`, plus explicit read-only folders from
  `docker-compose.mounts.yaml`). `/var/run/docker.sock` is not mounted. By
  default there are **no privileged containers** in the stack.
- **Developer isolation.** Every instance has its own compose project, network,
  `./data` state and ports. A second stand on the same machine uses another
  `STACK_NAME`, ports and `HERMES_SUBNET`. Files in projects are created with
  your `HERMES_UID:HERMES_GID`.
- **Dependencies in containers.** `pip`/`npm`/`apt` inside the agent container
  never pollute the host. Need containers for builds and services? Opt in with
  `--docker`: a separate Docker-in-Docker daemon with its own images (not the
  host daemon).
- **Reproducible.** The image version is one variable (`HERMES_TAG`, default
  `latest` — no pin to an old version). Config is an overlay from this repo; no
  secrets in git. Delete `./data` and start clean.
- **One human-facing entry point.** A browser opens the webapp (Desktop UI)
  with a username and password; Hermes Desktop connects to the same instance as
  a Remote machine. In server mode only Caddy with automatic HTTPS is public.
- **Secrets in Bitwarden (optional but recommended).** Built-in Bitwarden
  Secrets Manager source plus the `vaultwarden` plugin for Bitwarden Password
  Manager / Vaultwarden.
- **Per-chat access to your computer.** The
  [`hermes-device-chat-gate`](https://github.com/zeus/hermes-device-chat-gate)
  plugin enables `device="user"` only in selected chats (off by default).

**Honest boundary.** This protects you from accidental damage and accidental
data exposure, not from malicious code — the kernel is shared. The optional
`--docker` mode starts a `privileged` container (host-root equivalent); enable
it deliberately. For a hard security boundary, run the stack in a dedicated VM.

## What is inside

| Mode | File | Services | Published ports |
|------|------|----------|-----------------|
| Local | `docker-compose.yaml` | `hermes`, `searxng`, optional `dind` (`--docker`) | `9120` (webapp) |
| Server | `docker-compose.server.yaml` | `caddy`, `hermes`, `searxng`, optional `dind` (`--docker`) | `443`/`80` (Caddy only) |

- **`hermes`** — official `nousresearch/hermes-agent` image (`HERMES_TAG=latest`).
  The gateway serves the webapp (Desktop in a browser) and native `/api/ws` on
  port 9120. The standalone `hermes dashboard` is not started
  (`HERMES_DASHBOARD=0`) — one process per instance, no "session busy" conflicts.
- **`searxng`** — local meta-search for the `searxng` MCP server (not published).
  Disable with `--no-search`.
- **`dind`** — optional `docker` profile: an isolated Docker daemon for the
  `docker` CLI inside the agent. Images live in `./data/docker-dind` (local) or
  `./data/server/docker-dind` (server stack).
- **`caddy`** — server mode only: automatic TLS for `HERMES_DOMAIN`,
  HTTP→HTTPS redirect, reverse proxy to the webapp listener `hermes:9120`.

## Quick start: local

Requirements: Docker Engine 24+ / Docker Desktop with `docker compose`, bash,
~8 GB RAM and ~15 GB disk, an API key of any LLM provider.

```bash
cp .env.example .env        # or run ./run.sh — it creates .env and stops to ask
# fill in .env: MODEL_DEFAULT and the provider key (OPENROUTER_API_KEY / DEEPSEEK_API_KEY / ...)
./run.sh
```

`run.sh` generates the login, password and session-signing secret (appends them
to `.env`), starts the containers, waits for the healthcheck and prints:

```
Webapp:  http://<host-ip>:9120
    login:    dev
    password: <generated>
```

Open the URL in a browser → login page → webapp. Stop with `./run.sh --down`.

Flags: `--docker` (enable the DinD sandbox), `--no-search` (no SearXNG),
`--pull` (update image), `--logs`, `--status`, `--help`.

### Projects and extra folders

- `PROJECTS_DIR` — host directory (in `.env` or environment). If empty, `run.sh`
  uses `../projects` next to the repo; if missing, it asks you to set the path.
  Mounted at `/opt/data/projects` (read-write).
- `PROJECTS_TARGET` — mount point inside the container.
- Extra folders:

```bash
cp docker-compose.mounts.example.yaml docker-compose.mounts.yaml
# edit paths (host source is absolute, container target under /opt/data/mounts/<name>)
./run.sh                    # the wrapper passes the override file automatically
```

Prefer `:ro` for extra folders and keep `PROJECTS_DIR` narrow: it is the agent's
only read-write host directory (besides `./data`).

### Local stack without privileged containers

`dind` is **not started by default**: the agent gets the container itself but
no Docker daemon. If you need containers for dependencies and builds:

```bash
./run.sh --docker
```

Inside the agent the `docker` CLI then talks to a separate `dind` daemon
(`DOCKER_HOST=tcp://dind:2375`), not to the host daemon. Again: `dind` is a
`privileged` container; use a VM for a hard boundary.

## Server mode: Caddy + webapp

Intended for a server exposed to the internet or a corporate network; only
Caddy (80/443) is public with valid TLS, and after logging in with a username
and password you get the webapp. Port 9120 is not published.

```bash
cp .env.server.example .env.server
# fill in .env.server:
#   HERMES_DOMAIN=hermes.example.com   # bare hostname, no https://
#   MODEL_DEFAULT=... and a provider key
#   PROJECTS_DIR=/srv/projects         # absolute path
./server.sh
```

Prerequisites: an A/AAAA record for `HERMES_DOMAIN` pointing at the server, open
80/443, free ports (defaults). Caddy obtains and renews the Let's Encrypt
certificate automatically. `./server.sh` generates credentials, starts the
stack, waits for the healthcheck and prints:

```
Webapp:  https://hermes.example.com
    login:    admin
    password: <generated>
```

Open the URL → `/login` → username/password → webapp. Stop with `./server.sh --down`.

- `--docker` — enable the optional DinD; `--no-search` — no SearXNG;
  `--pull` — update images; `--logs`, `--status`, `--help`.
- State: `./data/server` (agent) and `./data/caddy` (Caddy certificates).
- For a pre-DNS test: `HERMES_DOMAIN=localhost` (Caddy issues a self-signed
  certificate); non-standard `HERMES_HTTP_PORT` / `HERMES_HTTPS_PORT` are only
  for such a local test — a public domain needs 80/443 for Let's Encrypt.
- **Login security.** Basic auth is one shared password without MFA; upstream
  recommends OIDC/OAuth (Nous Portal, Keycloak, Authentik) or VPN/Cloudflare
  Tunnel for internet-facing hosts. This stack gives you working
  username/password auth out of the box; restrict access (firewall/front proxy)
  or configure an OIDC provider per Hermes `webapp-auth` docs for production.
- `HERMES_SESSION_TOKEN` (optional) enables deployment-token auth (passed to the
  container as `HERMES_DASHBOARD_SESSION_TOKEN`; ≥32 random characters
  recommended) — handy for Hermes Desktop (Session token) and Mobile.
- Behind Caddy, `config.server.yaml` sets `webapp.public_url` and
  `dashboard.trusted_proxies = HERMES_TRUSTED_PROXY_IP/32` (Caddy's static IP,
  default `10.213.0.10`) — only `X-Forwarded-*` from Caddy itself is trusted,
  not from any container in the stack network.

## Hermes Desktop: install and connect

**Install.** Download the app from the Hermes Desktop page
(<https://hermesagent.com/desktop>) — macOS (Apple Silicon), Windows; on Linux
install the Hermes CLI and run `hermes desktop`. If Hermes is already installed
locally, just run `hermes desktop` — the app starts on your existing config.

**First run.** The choice screen offers **Connect to existing Hermes** or a
local Hermes install.

**Connecting to an instance from this repo:**

1. **Settings → Machines** (older builds: *Settings → Gateways* or
   *Settings → Connections*).
2. **Saved connections → Add connection** → kind **Remote machine**.
3. **Name** — a unique machine name (e.g. `Laptop`, `Prod`).
4. **Machine URL**:
   - local stack: `http://<host-ip>:9120` (or `http://127.0.0.1:9120`);
   - server stack: `https://hermes.example.com`.
5. **Authentication**:
   - **Sign in** — opens the backend `/login` page; use the username/password
     from `.env` / `.env.server`;
   - **Session token** — paste the value of `HERMES_SESSION_TOKEN` if set.
6. **Save connection** → **Test** → it should report *Reachable* (checks HTTP
   and WebSocket).

One-off alternative: **Primary machine → Connection mode → Remote machine** →
Machine URL → **Test remote** → **Save and reconnect**.

### Several instances in one Desktop

- Each instance (local, server, laptop, SSH host) is a separate entry in
  **Settings → Machines → Saved connections**. All connections stay live at
  once; switch machines with the machine selector in the Sessions sidebar.
- **Primary** is the fallback machine for calls that do not name one; the
  *At startup, return to Sessions on the last-used gateway* setting resumes the
  last used machine after a restart.
- Duplicate URLs are rejected; **Test** checks HTTP and WebSocket; **Update all
  instances** fans out the Hermes update to every reachable machine.
- Quick jump: `Cmd/Ctrl+K` → *Machines*; plug button in the agent rail.
- Agents and chats stay with their machine; `@profile-machine` disambiguates
  same-named agents.

## `hermes-device-chat-gate` plugin

The Desktop switch **"Run on this computer"** applies to the agent as a whole:
once on, every chat can use the computer. The
[`zeus/hermes-device-chat-gate`](https://github.com/zeus/hermes-device-chat-gate)
plugin narrows this to a per-chat allowlist: `device="user"` is off in every
chat by default and enabled selectively.

**Install the backend half** (inside the agent container):

```bash
docker compose exec hermes /opt/hermes/.venv/bin/hermes \
  plugins install zeus/hermes-device-chat-gate --enable
# server stack:
# docker compose --env-file .env.server -f docker-compose.server.yaml exec hermes \
#   /opt/hermes/.venv/bin/hermes plugins install zeus/hermes-device-chat-gate --enable
```

**Desktop half:**

- **Webapp**: the backend publishes the plugin into `desktop-plugins`; enable it
  in *Hermes Market → Plugins → Installed* (toggle);
- native **Hermes Desktop** (Electron) loads plugins from its own local folder;
  copy `plugin.js` there:

```bash
docker compose cp hermes:/opt/data/plugins/device-chat-gate/desktop/plugin.js /tmp/plugin.js
mkdir -p ~/.hermes/desktop-plugins/device-chat-gate
cp /tmp/plugin.js ~/.hermes/desktop-plugins/device-chat-gate/plugin.js
# then: Hermes Market → Plugins → Local Files → Reload local plugins
```

**Usage:**

1. Enable the global switch: *Agent settings → Access → Safety & Approvals →
   This computer → Remote execution* (classic UI: *Settings → Gateways →
   This computer*).
2. The **"Computer"** button above the composer (blue — enabled for this chat,
   grey — off), the `⌘K` command "Computer for this chat", or the slash command
   `/devallow on|off|list`.
3. The allowlist is stored in `<HERMES_HOME>/user-device-chats.json`.
   Auto-compression keeps access; `/branch` creates a new `session_id` — enable
   access for the branch again.

**Limitations:** the allowlist lives inside the agent container — discipline for
normal use, not a boundary against a compromised agent (the hard boundary is the
Desktop switch on your machine). One profile per process is assumed; REST routes
are available to any signed-in user of the instance.

See the [plugin README](https://github.com/zeus/hermes-device-chat-gate/blob/main/README.md).

## Bitwarden / Vaultwarden (recommended)

Do not keep provider keys in `.env`, let alone in git — hand them to a password
manager.

**1) Bitwarden Secrets Manager (built into Hermes):**

```bash
docker compose exec -it hermes /opt/hermes/.venv/bin/hermes secrets bitwarden setup
# status / sync:
docker compose exec hermes /opt/hermes/.venv/bin/hermes secrets bitwarden status
docker compose exec hermes /opt/hermes/.venv/bin/hermes secrets bitwarden sync
```

The wizard installs `bws`, stores the access token in `/opt/data/.env` inside
the container (not the repo `.env`) and binds a project; secrets are loaded at
process startup.

**2) Bitwarden Password Manager / self-hosted Vaultwarden** — the
[`vaultwarden`](https://github.com/hansipie/hermes-vaultwarden) plugin (from the
Hermes catalog):

```bash
docker compose exec hermes /opt/hermes/.venv/bin/hermes plugins install vaultwarden --enable
```

Install the `bw` CLI inside the container (use a persistent path so it survives
container recreation):

```bash
docker compose exec hermes sh -c 'npm install -g --prefix /opt/data @bitwarden/cli'
docker compose exec -it hermes sh -c 'export PATH=/opt/data/bin:$PATH; bw config server https://bitwarden.example.com; bw login; export BW_SESSION=$(bw unlock --raw); /opt/hermes/.venv/bin/hermes vaultwarden setup'
```

Secrets are **custom fields of one vault item**, field name = environment
variable name (`OPENROUTER_API_KEY`, `DEEPSEEK_API_KEY`, ...). In `config.yaml`
(via `hermes config set`): `plugins.enabled` includes `vaultwarden`,
`secrets.vaultwarden.enabled: true`, `item_id: <item UUID>` (newer plugin
versions; older ones use `item_name` with the UUID or item name),
`binary_path: /opt/data/bin/bw`. Values apply **once per process**: restart the
gateway/dashboard after enabling or rotating secrets (`./run.sh --down && ./run.sh`).

## How it works

1. **Single front end.** `scripts/init-config.sh` prepares
   `/opt/data/config.yaml` at startup: image template → fill `model.*` from
   `MODEL_*` only when unset (Desktop edits survive) → overlay `config.yaml` →
   `config.d/*.yaml` → `HERMES_EXTRA_OVERLAY` (server `config.server.yaml`) →
   `exec hermes gateway run`. `HERMES_DASHBOARD=0`: the webapp listener `:9120`
   is the only UI process.
2. **Sign-in gate.** The webapp has no auth of its own: a non-loopback bind
   turns on the `basic` provider gate (username/password/secret from env). Empty
   password = fail-closed.
3. **Secret-free overlay.** Keys in `config.yaml` are `${env:...}` references
   only; values live in `.env` (git-ignored).
4. **Network.** Each stack has its own bridge: local `10.212.0.0/24`, server
   `10.213.0.0/24` (override `HERMES_SUBNET`); nested dockerd uses
   `10.200.0.0/16`.
5. **State.** `./data` (local) and `./data/server` + `./data/caddy` (server) hold
   all state; `./data/docker-dind` or `./data/server/docker-dind` holds DinD images.

## Updating

`HERMES_TAG=latest` by default (no version pin). Update deliberately:

```bash
./run.sh --pull      # or ./server.sh --pull
```

Need reproducibility? Pin a tag: `HERMES_TAG=v1.1.2` in `.env` / `.env.server`.
Back up `./data` before updating.

## Custom image

Add your packages (VPN client, corporate CAs, rare tools) in a `Dockerfile` on
top of the official image:

```dockerfile
FROM nousresearch/hermes-agent:latest
USER root
RUN apt-get update && apt-get install -y --no-install-recommends <packages> \
    && rm -rf /var/lib/apt/lists/*
```

```bash
docker build -t hermes-dev:local .
# in .env: HERMES_IMAGE=hermes-dev  HERMES_TAG=local
```

`init-config.sh`, `config.yaml` and `config.d/` are mounted from the repo and
are not affected by your layers.

## Repository layout

```
hermes-stack/
├── docker-compose.yaml             local stack
├── docker-compose.server.yaml      server stack (Caddy + hermes + searxng)
├── docker-compose.mounts.example.yaml  example extra mounts (override)
├── Caddyfile                       server reverse proxy
├── config.yaml                     base overlay (mandatory sections)
├── config.server.yaml              server overlay (public_url, trusted_proxies)
├── config.d/                       optional overlay files (*.yaml)
├── scripts/init-config.sh          runtime config preparation + gateway start
├── searxng/settings.yml            local SearXNG config
├── run.sh / server.sh              start/stop/log wrappers
├── .env.example / .env.server.example
└── data/                           state (git-ignored, created on start)
```

## Security and threat model

- `.env`, `.env.server`, `data/` are in `.gitignore`; gate passwords are
  generated randomly on first start.
- **Never expose webapp port 9120 directly to the internet.** In server mode
  only Caddy with TLS is public; the raw HTTP port is not published. For remote
  access to a local stack use a VPN or SSH tunnel
  (`ssh -L 9120:localhost:9120 user@host`).
- Basic auth is one shared password; for internet-facing hosts prefer
  OIDC/OAuth (Nous Portal, Keycloak, Authentik) or Cloudflare Tunnel/Tailscale.
- `dind` (`--docker`) is a `privileged` container: the agent (and any code it
  runs) gets host-root-equivalent power. Do not enable it unless needed; use a
  VM for a hard isolation boundary.
- The `PROJECTS_DIR` folder is read-write for the agent; do not mount `~`,
  `.ssh`, keys or secrets there. Mount extra folders read-only when possible.
- `./data` holds sessions, memory, `.env` and tokens — back it up and never
  commit it.

## Troubleshooting

| Symptom | Cause / action |
|---------|----------------|
| `webapp не стартует`, port 9120 closed | empty `HERMES_DASHBOARD_PASSWORD`/`HERMES_DASHBOARD_SECRET` — non-loopback bind without auth is fail-closed on purpose. `./run.sh` appends credentials; check `./run.sh --logs` |
| Login returns `401 Invalid credentials` | password from `.env`/`.env.server` (`HERMES_DASHBOARD_PASSWORD`); after editing run `--down` and start again |
| Provider error / 401 | check `MODEL_PROVIDER`, key and `MODEL_DEFAULT`: `docker compose exec hermes /opt/hermes/.venv/bin/hermes doctor`. `MODEL_DEFAULT`/`MODEL_PROVIDER`/`MODEL_BASE_URL` from `.env` are applied only when unset in `data/config.yaml` — change them in Desktop/Settings → Model or via `hermes config set` |
| `Cannot connect to the Docker daemon at tcp://dind:2375` | `--docker` not enabled, or `dind` is still starting: `./run.sh --docker`, `docker compose ps` |
| Caddy cannot get a certificate | DNS `HERMES_DOMAIN` does not point to the server or 80/443 are blocked; `./server.sh --logs` / `docker logs <stack>-caddy` |
| Files in projects owned by a different UID | `HERMES_UID`/`HERMES_GID` do not match the host user (`id -u`, `id -g`) |
| `bind: address already in use` | port `HERMES_WEBAPP_PORT` (or 80/443) is busy — change it in env |
| `config.yaml` edits have no effect | the overlay is applied at container start: `--down` and start again |
| `PROJECTS_DIR=... does not exist` | set the path explicitly in `.env`/`.env.server` |
| MCP `searxng` does not respond | the stack runs with `--no-search` or `docker compose logs searxng` |

Useful commands:

```bash
./run.sh --status
./run.sh --logs
docker compose exec hermes /opt/hermes/.venv/bin/hermes config
docker compose exec hermes /opt/hermes/.venv/bin/hermes doctor
```

## Links

- Hermes Agent: <https://github.com/NousResearch/hermes-agent> · docs:
  <https://hermes-agent.nousresearch.com/docs/>
- Hermes Desktop and Webapp: *Desktop & Webapp* in the Hermes docs.
- `device-chat-gate` plugin:
  <https://github.com/zeus/hermes-device-chat-gate>
- `vaultwarden` plugin: <https://github.com/hansipie/hermes-vaultwarden>

License: MIT (see `LICENSE`).
