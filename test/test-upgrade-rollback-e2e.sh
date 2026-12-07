#!/usr/bin/env bash
set -uo pipefail

# ============================================================
# Upgrade rollback e2e: OpenChamber 2.8.2 -> 2.9.0 -> rollback
# Usage: ./test/test-upgrade-rollback-e2e.sh
#
# Verifies the documented 3-step rollback procedure printed by
# upgrade-v2.sh against a sandbox (fake docker, fixture files):
#   1. backup holds restorable compose + env copies (2.8.2 pins)
#   2. simulated upgrade bumps the pin to 2.9.0
#   3. simulated health failure triggers the rollback steps:
#        cp <backup>/COMPOSE_FILE COMPOSE_FILE
#        cp <backup>/ENV_FILE ENV_FILE
#        docker compose --env-file ENV -f COMPOSE up -d --force-recreate
#   4. after rollback the pin is back at 2.8.2 and docker was
#      asked to force-recreate
# Also asserts upgrade-v2.sh still documents exactly this procedure,
# so the test stays in sync with the script.
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
PASS=0
FAIL=0
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
pass() { PASS=$((PASS + 1)); echo -e "  ${GREEN}PASS${NC} $1"; }
fail() { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

if ! command -v jq >/dev/null 2>&1; then
    echo -e "  ${YELLOW}SKIP${NC} upgrade-rollback-e2e: jq is required"
    exit 0
fi

# --- upgrade-v2.sh must document the 3-step rollback we exercise ---
for line in \
    'cp ${backup_dir}/${COMPOSE_FILE} ${COMPOSE_FILE}' \
    'cp ${backup_dir}/${ENV_FILE} ${ENV_FILE}' \
    'up -d --force-recreate'; do
    if grep -Fq "$line" "$PROJECT_DIR/upgrade-v2.sh"; then
        pass "upgrade-v2.sh documents rollback step: $line"
    else
        fail "upgrade-v2.sh no longer documents rollback step: $line"
    fi
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"
export FAKE_DOCKER_LOG="$WORK/docker.log"
touch "$FAKE_DOCKER_LOG"

cat > "$BIN/docker" <<'FAKE_DOCKER'
#!/usr/bin/env bash
echo "docker $*" >> "${FAKE_DOCKER_LOG:-/dev/null}"
exit 0
FAKE_DOCKER
chmod +x "$BIN/docker"
export PATH="$BIN:$PATH"

# --- sandbox: pre-upgrade state pinned at 2.8.2 ---
COMPOSE_FILE="docker-compose.v2.yml"
ENV_FILE=".env.v2"
cat > "$WORK/$COMPOSE_FILE" <<'YML'
services:
  ai-dev:
    build:
      args:
        OPENCHAMBER_VERSION: 2.8.2
YML
cat > "$WORK/$ENV_FILE" <<'ENV'
OPENCHAMBER_VERSION=2.8.2
BACKUP_RETENTION=5
ENV

# --- step 1: backup (mirrors backup_files in upgrade-v2.sh) ---
BACKUP_DIR="$WORK/backup_v2_20261208_000000"
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR"
cp "$WORK/$COMPOSE_FILE" "$BACKUP_DIR/$COMPOSE_FILE"
cp "$WORK/$ENV_FILE" "$BACKUP_DIR/$ENV_FILE"
if grep -q "2\.8\.2" "$BACKUP_DIR/$COMPOSE_FILE" && grep -q "2\.8\.2" "$BACKUP_DIR/$ENV_FILE"; then
    pass "backup holds restorable 2.8.2 compose + env"
else
    fail "backup does not hold 2.8.2 pins"
fi

# --- step 2: simulated upgrade 2.8.2 -> 2.9.0 ---
sed -i 's/2\.8\.2/2.9.0/' "$WORK/$COMPOSE_FILE" "$WORK/$ENV_FILE"
if grep -q "2\.9\.0" "$WORK/$COMPOSE_FILE"; then
    pass "upgrade bumps pin to 2.9.0"
else
    fail "upgrade did not bump pin"
fi

# --- step 3: simulated health failure -> documented rollback ---
# (health gate fails, so the operator runs the 3 printed steps)
cd "$WORK"
cp "${BACKUP_DIR}/${COMPOSE_FILE}" "${COMPOSE_FILE}"
cp "${BACKUP_DIR}/${ENV_FILE}" "${ENV_FILE}"
docker compose --env-file "${ENV_FILE}" -f "${COMPOSE_FILE}" up -d --force-recreate

if grep -q "2\.8\.2" "$WORK/$COMPOSE_FILE" && grep -q "2\.8\.2" "$WORK/$ENV_FILE"; then
    pass "rollback restores 2.8.2 compose + env"
else
    fail "rollback did not restore 2.8.2 pins"
fi
if grep -Fq "up -d --force-recreate" "$FAKE_DOCKER_LOG"; then
    pass "rollback force-recreates services via docker compose"
else
    fail "rollback did not call docker compose up --force-recreate"
fi

# --- part 2: one-click --rollback flag (live run against a sandbox) ---
# Exercises upgrade-v2.sh --rollback end to end with a canned fake docker:
# fixture backup at 2.8.2, broken current state at 2.9.0.
FLAG_WORK="$(mktemp -d)"
trap 'rm -rf "$WORK" "$FLAG_WORK"' EXIT
FLAG_BIN="$FLAG_WORK/bin"
mkdir -p "$FLAG_BIN"
export FLAG_DOCKER_LOG="$FLAG_WORK/docker.log"
touch "$FLAG_DOCKER_LOG"

cat > "$FLAG_BIN/docker" <<'FAKE_DOCKER2'
#!/usr/bin/env bash
log="${FLAG_DOCKER_LOG:-/dev/null}"
case "$*" in
  *"ps -q ai-dev"*)
    echo "fake-ai-dev-container"
    ;;
  *"--status running"*)
    printf 'ai-engkit-v2\nai-engkit-admin-v2\n'
    ;;
  "cp "*)
    # Simulate a successful copy producing a local file (container:paths are ignored).
    # NOTE: $* starts with the subcommand, so match the leading word (quoted: a bare
    # `cp *)` pattern breaks parsing here).
    dest="${@: -1}"
    case "$dest" in *:*);; *) [ -n "$dest" ] && touch "$dest" 2>/dev/null;; esac
    echo "docker $*" >> "$log"
    ;;
  *"inspect"*Mounts*)
    echo "fake-opencode-data-vol"
    ;;
  *"inspect"*)
    echo "fake-image:latest"
    ;;
  *)
    echo "docker $*" >> "$log"
    ;;
