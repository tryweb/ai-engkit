# Tooling Guide

This document summarizes the tools that ship with AI-EngKit and where to extend them.

## Overview

AI-EngKit combines four layers of tooling in one container:

1. **AI workspace** — OpenCode, OpenChamber, OpenSpec, plugins, and baked skills
2. **MCP integrations** — CodeGraph, lean-ctx, and Playwright
3. **Developer CLI stack** — git, `gh`, `glab`, Docker CLI, Compose, Buildx, bun, Python, and shell tools
4. **Runtime extension points** — extra apt, Homebrew, and bun packages installed at container startup

## Built-in MCP Servers

AI-EngKit preconfigures these MCP servers for OpenCode:

| Tool | Purpose | Notes |
|------|---------|-------|
| **CodeGraph** | Code graph, symbol relationships, dependency analysis | Installed as `@colbymchenry/codegraph` |
| **lean-ctx** | Context-aware read/search/shell workflows | Includes persistent state and knowledge volumes; V2 entrypoint adds top-level `permissions` rules allowing the read-only tools (`lean-ctx_ctx_read/search/glob/tree/callgraph/compose/expand/session`) for every agent — shell-capable tools (`ctx_shell`, `ctx_patch`) stay per-agent. Agents call them explicitly; no auto-routing (fleet `disable-routing` unchanged) |
| **Playwright** | Browser automation and UI testing | Playwright-bundled Chromium; `pw-mcp` wrapper resolves the executable path and launches `@playwright/mcp` with `--executable-path --no-sandbox --headless` |
| **context7** | Third-party library / framework documentation lookup | Registered directly by the V2 entrypoint (`mcp.servers.context7`, remote, OAuth off), with a top-level `permissions` rule allowing `context7_*` for every agent |

The V2 runtime does not load `oh-my-openagent`; `websearch` is provided by
native OpenCode, documentation lookup by the registered `context7` MCP, and
GitHub code search by `gh search code`.

Related files:

- `Dockerfile`
- `entrypoint.d/02-init-config.sh`
- `docs/knowledge/tooling/lean-ctx-xdg-layout.md`

## Authority and Routing

CodeGraph is authoritative for indexed source, symbols, dependencies, and source/flow tracing. For correctness-sensitive source work, use native anchored reads and edits, direct LSP diagnostics, direct tests/builds, and direct git commands. These native surfaces are the authority for claims about diagnostics, tests, git, and writes.

lean-ctx remains available for memory and knowledge persistence (`ctx_knowledge`, `ctx_session`) and for non-authoritative exploration (`ctx_read`, `ctx_shell`). Raw hatches such as `LEAN_CTX_RAW=1` and `LEAN_CTX_DISABLED=1` are not guaranteed under daemon or configuration drift and do not establish correctness. MCP registration, permission inheritance, path jail, and memory/knowledge persistence remain unchanged.

The task-7 G0 verdict is immutably `disable-routing` because the required campaign stopped before execution (`campaignExecuted=false`, `campaignCommandCount=0`). This repository therefore has no runtime routing toggle: generated guidance is the routing state, and automatic Read, Search, and Shell routing is absent/disabled. Re-enable requires a new isolated passing G0-G4 evaluation followed by an explicit repository guidance decision; drift reports remain report-only and never re-enable routing.

The one-time migration changes only an `off` runtime compression value (to `lite`); `lite`, `standard`, and `max` are left alone. It first writes `${LEANCTX_RUNTIME_CONFIG}.pre-migration-v2`, then writes `lite` and `${LEANCTX_RUNTIME_CONFIG}.migration-v2`. To roll back in a disposable environment, restore that versioned backup and keep the marker so startup does not silently migrate it again; Apply and restart remain explicit administrator actions. Removing the marker is an intentional migration re-run, not a routing re-enable.

Use only a disposable runtime configuration when rehearsing rollback:

```bash
CONFIG=/tmp/opencode/lean-ctx-rollback/config.toml
cp -- "${CONFIG}.pre-migration-v2" "$CONFIG"
test -f "${CONFIG}.migration-v2"
```

Re-enable has no direct toggle. A candidate must first pass the checked-in live gates and isolated campaign, then receive an explicit repository-guidance decision:

```bash
OUT="$PWD/.omo/evidence/lean-ctx-reliability-gate/re-enable-candidate"
./test/leanctx-reliability-gate.sh --gates
./test/leanctx-reliability-gate.sh --campaign --execute-campaign --out-dir "$OUT"
```

These commands do not themselves re-enable routing. Review `$OUT/verdict.json`; routing remains disabled unless the deterministic verdict is `retain` and repository guidance is deliberately updated.

