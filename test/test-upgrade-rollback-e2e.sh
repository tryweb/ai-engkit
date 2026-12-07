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

echo ""
echo -e "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
