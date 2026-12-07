# Architecture Guide (V2 line)

This document explains the AI-EngKit **V2 line** system architecture, the relationships between components, and the main data flows.

> **Line scope:** this branch (`v2`) is the V2 release line — native OpenCode 2 agent runtime with **no `oh-my-openagent`**, fully disjoint `-v2` volumes, and no shared state with the V1 line (`main` branch: OpenCode 1.x + `oh-my-openagent`, ports 8000/8080). The V1 architecture is documented on `main`; this file describes only V2. compose file `docker-compose.v2.yml`, env file `.env.v2`, image `ghcr.io/tryweb/ai-engkit:v2`.

## Table of Contents

- [System Overview](#system-overview)
- [Service Architecture](#service-architecture)
- [Port Coexistence](#port-coexistence)
- [ai-admin Dashboard](#ai-admin-dashboard)
- [Domain Compose Overlay (V1-only)](#domain-compose-overlay-v1-only)
- [Admin Agent (center connection)](#admin-agent-center-connection)
- [Container Architecture](#container-architecture)
- [Data Flow](#data-flow)
- [Network Architecture](#network-architecture)
- [Storage Architecture](#storage-architecture)
- [Startup Flow](#startup-flow)
- [Component Reference](#component-reference)
- [Configuration Options](#configuration-options)

## System Overview

AI-EngKit V2 is a Docker-based AI development environment that combines the OpenCode 2 AI assistant (backend), the OpenChamber 2 web UI (frontend), and a preinstalled day-to-day developer toolchain.

```mermaid
graph TB
    subgraph "Host"
        BROWSER["🌐 Browser<br/>OpenChamber Web UI"]
        ADMIN_BROWSER["🌐 Browser<br/>Admin Dashboard :8082"]
        DOCKER_EXEC["💻 docker exec<br/>OpenCode CLI (in-container only)"]
    end

    subgraph "Docker Environment (project v2)"
        subgraph "ai-engkit-v2 (ai-dev)"
            OC["OpenCode 2<br/>AI Assistant (Backend)"]
            CH["OpenChamber 2<br/>Web Server (Frontend)"]
            API["API :4095 (internal)"]
            TOOLS["Developer Tools<br/>git, python, tmux..."]
        end

        subgraph "ai-engkit-admin-v2 (ai-admin)"
            ADMIN["Admin Dashboard<br/>:8080 → host :8082"]
        end
    end

    subgraph "Host Resources"
        HOST_DOCKER["Docker Socket"]
    end

    BROWSER -->|"HTTP/WS host :8002 → :3000"| CH
    CH -->|"WebSocket :4095"| API
    ADMIN_BROWSER -->|"HTTP host :8082 → :8080"| ADMIN
    ADMIN -->|"docker exec"| OC
    DOCKER_EXEC["💻 docker exec<br/>OpenCode CLI (in-container only)"] -->|"exec into ai-engkit-v2"| OC
    OC -.->|"via named volumes"| GIT_VOLS["git-config-v2<br/>ssh-keys-v2 volumes"]
    OC -.->|"read/write"| HOST_DOCKER

    style BROWSER fill:#e1f5fe
    style ADMIN_BROWSER fill:#e1f5fe
    style DOCKER_EXEC fill:#e8f5e9
    style OC fill:#fff3e0
    style CH fill:#f3e5e5
    style API fill:#e3f2fd
    style ADMIN fill:#e8f5e9
    style GIT_VOLS fill:#e8f5e9
```

## Service Architecture

Compose project name is **`v2`** (`name: v2` in `docker-compose.v2.yml`). The image channel is `ghcr.io/tryweb/ai-engkit:${AI_ENGKIT_VERSION:-v2}` (override with `AI_ENGKIT_VERSION`; the dev stack `docker-compose.v2.dev.yml`, project `v2dev`, builds the image locally instead of pulling).

### Primary Services

```mermaid
graph LR
    subgraph "ai-dev Service (container ai-engkit-v2)"
        direction TB
        PORT3000[":3000 OpenChamber 2<br/>Web UI"]
        OC_API[":4095 OpenCode 2<br/>API Server"]
        ENTRYPOINT["entrypoint.sh (image ENTRYPOINT)"]
        INIT_SCRIPTS["entrypoint.d/* init scripts"]
        CMD_BOX["CMD: openchamber serve → reconcile-agent-models → openchamber logs"]
    end

    PORT3000 -->|"WebSocket/SSE"| OC_API
    ENTRYPOINT --> INIT_SCRIPTS
    INIT_SCRIPTS --> CMD_BOX
    CMD_BOX --> PORT3000

    style PORT3000 fill:#f3e5f5
    style OC_API fill:#e3f2fd
```

- **ai-dev** (`ai-engkit-v2`): workspace container. Image default `ENTRYPOINT` is `tini → /entrypoint.sh`; default `CMD` runs `openchamber serve`, then the agent-models reconcile script, then `openchamber logs`. No `healthcheck` block in Compose — the host `upgrade-v2.sh` health gate counts both services as `running` (`dc ps --status running`, 30 × 2 s).
- **ai-admin** (`ai-engkit-admin-v2`): same image, explicit `entrypoint: [tini, /entrypoint.sh]`, `working_dir: /opt/admin`, `command: bun run /opt/admin/server.ts`. Has its own `healthcheck` (`curl -f http://localhost:8080/healthz`, 30 s interval). Mounts the **host install directory** (`./.env.v2`, `./docker-compose.v2.yml`, `./admin-data-v2`, `./backups-v2`, `./extensions`) so the Admin UI upgrade path can rewrite them — these file-level binds only resolve when Compose runs **on the Docker host** (`install-v2.sh` / `upgrade-v2.sh` refuse to run inside a container).

### Service Dependencies

```mermaid
graph TD
    A["ai-dev starts"] --> D["OpenCode 2 API :4095 ready"]
    D --> E["OpenChamber 2 Web :3000 starts"]
    E --> F["Open the Web UI"]

    G["User accesses host :8002"] --> H["OpenChamber :3000"]
    H -->|"WebSocket/SSE"| I["OpenCode :4095"]

    style A fill:#fff3e0
    style D fill:#e3f2fd
    style E fill:#f3e5f5
    style H fill:#f3e5f5
    style I fill:#e3f2fd
```

## Port Coexistence

One host can run all four stacks at once. Every V2 volume is `-v2` (prod) or `-v2dev` (dev) suffixed because the OpenCode 2 binary migrates the shared `opencode.db` in place and would break V1 — V2 volumes are never shared with V1 or with each other.

| Service | V1 prod | V1 dev | V2 prod | V2 dev |
|---|---|---|---|---|
| OpenChamber | 8000 | 8001 | **8002** (`CHAMBER_V2_PORT`) | 8003 (`CHAMBER_V2DEV_PORT`) |
| Admin | 8080 | 8081 | **8082** (`ADMIN_V2_PORT`) | 8083 (`ADMIN_V2DEV_PORT`) |

Inside the containers both lines still listen on `:3000` (OpenChamber) and `:8080` (Admin); only the host mappings differ.

## ai-admin Dashboard

### Sidecar Service

ai-admin is a web-based admin dashboard shipped as a Docker sidecar service alongside the main `ai-dev` container. It runs on the same Bun runtime already present in the Docker image — **zero additional image layers**.

```mermaid
graph TB
    subgraph "Docker Compose (project v2)"
        subgraph "Main"
            AIDEV["ai-engkit-v2<br/>OpenCode 2 + OpenChamber 2"]
        end
        subgraph "Sidecar"
            AIADMIN["ai-engkit-admin-v2<br/>container :8080 → host :8082"]
        end
    end

    subgraph "Host (install directory)"
        HOST["Host Machine"]
        BROWSER["Browser"]
        DOCKER_SOCK["Docker Socket"]
    end

    BROWSER -->|"HTTP :8082"| AIADMIN
    AIADMIN -->|"docker exec"| AIDEV
    AIADMIN -->|"read/write"| ENV_FILE["/opt/ai-engkit/.env.v2"]
    AIADMIN -->|"read/write"| COMPOSE_FILE["/opt/ai-engkit/compose.yml"]
    AIADMIN -->|"stage"| STAGED_BASE["/opt/ai-engkit/compose-upgrade-base.yml"]
    AIADMIN -->|"read-only"| OVERLAY["/opt/ai-engkit/extensions/ (V1-only)"]
    AIADMIN -->|"backup/restore"| BACKUPS["/opt/ai-engkit/backups/"]

    style AIADMIN fill:#e8f5e9
    style AIDEV fill:#fff3e0
    style BROWSER fill:#e1f5fe
```

### Features

| Feature | Endpoint | Description |
|---------|----------|-------------|
| Auth | `POST /api/login` | HMAC-signed session cookie, brute-force protection |
| Setup | `GET /setup`, `POST /api/setup` | First-run password setup with redirect |
| Version Dashboard | `GET /api/versions` | CLI and runtime version table |
| Upgrade version selector | `GET /api/upgrade/versions` | V2-major-only targets (`v2.x.y`, plus `v2-dev` on dev builds); reads `AI_ENGKIT_VERSION` |
| Env Config Editor | `GET /api/env`, `PUT /api/env/:key` | Inline `.env.v2` editing with masked secrets |
| Upgrade Engine | `POST /api/upgrade`, `GET /api/upgrade/log` | Version-gated upgrade trigger with SSE log stream |
| Upgrade Status | `GET /api/upgrade/status` | Upgrade state and event log |
| Project Init | `GET /api/projects`, `POST /api/projects` | Project scaffold with subdomain validation |
| Project Sync | `POST /api/projects/sync` (via project-sync routes) | Sync project list with lean-ctx status |
| Providers | `/providers` routes | `OPENCODE_PROVIDER` structured cards; API keys via the key registry (`admin-data-v2/provider-keys.json`, `0600`, never in `.env.v2`) |
| GitHub Auth | `POST /api/auth/gh/start`, `GET /api/auth/gh/status` | Device code flow for `gh` CLI auth |
| GitLab Auth | `POST /api/auth/glab/start`, `GET /api/auth/glab/status` | Device code flow for `glab` CLI auth |
| Git Config | `GET /api/git/config`, `PUT /api/git/config` | Git identity and credential management |
| SSH Keys | `GET /api/ssh/keys`, `POST /api/ssh/keys` | SSH key generation and public key display |
| Secrets | secrets routes | Password updates (reports activation status) |
| Docker Compose | `POST /api/compose/up`, `POST /api/compose/down` | Docker compose lifecycle (DooD mode) |
| DB Maintenance / Health | db-maintenance + db-health routes | OpenCode database maintenance with SSE progress |
| Retention Policy | retention-policy routes | Backup retention management |
| Agent Models | agent-models routes | List/set the active agent model |
| OpenChamber settings | openchamber routes | OpenChamber settings reconciliation |
| lean-ctx | leanctx routes | lean-ctx index/knowledge status |
| Host Maintenance | host-maintenance routes | Host-level maintenance operations |
| Admin self-status / restart | `GET /api/admin/status`, `POST /api/admin/restart` | Admin version/uptime; schedules a detached helper that recreates ai-admin |
| Status | `GET /api/status` | Aggregated system health summary |
| Health | `GET /healthz` | Liveness probe (used by the Compose `healthcheck`) |
| OpenAPI | `GET /api/openapi.json` | API specification |
| LSP Server Management | `GET /lsp`, `GET /api/lsp`, `PUT /api/lsp`, `POST /api/lsp/apply` | Manage the OpenCode-facing LSP catalog, enable/pin servers, and reconcile against installed state |

### Upgrade Pipeline

Host upgrades run through **`upgrade-v2.sh`** (formal path; `make upgrade` wraps the same script). Stages:

```mermaid
flowchart LR
    A["0. Verify host<br/>(refuse in-container)"] --> B["1-2. System + Docker checks"]
    B --> C["3. Guard: V2 install?<br/>(refuse V1 dir, warn on V1 vols)"]
    C --> D["4. Backup → backup_v2_&lt;ts&gt;/<br/>(compose, .env.v2, upgrade-base,<br/>openchamber settings)"]
    D --> E["5. Download latest<br/>docker-compose.v2.yml"]
    E --> F["6. Merge .env.v2<br/>(add new keys only)"]
    F --> G["7. pull + up -d --force-recreate"]
    G --> H["Health poll<br/>(both services running, 30×2s)"]
    H --> I["Prune backups beyond BACKUP_RETENTION=5"]

    style A fill:#fff3e0
    style D fill:#e3f2fd
    style I fill:#e8f5e9
```

Rollback is one click and never destroys evidence — the current (possibly broken) state is snapshotted first:

```bash
./upgrade-v2.sh --rollback                 # latest backup_v2_* directory
./upgrade-v2.sh --rollback backup_v2_20261201_000000
# or: make rollback [BACKUP=backup_v2_...]
```

The Admin API upgrade path (`POST /api/upgrade`) is version-gated to the V2 major line (`v2.x.y`, plus `v2-dev` on dev builds) with `v2` as the stable tag, and persists the target via `AI_ENGKIT_VERSION` (or clears it for the official target) before running.

### Key Decisions

| Decision | Rationale |
|----------|-----------|
| Bun runtime (no extra layers) | Bun is already installed for the OpenCode server |
| `working_dir: /opt/admin` required | `tsconfig.json` at `/opt/admin/` configures Hono JSX runtime; Bun finds it via CWD |
| HMAC session cookies over JWT | No dependency on JWK/JWKS; ADMIN_PASSWORD as shared secret |
| SSE over WebSocket logs | Simpler server-sent protocol, no bidirectional channel needed |
| DooD (Docker-out-of-Docker) | Reuses the host Docker socket already passed to the container |
| `/opt/ai-engkit/` host paths | Isolates operational files (`.env.v2`, `compose.yml`, staged base, `backups/`) from user workspace |
| Host `Makefile` (shipped as `./Makefile` by `install-v2.sh`) | V2 file names (`docker-compose.v2.yml`, `.env.v2`) are not Compose defaults — every target pins `-f/--env-file` so bare `docker compose` mistakes can't happen |

### Environment Variables

`.env.v2` (copy `.env.v2.example` → `.env.v2`; run with `docker compose --env-file .env.v2 -f docker-compose.v2.yml ...`, or just use `make`). Compose variable substitution reads `--env-file`, and the file also feeds the containers via `env_file` / bind mounts.

| Variable | Default | Description |
|----------|---------|-------------|
| `ADMIN_PORT` | `8080` | Container port for the admin dashboard (host side is `ADMIN_V2_PORT`) |
| `ADMIN_PASSWORD` | *(required)* | Admin login password (prompted by `install-v2.sh`) |
| `CHAMBER_V2_PORT` | `8002` | Host port for OpenChamber (V2 prod; dev uses `CHAMBER_V2DEV_PORT=8003`) |
| `ADMIN_V2_PORT` | `8082` | Host port for the Admin Dashboard (V2 prod; dev uses `ADMIN_V2DEV_PORT=8083`) |
| `OPENCODE_SERVER_PASSWORD` | `devonly` | OpenCode API authentication (replace in real deployments) |
| `OPENCHAMBER_UI_PASSWORD` | `chamber` | Web UI authentication (replace in real deployments) |
| `OPENCHAMBER_HOST` | `0.0.0.0` | Bind address for OpenChamber |
| `AI_ENGKIT_VERSION` | unset (follows `:v2` channel) | Optional image/release tag to pin |
| `WORKSPACE_PATH` | named volume `workspace-v2` | Set an **absolute host path** for a bind-mounted workspace |
| `BACKUP_RETENTION` | `5` | How many `backup_v2_*` directories `upgrade-v2.sh` keeps |
| `BREW_PACKAGES` | `go` | Extra brew packages installed at container start |
| `BUN_PACKAGES` | `pyright @biomejs/biome @biomejs/cli-linux-x64 typescript@5.8.3` | Extra bun packages installed at container start (lives in container layer — reinstalls on recreate) |
| `CENTER_URL` | *(empty — disabled)* | WebSocket URL of the AI-EngKit-Manager center |
| `CENTER_TOKEN` | *(empty)* | Registration token for center authentication |
| `AGENT_ID` | *(auto-generated)* | Agent identifier sent during handshake |
| `CENTER_TLS_CA` | *(empty)* | Path to CA PEM for mTLS to center |
| `CENTER_TLS_CERT` | *(empty)* | Path to client cert PEM for mTLS |
| `CENTER_TLS_KEY` | *(empty)* | Path to client key PEM for mTLS |

### LSP Server Management

The ai-admin dashboard manages the OpenCode-facing language servers (the `lsp` block of the generated `opencode.json`) from a typed **catalog** in `src/admin/lib/lsp-catalog.ts`. Supported servers are known/shipped with the image; the catalog declares the npm package, the binary command, the file extensions it serves, and whether it is enabled by default.

User intent is expressed as a structured JSON override var in `.env.v2`:

```bash
# .env.v2 — LSP_SERVERS overrides the baseline catalog; absent = default (unpinned, disabled unless default-enabled)
LSP_SERVERS='{"typescript":{"enabled":true,"version":"6.0.0"},"biome":{"enabled":true,"version":null}}'
```

- `version: null` means *latest (unpinned)*; a concrete version pins that exact release.
- A missing/unknown key falls back to the catalog baseline — except built-in-backed servers (`typescript`, `yaml-ls`, `pyright`), whose `enabled:false` is normalized to managed (`true`).
- No `LSP_SERVERS` at all ⇒ non-backed servers disabled/unpinned; backed servers resolve to managed.

Installation rides the existing startup package mechanism. `src/admin/lib/lsp-reconciler.ts` computes the **desired** set (catalog + overrides) against the **observed** state (globally installed npm versions + the generated `lsp` block), reporting drift per server:

- `missing_install` — an enabled server is not installed;
- `version_mismatch` — an enabled pinned server's installed version differs;
- `not_enabled_in_lsp` — an enabled server is missing from the `lsp` block.

The Admin **LSP Servers** page (`views/lsp.tsx`, mounted under the auth guard at `/lsp`) lists the catalog with live observed state, lets the operator enable servers and pin versions (choosing from registry-discovered versions, newest first with an incremental "Show more"), and triggers an **apply** (`POST /api/lsp/apply`) that installs changed servers via `bun install -g` through `BUN_PACKAGES` and merges the enabled servers into the generated `opencode.json` `lsp` block. On failure the persisted `.env.v2` state is left unchanged. On every successful apply the Admin also pushes both vars to `lsp-managed.env` in the opencode-config volume, and `entrypoint.d/02-init-config.sh` regenerates the `lsp` block at startup from the enabled entries, reading `BUN_PACKAGES`/`LSP_SERVERS` from that file only when the container environment does not already define them.

---

## Domain Compose Overlay (V1-only)

> **V1-only — not available on the V2 line.** `upgrade-v2.sh` has **no overlay logic**: it backs up and recreates exactly `docker-compose.v2.yml` + `.env.v2` (+ `admin-data-v2/upgrade-base.yml` and OpenChamber settings). There is no `AI_ENGKIT_COMPOSE_OVERLAY` support in the V2 host upgrade path, and no overlay editor or UI warning flow.
>
> The section below describes the V1 (`main` branch) mechanism for reference. For the full contract see [Domain Compose Overlay](./DOMAIN_COMPOSE_OVERLAY.md) and the `main` branch docs.
>
> Implementation note: the V2 `src/admin` codebase still ships the `compose-overlay` resolution helpers (used by the ai-admin restart/status paths), but nothing on the V2 host path stages, validates, or merges an overlay — do not rely on overlay behavior on V2.

The (V1) Admin sidecar keeps the upstream Compose file as the Admin-owned base and optionally applies one domain-owned overlay configured by `AI_ENGKIT_COMPOSE_OVERLAY`. The overlay is resolved beneath `/opt/ai-engkit/extensions/`, validated on its own and again after merging with the staged base, then used for Admin upgrade, ai-dev restart, database maintenance, and other Admin-managed ai-dev recreates. With no overlay, these paths use the historical single-file Compose flow.

Only `ai-dev` integration fields are allowed: environment, named volumes, labels, and healthcheck. The overlay cannot change the image, container identity, ports, privilege/security settings, Docker socket mounts, Admin service, or domain worker lifecycle. The Admin API reports overlay status.

---

## Admin Agent (center connection)

### Overview

The Admin Agent is an **outbound WebSocket client** built into `ai-admin` that allows a remote AI-EngKit-Manager (center) to manage one or more AI-EngKit instances. It is **disabled by default** — activated only when `CENTER_URL` is set.

```mermaid
graph LR
    subgraph "Center (Manager)"
        MANAGER["AI-EngKit-Manager<br/>Command Sender + UI"]
    end

    subgraph "ai-admin"
        AGENT["Admin Agent<br/>WebSocket Client"]
        DISPATCHER["Command Dispatcher"]
    end

    subgraph "ai-dev"
        AIDEV["OpenCode + OpenChamber"]
    end

    MANAGER -->|"WebSocket (outbound)"| AGENT
    AGENT -->|"dispatch"| DISPATCHER
    DISPATCHER -->|"execInAiDev"| AIDEV
    AGENT -->|"heartbeat + events"| MANAGER

    style MANAGER fill:#e3f2fd
    style AGENT fill:#e8f5e9
    style AIDEV fill:#fff3e0
```

### Connection model

| Aspect | Detail |
|--------|--------|
| Direction | **Outbound** from ai-admin to center (no inbound port opened) |
| Transport | WebSocket (`ws://` or `wss://`) |
| Activation | `CENTER_URL` env var; empty/absent → agent disabled |
| Authentication | Registration token via `?token=` query param or `CENTER_TOKEN` env var |
| TLS | Optional mTLS via `CENTER_TLS_CA`, `CENTER_TLS_CERT`, `CENTER_TLS_KEY` env vars, or `ca` query param (base64url-encoded PEM) |
| Reconnection | Exponential backoff with jitter; resets on successful handshake |
| Heartbeat | Periodic status reports (container health, versions, upgrade state, auth status) |

### Command protocol

The center sends **commands**; the agent dispatches them to shared libraries already used by the local admin UI. Each command returns an **ack** (immediate acceptance) and optionally a **result** (final outcome).

#### Commands (center → agent)

| Command | Description |
|---------|-------------|
| `upgrade` | Trigger the upgrade pipeline |
| `reconfigure` | Restart ai-dev with updated config |
| `restart` | Restart ai-dev container |
| `providers.key.add` | Add an API key for a provider |
| `providers.key.set-active` | Switch the active provider key |
| `providers.key.delete` | Remove a provider key |
| `providers.key.update-note` | Update key note/label |
| `secrets.set` | Update passwords (reports activation status) |
| `ssh.key.add` | Generate or import an SSH key |
| `ssh.key.delete` | Remove an SSH key |
| `git.config.set` | Update global git config |
| `gh.auth.start` | Start GitHub device-code auth flow |
| `gh.auth.logout` | Disconnect GitHub auth |
| `glab.instance.add` | Add a GitLab instance |
| `glab.instance.remove` | Remove a GitLab instance |
| `projects.create` | Create or clone a project |
| `projects.set-remote` | Set project git remote |
| `projects.enable` / `disable` | Enable/disable a project |
| `projects.enable-feature` | Enable a project feature |
| `projects.sync` | Sync project list (add/remove) |
| `agent-models.set` | Switch the active agent model |

#### Queries (center → agent, read-only)

| Query | Returns |
|-------|---------|
| `status` | Aggregated health, auth, versions, upgrade state |
| `env.get` | Masked environment variables |
| `projects.list` | Project list with lean-ctx status |
| `providers.list` | Provider definitions and key metadata |
| `git.config.get` | Masked global git config |
| `glab.instances` | GitLab instances (hostname, username, auth status) |
| `ssh.key.list` | SSH key names, types, fingerprints |
| `agent-models.list` | Available agent models |

#### Events (agent → center, fire-and-forget)

| Event | Payload |
|-------|---------|
| `upgrade` | Real-time upgrade pipeline progress (step, status, message) |

### Security model

- All command logic is **shared** with the local admin routes — identical behavior whether triggered locally or remotely.
- Secret material (PATs, passwords, device codes) is **never echoed** outside the command payload; the only outbound occurrence is `gh.auth.start` ack `data` carrying the device code.
- `git.config.get` drops `credential.*` and `url.*` entries; remaining values matching `KEY_MATERIAL_PATTERN` are masked.
- `glab.instances` omits tokens by construction; `ssh.key.list` returns only name/type/fingerprint.
- The agent connection is **outbound only** — no additional ports are opened on the host.

### Key files

| File | Purpose |
|------|---------|
| `src/admin/agent/client.ts` | WebSocket lifecycle, reconnection, heartbeat |
| `src/admin/agent/protocol.ts` | Envelope format, command/query name whitelist, message builders |
| `src/admin/agent/commands.ts` | Command dispatcher, handler registration |
| `src/admin/agent/heartbeat.ts` | Status report builder, heartbeat interval |
| `src/admin/agent/auth.ts` | Registration token resolution |
| `src/admin/agent/tls.ts` | TLS/mTLS configuration |
| `src/admin/agent/backoff.ts` | Exponential backoff with jitter |

---

## Container Architecture

### ai-dev Internal Layout (V2)

```mermaid
graph TB
    subgraph "ai-engkit-v2 Container (Ubuntu 24.04)"
        USER["devuser (UID 1000)"]

        subgraph "Application Layer"
            OC_SERVER["OpenCode 2 Server"]
            OC_BAKED["Baked plugins<br/>b1-routing + m3-enforcer"]
            CH_SERVER["OpenChamber 2 Server"]
            GITGRAPH["Baked OpenChamber extension<br/>git-graph"]
        end

        subgraph "Runtime"
            BUN["Bun Runtime"]
            HOMEBREW["Homebrew"]
            NODE_SHIM["Node Shim"]
        end

        subgraph "Directory Layout"
            WORKSPACE["~/workspace"]
            CONFIG["~/.config/"]
            DATA["~/.local/share/"]
            CACHE["~/.cache/"]
            SSH["~/.ssh/ (named volume)"]
            GIT["~/.config/git/ (named volume)"]
        end
    end

    USER --> OC_SERVER
    USER --> CH_SERVER
    OC_SERVER --> OC_BAKED
    OC_SERVER --> BUN
    CH_SERVER --> BUN
    CH_SERVER --> GITGRAPH
    BUN --> NODE_SHIM
    HOMEBREW --> CH_SERVER

    OC_SERVER --> CONFIG
    OC_SERVER --> DATA
    OC_SERVER --> GIT
    OC_SERVER --> SSH
    OC_SERVER --> CACHE
    CH_SERVER --> CONFIG
    OC_SERVER --> WORKSPACE

    style USER fill:#fff9c4
    style OC_SERVER fill:#fff3e0
    style CH_SERVER fill:#f3e5f5
```

There is **no `oh-my-openagent` runtime** on the V2 line: `entrypoint.d/02-init-config.sh` hardcodes `PLUGINS=""` and always writes a plugin-free `opencode.json`. Routing/fallback (`b1-routing`) and enforcement (`m3-enforcer`) load baked from the image instead — built in the `Dockerfile` from `src/v2-plugins/` into `/opt/opencode/v2-plugins/*.js` and deployed on every boot by `entrypoint.d/08-deploy-v2-plugins.sh` into `~/.config/opencode/plugins` (redeployed each start so image upgrades take effect on recreate). Likewise `09-deploy-openchamber-extensions.sh` re-syncs the baked `git-graph` extension into the OpenChamber data dir on every boot (additive registration; an explicit user removal is respected via a marker file).

## Data Flow

### AI Conversation Flow

```mermaid
sequenceDiagram
    participant U as User
    participant UI as OpenChamber 2 Web UI
    participant API as OpenCode 2 API
    participant OC as OpenCode 2 Engine
    participant DB as Database (opencode-data-v2)
    participant OL as LLM Model

    U->>UI: Enter a prompt
    UI->>API: WebSocket/SSE request
    API->>OC: Forward request
    OC->>DB: Store conversation record
    OC->>OL: Generate request (embedding)
    OL-->>OC: Vector result
    OC->>OL: Generate request (LLM)
    OL-->>OC: Generated response
    OC->>DB: Store response
    OC-->>API: SSE response
    API-->>UI: SSE response
    UI-->>U: Display result
```

## Network Architecture

### Container Network Topology (V2 prod)

```mermaid
graph TB
    subgraph "Host Network"
        HOST_PORT_8002[":8002 OpenChamber UI"]
        HOST_PORT_8082[":8082 Admin Dashboard"]
    end

    subgraph "Docker Bridge Network (project v2)"
        subgraph "ai-engkit-v2"
            CONTAINER_3000["3000 OpenChamber<br/>Web Server"]
            CONTAINER_4095["4095 OpenCode<br/>API Server (internal)"]
        end

        subgraph "ai-engkit-admin-v2"
            CONTAINER_8080["8080 Admin<br/>Dashboard"]
        end
    end

    HOST_PORT_8002 -->|"mapped to"| CONTAINER_3000
    HOST_PORT_8082 -->|"mapped to"| CONTAINER_8080

    CONTAINER_3000 -->|"WebSocket/SSE"| CONTAINER_4095

    style HOST_PORT_8002 fill:#f3e5f5
    style HOST_PORT_8082 fill:#e8f5e9
    style CONTAINER_3000 fill:#f3e5f5
    style CONTAINER_4095 fill:#e3f2fd
    style CONTAINER_8080 fill:#e8f5e9
```

(V2 dev maps the same container ports to host `:8003` / `:8083`.)

### Environment Variables

| Variable | Purpose | Default | Scope |
|------|------|--------|------|
| `CHAMBER_V2_PORT` | Web UI host port | 8002 | Host |
| `ADMIN_V2_PORT` | Admin dashboard host port | 8082 | Host |
| `OPENCODE_SERVER_PASSWORD` | API authentication | `devonly` | Application |
| `OPENCHAMBER_UI_PASSWORD` | Web UI authentication | `chamber` | Application |

## Storage Architecture

### Volume Configuration (V2 prod — all `-v2` suffixed, never shared with V1)

```mermaid
graph TB
    subgraph "Docker Volumes"
        VOL_WS["workspace-v2<br/>Project files"]
        VOL_DATA["opencode-data-v2<br/>Database"]
        VOL_CONFIG["opencode-config-v2<br/>Configuration"]
        VOL_CACHE["opencode-cache-v2<br/>Cache"]
        VOL_CHAMBER["openchamber-data-v2<br/>UI settings"]
        VOL_GIT["git-config-v2<br/>Git settings"]
        VOL_SSH["ssh-keys-v2<br/>SSH keys"]
        VOL_GH["gh-config-v2<br/>GitHub CLI settings"]
        VOL_GLAB["glab-config-v2<br/>GitLab CLI settings"]
        VOL_LC_DATA["lean-ctx-data-v2<br/>Vector index / knowledge base"]
        VOL_LC_STATE["lean-ctx-state-v2<br/>Event logs"]
        VOL_LC_CONF["lean-ctx-config-v2<br/>lean-ctx config"]
        VOL_OC_CACHE["opencode-cache-v2<br/>opencode cache"]
    end

    subgraph "Container Paths"
        C_WS["~/workspace"]
        C_DATA["~/.local/share/opencode"]
        C_LC_DATA["~/.local/share/lean-ctx"]
        C_LC_STATE["~/.local/state/lean-ctx"]
        C_LC_CONF["~/.config/lean-ctx"]
        C_CONFIG["~/.config/opencode"]
        C_CACHE["~/.cache/opencode"]
        C_CHAMBER["~/.config/openchamber"]
        C_GIT["~/.config/git<br/>~/.gitconfig"]
        C_SSH["~/.ssh"]
        C_GH["~/.config/gh"]
        C_GLAB["~/.config/glab-cli"]
    end

    VOL_WS --> C_WS
    VOL_DATA --> C_DATA
    VOL_CONFIG --> C_CONFIG
    VOL_CACHE --> C_CACHE
    VOL_CHAMBER --> C_CHAMBER
    VOL_GIT --> C_GIT
    VOL_SSH --> C_SSH
    VOL_GH --> C_GH
    VOL_GLAB --> C_GLAB
    VOL_LC_DATA --> C_LC_DATA
    VOL_LC_STATE --> C_LC_STATE
    VOL_LC_CONF --> C_LC_CONF

    style VOL_WS fill:#fff3e0
    style VOL_DATA fill:#e3f2fd
    style VOL_GIT fill:#e8f5e9
    style VOL_SSH fill:#e8f5e9
    style VOL_GH fill:#e8f5e9
    style VOL_GLAB fill:#e8f5e9
```

The ai-admin sidecar additionally bind-mounts the **host install directory** (not volumes): `./.env.v2`, `./docker-compose.v2.yml`, `./admin-data-v2`, `./backups-v2` (rw), `./extensions` (ro). The V2 dev stack is volume-only (incl. `admin-data-v2dev`) and has no host file binds.

### Persistence Strategy

| Data Type | Storage Location | Retention | Backup Recommendation |
|---------|---------|---------|---------|
| Project files | workspace-v2 | Critical | Back up regularly to Git |
| Conversation history | opencode-data-v2 | Critical | Export regularly |
| User configuration | opencode-config-v2 | Critical | Keep under version control |
| Git settings | git-config-v2 | Critical | Includes `.gitconfig`, `.git-credentials` |
| SSH keys | ssh-keys-v2 | Critical | Includes `known_hosts` |
| GitHub CLI settings | gh-config-v2 | Critical | Includes host auth and cache |
| GitLab CLI settings | glab-config-v2 | Critical | Includes host auth and cache |
| Cache data | opencode-cache-v2 | Rebuildable | No backup needed |
| UI settings | openchamber-data-v2 | Normal | No backup needed |
| lean-ctx vector index / knowledge base | lean-ctx-data-v2 | Critical | Includes sessions, vectors, graphs, knowledge |
| lean-ctx event logs / state | lean-ctx-state-v2 | Normal | Includes events, journal, agent keys |
| lean-ctx config | lean-ctx-config-v2 | Normal | Kept under version control |

## Startup Flow

### Container Startup Order

`entrypoint.sh` runs every executable in `/entrypoint.d/` in glob order, then re-execs the CMD as `devuser` with refreshed supplementary groups (`sudo -E -u devuser env PATH="$PATH" "$@"`, so the Docker-GID fix takes effect). `03-fix-docker-gid.sh` runs via `sudo bash`; `04-init-git-ssh.sh` / `05-init-gh-cli.sh` run via `sudo bash` but tolerate failure (warning only); the rest run directly.

```mermaid
sequenceDiagram
    participant D as Docker Compose (project v2)
    participant I as init scripts
    participant A as ai-engkit-v2

    D->>A: Start the ai-dev container
    A->>I: Run entrypoint.d scripts

    Note over I: 00-fix-perms.sh<br/>Fix permissions

    Note over I: 01-install-packages.sh<br/>Install APT/BREW/BUN packages

    Note over I: 02-init-config.sh<br/>Plugin-free opencode.json + LSP block

    Note over I: 03-fix-docker-gid.sh<br/>Fix Docker GID (requires sudo)

    Note over I: 04-init-git-ssh.sh<br/>Initialize Git/SSH settings (named volumes)

    Note over I: 05-init-gh-cli.sh<br/>Initialize GitHub CLI settings (named volume)

    Note over I: 06-init-glab-cli.sh<br/>Initialize GitLab CLI settings (named volume)

    Note over I: 06-setup-opencode-path.sh<br/>Set up opencode PATH

    Note over I: 07-reconcile-openchamber.sh<br/>Re-add dropped project registrations

    Note over I: 08-deploy-v2-plugins.sh<br/>Deploy b1-routing + m3-enforcer

    Note over I: 09-deploy-openchamber-extensions.sh<br/>Deploy git-graph extension

    I->>A: Initialization complete
    A->>A: openchamber serve → reconcile-agent-models
    A->>A: exec openchamber logs (foreground)
    A->>D: Services ready
```

The ai-admin container (`ai-engkit-admin-v2`) uses the same `entrypoint.sh` with `command: bun run /opt/admin/server.ts`, so it runs the same init scripts before starting the dashboard server.

### Initialization Script Order

```mermaid
flowchart LR
    A["entrypoint.sh"] --> B["00-fix-perms.sh"]
    B --> C["01-install-packages.sh"]
    C --> D["02-init-config.sh"]
    D --> E["03-fix-docker-gid.sh"]
    E --> F["04-init-git-ssh.sh"]
    F --> G["05-init-gh-cli.sh"]
    G --> GA["06-init-glab-cli.sh"]
    GA --> GB["06-setup-opencode-path.sh"]
    GB --> GC["07-reconcile-openchamber.sh"]
    GC --> GD["08-deploy-v2-plugins.sh"]
    GD --> GE["09-deploy-openchamber-extensions.sh"]
    GE --> H["Run CMD"]

    B -->|"fix"| PERMS["Volume permissions"]
    C -->|"install"| PKGS["apt/brew/bun packages"]
    D -->|"create"| CONFIGS["Plugin-free opencode.json + LSP"]
    E -->|"fix"| DOCKER["Docker group"]
    F -->|"initialize"| GITSETUP["Git/SSH settings"]
    G -->|"initialize"| GH_SETUP["GitHub CLI settings"]
    GA -->|"initialize"| GLAB_SETUP["GitLab CLI settings"]
    GB -->|"configure"| PATH_SETUP["opencode PATH"]
    GC -->|"repair"| RECONCILE["OpenChamber registrations"]
    GD -->|"deploy"| V2PLUGINS["b1-routing + m3-enforcer"]
    GE -->|"deploy"| OCEXT["git-graph extension"]

    style A fill:#fff3e0
    style G fill:#c8e6c9
```

## Component Reference

### OpenCode

| Attribute | Description |
|------|------|
| Purpose | AI coding assistant (backend engine) |
| Version | `2.4.5` (`ARG OPENCODE_VERSION` / `OPENCODE_CLI_VERSION` in `Dockerfile`, package `@opencode/cli`) |
| Config file | `~/.config/opencode/opencode.json` (always plugin-free on V2) |
| Default agent | Sisyphus (`default_agent` in the managed config slice) |
| Database | `~/.local/share/opencode/opencode.db` (V2 migrates it in place — hence disjoint volumes) |
| API port | 4095 |
| Protocol | HTTP + SSE (Server-Sent Events) |
| SDK | `@opencode-ai/sdk` |

### OpenChamber

| Attribute | Description |
|------|------|
| Purpose | Web/Desktop UI for OpenCode (frontend GUI) |
| Version | `2.9.0` (`ARG OPENCHAMBER_VERSION` in `Dockerfile`, package `@openchamber/web`) |
| Relationship to OpenCode | Separate project that connects to the OpenCode server over API |
| Service port | 3000 (mapped to host port 8002 on V2 prod, 8003 on V2 dev) |
| Transport | WebSocket (terminal) + SSE (chat) |
| Frontend framework | React (Tauri for desktop) |

> 📝 **Architecture note**: OpenChamber is not part of OpenCode. It is a separate project ([openchamber/openchamber](https://github.com/openchamber/openchamber)) that acts as a client and connects to the OpenCode server through `@opencode-ai/sdk/v2`, either by starting a local server automatically or by connecting to a remote one.

### Developer Toolchain

```mermaid
graph LR
    subgraph "Version Control"
        GIT["git"]
        GH["gh (GitHub CLI)"]
        GLAB["glab (GitLab CLI)"]
    end

    subgraph "Runtime"
        PYTHON["python3"]
        BUN["bun"]
        NODE["node (shim)"]
    end

    subgraph "Terminal Tools"
        TMUX["tmux"]
        NEOVIM["nvim"]
        VIM["vim"]
        NANO["nano"]
    end

    subgraph "Utility Tools"
        JQ["jq"]
        TREE["tree"]
        CURL["curl"]
        WGET["wget"]
    end

    subgraph "Container Tools"
        DOCKER["docker CLI"]
        COMPOSE["docker compose"]
    end

    style GIT fill:#e8f5e9
    style GH fill:#e8f5e9
    style GLAB fill:#e8f5e9
    style BUN fill:#fff3e0
    style DOCKER fill:#e3f2fd
```

### Plugin System (V2: baked, not runtime)

| Plugin | Purpose | Description | Delivery |
| `b1-routing` | Routing / fallback | Model routing and fallback behavior | Baked in image (`src/v2-plugins/b1-routing` → `/opt/opencode/v2-plugins/b1-routing.js`), deployed by `08-deploy-v2-plugins.sh` |
| `m3-enforcer` | Enforcement | Todo-continuation / policy enforcement | Baked in image (`src/v2-plugins/m3-enforcer` → `/opt/opencode/v2-plugins/m3-enforcer.js`), deployed by `08-deploy-v2-plugins.sh` |

The opencode `plugin` list is **empty by design** — there is no `oh-my-openagent` runtime and no `OPENCODE_PLUGINS` mechanism on the V2 line. `opencode.json` always carries `"plugin": []`; the baked plugins are auto-discovered as direct `.js` files under `~/.config/opencode/plugins`, so no config entry is needed.

### Plugin Version Management

`AI_ENGKIT_VERSION` selects the deployed V2 image tag and remains unset (following the `:v2` channel) by default in `docker-compose.v2.yml`. The baked plugin sources live in-tree under `src/v2-plugins/` and are compiled during `docker build` against the matching `@opencode/plugin` version — there is no separate plugin version pin to manage at deploy time. The V2 dev stack (`docker-compose.v2.dev.yml`) builds the image locally:

```bash
# V2 dev: build locally, run on 8003/8083
docker compose -f docker-compose.v2.dev.yml build --no-cache
docker compose -f docker-compose.v2.dev.yml up -d
```

## Configuration Options

### Dynamic Package Installation

Install extra packages at container startup through environment variables (`.env.v2`):

```bash
# .env.v2
APT_PACKAGES="htop,iotop"
BREW_PACKAGES="go"
BUN_PACKAGES="pyright @biomejs/biome @biomejs/cli-linux-x64 typescript@5.8.3"
```

`01-install-packages.sh` installs each set at every container start. Cost note: these live in the container layer (`~/.bun`, linuxbrew), not in a named volume, so they reinstall on every container recreate and the first boot after a recreate is slower.

### Workspace Options

| Mode | Setting | Advantages | Drawbacks |
|------|------|------|------|
| Named Volume | Leave `WORKSPACE_PATH` unset (default: `workspace-v2`) | Managed by Docker, auto-initializes Git/SSH settings | Requires `docker cp` for direct host access |
| Bind Mount | `WORKSPACE_PATH=/home/user/ai-workspace` | Editable directly with a local IDE | Permission issues are more common |
| Host Path | `WORKSPACE_PATH=/home/user/projects` | Reuses an existing project directory | Requires careful permission management |

> **Docker-out-of-Docker (DooD) note:** always use an **absolute host path**.
> A relative path such as `./workspace` resolves against the admin container's
> Compose directory (`/opt/ai-engkit`) and can bind the wrong host directory
> during upgrades. See the README's [workspace section](../README.md#workspace-and-persistent-data). (The V2 dev stack sidesteps this entirely with a named `workspace-v2dev` volume — seed it with `docker cp`.)

### Host Maintenance (Makefile)

The install directory ships a `Makefile` (source: `Makefile.v2` in the repo) that wraps the non-standard Compose file names — use it instead of bare `docker compose` commands:

```bash
cd /opt/ai-engkit   # or wherever install-v2.sh placed the install
make            # list all maintenance targets
make ps         # container status
make status     # chamber + admin health
make logs SVC=ai-admin   # follow logs (SVC=ai-dev for the workspace container)
make up         # recreate after editing .env.v2 (restart alone does NOT re-read env)
make upgrade    # formal upgrade (same as ./upgrade-v2.sh)
make rollback   # one-click rollback to the latest backup
```

Requires GNU `make` on the host; the installer warns when it is missing.

---

> 📖 **Further reading**: See [TROUBLESHOOTING.md](./TROUBLESHOOTING.md) for common issues, and the [README's V2 sections](../README.md) for install/upgrade/rollback procedures.
