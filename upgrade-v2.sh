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
# opencode.db lives on the opencode-data-v2 volume at this in-container path.
OPENCODE_DB_PATH="/home/devuser/.local/share/opencode/opencode.db"
SELF_NAME="upgrade-v2.sh"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# --- Domain overlay state (set by detect_overlay_configuration) ---
# Mirrors the Admin resolver (src/admin/lib/compose-overlay.ts) and V1's
# upgrade.sh: exactly one overlay, extending ONLY the ai-dev service with
# environment/networks/volumes/labels/healthcheck. No image/ports/socket
# changes, no bind mounts, no extra services.
OVERLAY_ACTIVE=0
OVERLAY_REF=""
OVERLAY_HOST=""
OVERLAY_STAGING_BASE=""
OVERLAY_VALIDATION_ERROR=""
# Empty for base-only installs so dc() stays explicit; set to
# `--env-file <env> --project-directory <install> -f <staged base> -f <overlay>`
# for overlay runs.
COMPOSE_ARGS=()

# Single-overlay allowlist policy, mirrored from the Admin resolver. Named
# volumes are allowed; every bind mount is rejected, with the Docker socket
# keeping its own explicit message. Emits "ok" on success or a sanitized reason
# (never overlay values) on rejection.
OVERLAY_ALLOWLIST_JQ='
  if (type != "object") then "overlay config is not an object"
  else
    (["name","services","networks","volumes"]) as $top
    | (keys_unsorted - $top) as $bad
    | if ($bad | length) > 0 then "unsupported top-level key: \($bad[0])"
      elif ([.networks, .volumes] | map(select(. != null and (type != "object"))) | length) > 0 then "overlay network/volume declarations must be mappings"
      elif ((.services | type) != "object") then "overlay must declare a services mapping"
      else
        (.services | keys_unsorted) as $names
        | ($names - ["ai-dev"]) as $foreign
        | if ($foreign | length) > 0 then "overlay must not define service: \($foreign[0])"
          elif (($names | index("ai-dev")) == null) then "overlay must define the ai-dev service"
          elif ((.services["ai-dev"] | type) != "object") then "overlay ai-dev service must be a mapping"
          else
            ([.services["ai-dev"] | to_entries[] | . as $e
              | if (["environment","networks","volumes","labels","healthcheck"] | index($e.key)) then empty
                elif (($e.key == "command" or $e.key == "entrypoint") and ($e.value == null)) then empty
                else "unsupported ai-dev field: \($e.key)"
                end] | .[0] // "") as $svc
            | if $svc != "" then $svc
              elif ([.services["ai-dev"].volumes[]? | select((type == "object") and (.type == "bind") and ((.source | type) == "string") and (.source | endswith("/docker.sock")))] | length) > 0
                then "overlay must not mount the Docker socket"
              elif ([.services["ai-dev"].volumes[]? | select((type == "object") and (.type == "bind"))] | length) > 0
                then "overlay must not bind-mount host paths"
              else "ok"
              end
          end
      end
  end
'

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
# line uses. In overlay mode COMPOSE_ARGS carries the staged base + overlay
# instead of the static files below.
dc() {
    if [ "${#COMPOSE_ARGS[@]}" -gt 0 ]; then
        docker compose "${COMPOSE_ARGS[@]}" "$@"
    else
        docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" "$@"
    fi
}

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

# --- Domain overlay: detect, resolve, validate, stage, switch ---
# Mirrors V1's upgrade.sh host flow and the Admin resolver
# (src/admin/lib/compose-overlay.ts). Detects AI_ENGKIT_COMPOSE_OVERLAY in
# $ENV_FILE; refuse-before-change on every failure (bad ref, missing jq,
# unparseable overlay, allowlist violation, unrenderable merge, missing
# Admin mounts in the target base).

detect_overlay_configuration() {
    OVERLAY_ACTIVE=0
    OVERLAY_REF=""
    [ -f "$ENV_FILE" ] || return 0
    local line value
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in
            AI_ENGKIT_COMPOSE_OVERLAY=*) value="${line#AI_ENGKIT_COMPOSE_OVERLAY=}" ;;
            "export "*AI_ENGKIT_COMPOSE_OVERLAY=*)
                value="${line#export }"
                value="${value#AI_ENGKIT_COMPOSE_OVERLAY=}"
                ;;
            *) continue ;;
        esac
        case "$value" in
            \"*\") value="${value#\"}"; value="${value%\"}" ;;
            \'*\') value="${value#\'}"; value="${value%\'}" ;;
        esac
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        if [ -n "$value" ]; then
            OVERLAY_ACTIVE=1
            OVERLAY_REF="$value"
        fi
    done < "$ENV_FILE"
}

