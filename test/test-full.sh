#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Full Integration Test: Build -> Start -> Test -> Cleanup
# Usage: ./test/test-full.sh
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
COMPOSE_FILE="docker-compose.v2.dev.yml"
CONTAINER="${CONTAINER_NAME:-ai-engkit-v2dev}"
if [ "$CONTAINER" = "ai-engkit-v2dev" ] && ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$CONTAINER"; then
  CONTAINER="$(docker ps --filter 'label=com.docker.compose.project=dev' --filter 'label=com.docker.compose.service=ai-dev' --filter 'status=running' --format '{{.Names}}' 2>/dev/null | head -n 1)"
fi
CONTAINER="${CONTAINER:-ai-engkit-v2dev}"
CHAMBER_DEV_PORT="${CHAMBER_DEV_PORT:-8001}"
export CHAMBER_DEV_PORT

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# The v2dev compose file hardcodes container_name (ai-engkit-v2dev /
# ai-engkit-admin-v2dev), so a different -p does NOT isolate: `up` collides
# with a live v2dev stack instead of creating its own. Tearing that stack
# down could kill the very session running this script, so when both
# containers are already up we reuse them and run only the tests.
REUSE=0
if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "ai-engkit-v2dev" \
    && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "ai-engkit-admin-v2dev"; then
  REUSE=1
  CONTAINER="ai-engkit-v2dev"
  echo -e "${YELLOW}Live v2dev stack detected — reusing it, skipping build/start/cleanup${NC}"
fi

if [ "$REUSE" -eq 0 ]; then
echo -e "${GREEN}=== Step 1: Cleanup ===${NC}"
cd "$PROJECT_DIR"
docker compose -p dev -f "$COMPOSE_FILE" down --remove-orphans 2>/dev/null || true
docker compose -p dev -f "$COMPOSE_FILE" down -v --remove-orphans 2>/dev/null || true
sleep 2

echo -e "${GREEN}=== Step 2: Build ===${NC}"
docker compose -p dev -f "$COMPOSE_FILE" build --no-cache
echo -e "${GREEN}Build complete${NC}"

echo -e "${GREEN}=== Step 3: Start ===${NC}"
docker compose -p dev -f "$COMPOSE_FILE" up -d
echo "Waiting for services to stabilize..."
sleep 20
fi

echo -e "${GREEN}=== Step 4: Run Tests ===${NC}"
bash "$SCRIPT_DIR/run-tests.sh" "$CONTAINER"
TEST_EXIT=$?

echo ""
if [ $TEST_EXIT -eq 0 ]; then
  echo -e "${GREEN}All tests passed!${NC}"
else
  echo -e "${RED}Some tests failed!${NC}"
fi

if [ "$REUSE" -eq 0 ]; then
echo ""
echo -e "${YELLOW}=== Step 5: Cleanup ===${NC}"
docker compose -p dev -f "$COMPOSE_FILE" down --remove-orphans 2>/dev/null || true
echo -e "${YELLOW}Services stopped${NC}"
else
echo ""
echo -e "${YELLOW}=== Step 5: Cleanup skipped (reused live stack) ===${NC}"
fi

exit $TEST_EXIT
