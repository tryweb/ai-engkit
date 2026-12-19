#!/usr/bin/env bash
# test-v1-to-v2-new-repo-target.sh — the V1 -> V2 switch (upgrade.sh --to-v2)
# must target the NEW V2 repository (tryweb/ai-engkit-v2), not the frozen
# old-repository v2 branch/image.
#
# Contract under test:
#   * V2_LINE_URL points at raw.githubusercontent.com/tryweb/ai-engkit-v2/main
#     (this also drives v2_fetch_cli, which seeds upgrade-v2.sh on the host).
#   * The default V2 image is ghcr.io/tryweb/ai-engkit-v2:latest; no
#     ghcr.io/tryweb/ai-engkit:v2 default remains anywhere in upgrade.sh.
#   * v2_normalize_image_ref() rewrites legacy operator refs:
#       ghcr.io/tryweb/ai-engkit:v2        -> ghcr.io/tryweb/ai-engkit-v2:latest
#       ghcr.io/tryweb/ai-engkit:v2.1.1    -> ghcr.io/tryweb/ai-engkit-v2:v2.1.1
#       ghcr.io/tryweb/ai-engkit-v2:v2     -> ghcr.io/tryweb/ai-engkit-v2:latest
#       ghcr.io/tryweb/ai-engkit-v2:v2.2.2 -> unchanged
#   * The on-disk V2 pair keeps the .v2 names in the dual-layout directory
#     (V1 rollback contract), while the downloaded upstream standard-name
#     base is bind-transformed to the .v2 sources by
#     v2_transform_compose_binds (idempotent; image lines untouched).
#   * V1's own lines are untouched: REPO_URL and resolve_pins still track
#     tryweb/ai-engkit (main).
#
# Exits 0 when all cases pass, 1 otherwise. Runs offline: functions are
# exercised by sourcing upgrade.sh (its entrypoint guard prevents main()).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPGRADE="$REPO_ROOT/upgrade.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  PASS $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }

[ -f "$UPGRADE" ] || { echo "ERROR: upgrade.sh not found: $UPGRADE" >&2; exit 2; }

bash -n "$UPGRADE" && pass "upgrade.sh parses" || fail "upgrade.sh fails bash -n"

# --- Static target assertions -------------------------------------------------
grep -Fq 'V2_LINE_URL="https://raw.githubusercontent.com/tryweb/ai-engkit-v2/main"' "$UPGRADE" \
  && pass "V2_LINE_URL targets the new repository main branch" \
  || fail "V2_LINE_URL does not target ai-engkit-v2/main"

grep -Fq 'V2_UPSTREAM_COMPOSE_FILE="docker-compose.yml"' "$UPGRADE" \
  && pass "upstream compose asset uses the standard name in the new repo" \
  || fail "V2_UPSTREAM_COMPOSE_FILE is not docker-compose.yml"

grep -Fq 'V2_COMPOSE_FILE="docker-compose.v2.yml"' "$UPGRADE" \
  && pass "on-disk V2 compose keeps the .v2 name (dual-layout rollback contract)" \
  || fail "V2_COMPOSE_FILE changed away from docker-compose.v2.yml"

grep -Fq 'V2_IMAGE_REF="${V2_IMAGE_REF:-ghcr.io/tryweb/ai-engkit-v2:latest}"' "$UPGRADE" \
  && pass "default V2 image is the new repository :latest channel" \
  || fail "default V2 image is not ghcr.io/tryweb/ai-engkit-v2:latest"

if grep -Fq 'ghcr.io/tryweb/ai-engkit:v2' "$UPGRADE"; then
  fail "a ghcr.io/tryweb/ai-engkit:v2 default remains in upgrade.sh"
else
  pass "no old-repository :v2 default remains in upgrade.sh"
fi

grep -Fq 'REPO_URL="https://raw.githubusercontent.com/tryweb/ai-engkit/main"' "$UPGRADE" \
  && pass "V1 self-update still tracks tryweb/ai-engkit main" \
  || fail "V1 REPO_URL was redirected away from main"

grep -Fq 'download "${V2_LINE_URL}/upgrade-v2.sh"' "$UPGRADE" \
  && pass "v2_fetch_cli seeds upgrade-v2.sh from the new repository" \
  || fail "v2_fetch_cli does not fetch upgrade-v2.sh via V2_LINE_URL"

