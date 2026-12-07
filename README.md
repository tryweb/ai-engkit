# AI-EngKit (V2 line)

> **A reproducible, self-hosted AI engineering workspace for developers and small teams — OpenCode 2 + OpenChamber 2.**

AI-EngKit packages [OpenCode](https://opencode.ai), [OpenChamber](https://openchamber.dev/), MCP tooling, browser automation, Git workflows, and common build tools into a persistent Ubuntu 24.04 Docker environment.

It is for people who want a ready-to-run AI coding workspace without assembling and maintaining the toolchain by hand. It is **not** a hosted AI service and is designed for trusted development environments.

This branch (`v2`) is the V2 release line: native OpenCode 2 agent runtime with **no `oh-my-openagent`**, fully disjoint `-v2` volumes, and no shared state with the V1 line (`main` branch).

[![CI](https://github.com/tryweb/ai-engkit/actions/workflows/ci.yml/badge.svg)](https://github.com/tryweb/ai-engkit/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](./LICENSE)
[![Ubuntu](https://img.shields.io/badge/Ubuntu-24.04-orange?logo=ubuntu&logoColor=white)](https://ubuntu.com/)

## Why AI-EngKit?

- **Browser-based AI workspace** — OpenChamber provides a full-featured web UI; the OpenCode CLI runs inside the container for advanced users who `docker exec` in.
- **Pre-wired engineering tools** — CodeGraph, lean-ctx, Playwright, GitHub/GitLab CLI, Docker, and everyday build utilities are included.
- **Persistent by default** — configuration, sessions, caches, credentials, workspace files, and knowledge data live in separate Docker volumes.
- **Operationally manageable** — the Admin Dashboard handles environment settings, authentication, project initialization, version inspection, and upgrades; optional center-agent connection enables remote management of multiple instances.
- **Extensible without rebuilding** — add apt, Homebrew, or bun packages through environment variables at startup.

## Requirements and security boundary

Before installing, have:

- Docker Engine with Docker Compose V2
- At least 2 CPU cores, 2 GB RAM (4 GB recommended), and 30 GB free disk space (5 GB minimum for upgrades)
- An AVX2-capable CPU, required by the OpenCode runtime

> **Security warning:** AI-EngKit mounts the Docker socket so agents and the Admin Dashboard can manage sibling containers. This is a high-trust capability, not a security sandbox. Keep the dashboard and services on a trusted network, change all passwords, and read [SECURITY.md](./SECURITY.md) before exposing anything beyond localhost.

## Quick start

Install the V2 production stack from this branch (a directory separate from any V1 install):

```bash
curl -fsSL https://raw.githubusercontent.com/tryweb/ai-engkit/v2/install-v2.sh | bash
```

The installer checks system requirements, asks for the OpenChamber and Admin passwords when they are not already set, downloads the Compose file, env example, `upgrade-v2.sh`, and host `Makefile`, creates the persistent volumes, and starts the services.

After installation:

- OpenChamber: [http://localhost:8002](http://localhost:8002)
- Admin Dashboard: [http://localhost:8082](http://localhost:8082)

The installer-generated `.env.v2` is the source of truth for your ports and credentials (note the leading dot — use `ls -la` to see it). Do not use the example passwords in a network-accessible deployment; `OPENCHAMBER_UI_PASSWORD` is `chamber` and `OPENCODE_SERVER_PASSWORD` is `devonly` in the example configuration, and both should be replaced. `ADMIN_PASSWORD` must also be set to a deployment-specific value.

Port map across lines (V2 coexists on one host with V1):

| Service | V1 prod | V1 dev | V2 prod | V2 dev |
|---|---|---|---|---|
| OpenChamber | 8000 | 8001 | **8002** | 8003 |
| Admin | 8080 | 8081 | **8082** | 8083 |

## What is included?

### Core workspace

- OpenCode 2.x AI agent (native, backend) with OpenChamber 2.x web UI (frontend); the CLI is available inside the container via `docker exec`
- No `oh-my-openagent` runtime: the opencode `plugin` list is empty by design; routing/fallback (`b1-routing`) and enforcement (`m3-enforcer`) plugins load baked from the image
- CodeGraph, lean-ctx, and Playwright MCP integrations
- OpenSpec, Superpowers, and baked skills
- `git`, `gh`, `glab`, Docker Compose, Buildx, Homebrew, bun, Python, ripgrep, jq, tmux, SSH, rsync, and common build tools
- Bundled Playwright Chromium, resolved at runtime through the `pw-mcp` wrapper

### Admin Dashboard

The `ai-admin` service (container `ai-engkit-admin-v2`) runs as a separate service from the main `ai-dev` service (container `ai-engkit-v2`), using the same image and shared operational volumes. No separate Admin image is required.

It provides:

- Version and container health overview
- Masked environment-variable editing
- Backup-aware image upgrades with health polling
- Workspace project initialization
- GitHub and GitLab device-code authentication
- Git identity, credentials, and SSH public-key management

<p align="center">
  <img src="./docs/images/admin-dashboard.png" width="900" alt="AI-EngKit Admin Dashboard overview">
</p>

See the [architecture guide](./docs/ARCHITECTURE.md) for the service and storage model.

## Upgrade and rollback

Upgrade with the same script the installer fetched (or pipe it directly):

```bash
./upgrade-v2.sh
# or: curl -fsSL https://raw.githubusercontent.com/tryweb/ai-engkit/v2/upgrade-v2.sh | bash
```

The upgrade script backs up the Compose file and `.env.v2` into `backup_v2_<timestamp>/`, downloads the latest Compose configuration, merges newly introduced variables without overwriting custom values, pulls the image, recreates the services, waits for them to report running, and prunes old backups beyond `BACKUP_RETENTION` (default 5). The V2 line never shares state with V1 — the upgrade refuses a V1 directory and warns on V1 volumes.

One-click rollback to any backup (snapshots the current, possibly broken state first, so nothing is lost):

```bash
./upgrade-v2.sh --rollback                 # latest backup_v2_* directory
./upgrade-v2.sh --rollback backup_v2_20261201_000000
```

### Domain overlay (optional)

One local overlay extending only the `ai-dev` service (environment, networks,
named volumes, labels, healthcheck) from `./extensions/`:

```bash
echo "AI_ENGKIT_COMPOSE_OVERLAY=ep-design.yml" >> .env.v2
./upgrade-v2.sh   # validates, stages, and switches to base+overlay
```

The upgrade validates the overlay against the same allowlist as the Admin
(no image/ports/socket changes, no bind mounts, no extra services) and refuses
before changing anything on any failure — there is no silent base-only
fallback. `make up`/`make ps` track the overlay automatically once staged.
See [Domain Compose Overlay](./docs/DOMAIN_COMPOSE_OVERLAY.md).

## Host maintenance

The install directory ships a `Makefile` that wraps the non-standard Compose file names — use it instead of bare `docker compose` commands, which fail with `no configuration file provided` (or silently miss `.env.v2`):

```bash
cd /opt/ai-engkit
make            # list all maintenance targets
make ps         # container status
make status     # chamber + admin health
make logs SVC=ai-admin   # follow logs (SVC=ai-dev for the workspace container)
make up         # recreate after editing .env.v2 (restart alone does NOT re-read env)
make upgrade    # formal upgrade (same as ./upgrade-v2.sh)
make rollback   # one-click rollback to the latest backup
```

Requires GNU `make` on the host (`apk add make` on Alpine, `apt-get install -y make` on Debian/Ubuntu); the installer warns when it is missing.

## V1 line

The V1 line lives on the [`main`](https://github.com/tryweb/ai-engkit/blob/main/README.md) branch (OpenCode 1.x + `oh-my-openagent`, ports 8000/8080). The two lines share no state: disjoint `-v2` volumes, env files, and install directories.

## Configuration

Copy `.env.v2.example` to `.env.v2` when configuring a checkout manually. The installer normally creates it for you.

| Variable | Default / behavior | Purpose |
|----------|--------------------|---------|
| `CHAMBER_V2_PORT` | `8002` | Host port for OpenChamber |
| `ADMIN_V2_PORT` | `8082` | Host port for the Admin Dashboard |
| `AI_ENGKIT_VERSION` | unset (`v2`) | Optional image/release tag to pin |
| `OPENCODE_SERVER_PASSWORD` | `devonly` in example | OpenCode API password; replace it |
| `OPENCHAMBER_UI_PASSWORD` | `chamber` in example | OpenChamber password; installer prompts for it |
| `OPENCHAMBER_HOST` | `0.0.0.0` | Bind address for OpenChamber |
| `ADMIN_PASSWORD` | **required** | Admin Dashboard password; installer prompts for it |
| `OPENCODE_PROVIDER` | unset | Custom provider JSON injected into `opencode.json` |
| `WORKSPACE_PATH` | named volume | Set an absolute host path for a bind-mounted workspace |
| `BACKUP_RETENTION` | `5` | Number of upgrade backups to retain |
| `APT_PACKAGES` | unset | Extra apt packages installed at startup |
| `BREW_PACKAGES` | `"go"` in example | Extra Homebrew packages installed at startup |
| `BUN_PACKAGES` | `pyright @biomejs/biome @biomejs/cli-linux-x64 typescript@5.8.3` in example | Extra global bun packages installed at startup |
| `CENTER_URL` | unset | WebSocket URL for center-agent remote management |
| `CENTER_TOKEN` | unset | Registration token for center authentication |

### Workspace and persistent data

By default, the workspace uses the named `workspace-v2` volume. To edit files directly with a host IDE:

```bash
echo "WORKSPACE_PATH=/home/user/projects" >> .env.v2
docker compose --env-file .env.v2 -f docker-compose.v2.yml up -d --force-recreate
```

> **Docker-out-of-Docker (DooD) note:** Use an absolute host path, not `./workspace`. Relative paths resolve from the admin container's Compose directory (`/opt/ai-engkit`), which can mount the wrong host directory during upgrades.

Important persistent volumes include (all `-v2` suffixed, never shared with V1):

| Volume | Container path | Contents |
|--------|----------------|----------|
| `workspace-v2` | `/home/devuser/workspace` | Projects and source files |
| `opencode-config-v2` | `/home/devuser/.config/opencode` | OpenCode settings, agents |
| `opencode-data-v2` | `/home/devuser/.local/share/opencode` | Sessions and conversations |
| `openchamber-data-v2` | `/home/devuser/.config/openchamber` | OpenChamber settings and themes |
| `git-config-v2` / `ssh-keys-v2` | Git and SSH config paths | Git identity, credentials, keys |
| `gh-config-v2` / `glab-config-v2` | GitHub/GitLab CLI paths | CLI authentication state |

For HTTPS, SSH, multiple accounts, and credential isolation, see [Git authentication](./docs/GIT_AUTHENTICATION.md).

### Providers

The Admin Dashboard **Providers** page (`/providers`) edits `OPENCODE_PROVIDER` through structured cards with a raw-JSON fallback per provider, and manages API keys for key-managed providers through the key registry (`admin-data-v2/provider-keys.json`, `0600`, never in `.env.v2` so keys never leak through `docker inspect`).

- The active key for a key-managed provider is written to the opencode auth store (`~/.local/share/opencode/auth.json`) and applied by restarting the ai-dev container; the page shows a restart-required state.
- A fresh install with no provider keys shows an empty model catalog by design (`catalogAvailable: false`); configure at least one key to enable the live catalog.

## Ports

| Container port | Default host mapping | Purpose |
|----------------|----------------------|---------|
| `3000` | `${CHAMBER_V2_PORT:-8002}` | OpenChamber Web UI |
| `3000` | `${CHAMBER_V2DEV_PORT:-8003}` | OpenChamber Web UI in development |
| `4095` | internal | OpenCode service |
| `8080` | `${ADMIN_V2_PORT:-8082}` | Admin Dashboard |
| `8080` | `${ADMIN_V2DEV_PORT:-8083}` | Admin Dashboard in development |

## Documentation

- [Architecture](./docs/ARCHITECTURE.md) — services, data flow, storage, and startup behavior
- [Tooling](./docs/TOOLING.md) — MCP servers, CLI tools, package managers, and extension points
- [Security policy](./SECURITY.md) — threat model, trust assumptions, and reporting
- [Troubleshooting](./docs/TROUBLESHOOTING.md) — known issues and fixes
- [Git authentication](./docs/GIT_AUTHENTICATION.md) — HTTPS, SSH, `gh`, and `glab`
- [Changelog](./docs/CHANGELOG.md) — release history

Traditional Chinese guides are available for [contributing](./docs/CONTRIBUTING_zh-TW.md) and [security](./docs/SECURITY_zh-TW.md).

## Development and testing

Build and run the V2 development stack (builds the image locally, ports 8003/8083):

```bash
docker compose -f docker-compose.v2.dev.yml build --no-cache
docker compose -f docker-compose.v2.dev.yml up -d
```

Run the available checks:

```bash
./test/test-full.sh                  # full build, test, and cleanup cycle
./test/test-v2.sh [cell]             # isolated V2 cells against the dev stack
./test/test-v2-admin-integration.sh  # Admin Dashboard integration tests
./test/run-tests.sh                  # tests against a running container
```

See [CONTRIBUTING.md](./CONTRIBUTING.md) before submitting changes.

## License

ai-engkit's own code is MIT-licensed. See [LICENSE](./LICENSE). Third-party
components that are bundled, vendored, or derived from in this project remain
under their own licenses and are not relicensed by it — see
[THIRD-PARTY-NOTICES.md](./THIRD-PARTY-NOTICES.md).
