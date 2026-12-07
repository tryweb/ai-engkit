#!/usr/bin/env bash
# upgrade-v2.sh — upgrade an existing V2-line installation.
#
# The V2 line is a separate release line from V1 (main): it runs
# docker-compose.v2.yml (production, pull) with .env.v2 and disjoint `-v2`
# volumes, and shares NO mutable state with V1 (trial/DECISIONS.md D2).
#
# This script upgrades ONLY a V2 installation. For a V1 installation (main,
# docker-compose.yml + .env) run upgrade.sh from the main branch.
#
# Design (mirrors upgrade.sh's safety properties):
#   * non-interactive  * backup-first  * merge-only env  * explicit pull
#   * idempotent       * rollback instructions printed
set -euo pipefail

REPO_URL="https://raw.githubusercontent.com/tryweb/ai-engkit/v2"
COMPOSE_FILE="docker-compose.v2.yml"
ENV_FILE=".env.v2"
ENV_EXAMPLE=".env.v2.example"
PROJECT="v2"
ADMIN_DATA_DIR="admin-data-v2"
BACKUP_PREFIX="backup_v2_"
SELF_NAME="upgrade-v2.sh"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

if [ -t 1 ]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi

info()  { echo -e "  ${CYAN}ℹ${NC}  $1"; }
ok()    { echo -e "  ${GREEN}✅${NC} $1"; }
warn()  { echo -e "  ${YELLOW}⚠️${NC}  $1"; }
fail()  { echo -e "  ${RED}❌${NC} $1"; exit 1; }
header() {
    echo
    echo -e "${BOLD}========================================${NC}"
    echo -e "${BOLD} $1${NC}"
    echo -e "${BOLD}========================================${NC}"
}

download() {
    local url="$1" dest="$2"
    if command -v curl &>/dev/null; then
        curl -fsSL "$url" -o "$dest"
    elif command -v wget &>/dev/null; then
        wget -qO "$dest" "$url"
    else
        return 1
    fi
}

