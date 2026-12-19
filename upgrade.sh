#!/usr/bin/env bash
set -euo pipefail

REPO_URL="https://raw.githubusercontent.com/tryweb/ai-engkit/main"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# V1->V2 switch target (--to-v2 only): the V2 line lives in its own
# repository/image since the split (tryweb/ai-engkit-v2, :latest channel);
# V1's own assets above stay on tryweb/ai-engkit (main). Operators may
# override with a formal v2.x.y tag on the new image; legacy
# ghcr.io/tryweb/ai-engkit:<pin> refs are rewritten by
# v2_normalize_image_ref() before any use.
V2_IMAGE_REF="${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}"

# ──────────────────────────────────────────────────────────
# Color helpers (disabled if not terminal)
# ──────────────────────────────────────────────────────────
if [ -t 1 ]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    CYAN='\033[0;36m'
    BOLD='\033[1m'
    NC='\033[0m'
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

# ──────────────────────────────────────────────────────────
# Portable download helper (curl preferred, wget fallback)
# NOTE: wget -O is the output file, -o is the log file
# ──────────────────────────────────────────────────────────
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

# Resolve a WORKSPACE_PATH value read from .env without invoking a shell.
# Only plain paths and a leading "~/" are expanded, so command substitution and
# other shell syntax in .env are treated as literal text, never executed.
expand_workspace_path() {
    local path="$1"
    case "$path" in
        "~")   printf '%s' "$HOME" ;;
        "~/"*) printf '%s/%s' "$HOME" "${path:2}" ;;
        *)     printf '%s' "$path" ;;
    esac
}

# ──────────────────────────────────────────────────────────
# Domain overlay state (set by detect_overlay_configuration)
# ──────────────────────────────────────────────────────────
OVERLAY_ACTIVE=0
OVERLAY_REF=""
OVERLAY_HOST=""
OVERLAY_STAGING_BASE=""
OVERLAY_VALIDATION_ERROR=""
# Empty for base-only installs so `dc` stays `docker compose`; set to
# `--project-directory <install> -f <staged base> -f <overlay>` for overlay runs.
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

# Run `docker compose` with the effective (base-only or base+overlay) arguments.
dc() {
    if [ "${#COMPOSE_ARGS[@]}" -gt 0 ]; then
        docker compose "${COMPOSE_ARGS[@]}" "$@"
    else
        docker compose "$@"
    fi
}

# Snapshot opencode.db to a host destination path (WAL-safe).
# Prefers the live ai-dev exec path; falls back to a helper container
# (the V2 image ships sqlite3) that first copies the DB files read-only
# into a scratch volume, so the V1 volume is never mounted writable and
# the snapshot works even when ai-dev lacks sqlite3 or is stopped.
# Prints nothing; returns 0 on success with $1 written (mode 600).
db_snapshot_to() {
    local dest="$1" dev_ref db_tmp vol scratch
    dev_ref=$(docker compose ps -q ai-dev 2>/dev/null | head -1 || true)
    dev_ref="${dev_ref:-ai-engkit}"
    db_tmp="opencode.db.snap.$(date +%Y%m%d_%H%M%S)"
    if [ -n "$dev_ref" ] \
        && docker exec "$dev_ref" test -f /home/devuser/.local/share/opencode/opencode.db >/dev/null 2>&1 \
        && docker exec "$dev_ref" sqlite3 /home/devuser/.local/share/opencode/opencode.db ".backup '/tmp/${db_tmp}'" >/dev/null 2>&1 \
        && docker cp "${dev_ref}:/tmp/${db_tmp}" "$dest" >/dev/null 2>&1; then
        docker exec "$dev_ref" rm -f "/tmp/${db_tmp}" >/dev/null 2>&1 || true
        chmod 600 "$dest"
        return 0
    fi
    docker exec "$dev_ref" rm -f "/tmp/${db_tmp}" >/dev/null 2>&1 || true
    vol="${V1_VOL_PREFIX:-ai-engkit}_opencode-data"
    scratch="dbsnap-$(date +%Y%m%d%H%M%S)"
    docker volume inspect "$vol" >/dev/null 2>&1 || return 1
    docker volume create "$scratch" >/dev/null 2>&1 || return 1
    if docker run --rm -v "${vol}:/s:ro" -v "${scratch}:/d" alpine sh -c "cp /s/opencode.db /d/opencode.db && cp /s/opencode.db-wal /d/opencode.db-wal 2>/dev/null; cp /s/opencode.db-shm /d/opencode.db-shm 2>/dev/null; true" >/dev/null 2>&1 \
        && docker run --rm --user "$(id -u):$(id -g)" --entrypoint sqlite3 -v "${scratch}:/d" -v "$(cd "$(dirname "$dest")" && pwd):/o" "${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}" /d/opencode.db ".backup '/o/${db_tmp}'" >/dev/null 2>&1 \
        && [ -s "$(dirname "$dest")/${db_tmp}" ] \
        && cp "$(dirname "$dest")/${db_tmp}" "$dest" && rm -f "$(dirname "$dest")/${db_tmp}"; then
        chmod 600 "$dest"
        docker volume rm "$scratch" >/dev/null 2>&1 || true
        return 0
    fi
    rm -f "$(dirname "$dest")/${db_tmp}" 2>/dev/null || true
    docker volume rm "$scratch" >/dev/null 2>&1 || true
    return 1
}

# ──────────────────────────────────────────────────────────
# System requirement checks (shared with install.sh)
# ──────────────────────────────────────────────────────────
check_system() {
    header "1. Checking System Hardware Specifications"

    if [ "${SKIP_SYSTEM_CHECK:-0}" = "1" ]; then
        warn "SKIP_SYSTEM_CHECK=1 set, skipping hardware checks"
        return 0
    fi

    local RAM_KB cg_limit warnings=0
    CPU_CORES=$(nproc 2>/dev/null || echo 0)

    # Containers report host memory via /proc/meminfo — prefer cgroup limit when set
    RAM_KB=""
    if [ -r /sys/fs/cgroup/memory.max ]; then
        cg_limit=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
        if [ -n "$cg_limit" ] && [ "$cg_limit" != "max" ] && \
           [[ "$cg_limit" =~ ^[0-9]+$ ]] && [ "$cg_limit" -lt $((1 << 40)) ]; then
            RAM_KB=$((cg_limit / 1024))   # cgroup v2 limit is in bytes
        fi
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        cg_limit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)
        if [ -n "$cg_limit" ] && [[ "$cg_limit" =~ ^[0-9]+$ ]] && [ "$cg_limit" -lt $((1 << 40)) ]; then
            RAM_KB=$((cg_limit / 1024))   # cgroup v1 limit is in bytes
        fi
    fi
    if [ -z "$RAM_KB" ] || [ "$RAM_KB" -le 0 ] 2>/dev/null; then
        RAM_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || true)
    fi
    if [ -z "$RAM_KB" ] || [ "$RAM_KB" -le 0 ] 2>/dev/null; then
        RAM_KB=$(free -k 2>/dev/null | awk '/^Mem:/ {print $2}' || true)
    fi
    RAM_KB="${RAM_KB:-0}"

    DISK_KB=$(df -Pk / 2>/dev/null | tail -1 | awk '{print $4}')
    DISK_GB=$((DISK_KB / 1024 / 1024))

    # One decimal place so e.g. 3.9 GB is not truncated into a failing 3 GB
    RAM_GB=$(awk -v kb="$RAM_KB" 'BEGIN{printf "%.1f", kb/1048576}')
    RAM_GB_INT=$((RAM_KB / 1024 / 1024))

    echo "  CPU cores: $CPU_CORES  |  RAM: ${RAM_GB} GB  |  Disk: ${DISK_GB} GB"

    if [ "$CPU_CORES" -lt 2 ]; then
        fail "Insufficient CPU cores (requires at least 2 cores)"
    fi
    # Warn and continue below the recommended 4 GB; hard-fail only far below it
    if [ "$RAM_GB_INT" -lt 2 ]; then
        fail "Insufficient RAM (requires at least 2 GB; 4 GB recommended)"
    elif [ "$RAM_GB_INT" -lt 4 ]; then
        warn "RAM below recommended 4 GB — continuing, but performance may be limited"
        warnings=1
    fi
    if [ "$DISK_GB" -lt 5 ]; then
        fail "Insufficient disk space (requires at least 5 GB for upgrade)"
    fi

    CPU_FLAGS=$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null || echo "")
    HAS_AVX=false; HAS_AVX2=false
    echo "$CPU_FLAGS" | grep -qw 'avx'  && HAS_AVX=true
    echo "$CPU_FLAGS" | grep -qw 'avx2' && HAS_AVX2=true

    if [ "$HAS_AVX" = "false" ] || [ "$HAS_AVX2" = "false" ]; then
        echo "  ❌ CPU lacks required SIMD instruction sets:"
        [ "$HAS_AVX"  = "false" ] && echo "     - AVX not supported"
        [ "$HAS_AVX2" = "false" ] && echo "     - AVX2 not supported"
        fail "Unsupported CPU, please refer to install.sh for full details"
    fi

    if [ "$warnings" -eq 1 ]; then
        warn "System meets minimum requirements, but some specs are below recommendation"
    else
        ok "System specifications meet requirements"
    fi
}

check_docker() {
    header "2. Checking Docker Environment"

    command -v docker &>/dev/null || fail "Docker not installed"
    ok "Docker: $(docker --version | head -1)"

    if command -v docker compose &>/dev/null; then
        ok "Docker Compose V2 installed"
    else
        fail "Docker Compose V2 not installed"
    fi

    [ -S /var/run/docker.sock ] || fail "Docker socket does not exist"
    docker info &>/dev/null || fail "Cannot connect to Docker daemon"
    ok "Docker daemon running normally"

    command -v curl &>/dev/null || command -v wget &>/dev/null || fail "Missing curl or wget"
    ok "Network tools installed"
}