See `.opencode/AGENTS.md.default` for the generated user guidance and `docs/knowledge/tooling/lean-ctx-shell-silent-write-drop.md` for the verified silent-write failure boundary. lean-ctx 3.12.10 adds server-side MCP Tasks (SEP-2663) for background `ctx_shell` jobs when the host declares the extension, but pushes no completion notification — background results stay poll-only on both the legacy `background_action="status"` path and the `tasks/get` path; see `docs/knowledge/tooling/lean-ctx-shell-background-no-notification.md`.

## Built-in Developer CLI Tools

### Source control and repo workflows

- `git`
- `gh`
- `glab`
- `openssh-client`

See [GIT_AUTHENTICATION.md](./GIT_AUTHENTICATION.md) for auth setup and credential volumes.

### Container and build workflows

- Docker CLI
- `docker compose`
- Docker Buildx
- `build-essential`
- `pkg-config`
- `libssl-dev`
- `libclang-dev`

AI-EngKit is designed for Docker socket passthrough, so containerized workflows can still call Docker from inside the workspace.

### General development utilities

- bun
- Homebrew
- Python 3 + `pip` + `venv`
- `ripgrep`, `jq`, `tree`, `tmux`, `rsync`, `curl`, `wget`
- `vim`, `nano`, `less`, `htop`, `lsof`
- `comment-checker`

## OpenCode Plugins and Skills

Default plugin setup on the V2 line:

- opencode `plugin` list is empty by design (no `oh-my-openagent` runtime, D1)
- `b1-routing` / `m3-enforcer` load baked from the image automatically
- `superpowers` ships as baked skills (not an OpenCode plugin), symlinked per-project into `.opencode/skills`

AI-EngKit also bakes in project-visible skills such as:

- `karpathy-guidelines`
- `knowledge-capture`
- `enable-project-knowledge`
- `enable-finalize-maintenance`
- `enable-security-audit` (opt-in per project: pinned Cloudflare
  `security-audit` tree + `AGENTS.md` routing note; no `team_mode`
  toggle on V2 — audit runs with native subagents)

Related files:

- `.env.v2.example`
- `.opencode/baked-skills/`
- `entrypoint.d/02-init-config.sh`

## Runtime Extension Points

You can add extra packages at container startup with environment variables:

| Variable | Installs | Example |
|----------|----------|---------|
| `APT_PACKAGES` | apt packages | `APT_PACKAGES="fd-find bat"` |
| `BREW_PACKAGES` | Homebrew packages | `BREW_PACKAGES="fd bat"` |
| `BUN_PACKAGES` | global bun packages | `BUN_PACKAGES="typescript eslint"` |

These are processed by `entrypoint.d/01-install-packages.sh`.

The Admin **LSP Server Management** page (`/lsp`) is the operator-facing way to drive the OpenCode `lsp` block. It presents a typed catalog of supported language servers (`src/admin/lib/lsp-catalog.ts`), lets you enable servers and pin versions (from registry-discovered versions, newest first), and applies the desired set through `POST /api/lsp/apply`. Enablement/pinning is persisted as the `LSP_SERVERS` JSON override in `.env.v2` (`{ "serverKey": { "enabled": bool, "version": string|null } }`; `null` version = latest/unpinned), install rides `BUN_PACKAGES`, and `entrypoint.d/02-init-config.sh` regenerates the `lsp` block from the enabled entries at startup, sourcing `BUN_PACKAGES`/`LSP_SERVERS` from `lsp-managed.env` in the opencode-config volume (written on every successful apply) unless already defined in the container environment. The reconciler (`src/admin/lib/lsp-reconciler.ts`) reports per-server drift — `missing_install`, `version_mismatch`, `not_enabled_in_lsp` — computed live from installed versions and the generated `lsp` block.

## Persistence and State

Several tools keep their own persistent data:

- OpenCode config and package cache
- OpenChamber config
- lean-ctx data and state volumes
- git / SSH / `gh` / `glab` auth volumes

This keeps the workspace disposable while preserving the parts that should survive restarts.

The reliability decision does not remove or bypass the lean-ctx MCP registration, Admin editor/drift API, `ctx_knowledge`, `ctx_session`, permission inheritance, path jail, or shell-write policy. `lean-ctx-data` and `lean-ctx-state` remain persistent boundaries; no production volume is deleted. Configuration drift is report-only, and configuration Apply or service restart is never implicit after migration or evaluation.

## Where to Look Next

- [../README.md](../README.md) — project overview and quick start
- [./ARCHITECTURE.md](./ARCHITECTURE.md) — service and storage design
- [./GIT_AUTHENTICATION.md](./GIT_AUTHENTICATION.md) — auth details
- [./TROUBLESHOOTING.md](./TROUBLESHOOTING.md) — known issues