# V2 Compose invocations always pin the compose file and env file explicitly:
# `docker compose` defaults to docker-compose.yml/.env, neither of which the V2
# line uses.
dc() { docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"; }

# --- DooD contract -----------------------------------------------------------
# The V2 production stack keeps file-level host bind mounts that the Admin UI
# upgrade path requires (see the docker-compose.v2.yml header). Those binds only
# resolve correctly when `docker compose` runs on the Docker host: a container
# cannot resolve this install directory's host sources, so the host daemon would
# auto-create empty directories and break ai-admin (EISDIR / HTTP 500). Refuse to
# run from inside a container unless explicitly overridden for testing.
inside_container() {
    [ -f /.dockerenv ] && return 0
    [ -f /run/.containerenv ] && return 0
    grep -qaE '(^|[^a-z])(docker|containerd|kubepods|lxc)([^a-z]|$)' /proc/1/cgroup 2>/dev/null && return 0
    return 1
}

require_host() {
    header "0. Verifying Execution Environment"
    if inside_container; then
        if [ "${AI_ENGKIT_SKIP_HOST_CHECK:-0}" = "1" ]; then
            warn "Inside a container with AI_ENGKIT_SKIP_HOST_CHECK=1 — file bind sources may resolve incorrectly under DooD; test use only"
            return 0
        fi
        fail "Running inside a container. Docker-out-of-Docker cannot resolve this install directory's host file bind mounts; Docker would auto-create empty directories and break ai-admin. Run this on the Docker HOST from the install directory: cd <host-install-dir> && ./$(basename "$0")"
    fi
    ok "Running on the Docker host"
}

# File-level bind sources must be regular files on the Docker host. Docker
# auto-creates a missing source as an empty directory, which makes ai-admin read
# a directory at /opt/ai-engkit/.env and fail with EISDIR. Directory-level mounts
# (admin-data-v2/, backups-v2/, extensions/) are intentionally not checked: an
# empty auto-created directory there is harmless.
verify_bind_sources() { # $1 = 1 to also require each file to already exist
    local require_exist="${1:-0}" f
    for f in "$ENV_FILE" "$COMPOSE_FILE" "$ADMIN_DATA_DIR/upgrade-base.yml"; do
        if [ -d "$f" ]; then
            fail "$f is a DIRECTORY, not a file (a previous run let Docker auto-create it from a missing bind source). Remove it and re-run: rm -rf '$f'"
        fi
        if [ "$require_exist" = "1" ]; then
            [ -e "$f" ] || fail "$f is missing; Docker would auto-create a directory there and break ai-admin (EISDIR). Run install-v2.sh or restore the file first."
            [ -f "$f" ] || fail "$f is not a regular file"
        fi
    done
}

check_system() {
    header "1. Checking System Hardware Specifications"
    [ "${SKIP_SYSTEM_CHECK:-0}" = "1" ] && { warn "SKIP_SYSTEM_CHECK=1, skipping"; return 0; }

    local RAM_KB="" cg_limit warnings=0
    CPU_CORES=$(nproc 2>/dev/null || echo 0)
    if [ -r /sys/fs/cgroup/memory.max ]; then
        cg_limit=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
        [[ "$cg_limit" =~ ^[0-9]+$ ]] && [ "$cg_limit" -lt $((1 << 40)) ] && RAM_KB=$((cg_limit / 1024))
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        cg_limit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)
        [[ "$cg_limit" =~ ^[0-9]+$ ]] && [ "$cg_limit" -lt $((1 << 40)) ] && RAM_KB=$((cg_limit / 1024))
    fi
    { [ -z "$RAM_KB" ] || [ "$RAM_KB" -le 0 ]; } 2>/dev/null && RAM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || true)
    RAM_KB="${RAM_KB:-0}"
    DISK_KB=$(df -Pk / 2>/dev/null | tail -1 | awk '{print $4}')
    DISK_GB=$((DISK_KB / 1024 / 1024))
    RAM_GB_INT=$((RAM_KB / 1024 / 1024))
    echo "  CPU cores: $CPU_CORES  |  RAM: ${RAM_GB_INT} GB  |  Disk: ${DISK_GB} GB"

    [ "$CPU_CORES" -lt 2 ] && fail "Insufficient CPU cores (requires at least 2 cores)"
    [ "$RAM_GB_INT" -lt 2 ] && fail "Insufficient RAM (requires at least 2 GB; 4 GB recommended)"
    [ "$RAM_GB_INT" -lt 4 ] && { warn "RAM below recommended 4 GB — continuing"; warnings=1; }
    [ "$DISK_GB" -lt 5 ] && fail "Insufficient disk space (requires at least 5 GB)"

    CPU_FLAGS=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null || echo "")
    if ! echo "$CPU_FLAGS" | grep -qw 'avx' || ! echo "$CPU_FLAGS" | grep -qw 'avx2'; then
        fail "Unsupported CPU: AVX and AVX2 are required by the OpenCode runtime"
    fi
    [ "$warnings" -eq 1 ] && warn "System meets minimum requirements" || ok "System specifications meet requirements"
}

check_docker() {
    header "2. Checking Docker Environment"
    command -v docker &>/dev/null || fail "Docker not installed"
    docker compose version &>/dev/null || fail "Docker Compose V2 not installed"
    [ -S /var/run/docker.sock ] || fail "Docker socket does not exist"
    docker info &>/dev/null || fail "Cannot connect to Docker daemon"
    command -v curl &>/dev/null || command -v wget &>/dev/null || fail "Missing curl or wget"
    ok "Docker + Compose + daemon ready"
}