# ──────────────────────────────────────────────────────────
# Backup existing files
# ──────────────────────────────────────────────────────────
backup_files() {
    header "3. Backing Up Existing Configuration Files"

    local backup_dir="backup_${TIMESTAMP}"
    mkdir -p "$backup_dir"
    chmod 700 "$backup_dir"

    for f in docker-compose.yml .env; do
        if [ -f "$f" ]; then
            cp "$f" "${backup_dir}/${f}"
            chmod 600 "${backup_dir}/${f}"
            ok "${f} → ${backup_dir}/${f}"
        else
            info "${f} does not exist, skipping backup"
        fi
    done

    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        if [ -s "./admin-data/upgrade-base.yml" ]; then
            cp "./admin-data/upgrade-base.yml" "${backup_dir}/compose-upgrade-base.yml"
            chmod 600 "${backup_dir}/compose-upgrade-base.yml"
            ok "admin-data/upgrade-base.yml → ${backup_dir}/compose-upgrade-base.yml"
        fi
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

    # ── Snapshot OpenChamber registration list (pre-upgrade state) ──
    local dev_ref
    dev_ref=$(docker compose ps -q ai-dev 2>/dev/null | head -1 || true)
    dev_ref="${dev_ref:-ai-engkit}"
    if docker cp "${dev_ref}:/home/devuser/.config/openchamber/settings.json" "${backup_dir}/openchamber-settings.json" 2>/dev/null; then
        ok "OpenChamber settings → ${backup_dir}/openchamber-settings.json"
    else
        info "OpenChamber settings not found, skipping snapshot"
    fi

    # ── Snapshot native routing config (V1→V2 upgrade input) ──
    if docker cp "${dev_ref}:/home/devuser/.config/opencode/routing.json" "${backup_dir}/routing.json" 2>/dev/null \
        && chmod 600 "${backup_dir}/routing.json" 2>/dev/null; then
        ok "routing.json → ${backup_dir}/routing.json"
    else
        rm -f "${backup_dir}/routing.json"
        info "routing.json not found (OMO line without native routing), skipping snapshot"
    fi

    # ── Snapshot opencode.db with an online backup (WAL-safe) ──
    # A raw cp of the live main file while opencode writes would be
    # inconsistent; without this snapshot a V2 binary could boot on a
    # migrated database. Best-effort: never fails the upgrade.
    if db_snapshot_to "${backup_dir}/opencode.db"; then
        ok "opencode.db backed up (online snapshot)"
    else
        info "opencode.db snapshot skipped (ai-dev not running or sqlite3 unavailable)"
    fi

    # ── Prune old backups per retention setting ──
    local retention
    retention=$(grep -E "^BACKUP_RETENTION=" .env 2>/dev/null | head -1 | cut -d= -f2 || true)
    retention="${retention:-5}"

    if ! [[ "$retention" =~ ^[0-9]+$ ]] || [ "$retention" -lt 1 ]; then
        retention=5
    fi

    local backups=()
    while IFS= read -r d; do
        [ -n "$d" ] && backups+=("$d")
    done < <(find . -maxdepth 1 -type d -name 'backup_*' 2>/dev/null | sort)

    if [ "${#backups[@]}" -gt "$retention" ]; then
        local to_remove=$(( ${#backups[@]} - retention ))
        info "Keeping the most recent ${retention} backups, will delete ${to_remove} old backups"
        for ((i=0; i<to_remove; i++)); do
            rm -rf "${backups[$i]}"
            ok "Old backup deleted: ${backups[$i]}"
        done
    fi
    echo "$backup_dir"
}

# ──────────────────────────────────────────────────────────
# Update docker-compose.yml from upstream
# ──────────────────────────────────────────────────────────
update_compose() {
    header "4. Updating docker-compose.yml"

    echo "  Downloading latest docker-compose.yml..."
    if download "$REPO_URL/docker-compose.yml" docker-compose.yml.new && [ -s docker-compose.yml.new ]; then
        mv docker-compose.yml.new docker-compose.yml
        ok "docker-compose.yml updated"
    else
        rm -f docker-compose.yml.new
        fail "Failed to download docker-compose.yml, please check network connection"
    fi
}

# ──────────────────────────────────────────────────────────
# Merge new env vars into .env
# ──────────────────────────────────────────────────────────
merge_env() {
    header "5. Merging .env Settings"

    if [ ! -f ".env" ]; then
        warn ".env does not exist, downloading from upstream"
        if ! download "$REPO_URL/.env.example" .env; then
            rm -f .env
            fail "Failed to download .env.example, please check network connection"
        fi
        ok ".env created (using default values)"
        info "Please edit .env to set passwords and other custom values"
        return
    fi

    local tmp_example
    tmp_example=$(mktemp)
    if ! download "$REPO_URL/.env.example" "$tmp_example"; then
        rm -f "$tmp_example"
        warn "Failed to download .env.example, skipping env merge"
        return
    fi

    local added=0
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*#.*$ || -z "${line// /}" ]] && continue

        key="${line%%=*}"
        key="${key## }"; key="${key%% }"

        # NATIVE_AGENTS is a new-install default, not a silent backend migration
        # for existing .env files. Existing OMO installs migrate explicitly.
        if [[ "$key" == "NATIVE_AGENTS" ]] && ! grep -qE "^(export[[:space:]]+)?${key}=" .env 2>/dev/null; then
            info "Leaving NATIVE_AGENTS unset in existing .env; use the Admin migration to switch agent runtimes"
        elif grep -qE "^(export[[:space:]]+)?${key}=" .env 2>/dev/null; then
            :
        else
            echo "$line" >> .env
            added=$((added + 1))
            echo -e "  ${GREEN}➕${NC} ${key} added to .env"
        fi
    done < "$tmp_example"

    rm -f "$tmp_example"

    if [ "$added" -gt 0 ]; then
        ok "Merged ${added} new settings into .env"
    else
        ok ".env already contains all latest settings, no changes needed"
    fi
}

# ──────────────────────────────────────────────────────────
# Pull latest container image
# ──────────────────────────────────────────────────────────
pull_image() {
    header "6. Pulling Latest Docker Image"

    local old_id
    old_id=$(docker images "$IMAGE_REF" -q 2>/dev/null || true)
    if [ -n "$old_id" ]; then
        echo "  Current image ID: ${old_id:0:12}"
    else
        info "No AI-EngKit image found locally"
    fi

    echo "  Pulling ${IMAGE_REF}..."
    if docker compose pull 2>&1; then
        ok "Image updated to latest version"
    else
        ok "Image check completed"
    fi

    local new_id
    new_id=$(docker images "$IMAGE_REF" -q 2>/dev/null || true)
    if [ -n "$new_id" ] && [ "$new_id" != "$old_id" ] && [ -n "$old_id" ]; then
        echo "  New image ID: ${new_id:0:12}"
    fi
}

# ──────────────────────────────────────────────────────────
ensure_provider_state() {
    local state_dir="admin-data"
    local state_file="${state_dir}/provider-keys.json"
    local legacy_dir="provider-state"
    local legacy_file="${legacy_dir}/provider-keys.json"
    mkdir -p "$state_dir"

    # Migrate the legacy provider-state registry (preserve, never delete)
    if [ -d "$legacy_file" ]; then
        mv "$legacy_file" "${legacy_file}.legacy.${TIMESTAMP}"
    fi
    if [ -f "$legacy_file" ] && [ ! -e "$state_file" ]; then
        mv "$legacy_file" "$state_file"
        ok "Migrated provider-keys.json from ${legacy_dir}/ into ${state_dir}/"
    elif [ -e "$legacy_file" ]; then
        mv "$legacy_file" "${legacy_file}.legacy.${TIMESTAMP}"
        warn "Preserved legacy provider-keys.json as ${legacy_file}.legacy.${TIMESTAMP}"
    fi
    if [ -e provider-keys.json ]; then
        if [ -f provider-keys.json ] && [ ! -e "$state_file" ]; then
            mv provider-keys.json "$state_file"
            ok "Migrated legacy provider-keys.json into ${state_dir}/"
        else
            mv provider-keys.json "provider-keys.json.legacy.${TIMESTAMP}"
            warn "Preserved legacy provider-keys.json as provider-keys.json.legacy.${TIMESTAMP}"
        fi
    fi
    if [ ! -f "$state_file" ]; then
        printf '{"providers":{}}\n' > "$state_file"
        ok "Provider registry initialized"
    fi
    chown 1000:1000 "$state_dir" "$state_file" 2>/dev/null || true
    chmod 700 "$state_dir"
    chmod 600 "$state_file"
}

# ──────────────────────────────────────────────────────────
# Prepare host paths for the overlay-aware upgrade contract
# ──────────────────────────────────────────────────────────
prepare_overlay_paths() {
    mkdir -p ./extensions
    chmod 755 ./extensions
    ok "./extensions ready"

    mkdir -p ./admin-data
    if [ ! -f ./admin-data/upgrade-base.yml ]; then
        : > ./admin-data/upgrade-base.yml
    fi
    chmod 600 ./admin-data/upgrade-base.yml
    chown 1000:1000 ./admin-data/upgrade-base.yml 2>/dev/null || true
    ok "./admin-data/upgrade-base.yml ready"
}

# ──────────────────────────────────────────────────────────
# Detect and validate a configured domain Compose overlay
# ──────────────────────────────────────────────────────────
detect_overlay_configuration() {
    OVERLAY_ACTIVE=0
    OVERLAY_REF=""
    [ -f ".env" ] || return 0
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
    done < .env
}

require_jq_for_overlay() {
    [ "$OVERLAY_ACTIVE" = "1" ] || return 0
    if ! command -v jq >/dev/null 2>&1; then
        fail "jq is required to validate the domain Compose overlay declared by AI_ENGKIT_COMPOSE_OVERLAY.
   Install jq on the host (for example: apt-get install jq) and re-run upgrade.sh.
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

    mkdir -p ./admin-data
    OVERLAY_STAGING_BASE="./admin-data/upgrade-base.yml.staging"
    echo "  Downloading upstream base to ${OVERLAY_STAGING_BASE}..."
    if ! download "$REPO_URL/docker-compose.yml" "$OVERLAY_STAGING_BASE" || [ ! -s "$OVERLAY_STAGING_BASE" ]; then
        overlay_staging_fail "Failed to download docker-compose.yml, please check network connection"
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
        || overlay_staging_fail "Target base is missing the ai-admin ./admin-data/upgrade-base.yml mount required for overlay-aware upgrades"

    ok "Overlay ${OVERLAY_REF} validated and target base mounts verified"
}

overlay_switch_base() {
    mv "$OVERLAY_STAGING_BASE" ./admin-data/upgrade-base.yml
    chmod 600 ./admin-data/upgrade-base.yml
    chown 1000:1000 ./admin-data/upgrade-base.yml 2>/dev/null || true
    COMPOSE_ARGS=(--project-directory "$(pwd)" -f ./admin-data/upgrade-base.yml -f "$OVERLAY_HOST")
    ok "Effective base switched to ./admin-data/upgrade-base.yml + ${OVERLAY_REF}"
}

# ──────────────────────────────────────────────────────────
# Prepare host volumes for admin container
# ──────────────────────────────────────────────────────────
# Docker auto-creates a missing file-level bind source as an empty
# directory, which breaks ai-admin (EISDIR). Fail early with a clear
# remediation instead of dying cryptically at the first write.
# Mirrors install-v2.sh verify_bind_sources.
verify_upgrade_bind_sources() {
    local f
    for f in ./admin-data/upgrade-base.yml; do
        if [ -d "$f" ]; then
            fail "$f is a DIRECTORY, not a file (a previous run let Docker auto-create it from a missing bind source). Remove it and re-run: rm -rf '$f'"
        fi
    done
}

prepare_volumes() {
    header "7. Preparing Volume Directories"

    mkdir -p ./backups
    chmod 700 ./backups
    chown 1000:1000 ./backups 2>/dev/null || true
    ok "./backups ready"

    ensure_provider_state
    prepare_overlay_paths

    local ws_path
    ws_path=$(grep -E "^WORKSPACE_PATH=" .env 2>/dev/null | cut -d= -f2- || true)
    if [ -n "$ws_path" ]; then
        ws_path=$(expand_workspace_path "$ws_path")
        if [ ! -d "$ws_path" ]; then
            mkdir -p "$ws_path"
            ok "workspace directory created: ${ws_path}"
        fi
    fi
}

# ──────────────────────────────────────────────────────────
# Recreate containers
# ──────────────────────────────────────────────────────────
recreate_containers() {
    header "8. Recreating Containers"

    if [ -f ".env" ]; then
        local ws_path
        ws_path=$(grep -E "^WORKSPACE_PATH=" .env 2>/dev/null | head -1 | cut -d= -f2- || true)
        if [ -n "$ws_path" ]; then
            ws_path=$(expand_workspace_path "$ws_path")
            if [ ! -d "$ws_path" ]; then
                warn "WORKSPACE_PATH=${ws_path} directory does not exist, will create automatically"
                mkdir -p "$ws_path"
            fi
        fi
    fi

    echo "  Executing docker compose up -d --force-recreate..."
    dc up -d --force-recreate 2>&1 || {
        fail "Container startup failed, please check docker compose ps"
    }

    echo -n "  Waiting for service startup"
    for _ in {1..15}; do
        if dc ps --format json 2>/dev/null | grep -q '"Status":"running"' 2>/dev/null || \
           dc ps 2>/dev/null | grep -q "Up"; then
            break
        fi
        echo -n "."
        sleep 2
    done
    echo

    dc ps
    ok "Containers restarted"
}

# ──────────────────────────────────────────────────────────
# Recreate ai-admin and ai-dev with base + overlay
# ──────────────────────────────────────────────────────────
recreate_containers_overlay() {
    header "8. Recreating Containers (base + overlay)"

    if [ -f ".env" ]; then
        local ws_path
        ws_path=$(grep -E "^WORKSPACE_PATH=" .env 2>/dev/null | head -1 | cut -d= -f2- || true)
        if [ -n "$ws_path" ]; then
            ws_path=$(expand_workspace_path "$ws_path")
            if [ ! -d "$ws_path" ]; then
                warn "WORKSPACE_PATH=${ws_path} directory does not exist, will create automatically"
                mkdir -p "$ws_path"
            fi
        fi
    fi

    echo "  Executing docker compose (base + ${OVERLAY_REF}) up -d --force-recreate ai-admin ai-dev..."
    dc up -d --force-recreate ai-admin ai-dev 2>&1 || {
        fail "Container startup failed, please check docker compose ps"
    }

    echo -n "  Waiting for service startup"
    for _ in {1..15}; do
        if dc ps --format json 2>/dev/null | grep -q '"Status":"running"' 2>/dev/null || \
           dc ps 2>/dev/null | grep -q "Up"; then
            break
        fi
        echo -n "."
        sleep 2
    done
    echo

    dc ps
    ok "Containers restarted with base + overlay"
}

# ──────────────────────────────────────────────────────────
# Reconcile OpenChamber project registrations after recreate
# ──────────────────────────────────────────────────────────
reconcile_openchamber_projects() {
    header "9. Reconciling OpenChamber Project Registrations"

    local dev_ref out added
    dev_ref=$(dc ps -q ai-dev 2>/dev/null | head -1 || true)
    dev_ref="${dev_ref:-ai-engkit}"

    if ! out=$(docker exec "$dev_ref" /opt/ai-engkit/scripts/reconcile-openchamber-projects.sh 2>/dev/null); then
        warn "Reconcile unavailable (script missing in image or container not ready) — use Admin → Projects → Sync for manual recovery"
        return 0
    fi

    added=$(printf '%s' "$out" | sed -n 's/.*"added"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)
    if [ -n "$added" ] && [ "$added" -gt 0 ] 2>/dev/null; then
        ok "Restored ${added} OpenChamber project registration(s)"
    elif [ -n "$added" ]; then
        ok "OpenChamber registration list is consistent, nothing to restore"
    else
        warn "Reconcile returned unexpected output — use Admin → Projects → Sync for manual recovery"
    fi
}

# ──────────────────────────────────────────────────────────
# Clean up dangling images
# ──────────────────────────────────────────────────────────
cleanup_images() {
    header "10. Cleaning Up Old Images"

    local pruned
    pruned=$(docker image prune -f 2>&1 | grep -oE 'Total reclaimed space: .*' | sed 's/^Total reclaimed space: //' || true)
    if [ -n "$pruned" ]; then
        ok "Disk space freed: ${pruned}"
    else
        info "No cleanup needed"
    fi

    # Pinned installs keep every release tag forever — remove all but the active one
    local repo
    local keep
    local old_tags
    local tag
    repo="${IMAGE_REF%%:*}"
    keep="${IMAGE_REF##*:}"
    old_tags=$(docker images "$repo" --format '{{.Tag}}' 2>/dev/null || true)
    while IFS= read -r tag; do
        [ -z "$tag" ] && continue
        if [ "$tag" != "$keep" ]; then
            if docker rmi "${repo}:${tag}" 2>/dev/null; then
                ok "Old image removed: ${repo}:${tag}"
            else
                info "Skipping ${repo}:${tag} (in use by another stack?)"
            fi
        fi
    done <<< "$old_tags"
}

# ──────────────────────────────────────────────────────────
# Show upgrade summary
# ──────────────────────────────────────────────────────────
show_info() {
    local host_ip=""
    if command -v ip &>/dev/null; then
        host_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
    elif command -v hostname &>/dev/null; then
        host_ip=$(hostname -I 2>/dev/null | awk '{print $1}' | grep -v '^fe80\|^::' | head -1)
    fi

    local chamber_port
    chamber_port=$(grep -E "^CHAMBER_PORT=" .env 2>/dev/null | cut -d= -f2 || true)
    chamber_port="${chamber_port:-8000}"

    echo
    echo -e "${BOLD}========================================${NC}"
    echo -e "${BOLD}  Upgrade Complete!${NC}"
    echo -e "${BOLD}========================================${NC}"
    echo
    if [ -n "$host_ip" ] && [[ ! "$host_ip" =~ ^127\. ]]; then
        echo -e "  ${CYAN}🌐${NC} Web UI: http://${host_ip}:${chamber_port}"
    else
        echo -e "  ${CYAN}🌐${NC} Web UI: http://localhost:${chamber_port}"
    fi
    echo
    echo -e "  ${YELLOW}ℹ${NC}  Backup directory: backup_${TIMESTAMP}/"
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        echo "     (contains pre-upgrade compose upgrade base, overlay, and .env)"
        echo
        echo -e "  ${YELLOW}ℹ${NC}  To rollback:"
        echo "     docker compose down"
        echo "     cp backup_${TIMESTAMP}/compose-upgrade-base.yml admin-data/upgrade-base.yml"
        echo "     cp backup_${TIMESTAMP}/.env .env"
        echo "     docker compose --project-directory \"\$(pwd)\" -f admin-data/upgrade-base.yml -f ${OVERLAY_HOST} up -d"
    else
        echo "     (contains pre-upgrade docker-compose.yml and .env)"
        echo
        echo -e "  ${YELLOW}ℹ${NC}  To rollback:"
        echo "     docker compose down"
        echo "     cp backup_${TIMESTAMP}/docker-compose.yml docker-compose.yml"
        echo "     cp backup_${TIMESTAMP}/.env .env"
        echo "     docker compose up -d"
    fi
    echo
    echo -e "${BOLD}========================================${NC}"
}

# ──────────────────────────────────────────────────────────
# Self-update
# ──────────────────────────────────────────────────────────
self_update() {
    [ -n "${UPGRADE_SELF_UPDATED:-}" ] && return 0

    # Only self-update when running from a regular file on disk
    [ ! -f "$0" ] && return 0

    local tmp_file
    tmp_file=$(mktemp)

    if download "$REPO_URL/upgrade.sh" "$tmp_file" 2>/dev/null && [ -s "$tmp_file" ]; then
        if bash -n "$tmp_file" 2>/dev/null; then
            if ! cmp -s "$0" "$tmp_file"; then
                info "New version of upgrade.sh found, updating..."
                chmod +x "$tmp_file"
                mv "$tmp_file" "$0"
                ok "upgrade.sh updated to latest version"
                export UPGRADE_SELF_UPDATED=1
                exec bash "$0" "$@"
            fi
        fi
    fi
    rm -f "$tmp_file"
}

# ──────────────────────────────────────────────────────────
# Resolve version pin (AI_ENGKIT_VERSION in .env)
# ──────────────────────────────────────────────────────────
resolve_pins() {
    # Pinned installs fetch runtime assets (compose, .env.example) and
    # images matching their running version; unset tracks the stable
    # channel (:latest, moved only on explicit promotion).
    local pinned
    pinned="$(grep -E '^AI_ENGKIT_VERSION=' .env 2>/dev/null | tail -n1 | cut -d= -f2 | tr -d '"' || true)"
    if [ -n "$pinned" ]; then
        REPO_URL="https://raw.githubusercontent.com/tryweb/ai-engkit/${pinned}"
        IMAGE_REF="ghcr.io/tryweb/ai-engkit:${pinned}"
        info "Version pin detected: ${pinned}"
    else
        IMAGE_REF="ghcr.io/tryweb/ai-engkit:latest"
    fi
}

# ──────────────────────────────────────────────────────────
# V1→V2 readiness gate: refuse unless the OMO→native one-way migration is
# complete (marker + OMO_ENABLED=0 + plugin-free opencode.json). Mirrors the
# Admin migratability check (src/admin/routes/openchamber.ts isMigrated).
# Never touches V2 state; only inspects the V1 ai-dev container and .env.
# ──────────────────────────────────────────────────────────
check_v2_readiness() {
    check_v2_migrate
    check_v2_target
    ok "V1→V2 readiness passed; eligible for upgrade"
}

# Returns 0 when migration is still needed, 1 when the native line holds.
v2_migrate_needed() {
    local dev_ref omo_enabled marker plugin
    dev_ref=$(docker compose ps -q ai-dev 2>/dev/null | head -1 || true)
    dev_ref="${dev_ref:-ai-engkit}"
    omo_enabled="$(grep -E '^(export[[:space:]]+)?OMO_ENABLED=' .env 2>/dev/null | tail -n1 | cut -d= -f2 | tr -d '"' || true)"
    marker="$(docker exec "$dev_ref" test -e /home/devuser/.config/opencode/.native-agents-marker -o -e /home/devuser/.config/opencode/.native-agents 2>/dev/null && echo yes || echo no)"
    plugin="$(docker exec "$dev_ref" sh -c 'jq -e '\''(.plugin // []) | length == 0'\'' /home/devuser/.config/opencode/opencode.json >/dev/null 2>&1 && echo empty || echo present' 2>/dev/null || echo unknown)"
    if [ "$omo_enabled" = "0" ] && [ "$marker" = "yes" ] && [ "$plugin" = "empty" ]; then
        return 1
    fi
    return 0
}

check_v2_migrate() {
    header "V1→V2 Readiness (OMO→native must be complete)"
    local dev_ref omo_enabled marker plugin
    dev_ref=$(docker compose ps -q ai-dev 2>/dev/null | head -1 || true)
    dev_ref="${dev_ref:-ai-engkit}"
    omo_enabled="$(grep -E '^(export[[:space:]]+)?OMO_ENABLED=' .env 2>/dev/null | tail -n1 | cut -d= -f2 | tr -d '"' || true)"
    marker="$(docker exec "$dev_ref" test -e /home/devuser/.config/opencode/.native-agents-marker -o -e /home/devuser/.config/opencode/.native-agents 2>/dev/null && echo yes || echo no)"
    plugin="$(docker exec "$dev_ref" sh -c 'jq -e '\''(.plugin // []) | length == 0'\'' /home/devuser/.config/opencode/opencode.json >/dev/null 2>&1 && echo empty || echo present' 2>/dev/null || echo unknown)"
    echo "  OMO_ENABLED=${omo_enabled:-<unset>} marker=${marker} plugin=${plugin}"
    if v2_migrate_needed; then
        fail "V1 is still on the OMO line. Complete the one-way OMO→native migration first (Admin → POST /api/openchamber/migrate-to-native with {confirm:true}), or re-run with --auto-migrate."
    fi
    ok "V1 native line confirmed"
}

# One-way OMO→native migration via the local Admin API (used by
# --to-v2 --auto-migrate). Requires ADMIN_PASSWORD in .env. Restarts ai-dev;
# callers must re-verify the migrate gate afterwards.
v2_auto_migrate() {
    header "V1→V2: Auto-migrating OMO to native"
    local admin_port admin_pw jar i line
    admin_port="$(grep -E '^(export[[:space:]]+)?ADMIN_PORT=' .env 2>/dev/null | tail -n1 | cut -d= -f2 | tr -d '"' || true)"
    admin_port="${admin_port:-8080}"
    admin_pw="$(grep -E '^(export[[:space:]]+)?ADMIN_PASSWORD=' .env 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
    [ -n "$admin_pw" ] || fail "ADMIN_PASSWORD is not set in .env; cannot authenticate to Admin for auto-migration."
    jar="$(mktemp)"
    if ! curl -fsS --max-time 10 -c "$jar" -b "$jar" -X POST "http://127.0.0.1:${admin_port}/api/login" -H "Content-Type: application/json" -d "{\"password\":\"${admin_pw}\"}" 2>/dev/null | grep -q '"ok":true'; then
        rm -f "$jar"
        fail "Admin login failed on 127.0.0.1:${admin_port}; check ADMIN_PORT/ADMIN_PASSWORD."
    fi
    line="$(curl -fsS --max-time 10 -b "$jar" "http://127.0.0.1:${admin_port}/api/openchamber/agent-line" 2>/dev/null || true)"
    if printf '%s' "$line" | grep -q '"migrated":true'; then
        rm -f "$jar"
        ok "Already on the native line"
        return 0
    fi
    if ! printf '%s' "$line" | grep -q '"canMigrate":true'; then
        rm -f "$jar"
        fail "Migration is not available (agent-line: ${line:-unreachable}). Complete it in Admin manually."
    fi
    warn "Running one-way OMO→native migration now; ai-dev will restart and sessions will be interrupted."
    if ! curl -fsS --max-time 120 -b "$jar" -X POST "http://127.0.0.1:${admin_port}/api/openchamber/migrate-to-native" -H "Content-Type: application/json" -d '{"confirm":true}' 2>/dev/null | grep -q '"migrated":true'; then
        rm -f "$jar"
        fail "Migration request failed; complete it in Admin manually."
    fi
    rm -f "$jar"
    for i in $(seq 1 24); do
        sleep 10
        if v2_migrate_needed; then
            : # not yet
        else
            ok "Native line confirmed after migration"
            return 0
        fi
    done
    fail "Migration did not converge within 4 minutes; inspect ai-dev and re-run."
}

check_v2_target() {
    header "V1→V2 Target Checks (image, ports, volumes, disk)"
    local dev_ref failures=0
    dev_ref=$(docker compose ps -q ai-dev 2>/dev/null | head -1 || true)
    dev_ref="${dev_ref:-ai-engkit}"

    # 1) V2 image must be pullable before anything is touched.
    local v2_ref="${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}"
    if docker manifest inspect "$v2_ref" >/dev/null 2>&1; then
        ok "V2 image reachable (${v2_ref})"
    else
        warn "V2 image not reachable (${v2_ref}); upgrade would have no target"
        failures=$((failures + 1))
    fi

    # 2) V2 ports must be free (defaults; env overrides honoured).
    local chamber_port="${CHAMBER_V2_PORT:-8002}" admin_port="${ADMIN_V2_PORT:-8082}"
    local port_busy=0 p
    for p in "$chamber_port" "$admin_port"; do
        if (command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | grep -q ":${p} ") \
            || (command -v netstat >/dev/null 2>&1 && netstat -ltn 2>/dev/null | grep -q ":${p} ") \
            || docker ps --format '{{.Ports}}' 2>/dev/null | grep -qE "(^|[^0-9])${p}->"; then
            warn "Port ${p} is already in use; V2 stack would conflict"
            port_busy=1
        fi
    done
    if [ "$port_busy" -eq 0 ]; then
        ok "V2 ports free (${chamber_port}/${admin_port})"
    else
        failures=$((failures + 1))
    fi

    # 3) V2 data volumes must not already exist (a half-created V2 stack
    # would be clobbered or silently reused).
    local v2_vols
    v2_vols=$(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -E '^v2_.*-v2$' || true)
    if [ -z "$v2_vols" ]; then
        ok "No conflicting V2 volumes"
    else
        warn "Conflicting V2 volumes already exist:"; echo "$v2_vols" | sed 's/^/    /'
        failures=$((failures + 1))
    fi

    # 4) A DB snapshot path must exist: sqlite3 in ai-dev, or the helper
    # image (ships sqlite3) for the volume-based fallback.
    if docker exec "$dev_ref" which sqlite3 >/dev/null 2>&1; then
        ok "sqlite3 available in ai-dev (db snapshot will run)"
    elif docker manifest inspect "${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}" >/dev/null 2>&1; then
        ok "sqlite3 missing in ai-dev; helper-image snapshot fallback available"
    else
        warn "sqlite3 missing in ai-dev and helper image unreachable; opencode.db snapshot will be skipped"
    fi

    # 5) Disk space: V1 data copies + V2 image need headroom (5 GB floor).
    local disk_kb
    disk_kb=$(df -Pk / 2>/dev/null | tail -1 | awk '{print $4}')
    if [ -n "$disk_kb" ] && [ "$disk_kb" -ge $((5 * 1024 * 1024)) ]; then
        ok "Disk headroom ok ($((disk_kb / 1024 / 1024)) GB available)"
    else
        warn "Low disk space (${disk_kb:-unknown} KB); need at least 5 GB free"
        failures=$((failures + 1))
    fi

    if [ "$failures" -gt 0 ]; then
        fail "V1→V2 readiness failed with ${failures} blocking issue(s); fix them and re-run with --to-v2."
    fi
}

# ──────────────────────────────────────────────────────────
# V1→V2 switch: copy (never move) V1 state into V2 volumes, then start
# the V2 stack. V1 volumes are only ever read, so a failed switch rolls
# back to `docker compose up -d` on the untouched V1 stack. A configured
# single overlay is validated against the V2 base and carried over.
# ──────────────────────────────────────────────────────────
V2_COMPOSE_FILE="docker-compose.v2.yml"
V2_ENV_FILE=".env.v2"
V2_PROJECT="v2"
# The V2 line ships from its own repository (main branch). Its compose asset
# uses the standard name there; in a migrated dual-layout directory the V2
# pair keeps the .v2 names (the V1 rollback contract), so the downloaded
# base is bind-transformed to the .v2 sources (v2_transform_compose_binds).
V2_LINE_URL="https://raw.githubusercontent.com/tryweb/ai-engkit-v2/main"
V2_UPSTREAM_COMPOSE_FILE="docker-compose.yml"
# Source volume prefix (default: the live V1 `ai-engkit_*` set). Overridable
# for validating the switch against an isolated V1 copy (e.g. v1mig2_*).
V1_VOL_PREFIX="${V1_VOL_PREFIX:-ai-engkit}"

# V1 volume -> V2 volume copies (caches and omo-config intentionally left
# behind: V2 reseeds caches and no longer mounts omo-config).
V2_COPY_VOLUMES="opencode-config lean-ctx-data lean-ctx-state lean-ctx-config openchamber-data git-config ssh-keys gh-config glab-config"

# Rewrite a legacy V2 target onto the new repository before any use:
# ghcr.io/tryweb/ai-engkit:<pin> becomes ghcr.io/tryweb/ai-engkit-v2:<pin>
# (the :v2 channel becomes :latest, the new repository's stable channel).
# The trailing colon in the old-repo pattern deliberately excludes the
# -v2 repository. Idempotent; safe to call more than once.
v2_normalize_image_ref() {
    local tag
    case "${V2_IMAGE_REF}" in
        ghcr.io/tryweb/ai-engkit:*)
            tag="${V2_IMAGE_REF##*:}"
            [ "$tag" = "v2" ] && tag="latest"
            warn "V2 target ${V2_IMAGE_REF} uses the old repository; rewriting to ghcr.io/tryweb/ai-engkit-v2:${tag}"
            V2_IMAGE_REF="ghcr.io/tryweb/ai-engkit-v2:${tag}"
            ;;
        ghcr.io/tryweb/ai-engkit-v2:v2)
            warn "V2 channel :v2 is :latest in the new repository; using latest"
            V2_IMAGE_REF="ghcr.io/tryweb/ai-engkit-v2:latest"
            ;;
    esac
    export V2_IMAGE_REF
}

# Rewrite the bind/env sources of an upstream (standard-name) V2 compose
# base in place ($1) to the .v2 source names used in this dual-layout
# directory. Only host-side sources change; in-container targets
# (/opt/ai-engkit/.env, /opt/ai-engkit/compose.yml) stay as upstream
# defines them. Mirrors transform_compose_binds_for_dual_layout in the
# new repository's upgrade-v2.sh — keep the two in sync.
v2_transform_compose_binds() {
    local target="$1" tmp
    tmp=$(mktemp) || return 1
    if sed \
        -e 's|^\([[:space:]]*- path:[[:space:]]*\)\.env$|\1.env.v2|' \
        -e 's|^\([[:space:]]*- \)\./\.env:/opt/ai-engkit/\.env:|\1./.env.v2:/opt/ai-engkit/.env:|' \
        -e 's|^\([[:space:]]*- \)\./docker-compose\.yml:/opt/ai-engkit/compose\.yml:|\1./docker-compose.v2.yml:/opt/ai-engkit/compose.yml:|' \
        "$target" > "$tmp" && cat "$tmp" > "$target"; then
        rm -f "$tmp"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

v2_prepare_files() {
    header "V1→V2: Preparing V2 Files"
    v2_normalize_image_ref
    local v2_compose_stale=0 v2_compose_old_image=0
    if [ -f "$V2_COMPOSE_FILE" ]; then
        if grep -Eq '^[[:space:]]*image:[[:space:]]*"?ghcr\.io/tryweb/ai-engkit:' "$V2_COMPOSE_FILE"; then
            v2_compose_stale=1; v2_compose_old_image=1
        elif grep -Eq '^[[:space:]]*-[[:space:]]+\./\.env:' "$V2_COMPOSE_FILE"; then
            v2_compose_stale=1
        else
            ok "${V2_COMPOSE_FILE} present"
        fi
    fi
    if [ "$v2_compose_stale" = "1" ]; then
        info "Existing ${V2_COMPOSE_FILE} predates the new V2 repository (old image or standard-name binds); refreshing it from ${V2_LINE_URL}..."
    fi
    if [ ! -f "$V2_COMPOSE_FILE" ] || [ "$v2_compose_stale" = "1" ]; then
        info "Fetching ${V2_UPSTREAM_COMPOSE_FILE} from the new V2 repository..."
        if ! download "${V2_LINE_URL}/${V2_UPSTREAM_COMPOSE_FILE}" "${V2_COMPOSE_FILE}.new" || [ ! -s "${V2_COMPOSE_FILE}.new" ]; then
            rm -f "${V2_COMPOSE_FILE}.new"; fail "Failed to download ${V2_UPSTREAM_COMPOSE_FILE} from the new V2 repository"
        fi
        if ! v2_transform_compose_binds "${V2_COMPOSE_FILE}.new"; then
            rm -f "${V2_COMPOSE_FILE}.new"; fail "Failed to transform ${V2_UPSTREAM_COMPOSE_FILE} binds for the dual layout"
        fi
        mv "${V2_COMPOSE_FILE}.new" "$V2_COMPOSE_FILE"
        ok "${V2_COMPOSE_FILE} fetched"
        # A leftover .env.v2 from a pre-split attempt may pin an old-series
        # tag (e.g. v2.1.1) that the new repository does not publish. When
        # the compose we just replaced used the old image, migrate that pin
        # to latest; a new-repository pin on a binds-only refresh is kept.
        if [ "$v2_compose_old_image" = "1" ] && [ -f "$V2_ENV_FILE" ] \
            && grep -qE '^[[:space:]]*(export[[:space:]]+)?AI_ENGKIT_VERSION=' "$V2_ENV_FILE"; then
            sed -i \
                -e 's|^AI_ENGKIT_VERSION=.*|AI_ENGKIT_VERSION=latest|' \
                -e 's|^export AI_ENGKIT_VERSION=.*|export AI_ENGKIT_VERSION=latest|' \
                "$V2_ENV_FILE"
            warn "Migrated AI_ENGKIT_VERSION in existing ${V2_ENV_FILE} to latest (old-series pins do not exist on the new image)"
        fi
    fi
    if [ ! -f "$V2_ENV_FILE" ]; then
        info "Generating ${V2_ENV_FILE} from .env..."
        {
            echo "# Generated by upgrade.sh --to-v2 on $(date -u +%Y-%m-%dT%H:%M:%SZ)"
            echo "CHAMBER_V2_PORT=${CHAMBER_V2_PORT:-8002}"
            echo "ADMIN_V2_PORT=${ADMIN_V2_PORT:-8082}"
            for key in ADMIN_PASSWORD BACKUP_RETENTION OPENCHAMBER_HOST OPENCHAMBER_UI_PASSWORD OPENCODE_SERVER_PASSWORD WORKSPACE_PATH CENTER_URL CENTER_TOKEN AGENT_ID CENTER_CA_CERT CENTER_CLIENT_CERT CENTER_CLIENT_KEY; do
                val="$(grep -E "^(export[[:space:]]+)?${key}=" .env 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
                [ -n "$val" ] && echo "${key}=${val}"
            done
            # Pin the V2 version only when the target is a formal release
            # tag (v2.x.y). A channel ref like :latest is not a valid
            # configured version (Admin warns "not in the discovered release
            # list"), so leave the key out and let compose track the channel
            # default (${AI_ENGKIT_VERSION:-latest} on the new repository).
            case "${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}" in
                *:v2.*.*)
                    echo "AI_ENGKIT_VERSION=${V2_IMAGE_REF##*:}" ;;
            esac
        } > "$V2_ENV_FILE"
        chmod 600 "$V2_ENV_FILE"
        ok "${V2_ENV_FILE} generated (review passwords and ports before proceeding)"
    else
        ok "${V2_ENV_FILE} present (reusing)"
    fi
    # Admin registry carry-over: provider keys, git-hosting auth, scheduler
    # and policy state live in the host-bound ./admin-data (not in any
    # volume), so the switch must copy them into ./admin-data-v2.
    # Line-specific files are excluded: upgrade-base.yml (per-line staged
    # base) and omo.jsonc.snapshot-* (V1 legacy).
    mkdir -p ./admin-data-v2
    if [ -d "./admin-data-v2/upgrade-base.yml" ]; then
        rm -rf "./admin-data-v2/upgrade-base.yml"
        info "Removed Docker auto-created upgrade-base.yml directory"
    fi
    if [ -d "./admin-data" ]; then
        local reg carried=0
        for reg in ./admin-data/*; do
            [ -e "$reg" ] || continue
            case "$(basename "$reg")" in
                upgrade-base.yml*|omo.jsonc.snapshot-*) continue ;;
            esac
            if [ -f "$reg" ]; then
                cp "$reg" "./admin-data-v2/"
                chmod 600 "./admin-data-v2/$(basename "$reg")"
                carried=$((carried + 1))
            fi
        done
        chown 1000:1000 ./admin-data-v2 ./admin-data-v2/* 2>/dev/null || true
        ok "Admin registry carried over (${carried} files)"
    fi
    [ -f "./admin-data-v2/upgrade-base.yml" ] || : > "./admin-data-v2/upgrade-base.yml"
    [ -f "./admin-data-v2/provider-keys.json" ] || printf '{"providers":{}}\n' > "./admin-data-v2/provider-keys.json"
    chmod 600 ./admin-data-v2/upgrade-base.yml ./admin-data-v2/provider-keys.json 2>/dev/null || true
    # Migrate a V1 byte-based maintenance policy (watermark{mehr}Bytes)
    # to the V2 GB schema. V2 only learns this mapping in a later release;
    # without it the carried-over file fails validation as malformed.
    # Prefers host jq, falls back to python3 in the V2 image; skips silently
    # when neither is available (Admin then reports malformed policy).
    if [ -f "./admin-data-v2/host-maintenance-policy.json" ]; then
        if command -v jq >/dev/null 2>&1; then
            if jq -e 'has("watermarkWarnBytes") or has("watermarkCritBytes")' ./admin-data-v2/host-maintenance-policy.json >/dev/null 2>&1; then
                jq 'if has("watermarkWarnBytes") and (has("watermarkWarnGb") | not) then .watermarkWarnGb = (.watermarkWarnBytes / 1073741824) else . end | if has("watermarkCritBytes") and (has("watermarkCritGb") | not) then .watermarkCritGb = (.watermarkCritBytes / 1073741824) else . end | del(.watermarkWarnBytes, .watermarkCritBytes)' ./admin-data-v2/host-maintenance-policy.json > ./admin-data-v2/host-maintenance-policy.json.tmp 2>/dev/null \
                    && mv ./admin-data-v2/host-maintenance-policy.json.tmp ./admin-data-v2/host-maintenance-policy.json \
                    && ok "Host maintenance policy migrated (bytes to GB)" \
                    || rm -f ./admin-data-v2/host-maintenance-policy.json.tmp
            fi
        else
            if docker run --rm --user "$(id -u):$(id -g)" -v "$(pwd)/admin-data-v2:/d" --entrypoint python3 "${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}" -c "
import json
p = '/d/host-maintenance-policy.json'
d = json.load(open(p))
changed = False
for old_key, new_key in [('watermarkWarnBytes', 'watermarkWarnGb'), ('watermarkCritBytes', 'watermarkCritGb')]:
    if old_key in d and new_key not in d:
        d[new_key] = d.pop(old_key) / 1073741824
        changed = True
if changed:
    json.dump(d, open(p, 'w'), indent=2)
    print('migrated')
" 2>/dev/null | grep -q migrated; then
                ok "Host maintenance policy migrated (bytes to GB)"
            fi
        fi
        chmod 600 ./admin-data-v2/host-maintenance-policy.json 2>/dev/null || true
    fi
    # Overlay carry-over: the overlay file extends only ai-dev, so the same
    # file is valid for the V2 stack. Resolve, validate, and attach it.
    # The ref is also carried into .env.v2 so future V2 upgrades keep it.
    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        overlay_resolve_host_path
        if ! grep -qE '^(export[[:space:]]+)?AI_ENGKIT_COMPOSE_OVERLAY=' "$V2_ENV_FILE" 2>/dev/null; then
            echo "AI_ENGKIT_COMPOSE_OVERLAY=${OVERLAY_REF}" >> "$V2_ENV_FILE"
        fi
        local overlay_json
        overlay_json="$(docker compose -f "$V2_COMPOSE_FILE" -f "$OVERLAY_HOST" config --format json 2>/dev/null)" \
            || fail "Overlay ${OVERLAY_REF} does not render against ${V2_COMPOSE_FILE}; fix it before --to-v2."
        overlay_assert_allowlist "$overlay_json" \
            || fail "Overlay ${OVERLAY_REF} violates the single-overlay allowlist: ${OVERLAY_VALIDATION_ERROR}"
        printf '%s' "$overlay_json" | jq -e '.services["ai-dev"] != null' >/dev/null 2>&1 \
            || fail "Overlay ${OVERLAY_REF} yields no ai-dev service against ${V2_COMPOSE_FILE}."
        ok "Overlay ${OVERLAY_REF} validated against V2 base"
    fi
}

v2_dc() {
    if [ "$OVERLAY_ACTIVE" = "1" ] && [ -n "$OVERLAY_HOST" ]; then
        docker compose --env-file "$V2_ENV_FILE" -f "$V2_COMPOSE_FILE" -f "$OVERLAY_HOST" -p "$V2_PROJECT" "$@"
    else
        docker compose --env-file "$V2_ENV_FILE" -f "$V2_COMPOSE_FILE" -p "$V2_PROJECT" "$@"
    fi
}

v2_create_volumes() {
    header "V1→V2: Copying State to V2 Volumes"
    local dev_ref v
    dev_ref=$(docker compose ps -q ai-dev 2>/dev/null | head -1 || true)
    dev_ref="${dev_ref:-ai-engkit}"
    for v in $V2_COPY_VOLUMES; do
        if docker volume inspect "v2_${v}-v2" >/dev/null 2>&1; then
            fail "V2 volume v2_${v}-v2 appeared mid-switch; aborting to avoid clobbering."
        fi
        docker volume create "v2_${v}-v2" >/dev/null
        docker run --rm -v "${V1_VOL_PREFIX}_${v}:/s:ro" -v "v2_${v}-v2:/d" alpine sh -c "cp -a /s/. /d/" \
            || fail "Failed to copy ai-engkit_${v} to v2_${v}-v2"
        ok "${V1_VOL_PREFIX}_${v} → v2_${v}-v2"
    done
    # Workspace: bind path passes through untouched; named volume gets a copy.
    if grep -qE '^(export[[:space:]]+)?WORKSPACE_PATH=' .env 2>/dev/null; then
        info "WORKSPACE_PATH is a host bind; V2 will mount the same path (no copy)"
    else
        docker volume create "v2_workspace-v2" >/dev/null
        docker run --rm -v "${V1_VOL_PREFIX}_workspace:/s:ro" -v "v2_workspace-v2:/d" alpine sh -c "cp -a /s/. /d/" \
            || fail "Failed to copy ai-engkit_workspace to v2_workspace-v2"
        ok "${V1_VOL_PREFIX}_workspace → v2_workspace-v2"
    fi
    # opencode-data: copy the whole volume first (auth.json, storage, etc.
    # are the OpenCode credential/data store), then replace opencode.db
    # with a fresh WAL-safe snapshot and drop stale WAL/SHM sidecars.
    # On snapshot refusal, remove the volumes created above so a re-run
    # starts clean (the gate would otherwise block on our own leftovers).
    v2_cleanup_volumes() {
        docker volume rm v2_opencode-data-v2 $(echo $V2_COPY_VOLUMES | sed 's/[^ ]*/v2_&-v2/g') v2_workspace-v2 2>/dev/null || true
    }
    docker volume create "v2_opencode-data-v2" >/dev/null
    docker run --rm -v "${V1_VOL_PREFIX}_opencode-data:/s:ro" -v "v2_opencode-data-v2:/d" alpine sh -c "cp -a /s/. /d/" \
        || fail "Failed to copy ${V1_VOL_PREFIX}_opencode-data to v2_opencode-data-v2"
    ok "${V1_VOL_PREFIX}_opencode-data → v2_opencode-data-v2"
    rm -f /tmp/opencode.db.tov2
    if db_snapshot_to "/tmp/opencode.db.tov2"; then
        docker run --rm -v "v2_opencode-data-v2:/d" -v "/tmp/opencode.db.tov2:/s.db:ro" alpine sh -c "cp /s.db /d/opencode.db && rm -f /d/opencode.db-wal /d/opencode.db-shm" \
            && ok "opencode.db snapshotted → v2_opencode-data-v2" \
            || fail "Failed to place opencode.db snapshot into v2_opencode-data-v2"
        rm -f "/tmp/opencode.db.tov2"
    elif [ -n "${V1_DB_BACKUP:-}" ] && [ -f "$V1_DB_BACKUP" ]; then
        docker run --rm -v "v2_opencode-data-v2:/d" -v "${V1_DB_BACKUP}:/s.db:ro" alpine sh -c "cp /s.db /d/opencode.db && rm -f /d/opencode.db-wal /d/opencode.db-shm" \
            && ok "opencode.db restored from pre-stop backup → v2_opencode-data-v2" \
            || fail "Failed to place backup opencode.db into v2_opencode-data-v2"
    else
        v2_cleanup_volumes
        fail "opencode.db snapshot failed; refusing to switch without a consistent DB copy."
    fi
}

v2_wait_healthy() {    local i admin_port chamber_port
    admin_port="$(grep -E '^(export[[:space:]]+)?ADMIN_V2_PORT=' "$V2_ENV_FILE" 2>/dev/null | tail -n1 | cut -d= -f2 | tr -d '"' || true)"
    chamber_port="$(grep -E '^(export[[:space:]]+)?CHAMBER_V2_PORT=' "$V2_ENV_FILE" 2>/dev/null | tail -n1 | cut -d= -f2 | tr -d '"' || true)"
    admin_port="${admin_port:-8082}"; chamber_port="${chamber_port:-8002}"
    for i in $(seq 1 30); do
        if curl -fsS --max-time 3 "http://127.0.0.1:${admin_port}/healthz" >/dev/null 2>&1 \
            && curl -fsS --max-time 3 "http://127.0.0.1:${chamber_port}/" >/dev/null 2>&1; then
            ok "V2 stack healthy (admin :${admin_port}, chamber :${chamber_port})"
            return 0
        fi
        sleep 5
    done
    return 1
}

# Migrate V1 provider API keys into the V2 credential store.
# V2 imports auth.json only once during its DB migration, so a V2 stack
# booted without it stays keyless even after auth.json is copied in.
# Every API key in the V1 registry (provider-keys.json) is connected via
# `opencode api integration.connect.key` inside the new ai-dev, so the Admin
# UI keeps offering the same switchable set; the previously active key is
# re-activated. A key the auth.json import already placed in the store is
# not connected twice — its generic "API key" label is relabeled to the
# registry note instead (credential.update), so the active credential stays
# identifiable in the UI. OAuth entries cannot migrate non-interactively
# and are reported for manual reconnection. Best-effort: warns, never fails.
v2_migrate_credentials() {
    local v2dev reg_tmp auth_tmp py_tmp store_tmp spec new_id
    local p kid note is_active key cred_id cur_label
    local migrated=0 activated=0 relabeled=0
    v2dev=$(v2_dc ps -q ai-dev 2>/dev/null | head -1 || true)
    [ -n "$v2dev" ] || { info "V2 ai-dev not found; skipping credential migration"; return 0; }
    reg_tmp="$(mktemp)"; auth_tmp="$(mktemp)"; py_tmp="$(mktemp)"; store_tmp="$(mktemp)"
    # Provider KEYS_PATH lives in admin-data (host bind), not the config
    # volume: prefer it, fall back to any copy in the config volume.
    docker run --rm -v "$(pwd)/admin-data:/s:ro" -v "$(dirname "$reg_tmp"):/o" alpine sh -c "cp /s/provider-keys.json /o/$(basename "$reg_tmp")" >/dev/null 2>&1 \
        || docker run --rm -v "${V1_VOL_PREFIX:-ai-engkit}_opencode-config:/s:ro" -v "$(dirname "$reg_tmp"):/o" alpine sh -c "cp /s/provider-keys.json /o/$(basename "$reg_tmp")" >/dev/null 2>&1 \
        || true
    if [ ! -s "$reg_tmp" ]; then
        rm -f "$reg_tmp" "$auth_tmp" "$store_tmp"
        info "No V1 provider registry found; skipping credential migration"
        return 0
    fi
    docker run --rm -v "${V1_VOL_PREFIX:-ai-engkit}_opencode-data:/s:ro" -v "$(dirname "$auth_tmp"):/o" alpine sh -c "cp /s/auth.json /o/$(basename "$auth_tmp")" >/dev/null 2>&1 || true
    # Snapshot the current credential store so already-connected keys are
    # skipped (re-running the migration must not create duplicates).
    docker exec --user 1000:1000 "$v2dev" opencode api credential.list > "$store_tmp" 2>/dev/null || true
    cat > "$py_tmp" <<'PYEOF'
import json, os, sys
reg = {}
auth = {}
store = {}
try:
    with open('/r/' + os.environ['MIG_REG']) as f:
        reg = json.load(f)
except Exception:
    pass
try:
    with open('/a/' + os.environ['MIG_AUTH']) as f:
        auth = json.load(f)
except Exception:
    pass
try:
    with open('/s/' + os.environ['MIG_STORE']) as f:
        store = json.load(f)
except Exception:
    pass
active = {}
if isinstance(auth, dict):
    for _p, _e in auth.items():
        if isinstance(_e, dict) and isinstance(_e.get('key'), str):
            active[_p] = _e['key']
present = {}
if isinstance(store, dict):
    for _c in store.get('data', []):
        if not isinstance(_c, dict):
            continue
        _v = _c.get('value')
        if isinstance(_v, dict) and isinstance(_v.get('key'), str):
            present[(_c.get('integrationID'), _v['key'])] = (str(_c.get('id', '')), str(_c.get('label') or '').replace('"', ''))
provs = reg.get('providers', {}) if isinstance(reg, dict) else {}
for _p, _pd in provs.items():
    _keys = _pd.get('keys', []) if isinstance(_pd, dict) else []
    if not isinstance(_keys, list):
        continue
    for _k in _keys:
        if not isinstance(_k, dict):
            continue
        _v = _k.get('value')
        if not isinstance(_v, str) or not _v:
            continue
        _cid, _clab = present.get((_p, _v), ('', ''))
        _is = '1' if active.get(_p) == _v else '0'
        _note = str(_k.get('note') or '').replace('"', '')
        sys.stdout.write(_p + '\x1f' + str(_k.get('id', '')) + '\x1f' + _note + '\x1f' + _is + '\x1f' + _v + '\x1f' + _cid + '\x1f' + _clab + '\n')
PYEOF
    spec=$(MIG_REG="$(basename "$reg_tmp")" MIG_AUTH="$(basename "$auth_tmp")" MIG_STORE="$(basename "$store_tmp")" docker run --rm --user "$(id -u):$(id -g)" -e MIG_REG -e MIG_AUTH -e MIG_STORE -v "$(dirname "$py_tmp"):/t:ro" -v "$(dirname "$reg_tmp"):/r:ro" -v "$(dirname "$auth_tmp"):/a:ro" -v "$(dirname "$store_tmp"):/s:ro" --entrypoint python3 "${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}" /t/"$(basename "$py_tmp")" 2>/dev/null || true)
    rm -f "$py_tmp"
    if [ -z "$spec" ]; then
        info "No new V1 registry API keys to connect (store already holds them)"
    else
    # connect.key activates the newly added credential, so the V1-active
    # key must go last per provider; everything else first.
    local pass
    for pass in 0 1; do
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            IFS=$'\037' read -r p kid note is_active key cred_id cur_label _rest <<< "$line"
            [ -n "$key" ] || continue
            if [ -n "$cred_id" ]; then
                # Already in the store (typically imported from auth.json at
                # DB migration with the generic "API key" label): never
                # connect a duplicate — just adopt the registry note as its
                # label so the UI shows which key this credential is.
                if [ "$pass" = "0" ] && [ "$cur_label" != "$note" ]; then
                    if docker exec --user 1000:1000 "$v2dev" opencode api credential.update --param "credentialID=$cred_id" -d "{\"label\":\"$note\"}" >/dev/null 2>&1; then
                        relabeled=$((relabeled + 1))
                        ok "Relabeled existing ${p} credential to its registry note (${note})"
                    else
                        warn "Failed to relabel existing ${p} credential (continuing)"
                    fi
                fi
                unset key
                continue
            fi
            if [ "$pass" = "0" ] && [ "$is_active" = "1" ]; then continue; fi
            if [ "$pass" = "1" ] && [ "$is_active" != "1" ]; then continue; fi
            if ! docker exec --user 1000:1000 "$v2dev" opencode api integration.connect.key --param "integrationID=$p" --param location.directory=/home/devuser -d "{\"key\":\"$key\",\"label\":\"$note\"}" >/dev/null 2>&1; then
                warn "Failed to connect a key for ${p} (continuing)"
                unset key
                continue
            fi
            unset key
            migrated=$((migrated + 1))
            if [ "$is_active" = "1" ]; then activated=$((activated + 1)); fi
        done <<< "$spec"
    done
    ok "Provider API keys migrated to V2 credential store (${migrated} connected, ${relabeled} relabeled, ${activated} active as before)"
    fi
    # Repair pass: connecting auto-activates the newest key, so right after a
    # fresh migration another key may hold active. Re-assert the V1 active
    # key per provider when it exists in the store but is not active.
    # Only on runs that actually connected keys: on prune-only re-runs the
    # store is already settled and the user's current choice must stand —
    # the V1 snapshot is frozen at migration time and re-asserting it would
    # revert the user's later switch (seen live on .64).
    local fix_tmp repair_ids rid
    fix_tmp="$(mktemp)"
    if [ -n "$spec" ] && docker exec --user 1000:1000 "$v2dev" opencode api credential.list > "$fix_tmp" 2>/dev/null; then
        repair_ids=$(docker run --rm --user "$(id -u):$(id -g)" -v "$(dirname "$fix_tmp"):/s:ro" -v "$(dirname "$auth_tmp"):/a:ro" --entrypoint python3 "${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}" -c "
import json
try:
    store = json.load(open('/s/${fix_tmp##*/}'))
except Exception:
    store = {}
try:
    auth = json.load(open('/a/${auth_tmp##*/}'))
except Exception:
    auth = {}
if not isinstance(auth, dict):
    auth = {}
want = {}
for _p, _e in auth.items():
    if isinstance(_e, dict) and isinstance(_e.get('key'), str):
        want[_p] = _e['key']
byprov = {}
if isinstance(store, dict):
    for _c in store.get('data', []):
        if not isinstance(_c, dict):
            continue
        _v = _c.get('value')
        if not isinstance(_v, dict) or not isinstance(_v.get('key'), str):
            continue
        byprov.setdefault(_c.get('integrationID'), []).append(_c)
for _p, _w in want.items():
    _cs = byprov.get(_p, [])
    _match = [c for c in _cs if c.get('value', {}).get('key') == _w]
    if _match and not any(c.get('active') for c in _match):
        print(_match[0]['id'])
" 2>/dev/null || true)
        for rid in $repair_ids; do
            [ -n "$rid" ] || continue
            if docker exec --user 1000:1000 "$v2dev" opencode api credential.activate --param credentialID="$rid" >/dev/null 2>&1; then
                ok "Re-activated the previously active credential (${rid})"
            fi
        done
    fi
    rm -f "$fix_tmp"
    # Prune migrated keys from the V2 file copy: V2's runtime truth is the
    # credential store, and leaving migrated entries in the file makes every
    # consumer of the union view show them twice. Any file key whose value
    # already exists in the store is removed from the V2 copy (the V1
    # original is untouched in its own admin-data dir). Keys missing from
    # the store stay for a later retry. A .bak of the pre-prune file is kept.
    local prune_py
    prune_py="$(mktemp)"
    cat > "$prune_py" <<'PYEOF'
import json, os, shutil
d = '/d/provider-keys.json'
s = '/s/store.json'
try:
    with open(s) as f:
        store = json.load(f)
except Exception:
    store = {}
have = set()
if isinstance(store, dict):
    for _c in store.get('data', []):
        if not isinstance(_c, dict):
            continue
        _v = _c.get('value')
        if isinstance(_v, dict) and isinstance(_v.get('key'), str):
            have.add((_c.get('integrationID'), _v['key']))
try:
    with open(d) as f:
        reg = json.load(f)
except Exception:
    reg = None
changed = False
if isinstance(reg, dict):
    provs = reg.get('providers', {})
    if isinstance(provs, dict):
        for _p, _pd in provs.items():
            if not isinstance(_pd, dict) or not isinstance(_pd.get('keys'), list):
                continue
            kept = [k for k in _pd['keys']
                    if not (isinstance(k, dict) and isinstance(k.get('value'), str)
                            and (_p, k['value']) in have)]
            if len(kept) != len(_pd['keys']):
                _pd['keys'] = kept
                changed = True
            remaining = {k.get('id') for k in kept if isinstance(k, dict)}
            if _pd.get('activeKeyId') not in remaining:
                if _pd.get('activeKeyId') is not None:
                    _pd['activeKeyId'] = None
                    changed = True
if changed:
    bak = d + '.v1-migrated.bak'
    if not os.path.exists(bak):
        shutil.copy2(d, bak)
    with open(d, 'w') as f:
        json.dump(reg, f, indent=2)
    print('pruned')
PYEOF
    if docker exec --user 1000:1000 "$v2dev" opencode api credential.list > "$fix_tmp" 2>/dev/null \
        && cp "$fix_tmp" "$(dirname "$fix_tmp")/store.json" \
        && docker run --rm --user 0:0 -v "$(dirname "$prune_py"):/t:ro" -v "$(pwd)/admin-data-v2:/d" -v "$(dirname "$fix_tmp"):/s:ro" --entrypoint python3 "${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}" /t/"$(basename "$prune_py")" 2>/dev/null | grep -q pruned; then
        ok "Migrated keys pruned from V2 registry file copy (V1 original untouched)"
    fi
    rm -f "$prune_py"
    rm -f "$reg_tmp" "$auth_tmp" "$store_tmp" "$fix_tmp"
    info "Note: OAuth-connected providers (if any) cannot migrate non-interactively; reconnect them in Admin → Providers."
}

v2_rollback() {    warn "V2 switch failed; rolling back to V1..."
    v2_dc down 2>/dev/null || true
    docker compose up -d 2>/dev/null || warn "V1 restart needs attention: run 'docker compose up -d' manually"
    fail "Rolled back to V1. V1 volumes were never modified; V2 volumes left in place for inspection. Re-run with --to-v2 after fixing the cause."
}

v2_switch() {
    v2_prepare_files
    v2_create_volumes
    header "V1→V2: Starting V2 Stack"
    v2_dc pull || v2_rollback
    v2_dc up -d || v2_rollback
    v2_wait_healthy || v2_rollback
    v2_migrate_credentials
    ok "V2 stack is up and healthy"
    header "V1→V2: Stopping V1 Stack"
    docker compose stop ai-dev ai-admin 2>/dev/null || docker compose stop 2>/dev/null || true
    ok "V1 stack stopped (volumes intact; restart with 'docker compose up -d')"
    v2_fetch_cli
}

# After a successful V1→V2 switch the install dir hosts both lines:
# upgrade.sh (V1 maintenance/rollback) + upgrade-v2.sh (V2 daily upgrades).
# Fetch upgrade-v2.sh alongside instead of overwriting upgrade.sh, so the
# V1 rollback path stays intact and self_update (main) cannot clobber it.
v2_fetch_cli() {
    if download "${V2_LINE_URL}/upgrade-v2.sh" "upgrade-v2.sh.new" 2>/dev/null \
        && [ -s "upgrade-v2.sh.new" ]; then
        mv "upgrade-v2.sh.new" "upgrade-v2.sh"
        chmod +x "upgrade-v2.sh"
        ok "upgrade-v2.sh ready — future V2 upgrades: ./upgrade-v2.sh (or Admin UI → Upgrade)"
    else
        rm -f "upgrade-v2.sh.new"
        warn "Could not fetch upgrade-v2.sh from ${V2_LINE_URL}; download it manually before the next V2 upgrade"
    fi
}

# ──────────────────────────────────────────────────────────
# Main
# ──────────────────────────────────────────────────────────
verify_installed_environment() {
    if [ -f "docker-compose.yml" ] && [ -f ".env" ]; then
        return 0
    fi

    fail "AI-EngKit installation environment not found (missing docker-compose.yml or .env).

upgrade.sh is for existing installations only. For first-time installation, run install.sh instead:

  curl -fsSL https://raw.githubusercontent.com/tryweb/ai-engkit/main/install.sh | bash

If you have already installed via install.sh, please make sure you are running this script in the correct installation directory."
}

main() {
    cd "$(dirname "$0")"

    verify_installed_environment
    detect_overlay_configuration
    require_jq_for_overlay

    # V1→V2 upgrade path: readiness gate + backup + copy-based switch.
    # V1 volumes are only read; rollback restarts the untouched V1 stack.
    # --reuse-ports: bind V2 to 8000/8080 instead of 8002/8082. V1 must stop
    # first (downtime + no parallel verification); the DB snapshot is taken
    # from the pre-stop backup instead of the live container.
    # --auto-migrate: run the one-way OMO→native migration via Admin when the
    # migrate gate fails, then continue (ai-dev restarts; sessions interrupt).
    local to_v2=0 reuse_ports=0 auto_migrate=0 arg
    for arg in "$@"; do
        case "$arg" in
            --to-v2) to_v2=1 ;;
            --reuse-ports) reuse_ports=1 ;;
            --auto-migrate) auto_migrate=1 ;;
        esac
    done
    if [ "$to_v2" = "1" ]; then
        # Normalize before anything can consult the target (backup DB
        # snapshot helpers included): legacy operator refs to
        # ghcr.io/tryweb/ai-engkit:<pin> target the new repository.
        v2_normalize_image_ref
        if [ "$auto_migrate" = "1" ] && v2_migrate_needed; then
            v2_auto_migrate
        fi
        if [ "$reuse_ports" = "1" ]; then
            export CHAMBER_V2_PORT=8000 ADMIN_V2_PORT=8080
            check_v2_migrate
            warn "Reusing V1 ports (8000/8080): V1 stops now; expect downtime until V2 is healthy."
            local backup_dir
            backup_dir=$(backup_files | tail -1)
            info "Pre-stop backup: $backup_dir"
            export V1_DB_BACKUP="$PWD/${backup_dir}/opencode.db"
            docker compose stop ai-dev ai-admin 2>/dev/null || docker compose stop 2>/dev/null || true
            check_v2_target
            v2_switch
            ok "V1→V2 switch complete on V1 ports (8000/8080); V1 backup retained for rollback reference"
            info "Next V2 upgrades: ./upgrade-v2.sh  (or Admin UI → Upgrade). upgrade.sh stays for V1 maintenance/rollback."
            return 0
        fi
        check_v2_readiness
        backup_files
        v2_switch
        ok "V1→V2 switch complete; V1 backup retained for rollback reference"
        info "Next V2 upgrades: ./upgrade-v2.sh  (or Admin UI → Upgrade). upgrade.sh stays for V1 maintenance/rollback."
        return 0
    fi

    # Migrated dir hosts both lines: plain ./upgrade.sh means the V1 flow,
    # which is wrong once the V2 stack is live. Divert instead of upgrading V1.
    if [ -f "docker-compose.v2.yml" ] && [ -f ".env.v2" ]; then
        fail "V2 installation detected (docker-compose.v2.yml + .env.v2). Run ./upgrade-v2.sh (or Admin UI → Upgrade) instead — upgrade.sh stays for V1 maintenance/rollback only."
    fi

    # Self-update before any operations (skipped when piped to shell)
    self_update "$@"
    resolve_pins

    echo
    echo -e "${BOLD}╔══════════════════════════════════════╗${NC}"
    echo -e "${BOLD}║   AI-EngKit Upgrade Script           ║${NC}"
    echo -e "${BOLD}╚══════════════════════════════════════╝${NC}"

    check_system
    check_docker
    verify_upgrade_bind_sources

    if [ "$OVERLAY_ACTIVE" = "1" ]; then
        overlay_resolve_host_path
        backup_files
        overlay_download_staging
        merge_env
        pull_image
        prepare_volumes
        overlay_switch_base
        recreate_containers_overlay
    else
        backup_files
        update_compose
        merge_env
        pull_image
        prepare_volumes
        recreate_containers
    fi

    reconcile_openchamber_projects
    cleanup_images
    show_info
}

# Pipe-safe entrypoint: under `curl ... | bash` BASH_SOURCE is unset, and
# `set -u` would abort on the bare reference. Default to running main when
# the source cannot be determined (piped execution always means run).
if [[ "${BASH_SOURCE[0]:-$0}" == "${0}" ]]; then
    main "$@"
fi