esac
exit 0
FAKE_DOCKER2
chmod +x "$FLAG_BIN/docker"

SANDBOX="$FLAG_WORK/sandbox"
mkdir -p "$SANDBOX"
cat > "$SANDBOX/docker-compose.v2.yml" <<'YML'
services:
  ai-dev:
    build:
      args:
        OPENCHAMBER_VERSION: 2.9.0
YML
cat > "$SANDBOX/.env.v2" <<'ENV'
OPENCHAMBER_VERSION=2.9.0
BACKUP_RETENTION=5
ENV
mkdir -p "$SANDBOX/backup_v2_20261201_000000"
cat > "$SANDBOX/backup_v2_20261201_000000/docker-compose.v2.yml" <<'YML'
services:
  ai-dev:
    build:
      args:
        OPENCHAMBER_VERSION: 2.8.2
YML
cat > "$SANDBOX/backup_v2_20261201_000000/.env.v2" <<'ENV'
OPENCHAMBER_VERSION=2.8.2
BACKUP_RETENTION=5
ENV
printf '%s\n' 'base: true' > "$SANDBOX/backup_v2_20261201_000000/compose-upgrade-base.yml"
printf '%s\n' '{"theme":"dark"}' > "$SANDBOX/backup_v2_20261201_000000/openchamber-settings.json"
printf '%s\n' 'fake-db-at-2.8.2' > "$SANDBOX/backup_v2_20261201_000000/opencode.db"

if [ ! -x "$PROJECT_DIR/upgrade-v2.sh" ]; then
    fail "upgrade-v2.sh is not executable"
else
    pass "upgrade-v2.sh is executable"
fi

# Missing backup dir must fail, not touch anything.
if (cd "$SANDBOX" && PATH="$FLAG_BIN:$PATH" AI_ENGKIT_SKIP_HOST_CHECK=1 SKIP_SYSTEM_CHECK=1 \
    UPGRADE_SELF_UPDATED=1 "$PROJECT_DIR/upgrade-v2.sh" --rollback "$SANDBOX/does-not-exist" \
    >/dev/null 2>&1); then
    fail "--rollback with missing backup dir should fail"
else
    pass "--rollback with missing backup dir fails safely"
fi
if grep -q "2\.9\.0" "$SANDBOX/docker-compose.v2.yml"; then
    pass "failed rollback leaves broken state untouched"
else
    fail "failed rollback modified state before validating the backup"
fi