# DECISIONS D2: refuse to run a V2 upgrade in a V1 directory, and warn if V1
# volumes exist on the host (V2 must never read or clobber V1 state).
guard_line() {
    # $1 = 1 to also require bind-source files to already exist (upgrade
    # path). Rollback passes 0: it restores the files from backup first and
    # verifies afterwards, so a broken current state must not fail the guard.
    local require_exist="${1:-1}"
    header "3. Verifying a V2 installation"
    if [ ! -f "$COMPOSE_FILE" ]; then
        if [ -f "docker-compose.yml" ]; then
            fail "This looks like a V1 install (docker-compose.yml, no $COMPOSE_FILE). Run the V1 upgrade from the main branch instead."
        fi
        fail "No $COMPOSE_FILE in $(pwd). Run this from a V2 install directory, or use install-v2.sh for a fresh install."
    fi
    local v1_vols
    v1_vols=$(docker volume ls --format '{{.Name}}' 2>/dev/null \
        | grep -E '(^|_)(workspace|opencode-data|opencode-config|openchamber-data)$' || true)
    if [ -n "$v1_vols" ]; then
        warn "V1 volumes detected on this host; the V2 line uses disjoint -v2 volumes and never shares state with V1."
    fi
    ok "V2 installation detected ($COMPOSE_FILE)"
    verify_bind_sources "$require_exist"
}

backup_files() {
    header "4. Backing Up Configuration"
    local backup_dir="${BACKUP_PREFIX}${TIMESTAMP}"
    mkdir -p "$backup_dir"; chmod 700 "$backup_dir"
    for f in "$COMPOSE_FILE" "$ENV_FILE"; do
        if [ -f "$f" ]; then
            cp "$f" "${backup_dir}/${f}"; chmod 600 "${backup_dir}/${f}"
            ok "${f} → ${backup_dir}/${f}"
        else
            info "${f} does not exist, skipping"
        fi
    done
    if [ -s "./${ADMIN_DATA_DIR}/upgrade-base.yml" ]; then
        cp "./${ADMIN_DATA_DIR}/upgrade-base.yml" "${backup_dir}/compose-upgrade-base.yml"; chmod 600 "${backup_dir}/compose-upgrade-base.yml"
        ok "compose-upgrade-base.yml backed up"
    fi
    local dev_ref
    dev_ref=$(dc ps -q ai-dev 2>/dev/null | head -1 || true)
    if [ -n "$dev_ref" ] && docker cp "${dev_ref}:/home/devuser/.config/openchamber/settings.json" "${backup_dir}/openchamber-settings.json" 2>/dev/null; then
        ok "OpenChamber settings backed up"
    fi
    echo "$backup_dir"
}

update_compose() {
    header "5. Updating $COMPOSE_FILE"
    echo "  Downloading latest $COMPOSE_FILE..."
    if download "$REPO_URL/$COMPOSE_FILE" "${COMPOSE_FILE}.new" && [ -s "${COMPOSE_FILE}.new" ]; then
        mv "${COMPOSE_FILE}.new" "$COMPOSE_FILE"
        ok "$COMPOSE_FILE updated"
    else
        rm -f "${COMPOSE_FILE}.new"
        fail "Failed to download $COMPOSE_FILE, please check network connection"
    fi
}

merge_env() {
    header "6. Merging $ENV_FILE Settings"
    if [ ! -f "$ENV_FILE" ]; then
        warn "$ENV_FILE does not exist, downloading from upstream"
        download "$REPO_URL/$ENV_EXAMPLE" "$ENV_FILE" || { rm -f "$ENV_FILE"; fail "Failed to download $ENV_EXAMPLE"; }
        ok "$ENV_FILE created from $ENV_EXAMPLE — edit it to set passwords"
        chmod 600 "$ENV_FILE"
        return 0
    fi
    local tmp_example added=0 line key
    tmp_example=$(mktemp)
    if ! download "$REPO_URL/$ENV_EXAMPLE" "$tmp_example"; then
        rm -f "$tmp_example"; warn "Failed to download $ENV_EXAMPLE, skipping env merge"; return 0
    fi
    while IFS= read -r line; do
        case "$line" in ''|\#*) continue ;; esac
        key="${line%%=*}"
        [ -z "$key" ] && continue
        if ! grep -qE "^(export[[:space:]]+)?${key}=" "$ENV_FILE" 2>/dev/null; then
            echo "$line" >> "$ENV_FILE"
            ok "➕ ${key} added to $ENV_FILE"
            added=$((added + 1))
        fi
    done < "$tmp_example"
    rm -f "$tmp_example"
    [ "$added" -gt 0 ] && ok "Merged $added new settings" || ok "$ENV_FILE already has all settings"
}