require_jq_for_overlay() {
    [ "$OVERLAY_ACTIVE" = "1" ] || return 0
    if ! command -v jq >/dev/null 2>&1; then
        fail "jq is required to validate the domain Compose overlay declared by AI_ENGKIT_COMPOSE_OVERLAY.
   Install jq on the host (for example: apt-get install jq) and re-run upgrade-v2.sh.
   No files were changed."
    fi
}

canonicalize_path() {
    local path="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath "$path" 2>/dev/null && return 0
    fi
    if readlink -f "$path" >/dev/null 2>&1; then
        readlink -f "$path" && return 0
    fi
    local dir base dir_real
    dir="$(dirname "$path")"
    base="$(basename "$path")"
    dir_real="$(cd "$dir" 2>/dev/null && pwd -P)" || return 1
    printf '%s/%s\n' "$dir_real" "$base"
}

overlay_resolve_host_path() {
    local ref="$OVERLAY_REF" candidate
    case "$ref" in
        /opt/ai-engkit/extensions/*) candidate="./extensions/${ref#/opt/ai-engkit/extensions/}" ;;
        /*) fail "AI_ENGKIT_COMPOSE_OVERLAY must resolve beneath ./extensions (got ${ref})" ;;
        *) candidate="./extensions/${ref}" ;;
    esac

    [ -d "./extensions" ] || fail "./extensions is missing; create it and place the overlay before upgrading"

    local canonical extensions_real
    canonical="$(canonicalize_path "$candidate")" \
        || fail "AI_ENGKIT_COMPOSE_OVERLAY could not be resolved (got ${ref})"
    extensions_real="$(canonicalize_path "./extensions")" \
        || fail "./extensions could not be resolved"

    case "$canonical" in
        "${extensions_real}"/*) : ;;
        *) fail "AI_ENGKIT_COMPOSE_OVERLAY must resolve beneath ./extensions (got ${ref})" ;;
    esac

    [ -f "$canonical" ] || fail "AI_ENGKIT_COMPOSE_OVERLAY is not a regular file: ${ref}"
    [ -r "$canonical" ] || fail "AI_ENGKIT_COMPOSE_OVERLAY is not readable: ${ref}"
    OVERLAY_HOST="$canonical"
}

overlay_assert_allowlist() {
    local json="$1" result
    result="$(printf '%s' "$json" | jq -r "$OVERLAY_ALLOWLIST_JQ" 2>/dev/null)" || result=""
    if [ "$result" != "ok" ]; then
        OVERLAY_VALIDATION_ERROR="${result:-overlay config could not be parsed}"
        return 1
    fi
    return 0
}

overlay_staging_fail() {
    [ -n "$OVERLAY_STAGING_BASE" ] && rm -f "$OVERLAY_STAGING_BASE"
    fail "$1"
}

overlay_download_staging() {
    header "4. Staging Overlay-Aware Upgrade"

    mkdir -p "./$ADMIN_DATA_DIR"
    OVERLAY_STAGING_BASE="./${ADMIN_DATA_DIR}/upgrade-base.yml.staging"
    echo "  Downloading upstream base to ${OVERLAY_STAGING_BASE}..."
    if ! download "$REPO_URL/$COMPOSE_FILE" "$OVERLAY_STAGING_BASE" || [ ! -s "$OVERLAY_STAGING_BASE" ]; then
        overlay_staging_fail "Failed to download $COMPOSE_FILE, please check network connection"
    fi

    local project_dir
    project_dir="$(pwd)"

    echo "  Validating overlay-only configuration..."
    local overlay_json
    if ! overlay_json="$(docker compose --project-directory "$project_dir" -f "$OVERLAY_HOST" config --no-consistency --format json 2>/dev/null)"; then
        overlay_staging_fail "Overlay validation failed: docker compose could not render ${OVERLAY_REF}"
    fi
    if ! overlay_assert_allowlist "$overlay_json"; then
        overlay_staging_fail "Overlay validation failed: ${OVERLAY_VALIDATION_ERROR}"
    fi

    echo "  Validating effective base+overlay configuration..."
    local merged_json
    if ! merged_json="$(docker compose --project-directory "$project_dir" -f "$OVERLAY_STAGING_BASE" -f "$OVERLAY_HOST" config --format json 2>/dev/null)"; then
        overlay_staging_fail "Effective base+overlay validation failed: docker compose could not render the merged configuration"
    fi
    printf '%s' "$merged_json" | jq -e '.services["ai-dev"] != null' >/dev/null 2>&1 \
        || overlay_staging_fail "Effective base+overlay configuration has no ai-dev service"

    # The new base must carry the Admin mounts that make the overlay visible to
    # a future Admin-managed upgrade; otherwise this bootstrap would not stick.
    printf '%s' "$merged_json" | jq -e '[.services["ai-admin"].volumes[]?.target] | index("/opt/ai-engkit/extensions") != null' >/dev/null 2>&1 \
        || overlay_staging_fail "Target base is missing the ai-admin ./extensions mount required for overlay-aware upgrades"
    printf '%s' "$merged_json" | jq -e '[.services["ai-admin"].volumes[]?.target] | index("/opt/ai-engkit/compose-upgrade-base.yml") != null' >/dev/null 2>&1 \
        || overlay_staging_fail "Target base is missing the ai-admin ./admin-data-v2/upgrade-base.yml mount required for overlay-aware upgrades"

    ok "Overlay ${OVERLAY_REF} validated and target base mounts verified"
}

overlay_switch_base() {
    mv "$OVERLAY_STAGING_BASE" "./${ADMIN_DATA_DIR}/upgrade-base.yml"
    chmod 600 "./${ADMIN_DATA_DIR}/upgrade-base.yml"
    chown 1000:1000 "./${ADMIN_DATA_DIR}/upgrade-base.yml" 2>/dev/null || true
    COMPOSE_ARGS=(--env-file "$ENV_FILE" --project-directory "$(pwd)" -f "./${ADMIN_DATA_DIR}/upgrade-base.yml" -f "$OVERLAY_HOST")
    ok "Effective base switched to ./${ADMIN_DATA_DIR}/upgrade-base.yml + ${OVERLAY_REF}"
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
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        if [ -n "$OVERLAY_HOST" ] && [ -f "$OVERLAY_HOST" ]; then
            local overlay_dir="${backup_dir}/overlay" overlay_name
            overlay_name="$(basename "$OVERLAY_HOST")"
            mkdir -p "$overlay_dir"
            chmod 700 "$overlay_dir"
            cp "$OVERLAY_HOST" "${overlay_dir}/${overlay_name}"
            chmod 600 "${overlay_dir}/${overlay_name}"
            printf '%s\n%s\n' "$OVERLAY_REF" "$OVERLAY_HOST" > "${backup_dir}/overlay-reference.txt"
            chmod 600 "${backup_dir}/overlay-reference.txt"
            ok "overlay ${OVERLAY_REF} → ${backup_dir}/overlay/"
        fi
    fi
    local dev_ref
    dev_ref=$(dc ps -q ai-dev 2>/dev/null | head -1 || true)
    if [ -n "$dev_ref" ] && docker cp "${dev_ref}:/home/devuser/.config/openchamber/settings.json" "${backup_dir}/openchamber-settings.json" 2>/dev/null; then
        ok "OpenChamber settings backed up"
    fi
    # Snapshot opencode.db with an online backup (WAL-safe): a raw cp of the
    # live main file while opencode writes would be inconsistent, and a V2
    # binary may migrate the schema in place — without this snapshot a
    # rollback could boot an old binary on a migrated database.
    local db_tmp="opencode.db.backup.${TIMESTAMP}"
    if [ -n "$dev_ref" ] \
        && docker exec "$dev_ref" test -f "$OPENCODE_DB_PATH" >/dev/null 2>&1 \
        && docker exec "$dev_ref" sqlite3 "$OPENCODE_DB_PATH" ".backup '/tmp/${db_tmp}'" >/dev/null 2>&1 \
        && docker cp "${dev_ref}:/tmp/${db_tmp}" "${backup_dir}/opencode.db" >/dev/null 2>&1; then
        chmod 600 "${backup_dir}/opencode.db"
        ok "opencode.db backed up (online snapshot)"
    else
        info "opencode.db snapshot skipped (ai-dev not running or sqlite3 unavailable)"
    fi
    docker exec "$dev_ref" rm -f "/tmp/${db_tmp}" >/dev/null 2>&1 || true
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
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        echo "  docker compose (base + ${OVERLAY_REF}) pull"
    else
        echo "  docker compose --env-file $ENV_FILE -f $COMPOSE_FILE pull"
    fi
    dc pull || fail "docker compose pull failed"
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        # Service-scoped recreate: the overlay may only extend ai-dev, so only
        # ai-admin + ai-dev are recreated (never start extra services).
        echo "  docker compose (base + ${OVERLAY_REF}) up -d --force-recreate ai-admin ai-dev"
        dc up -d --force-recreate ai-admin ai-dev || fail "Container startup failed; check 'docker compose ps'"
    else
        echo "  docker compose ... up -d --force-recreate"
        dc up -d --force-recreate || fail "Container startup failed; check 'docker compose ps'"
    fi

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

    # Snapshot current state before touching anything (best-effort overlay
    # awareness: a broken overlay ref must not block the rollback itself).
    detect_overlay_configuration
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        # Probe in a subshell: overlay_resolve_host_path exits the script on
        # failure, which must not block the rollback itself.
        if (overlay_resolve_host_path) 2>/dev/null; then
            overlay_resolve_host_path 2>/dev/null
        else
            info "Current overlay ref did not resolve; snapshotting base files only"
            OVERLAY_ACTIVE=0
            OVERLAY_REF=""
        fi
    fi
    local snap
    snap=$(backup_files | tail -1)
    info "Pre-rollback snapshot: $snap"
    # The backup being restored determines the overlay state from here on.
    OVERLAY_ACTIVE=0
    OVERLAY_REF=""
    OVERLAY_HOST=""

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
    # Overlay installs: restore the overlay file to its recorded host path so
    # the effective base+overlay configuration comes back as a whole.
    if [ -f "${backup_dir}/overlay-reference.txt" ]; then
        local ref_path host_path overlay_name
        ref_path="$(sed -n '1p' "${backup_dir}/overlay-reference.txt")"
        host_path="$(sed -n '2p' "${backup_dir}/overlay-reference.txt")"
        overlay_name="$(basename "$host_path")"
        if [ -f "${backup_dir}/overlay/${overlay_name}" ] && [ -n "$host_path" ]; then
            mkdir -p "$(dirname "$host_path")"
            cp "${backup_dir}/overlay/${overlay_name}" "$host_path"
            chmod 600 "$host_path"
            ok "overlay ${ref_path} → ${host_path}"
            restored=$((restored + 1))
            OVERLAY_ACTIVE=1
            OVERLAY_REF="$ref_path"
            OVERLAY_HOST="$host_path"
        else
            warn "Backup references overlay ${ref_path} but the file is missing; restoring base only"
        fi
    fi
    [ "$restored" -gt 0 ] || fail "Backup $backup_dir holds nothing restorable"
    verify_bind_sources 1

    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        COMPOSE_ARGS=(--env-file "$ENV_FILE" --project-directory "$(pwd)" -f "./${ADMIN_DATA_DIR}/upgrade-base.yml" -f "$OVERLAY_HOST")
        info "Recreating with base + overlay ${OVERLAY_REF}"
    fi

    # Restore the database snapshot: the new image may have migrated the
    # schema in place, and the restored (old) binary must boot the schema it
    # understands. ai-dev is stopped so there is no writer; the helper
    # container shares ai-dev's volumes, so no host bind mounts are needed.
    # The file is swapped atomically (cp + mv) and stale WAL/SHM sidecars
    # are removed so they can never shadow the restored main file.
    if [ -f "${backup_dir}/opencode.db" ]; then
        local rb_ref rb_vol rb_img
        rb_ref=$(dc ps -q ai-dev 2>/dev/null | head -1 || true)
        if [ -z "$rb_ref" ]; then
            warn "ai-dev container not found; skipping opencode.db restore (volume data left untouched)"
        else
            dc stop ai-dev >/dev/null 2>&1 || true
            rb_img=$(docker inspect -f '{{.Config.Image}}' "$rb_ref" 2>/dev/null || true)
            rb_vol=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/home/devuser/.local/share/opencode"}}{{.Name}}{{end}}{{end}}' "$rb_ref" 2>/dev/null || true)
            if [ -z "$rb_img" ] || [ -z "$rb_vol" ]; then
                warn "opencode.db volume or image not resolvable; skipping db restore (volume data left untouched)"
            elif docker run --rm --volumes-from "$rb_ref" -v "$(pwd)/${backup_dir}:/backup:ro" "$rb_img" \
                sh -c 'cp /backup/opencode.db /home/devuser/.local/share/opencode/opencode.db.new && mv /home/devuser/.local/share/opencode/opencode.db.new /home/devuser/.local/share/opencode/opencode.db && rm -f /home/devuser/.local/share/opencode/opencode.db-wal /home/devuser/.local/share/opencode/opencode.db-shm' >/dev/null 2>&1; then
                ok "opencode.db restored from backup (stale WAL/SHM cleared)"
            else
                fail "opencode.db restore failed; pre-rollback state is preserved in $snap"
            fi
        fi
    else
        info "No opencode.db in backup; volume database left untouched"
    fi

    header "5. Recreating Services From Backup"
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        dc up -d --force-recreate ai-admin ai-dev || fail "Container startup failed; pre-rollback state is preserved in $snap"
    else
        dc up -d --force-recreate || fail "Container startup failed; pre-rollback state is preserved in $snap"
    fi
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
            echo "                       (overlay run when AI_ENGKIT_COMPOSE_OVERLAY is set:"
            echo "                       validate -> stage -> switch base -> recreate base+overlay)"
            echo "  --rollback [dir]     restore compose/env/upgrade-base (+overlay, +settings) from"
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
    detect_overlay_configuration
    require_jq_for_overlay
    self_update "$@"
    check_system
    check_docker
    guard_line
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        info "Domain overlay configured: ${OVERLAY_REF}"
        overlay_resolve_host_path
    fi
    local backup_dir
    backup_dir=$(backup_files | tail -1)
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        overlay_download_staging
        merge_env
        overlay_switch_base
        apply
    else
        update_compose
        merge_env
        apply
    fi
    retention "$backup_dir"

    header "Upgrade complete"
    echo -e "  Backup directory: ${BOLD}${backup_dir}${NC}"
    echo
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        echo -e "  ${BOLD}Rollback:${NC} $0 --rollback ${backup_dir}  (or manually:)"
        echo "     cp ${backup_dir}/compose-upgrade-base.yml ./${ADMIN_DATA_DIR}/upgrade-base.yml"
        echo "     cp ${backup_dir}/${ENV_FILE} ${ENV_FILE}"
        echo "     cp -r ${backup_dir}/overlay/* ./extensions/"
        echo "     docker compose --env-file ${ENV_FILE} --project-directory \"\$(pwd)\" -f ./${ADMIN_DATA_DIR}/upgrade-base.yml -f <overlay> up -d"
        echo "     (opencode.db is restored automatically by --rollback; manual restore needs ai-dev stopped + WAL/SHM cleanup)"
    else
        echo -e "  ${BOLD}Rollback:${NC} $0 --rollback ${backup_dir}  (or manually:)"
        echo "     cp ${backup_dir}/${COMPOSE_FILE} ${COMPOSE_FILE}"
        echo "     cp ${backup_dir}/${ENV_FILE} ${ENV_FILE}"
        echo "     docker compose --env-file ${ENV_FILE} -f ${COMPOSE_FILE} up -d --force-recreate"
        echo "     (opencode.db is restored automatically by --rollback; manual restore needs ai-dev stopped + WAL/SHM cleanup)"
    fi
    echo
    info "The V2 line shares no state with V1; a V1↔V2 switch needs fresh volumes."
}

main "$@"
