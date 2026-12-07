#!/usr/bin/env bash
set -uo pipefail

# ============================================================
# install-v2 fetch_assets e2e (offline, file:// upstream stand-in)
# Usage: ./test/test-install-fetch-assets.sh
#
# Exercises the REAL fetch_assets() from install-v2.sh with
# REPO_URL pointed at a local file:// directory standing in for
# raw.githubusercontent.com, so no network is needed:
#   - compose + env example are fetched on first install
#   - upgrade-v2.sh is (re)downloaded every run (V1 parity: install.sh
#     always refreshes upgrade.sh), and left executable
#   - an existing .env.v2 (with passwords) is never overwritten
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
PASS=0
FAIL=0
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
pass() { PASS=$((PASS + 1)); echo -e "  ${GREEN}PASS${NC} $1"; }
fail() { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    echo -e "  ${YELLOW}SKIP${NC} install-fetch-assets: needs curl or wget"
    exit 0
fi

# Static contract: install must refresh upgrade-v2.sh like V1 refreshes upgrade.sh.
if grep -Fq 'download "$REPO_URL/upgrade-v2.sh" upgrade-v2.sh' "$PROJECT_DIR/install-v2.sh" \
    && grep -Fq 'chmod +x upgrade-v2.sh' "$PROJECT_DIR/install-v2.sh"; then
    pass "install-v2.sh refreshes upgrade-v2.sh (V1 parity)"
else
    fail "install-v2.sh does not refresh upgrade-v2.sh"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
UPSTREAM="$WORK/upstream"
SANDBOX="$WORK/sandbox"
mkdir -p "$UPSTREAM" "$SANDBOX"

# Fake upstream: the three fetchable assets, content = repo files.
cp "$PROJECT_DIR/docker-compose.v2.yml" "$UPSTREAM/docker-compose.v2.yml"
cp "$PROJECT_DIR/.env.v2.example" "$UPSTREAM/.env.v2.example" 2>/dev/null \
    || printf 'ADMIN_PASSWORD=\n' > "$UPSTREAM/.env.v2.example"
cp "$PROJECT_DIR/upgrade-v2.sh" "$UPSTREAM/upgrade-v2.sh"
printf '# stale\n' > "$SANDBOX/upgrade-v2.sh"

# Extract the real helpers + fetch_assets (same technique as
# entrypoint.d/02-init-config.test.sh).
{
    sed -n '17,27p' "$PROJECT_DIR/install-v2.sh"
    sed -n '/^download()/,/^}/p' "$PROJECT_DIR/install-v2.sh"
    sed -n '/^verify_bind_sources()/,/^}/p' "$PROJECT_DIR/install-v2.sh"
    sed -n '/^fetch_assets()/,/^}/p' "$PROJECT_DIR/install-v2.sh"
} > "$WORK/fetch.sh"

cat > "$WORK/run.sh" <<'RUNNER'
COMPOSE_FILE="docker-compose.v2.yml"
ENV_FILE=".env.v2"
ENV_EXAMPLE=".env.v2.example"
ADMIN_DATA_DIR="admin-data-v2"
# shellcheck disable=SC1091
source "$1/fetch.sh"
REPO_URL="file://$1/upstream"
cd "$1/sandbox"
fetch_assets
RUNNER

if ! bash "$WORK/run.sh" "$WORK" > "$WORK/fetch-out.log" 2>&1; then
    fail "fetch_assets failed against file:// upstream (see log)"
    cat "$WORK/fetch-out.log"
else
    pass "fetch_assets completes against file:// upstream"
fi

if [ -f "$SANDBOX/docker-compose.v2.yml" ] && [ -f "$SANDBOX/.env.v2" ]; then
    pass "compose + env example fetched on first install"
else
    fail "compose or env example missing after fetch_assets"
fi
if [ -x "$SANDBOX/upgrade-v2.sh" ] && ! grep -q "stale" "$SANDBOX/upgrade-v2.sh" \
    && cmp -s "$SANDBOX/upgrade-v2.sh" "$PROJECT_DIR/upgrade-v2.sh"; then
    pass "upgrade-v2.sh refreshed to latest and executable"
else
    fail "upgrade-v2.sh not refreshed to latest executable copy"
fi

# Second run: existing .env.v2 (passwords) must survive; upgrade refreshes.
printf '%s\n' 'ADMIN_PASSWORD=keepme' > "$SANDBOX/.env.v2"
printf '# stale again\n' > "$SANDBOX/upgrade-v2.sh"
if bash "$WORK/run.sh" "$WORK" > "$WORK/fetch-out2.log" 2>&1 \
    && grep -qx 'ADMIN_PASSWORD=keepme' "$SANDBOX/.env.v2" \
    && cmp -s "$SANDBOX/upgrade-v2.sh" "$PROJECT_DIR/upgrade-v2.sh"; then
    pass "rerun preserves .env.v2 passwords, still refreshes upgrade-v2.sh"
else
    fail "rerun clobbered .env.v2 or skipped upgrade-v2.sh refresh"
fi

echo ""
echo -e "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