wait_healthy() {
    local i
    for i in $(seq 1 30); do
        if [ "$(dc ps --status running --format '{{.Name}}' 2>/dev/null | wc -l)" -ge 2 ]; then
            ok "V2 services running"; return 0
        fi
        [ "$i" -eq 30 ] && warn "Services did not report running within 60s; check 'docker compose ps'"
        sleep 2
    done
}

apply() {
    header "7. Pulling and Recreating"
    echo "  docker compose --env-file $ENV_FILE -f $COMPOSE_FILE pull"
    dc pull || fail "docker compose pull failed"
    echo "  docker compose ... up -d --force-recreate"
    dc up -d --force-recreate || fail "Container startup failed; check 'docker compose ps'"

    wait_healthy
}

# One-click rollback to a previous backup (created by backup_files).
# Snapshots the current (possibly broken) state first, so rollback never
# destroys evidence. Usage: upgrade-v2.sh --rollback [backup-dir]
# (backup-dir defaults to the latest backup_v2_* directory).
rollback() {
    header "4. Restoring Backup"
    local backup_dir="${1:-}"
    if [ -z "$backup_dir" ]; then
        backup_dir=$(find . -maxdepth 1 -type d -name "${BACKUP_PREFIX}*" 2>/dev/null | sort | tail -1 || true)
        [ -n "$backup_dir" ] || fail "No ${BACKUP_PREFIX}* backup directory found; pass one explicitly: $0 --rollback <backup-dir>"
        info "Using latest backup: $backup_dir"
    fi
    [ -d "$backup_dir" ] || fail "Backup directory not found: $backup_dir"

    # Snapshot current state before touching anything.
    local snap
    snap=$(backup_files | tail -1)
    info "Pre-rollback snapshot: $snap"

    local restored=0
    if [ -f "${backup_dir}/${COMPOSE_FILE}" ]; then
        cp "${backup_dir}/${COMPOSE_FILE}" "$COMPOSE_FILE"
        ok "${backup_dir}/${COMPOSE_FILE} → ${COMPOSE_FILE}"
        restored=$((restored + 1))
    else
        warn "Backup has no ${COMPOSE_FILE}; keeping current file"
    fi
    if [ -f "${backup_dir}/${ENV_FILE}" ]; then
        cp "${backup_dir}/${ENV_FILE}" "$ENV_FILE"; chmod 600 "$ENV_FILE"
        ok "${backup_dir}/${ENV_FILE} → ${ENV_FILE}"
        restored=$((restored + 1))
    else
        warn "Backup has no ${ENV_FILE}; keeping current file"
    fi
    if [ -f "${backup_dir}/compose-upgrade-base.yml" ]; then
        mkdir -p "$ADMIN_DATA_DIR"
        cp "${backup_dir}/compose-upgrade-base.yml" "./${ADMIN_DATA_DIR}/upgrade-base.yml"
        ok "compose-upgrade-base.yml → ./${ADMIN_DATA_DIR}/upgrade-base.yml"
        restored=$((restored + 1))
    fi
    [ "$restored" -gt 0 ] || fail "Backup $backup_dir holds nothing restorable"
    verify_bind_sources 1

    header "5. Recreating Services From Backup"
    dc up -d --force-recreate || fail "Container startup failed; pre-rollback state is preserved in $snap"
    wait_healthy

    # Best-effort OpenChamber settings restore (read at container startup, so
    # the service restarts to pick the restored file up).
    local dev_ref
    dev_ref=$(dc ps -q ai-dev 2>/dev/null | head -1 || true)
    if [ -f "${backup_dir}/openchamber-settings.json" ] && [ -n "$dev_ref" ]; then
        if docker cp "${backup_dir}/openchamber-settings.json" "${dev_ref}:/home/devuser/.config/openchamber/settings.json" 2>/dev/null; then
            ok "OpenChamber settings restored; restarting ai-dev to apply"
            dc restart ai-dev 2>/dev/null || warn "ai-dev restart failed; restart it manually to apply restored settings"
        else
            warn "Could not restore OpenChamber settings into the container"
        fi
    fi

    retention "$snap"

    header "Rollback complete"
    echo -e "  Restored from: ${BOLD}${backup_dir}${NC}"
    echo -e "  Pre-rollback snapshot (previous state preserved): ${BOLD}${snap}${NC}"
}

