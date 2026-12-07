# Troubleshooting Guide (V2 line)

This document collects common AI-EngKit **V2 line** (`v2` branch) issues and
their recommended fixes.

> V2 scope: production stack `docker-compose.v2.yml` + `.env.v2`
> (ports 8002/8082, containers `ai-engkit-v2` / `ai-engkit-admin-v2`,
> project name `v2`). The V2 dev stack uses `docker-compose.v2.dev.yml`
> (ports 8003/8083, `CHAMBER_V2DEV_PORT` / `ADMIN_V2DEV_PORT`).
> Always pass `--env-file .env.v2 -f docker-compose.v2.yml` — or better, use
> the `make` shortcuts below, which wrap those flags for you.
> `.env.v2` is a dotfile: use `ls -la` to see it.
> For the V1 line (`main` branch, ports 8000/8080), see the V1 docs on `main`.

## Table of Contents

- [Quick Diagnostic Flow](#quick-diagnostic-flow)
- [Container Issues](#container-issues)
- [Network Connectivity Issues](#network-connectivity-issues)
- [Permission Issues](#permission-issues)
- [Web UI Issues](#web-ui-issues)
- [Performance Issues](#performance-issues)
- [Data Issues](#data-issues)
- [Upgrade and Rollback](#upgrade-and-rollback)
- [Logs and Debugging](#logs-and-debugging)
- [Common Error Codes](#common-error-codes)
- [Still Not Resolved?](#still-not-resolved)

## Quick Diagnostic Flow

```mermaid
flowchart TD
    START["Problem occurs"] --> CHECK{"Is the container running?"}

    CHECK -->|"No"| START_DOCK["Start the container<br/>make up"]
    CHECK -->|"Yes"| CHECK_HTTP{"HTTP response?"}

    CHECK_HTTP -->|"No"| CHECK_PORT{"Is the port correct?"}
    CHECK_HTTP -->|"Yes"| CHECK_HEALTH{"Health check?"}

    CHECK_PORT -->|"No"| FIX_PORT["Check .env.v2<br/>CHAMBER_V2_PORT setting"]
    CHECK_PORT -->|"Yes"| CHECK_LOGS_D["Inspect container logs"]
    CHECK_HEALTH -->|"No"| CHECK_PROCESS["Check process state"]
    CHECK_HEALTH -->|"Yes"| CHECK_FUNC["Functional test"]

    FIX_PORT --> VERIFY["Verify resolution"]
    CHECK_LOGS_D --> ANALYZE["Analyze log errors"]
    CHECK_PROCESS --> RESTART["Restart services"]
    CHECK_FUNC --> SPECIFIC["Inspect the specific issue"]

    ANALYZE --> FIX["Apply fix"]
    RESTART --> FIX
    SPECIFIC --> FIX
    FIX --> VERIFY

    START_DOCK --> VERIFY

    style START fill:#ffcccc
    style VERIFY fill:#ccffcc
    style FIX fill:#ffffcc
```

> `make` targets used below (`ps`/`logs`/`status`/`up`/`upgrade`/`rollback`)
> come from `Makefile.v2` (installed as `./Makefile` by `install-v2.sh`) and
> already include the `--env-file .env.v2 -f docker-compose.v2.yml` flags.
> Always run `make` from the install directory. Raw `docker compose` commands
> in this guide spell the flags out explicitly.

## Container Issues

### Container Fails to Start

**Symptom**: after `make up`, the container does not exist or exits immediately.

```bash
# Check container status
make ps
# or: docker compose --env-file .env.v2 -f docker-compose.v2.yml ps -a

# View error logs
make logs
```

**Possible causes and fixes**:

| Cause | Example error | Fix |
| Port conflict | `Bind for 0.0.0.0:8002 failed: port is already allocated` | Change `CHAMBER_V2_PORT` in `.env.v2`, then `make up` |
| Image missing | `Error response from daemon: pull access denied` | Run `make pull` |
| Disk full | `no space left on device` | Clean Docker resources: `docker system prune -a` |
| Insufficient memory | `container killed` | Increase Docker Desktop memory limits |

If the failure mentions a missing bind source (e.g. `.env.v2`,
`docker-compose.v2.yml`, or `admin-data-v2/upgrade-base.yml` showing up as a
directory instead of a file), Docker auto-created an empty directory from a
missing file bind. Remove the stray directory (`rm -rf <path>`) and restore
the file — `install-v2.sh` refuses to start in that state and tells you which
path is wrong.

### Container Restarts Frequently

```mermaid
graph LR
    A["Container restarts"] --> B{"Check restart count"}
    B -->|"A few times"| C["Normal startup flow"]
    B -->|"Keeps restarting"| D{"Inspect error type"}

    D --> E["Health check failure"]
    D --> F["Application crash"]
    D --> G["Insufficient resources"]

    E --> H["Adjust healthcheck<br/>start_period"]
    F --> I["Inspect app logs"]
    G --> J["Increase resource limits"]

    style A fill:#ffcccc
    style H fill:#ccffcc
    style I fill:#ccffcc
    style J fill:#ccffcc
```

```bash
# Check restart reason
docker inspect ai-engkit-v2 --format '{{.RestartCount}}'
docker logs --tail 100 ai-engkit-v2

# Reset and restart (volumes kept, no data loss)
make down
make up
```

## Network Connectivity Issues

### Cannot Access the Web UI

**Diagnostic steps**:

```mermaid
flowchart LR
    A["Cannot access UI"] --> B["curl localhost:8002"]
    B --> C{"Response?"}
    C -->|"200 OK"| D["Browser issue<br/>clear cache"]
    C -->|"Connection failed"| E["Container issue"]
    C -->|"Timeout"| F["Firewall issue"]

    E --> G["make ps"]
    F --> H["Check firewall rules"]

    style A fill:#ffcccc
    style D fill:#ccffcc
    style G fill:#ffffcc
    style H fill:#ffffcc
```

```bash
# 1. Confirm the container is running
make ps

# 2. Test connectivity inside the container
docker exec ai-engkit-v2 curl -s -o /dev/null -w "%{http_code}" http://localhost:3000

# 3. Test host connectivity
curl -s -o /dev/null -w "%{http_code}" http://localhost:${CHAMBER_V2_PORT:-8002}

# 4. Check port mapping
docker port ai-engkit-v2

# 5. Admin Dashboard health
curl -sf http://localhost:${ADMIN_V2_PORT:-8082}/healthz
```

**Common fixes**:

```bash
# Port is already in use
netstat -tlnp | grep 8002

# Change .env.v2 (note: restart alone does NOT re-read env — recreate)
echo "CHAMBER_V2_PORT=8002" >> .env.v2
make up

# Firewall blocked the port (Ubuntu)
sudo ufw allow 8002/tcp
```

> V2 dev stack instead of prod? It listens on 8003/8083 via
> `CHAMBER_V2DEV_PORT` / `ADMIN_V2DEV_PORT` in `docker-compose.v2.dev.yml`.

### A Nested Project Started Inside the Container Is Not Reachable from the Host

> ⚠️ **This section describes a host Docker daemon environment issue, not an AI-EngKit bug.** On a standard Docker host (CI / staging / production), this usually does not happen. It belongs to the same class of issue as [glab as a Git credential helper with a versioned path](#glab-as-a-git-credential-helper-with-a-versioned-path): the problem is on the user's host, not inside the container.

**Scenario**: you start your own nested project inside the ai-engkit container with `docker compose up -d`. Port mapping looks correct (for example, `0.0.0.0:8020:80`), but from the host `curl http://localhost:8020/` returns `Connection refused`.

**Quick diagnosis** (run inside the ai-engkit container):

```bash
# 1. Is the nested project container running? Was port mapping created?
docker ps --format 'table {{.Names}}\t{{.Ports}}'

# 2. Is the service reachable inside the nested container?
docker exec <nested-project-container> curl -s -o /dev/null -w "%{http_code}\n" http://localhost:80

# 3. What is the bridge gateway IP?
docker network inspect <nested-project-network> --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}'
```

**Three-result matrix**:

| Test location | Result | Meaning |
|---------|------|------|
| `curl http://<container IP>:8020/` | ❌ Connection refused | The nested container usually lives in 172.20.0.0/16 and the host route table has no route for that subnet |
| `curl http://localhost:8020/` | ❌ Connection refused | The host `docker-proxy` did not start, so the host is not listening on 8020 |
| `curl http://<bridge gateway>:8020/` | ✅ 200 OK | **The service itself is healthy; the problem is host-side NAT only** |

**Root causes** (outside ai-engkit):

1. **Missing bridge route on the host**: Docker Compose creates a bridge network (for example 172.20.0.0/16), but the host route table has no corresponding route. Direct host access to the container IP fails.
2. **Host `docker userland-proxy` is not running**: `daemon.json` may have `userland-proxy: true`, but dockerd did not start the proxy process. This is common with multiple network namespaces, custom iptables rules, rootless Docker, WSL2, and similar setups.

**Temporary workaround** (run inside the ai-engkit container to bypass host NAT):

```bash
# Use the bridge gateway IP instead of localhost
curl http://<bridge gateway>:8020/
```

**Permanent fix** (**host-side only**, not part of ai-engkit):

```bash
# 1. Confirm Docker iptables chains still exist
sudo iptables -t nat -L -n | grep -i docker
sudo iptables -L -n      | grep -i docker

# 2. Missing chains? Restart dockerd so it recreates them
sudo systemctl restart docker

# 3. Still broken? Inspect dockerd logs
sudo journalctl -u docker --since "10 min ago"

# 4. Confirm daemon.json did not disable userland-proxy
cat /etc/docker/daemon.json   # should include "ip-forward": true, "userland-proxy": true
```

**How to confirm this is not an ai-engkit issue**:

- Run the same nested project `docker-compose.yml` on a standard Docker host. If it works there, the current host environment is the culprit.
- Inside the ai-engkit container, if `docker exec <nested-project-container> curl http://localhost:80` returns 200, the nested service itself is healthy.

## Permission Issues

### Permission Error Diagnostic Map

```mermaid
graph TD
    A["Permission error"] --> B{"Error type"}

    B --> C["Permission denied"]
    B --> D["EACCES"]
    B --> E["Operation not permitted"]

    C --> F{"What is affected?"}
    D --> F
    E --> G{"Does it involve Docker?"}

    F -->|"File or directory"| H["Repair with chmod/chown"]
    F -->|"Executable"| I["Check execute permissions"]

    G -->|"Yes"| J["Check docker.sock permissions"]
    G -->|"No"| K["Check user/group settings"]

    style A fill:#ffcccc
    style H fill:#ccffcc
    style I fill:#ccffcc
    style J fill:#ffffcc
    style K fill:#ffffcc
```

### Workspace Permission Problems

```bash
# Diagnose permissions
docker exec ai-engkit-v2 ls -la /home/devuser/workspace
docker exec ai-engkit-v2 id

# Repair permissions
docker exec ai-engkit-v2 sudo chown -R devuser:devuser /home/devuser/workspace

# Or recreate the container (volumes kept)
make down
make up
```

### SSH Key Permissions

> ⚠️ SSH setup uses the `ssh-keys-v2` named volume and is managed automatically inside the container.
> For custom SSH keys, see [initialization script order](./ARCHITECTURE.md#initialization-script-order).

```bash
# Check key permissions inside the container
docker exec ai-engkit-v2 ls -la /home/devuser/.ssh/
# Expected:
# -rw-r--r-- (644) public key

# Fix permissions if needed
docker exec ai-engkit-v2 chmod 600 /home/devuser/.ssh/id_*
docker exec ai-engkit-v2 chmod 644 /home/devuser/.ssh/*.pub
```

### GitHub CLI Permissions

> ⚠️ GitHub CLI settings use the `gh-config-v2` named volume and are managed automatically inside the container.

```bash
# Check GitHub CLI config permissions inside the container
docker exec ai-engkit-v2 ls -la /home/devuser/.config/gh/

# Fix permissions if needed
docker exec ai-engkit-v2 sudo chown -R devuser:devuser /home/devuser/.config/gh/
```

### glab as a Git Credential Helper with a Versioned Path

> Related issue: [#4](https://github.com/tryweb/ai-engkit/issues/4)
> Note: this happens on the user's **host** environment, not inside the container. Inside the container there is deliberately **no** `credential.helper = store` (it would persist tokens in plaintext and override the managed per-host `glab` helper); GitLab auth inside the container flows through the on-demand `git-credential-glab` helper after `glab auth login`, so the versioned-path problem does not apply there.

**Symptom**: after you manually configure `glab` as Git's credential helper, `brew upgrade glab` breaks authenticated operations such as `push` and `pull`:

```
/home/linuxbrew/.linuxbrew/Cellar/glab/1.92.0/bin/glab auth git-credential get: not found
fatal: could not read Username for 'https://gitlab.example.com': No such device or address
```

**Cause**: `git config` stores the current Homebrew Cellar versioned path (for example `…/Cellar/glab/1.92.0/bin/glab`). After `brew upgrade glab`, Homebrew removes the old version directory, but Git keeps the stale path.

**Fix**: replace the Git config entry with Homebrew's stable symlink path:

```bash
# Replace the versioned path with the stable symlink path
git config --global --replace-all \
  credential.https://gitlab-238.ichiayi.com.helper \
  '!/home/linuxbrew/.linuxbrew/bin/glab auth git-credential'
```

`/home/linuxbrew/.linuxbrew/bin/glab` is a symlink that automatically points to the latest upgraded version.

**Prevention**: any Homebrew-installed CLI used as a Git credential helper (`gh`, `glab`, and similar tools) should use the stable `bin/` symlink path instead of a versioned Cellar path.

### Docker Socket Access

```bash
# Check socket permissions
ls -la /var/run/docker.sock

# Verify access from inside the container
docker exec ai-engkit-v2 docker ps

# If access is denied, add devuser to the docker group
docker exec -u root ai-engkit-v2 usermod -aG docker devuser
docker compose --env-file .env.v2 -f docker-compose.v2.yml restart ai-dev
```

## Web UI Issues

### Authentication Failure

```bash
# Confirm password settings
docker exec ai-engkit-v2 env | grep OPENCHAMBER_UI_PASSWORD

# Reset password (then recreate so the container picks it up)
echo "OPENCHAMBER_UI_PASSWORD=[REDACTED:API key param]" >> .env.v2
docker compose --env-file .env.v2 -f docker-compose.v2.yml up -d --force-recreate
# service name, not container name, for compose subcommands:
# docker compose --env-file .env.v2 -f docker-compose.v2.yml restart ai-dev
```

Password precedence for a fresh `install-v2.sh` run: shell environment >
existing `.env.v2` > interactive prompt. Re-runs never overwrite a password
already stored in `.env.v2`. The Admin Dashboard password is `ADMIN_PASSWORD`
(same precedence); the example file ships it empty — it must be set to a
deployment-specific value.

### Empty Model Catalog After a Fresh Install

A fresh install with no provider keys shows an empty model catalog **by
design** (`catalogAvailable: false`). Configure at least one provider key
(Admin Dashboard **Providers** page, stored in
`admin-data-v2/provider-keys.json`) to enable the live catalog.

### Page Load Failure

```mermaid
graph LR
    A["Page load failure"] --> B{"Error type"}

    B --> C["Blank page"]
    B --> D["404"]
    B --> E["500"]

    C --> F["Check browser console<br/>for JavaScript errors"]
    D --> G["Confirm routes and<br/>service state"]
    E --> H["Inspect server logs"]

    F --> I["Clear cache and reload"]
    G --> J["Confirm healthy status"]
    H --> K["Check dependent services"]

    style A fill:#ffcccc
    style I fill:#ccffcc
    style J fill:#ccffcc
    style K fill:#ccffcc
```

```bash
# Check health status
curl http://localhost:${CHAMBER_V2_PORT:-8002}/health | jq .

# View container logs
docker compose --env-file .env.v2 -f docker-compose.v2.yml logs --tail 50 ai-dev
# or: make logs SVC=ai-dev
```

## Performance Issues

### Slow Response Diagnostics

```mermaid
graph TD
    A["System is slow"] --> B{"Which part?"}

    B --> C["Web UI"]
    B --> D["AI response"]
    B --> E["Overall system"]

    C --> F["Check container<br/>CPU and memory"]
    D --> G["Check Ollama<br/>GPU/model"]
    E --> H["Check Docker<br/>resource limits"]

    F --> I["docker stats"]
    G --> J["nvidia-smi<br/>(if GPU is present)"]
    H --> K["docker system df"]

    style A fill:#ffcccc
    style I fill:#ffffcc
    style J fill:#ffffcc
    style K fill:#ffffcc
```

```bash
# Real-time resource monitoring
docker stats

# Historical resource usage
docker system df

# Check container limits
docker inspect ai-engkit-v2 --format '{{.HostConfig.Memory}}'
docker inspect ai-engkit-v2 --format '{{.HostConfig.NanoCpus}}'
```

### Increase Resource Limits

```yaml
# docker-compose.v2.yml
services:
  ai-dev:
    deploy:
      resources:
        limits:
          memory: 8G
          cpus: '4'
```

## Data Issues

### Data Loss

```mermaid
flowchart TD
    A["Data loss"] --> B{"Data type"}

    B --> C["Workspace files"]
    B --> D["Config files"]
    B --> E["Conversation history"]

    C --> F{"Using bind mount?"}
    F -->|"Yes"| G["Files are on the host"]
    F -->|"No"| H["Files are in a volume"]

    G --> I["Access directly from the host"]
    H --> J["docker volume inspect"]

    D --> K["Config lives in<br/>opencode-config-v2"]
    E --> L["Data lives in<br/>opencode-data-v2"]

    J --> M["Mount the volume<br/>or use docker cp"]

    style A fill:#ffcccc
    style G fill:#ccffcc
    style I fill:#ccffcc
    style M fill:#ffffcc
```

All V2 volumes are `-v2` suffixed and never shared with V1. Key names:
`workspace-v2`, `opencode-config-v2`, `opencode-data-v2`,
`openchamber-data-v2`, `ssh-keys-v2`, `gh-config-v2` (plus `glab-config-v2`,
`git-config-v2`, `lean-ctx-*`).

```bash
# Check volume state
docker volume ls
docker volume inspect v2_opencode-data-v2

# Inspect files inside the volume
docker run --rm -v v2_opencode-data-v2:/data alpine ls -la /data

# Copy files back to the host
docker cp ai-engkit-v2:/home/devuser/workspace/important-file ./backup/
```

### Database Corruption

```bash
# Back up the database
docker cp ai-engkit-v2:/home/devuser/.local/share/opencode/opencode.db ./opencode.db.backup

# If corruption is confirmed, you may need to rebuild it
# (compose project name is "v2", so this only touches -v2 volumes)
make down
docker volume rm v2_opencode-data-v2
make up
```

> The V2 runtime migrates `opencode.db` in place in a way that breaks V1 —
> that is why V2 volumes are disjoint. Never point V2 at V1 volumes or vice
> versa. `upgrade-v2.sh` refuses a V1 directory and warns if V1 volumes exist
> on the host.

## Upgrade and Rollback

`upgrade-v2.sh` is backup-first: every run (upgrade or rollback) snapshots
`docker-compose.v2.yml`, `.env.v2` (merge-only — your values are never
overwritten), `admin-data-v2/upgrade-base.yml`, and OpenChamber settings into
`backup_v2_<timestamp>/`, then prunes old backups beyond `BACKUP_RETENTION`
(default 5). Env merge only *adds* keys from newer `.env.v2.example` files.

```bash
# Formal upgrade (backup -> update -> recreate)
make upgrade
# or: ./upgrade-v2.sh

# One-click rollback (snapshots current state first, so it never destroys evidence)
./upgrade-v2.sh --rollback                  # latest backup_v2_* directory
./upgrade-v2.sh --rollback backup_v2_20261201_000000
# or: make rollback [BACKUP=backup_v2_...]

# List existing backups
make backup-list
# or: ls -dt backup_v2_*
```

With `AI_ENGKIT_COMPOSE_OVERLAY` set, upgrade validates the overlay, stages
the upstream base into `admin-data-v2/upgrade-base.yml`, and recreates
`ai-admin` + `ai-dev` with base+overlay (service-scoped); any failure refuses
before changing the running deployment. `make` targets track the overlay
automatically once staged.

Upgrade/rollback must run on the Docker host from the install directory
(`install-v2.sh` / `upgrade-v2.sh` refuse to run inside a container unless
`AI_ENGKIT_SKIP_HOST_CHECK=1` is set for tests). To skip the hardware
preflight in constrained environments: `SKIP_SYSTEM_CHECK=1`.

> Domain overlays: set `AI_ENGKIT_COMPOSE_OVERLAY=<file>` in `.env.v2` (file
> lives in `./extensions/`). `upgrade-v2.sh` validates it against the same
> allowlist as the Admin resolver, stages the upstream base, and recreates
> with base+overlay; `--rollback` restores the overlay file and staged base
> together. See [Domain Compose Overlay](./DOMAIN_COMPOSE_OVERLAY.md). For
> V1 overlay questions, see the `main`-branch docs.

## Logs and Debugging

### Collect Logs

```mermaid
graph LR
    A["Need to debug"] --> B{"Log source"}

    B --> C["Container logs"]
    B --> D["Application logs"]
    B --> E["System logs"]

    C --> F["docker compose logs"]
    D --> G["Container directory<br/>~/.config/openchamber/logs"]
    E --> H["journalctl<br/>dmesg"]

    F --> I["Analyze errors"]
    G --> I
    H --> I

    style A fill:#ffcccc
    style I fill:#ccffcc
```

```bash
# Follow logs in real time
make logs
# or: docker compose --env-file .env.v2 -f docker-compose.v2.yml logs -f

# View logs for a specific service (service name, not container name)
make logs SVC=ai-dev
make logs SVC=ai-admin

# View recent logs
docker compose --env-file .env.v2 -f docker-compose.v2.yml logs --tail 100

# Export logs to a file
docker compose --env-file .env.v2 -f docker-compose.v2.yml logs > debug.log 2>&1
```

### Enter the Container for Debugging

```bash
# Open a shell in the container
docker exec -it ai-engkit-v2 bash
# or: make shell

# Check running processes
ps aux

# Check networking
netstat -tlnp
curl localhost:3000/health

# Check the filesystem
ls -la ~/.config/
df -h
```

### Reset the Environment

```mermaid
flowchart TD
    A["Severe problem"] --> B{"Keep data?"}

    B -->|"Yes"| C["Recreate container only"]
    B -->|"No"| D["Full reset"]

    C --> E["make down<br/>make up"]

    D --> F["docker compose down -v"]
    F --> G["docker system prune -a"]
    G --> H["Start again"]

    style A fill:#ffcccc
    style E fill:#ffffcc
    style H fill:#ffcccc
```

```bash
# Light reset (keep data)
make down
make up

# Full reset (delete all data — V2 project only touches -v2 volumes)
docker compose --env-file .env.v2 -f docker-compose.v2.yml down -v
docker system prune -a
make up
```

## Common Error Codes

| Error code | Possible cause | Fix |
|---------|---------|---------|
| `EADDRINUSE` | Port already in use | Change `CHAMBER_V2_PORT` / `ADMIN_V2_PORT` in `.env.v2` |
| `EACCES` | Insufficient permissions | Check file and directory permissions |
| `ENOENT` | File not found | Confirm the path is correct |
| `ENOMEM` | Not enough memory | Increase Docker memory limits |
| `ECONNREFUSED` | Connection refused | Check whether the service is running |
| `ETIMEDOUT` | Connection timed out | Check the network and firewall |

## Still Not Resolved?

1. **Collect diagnostics**:
   ```bash
   make ps > diagnostics.txt
   docker compose --env-file .env.v2 -f docker-compose.v2.yml logs >> diagnostics.txt
   docker stats --no-stream >> diagnostics.txt
   ```

2. **Search existing issues**: [GitHub Issues](https://github.com/tryweb/ai-engkit/issues)

3. **Open a new issue**: attach diagnostics and reproduction steps.

---

> 💡 **Tip**: Run `./test/test-v2.sh` (isolated V2 cells against the dev
> stack), `./test/test-v2-admin-integration.sh`, or `./test/test-full.sh`
> (full build, test, and cleanup cycle) to diagnose most common issues
> quickly. `./test/run-tests.sh` runs tests against a running container.