# Real rollback: explicit dir.
if (cd "$SANDBOX" && PATH="$FLAG_BIN:$PATH" AI_ENGKIT_SKIP_HOST_CHECK=1 SKIP_SYSTEM_CHECK=1 \
    UPGRADE_SELF_UPDATED=1 "$PROJECT_DIR/upgrade-v2.sh" --rollback "$SANDBOX/backup_v2_20261201_000000" \
    > "$FLAG_WORK/rollback-out.log" 2>&1); then
    pass "--rollback exits 0 on a valid backup"
else
    fail "--rollback exits nonzero on a valid backup"
fi
if grep -q "2\.8\.2" "$SANDBOX/docker-compose.v2.yml" && grep -q "2\.8\.2" "$SANDBOX/.env.v2"; then
    pass "--rollback restores 2.8.2 compose + env"
else
    fail "--rollback did not restore 2.8.2 pins"
fi
if [ -f "$SANDBOX/admin-data-v2/upgrade-base.yml" ] && grep -q "base: true" "$SANDBOX/admin-data-v2/upgrade-base.yml"; then
    pass "--rollback restores upgrade-base.yml"
else
    fail "--rollback did not restore upgrade-base.yml"
fi
SNAPS=( "$SANDBOX"/backup_v2_* )
SNAP_FOUND=0
for s in "${SNAPS[@]}"; do
    [ -d "$s" ] || continue
    if [ "$s" != "$SANDBOX/backup_v2_20261201_000000" ] && grep -q "2\.9\.0" "$s/docker-compose.v2.yml" 2>/dev/null; then
        SNAP_FOUND=1
    fi
done
if [ "$SNAP_FOUND" -eq 1 ]; then
    pass "--rollback snapshots broken state before restoring"
else
    fail "--rollback did not snapshot broken state first"
fi
if grep -Fq "up -d --force-recreate" "$FLAG_DOCKER_LOG"; then
    pass "--rollback force-recreates services"
else
    fail "--rollback did not recreate services"
fi
if grep -Fq "openchamber-settings.json" "$FLAG_DOCKER_LOG" && grep -Fq "restart ai-dev" "$FLAG_DOCKER_LOG"; then
    pass "--rollback restores settings into the container and restarts ai-dev"
else
    fail "--rollback did not restore container settings"
fi
# opencode.db: snapshot on the way in, atomic restore (with WAL/SHM cleanup) on the way back.
SNAP_DB_FOUND=0
for s in "$SANDBOX"/backup_v2_*/opencode.db; do
    [ -f "$s" ] && [ "$s" != "$SANDBOX/backup_v2_20261201_000000/opencode.db" ] && SNAP_DB_FOUND=1
done
if [ "$SNAP_DB_FOUND" -eq 1 ]; then
    pass "--rollback snapshots opencode.db before restoring"
else
    fail "--rollback did not snapshot opencode.db"
fi
if grep -Fq "stop ai-dev" "$FLAG_DOCKER_LOG" \
    && grep -Fq -- "--volumes-from fake-ai-dev-container" "$FLAG_DOCKER_LOG" \
    && grep -Fq "opencode.db.new" "$FLAG_DOCKER_LOG" \
    && grep -Fq "opencode.db-wal" "$FLAG_DOCKER_LOG"; then
    pass "--rollback stops ai-dev and restores opencode.db atomically (WAL/SHM cleared)"
else
    fail "--rollback db restore path incomplete"
fi

# No-arg form picks the latest backup.
mkdir -p "$SANDBOX/backup_v2_20261209_000000"
cp "$SANDBOX/backup_v2_20261201_000000/docker-compose.v2.yml" "$SANDBOX/backup_v2_20261209_000000/docker-compose.v2.yml"
cp "$SANDBOX/backup_v2_20261201_000000/.env.v2" "$SANDBOX/backup_v2_20261209_000000/.env.v2"
sed -i 's/2\.8\.2/2.9.0/' "$SANDBOX/docker-compose.v2.yml" "$SANDBOX/.env.v2"
if (cd "$SANDBOX" && PATH="$FLAG_BIN:$PATH" AI_ENGKIT_SKIP_HOST_CHECK=1 SKIP_SYSTEM_CHECK=1 \
    UPGRADE_SELF_UPDATED=1 "$PROJECT_DIR/upgrade-v2.sh" --rollback \
    > "$FLAG_WORK/rollback-latest.log" 2>&1) \
    && grep -Fq "backup_v2_20261209_000000" "$FLAG_WORK/rollback-latest.log"; then
    pass "--rollback without args uses the latest backup"
else
    fail "--rollback without args did not use the latest backup"
fi

echo ""
echo -e "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