grep -Fq 'opencode api credential.update' "$UPGRADE" \
  && pass "credential migration relabels auth-imported credentials to their registry note" \
  || fail "credential migration does not relabel imported credentials (credential.update missing)"

# --- v2_normalize_image_ref ---------------------------------------------------
normalize_case() {
  local label="$1" input="$2" expected="$3" actual
  actual="$(V2_IMAGE_REF="$input" bash -c \
    'source "$1"; v2_normalize_image_ref >/dev/null 2>&1; printf "%s" "$V2_IMAGE_REF"' \
    _ "$UPGRADE" 2>/dev/null)"
  if [ "$actual" = "$expected" ]; then
    pass "$label"
  else
    fail "$label (input='$input' expected='$expected' actual='$actual')"
  fi
}

normalize_case "old channel :v2 rewrites to new :latest" \
  "ghcr.io/tryweb/ai-engkit:v2" "ghcr.io/tryweb/ai-engkit-v2:latest"
normalize_case "old pin :v2.1.1 rewrites to new-repo :v2.1.1" \
  "ghcr.io/tryweb/ai-engkit:v2.1.1" "ghcr.io/tryweb/ai-engkit-v2:v2.1.1"
normalize_case "new channel :v2 rewrites to :latest" \
  "ghcr.io/tryweb/ai-engkit-v2:v2" "ghcr.io/tryweb/ai-engkit-v2:latest"
normalize_case "new pin :v2.2.2 is preserved" \
  "ghcr.io/tryweb/ai-engkit-v2:v2.2.2" "ghcr.io/tryweb/ai-engkit-v2:v2.2.2"
normalize_case "new :latest is preserved" \
  "ghcr.io/tryweb/ai-engkit-v2:latest" "ghcr.io/tryweb/ai-engkit-v2:latest"

# --- v2_transform_compose_binds ----------------------------------------------
SAMPLE="$WORK/docker-compose.yml"
cat > "$SAMPLE" <<'YAML'
services:
  ai-dev:
    image: ghcr.io/tryweb/ai-engkit-v2:${AI_ENGKIT_VERSION:-latest}
    env_file:
      - path: .env
        required: false
  ai-admin:
    image: ghcr.io/tryweb/ai-engkit-v2:${AI_ENGKIT_VERSION:-latest}
    volumes:
      - ./.env:/opt/ai-engkit/.env:rw
      - ./docker-compose.yml:/opt/ai-engkit/compose.yml:rw
      - ./admin-data-v2:/opt/ai-engkit/admin-data:rw
YAML

bash -c 'source "$1"; v2_transform_compose_binds "$2"' _ "$UPGRADE" "$SAMPLE" \
  && pass "bind transform runs" || fail "bind transform failed"

grep -Fq -- '- path: .env.v2' "$SAMPLE" \
  && pass "env_file source rewritten to .env.v2" || fail "env_file source not rewritten"
grep -Fq -- '- ./.env.v2:/opt/ai-engkit/.env:rw' "$SAMPLE" \
  && pass "admin env bind source rewritten to ./.env.v2 (target unchanged)" \
  || fail "admin env bind not rewritten"
grep -Fq -- '- ./docker-compose.v2.yml:/opt/ai-engkit/compose.yml:rw' "$SAMPLE" \
  && pass "admin compose bind source rewritten to ./docker-compose.v2.yml" \
  || fail "admin compose bind not rewritten"
grep -Fq 'ghcr.io/tryweb/ai-engkit-v2:${AI_ENGKIT_VERSION:-latest}' "$SAMPLE" \
  && pass "image lines untouched by the transform" || fail "image line altered by the transform"
if grep -Fq -- '- ./.env:' "$SAMPLE" || grep -Fq -- '- path: .env$' "$SAMPLE"; then
  fail "a standard-name bind source remains after the transform"
else
  pass "no standard-name bind source remains"
fi

SUM1="$(sha256sum "$SAMPLE" | cut -d' ' -f1)"
bash -c 'source "$1"; v2_transform_compose_binds "$2"' _ "$UPGRADE" "$SAMPLE"
SUM2="$(sha256sum "$SAMPLE" | cut -d' ' -f1)"
[ "$SUM1" = "$SUM2" ] \
  && pass "bind transform is idempotent" || fail "bind transform is not idempotent"

echo
echo "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
