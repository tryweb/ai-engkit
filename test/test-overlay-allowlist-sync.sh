#!/usr/bin/env bash
set -uo pipefail

# ============================================================
# Overlay allowlist sync test (V1 <-> V2 host scripts)
# Usage: ./test/test-overlay-allowlist-sync.sh
#
# The domain-overlay allowlist policy (OVERLAY_ALLOWLIST_JQ) is deliberately
# mirrored between V1's upgrade.sh (main branch) and V2's upgrade-v2.sh
# (this branch), and both mirror the Admin resolver
# (src/admin/lib/compose-overlay.ts). A policy change must land in all three
# or the lines disagree on what an overlay may do.
#
# This test extracts the jq program from both shell scripts and requires
# byte-identical text. The Admin TypeScript side is covered by its own
# fixtures (src/admin/lib/compose-overlay.test.ts) plus the host end-to-end
# fixtures (test/test-overlay-v2-upgrade.sh).
#
# If the main branch is not fetched (shallow/single-branch CI checkout),
# the cross-branch half is SKIPPED — local consistency is still checked.
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
PASS=0
FAIL=0
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
pass() { PASS=$((PASS + 1)); echo -e "  ${GREEN}PASS${NC} $1"; }
fail() { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

extract_allowlist() {
    # $1 = file (or git show-able ref:path resolved by caller into a file)
    sed -n "/^OVERLAY_ALLOWLIST_JQ='/,/^'$/p" "$1"
}

# --- local consistency: defined once, actually used ---
V2_BLOCK="$WORK/allow-v2.jq"
extract_allowlist "$PROJECT_DIR/upgrade-v2.sh" > "$V2_BLOCK"
if [ -s "$V2_BLOCK" ]; then
    pass "upgrade-v2.sh carries an OVERLAY_ALLOWLIST_JQ block"
else
    fail "OVERLAY_ALLOWLIST_JQ block missing from upgrade-v2.sh"
fi
if grep -Fq 'jq -r "$OVERLAY_ALLOWLIST_JQ"' "$PROJECT_DIR/upgrade-v2.sh"; then
    pass "upgrade-v2.sh actually evaluates the allowlist (not a dead copy)"
else
    fail "OVERLAY_ALLOWLIST_JQ is never evaluated by upgrade-v2.sh"
fi

# --- cross-branch sync: main's upgrade.sh must carry the identical policy ---
if git -C "$PROJECT_DIR" rev-parse --verify --quiet "main:upgrade.sh" >/dev/null 2>&1; then
    git -C "$PROJECT_DIR" show "main:upgrade.sh" > "$WORK/upgrade-main.sh"
    V1_BLOCK="$WORK/allow-v1.jq"
    extract_allowlist "$WORK/upgrade-main.sh" > "$V1_BLOCK"
    if [ ! -s "$V1_BLOCK" ]; then
        fail "main:upgrade.sh has no OVERLAY_ALLOWLIST_JQ block to sync against"
    elif cmp -s "$V2_BLOCK" "$V1_BLOCK"; then
        pass "V1/V2 host allowlists are byte-identical"
    else
        fail "V1/V2 host allowlists diverged (diff below; port the change to both)"
        diff "$V1_BLOCK" "$V2_BLOCK" | head -20 || true
    fi
    if grep -Fq 'jq -r "$OVERLAY_ALLOWLIST_JQ"' "$WORK/upgrade-main.sh"; then
        pass "main:upgrade.sh actually evaluates the allowlist"
    else
        fail "main:upgrade.sh no longer evaluates OVERLAY_ALLOWLIST_JQ"
    fi
else
    echo -e "  ${YELLOW}SKIP${NC} main branch not fetched; cross-branch sync unchecked"
fi

echo ""
echo -e "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