retention() {
    local backup_dir="$1" retention
    retention=$(grep -E "^BACKUP_RETENTION=" "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2 || true)
    retention="${retention:-5}"
    mapfile -t backups < <(find . -maxdepth 1 -type d -name "${BACKUP_PREFIX}*" 2>/dev/null | sort)
    local count=${#backups[@]}
    if [ "$count" -gt "$retention" ]; then
        local remove=$((count - retention)) i
        for ((i = 0; i < remove; i++)); do
            rm -rf "${backups[$i]}"
            info "Removed old backup ${backups[$i]}"
        done
    fi
}

self_update() {
    [ -n "${UPGRADE_SELF_UPDATED:-}" ] && return 0
    [ -f "$0" ] || return 0
    local tmp_file
    tmp_file=$(mktemp)
    if download "$REPO_URL/$SELF_NAME" "$tmp_file" 2>/dev/null && [ -s "$tmp_file" ]; then
        if ! cmp -s "$tmp_file" "$0"; then
            cp "$tmp_file" "$0"; chmod +x "$0"
            export UPGRADE_SELF_UPDATED=1
            ok "Self-updated $SELF_NAME; re-executing"
            exec "$0" "$@"
        fi
    fi
    rm -f "$tmp_file"
}

main() {
    case "${1:-}" in
        -h|--help)
            echo "Usage: $SELF_NAME [--rollback [backup-dir]]"
            echo
            echo "  (no args)            backup, update $COMPOSE_FILE, merge $ENV_FILE, recreate"
            echo "  --rollback [dir]     restore compose/env/upgrade-base (+settings) from"
            echo "                       backup dir (default: latest ${BACKUP_PREFIX}*), recreate."
            echo "                       Snapshots current state first; never destroys evidence."
            return 0
            ;;
        --rollback)
            echo -e "${BOLD}AI-EngKit — V2 line rollback${NC}"
            require_host
            self_update "$@"
            check_system
            check_docker
            guard_line 0
            rollback "${2:-}"
            return 0
            ;;
    esac
    echo -e "${BOLD}AI-EngKit — V2 line upgrade${NC}"
    require_host
    self_update "$@"
    check_system
    check_docker
    guard_line
    local backup_dir
    backup_dir=$(backup_files | tail -1)
    update_compose
    merge_env
    apply
    retention "$backup_dir"

    header "Upgrade complete"
    echo -e "  Backup directory: ${BOLD}${backup_dir}${NC}"
    echo
    echo -e "  ${BOLD}Rollback:${NC} $0 --rollback ${backup_dir}  (or manually:)"
    echo "     cp ${backup_dir}/${COMPOSE_FILE} ${COMPOSE_FILE}"
    echo "     cp ${backup_dir}/${ENV_FILE} ${ENV_FILE}"
    echo "     docker compose --env-file ${ENV_FILE} -f ${COMPOSE_FILE} up -d --force-recreate"
    echo
    info "The V2 line shares no state with V1; a V1↔V2 switch needs fresh volumes."
}

main "$@"
