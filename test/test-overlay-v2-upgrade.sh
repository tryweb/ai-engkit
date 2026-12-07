#!/usr/bin/env bash
set -uo pipefail

# ============================================================
# V2 overlay-aware upgrade integration test (host path)
# Usage: ./test/test-overlay-v2-upgrade.sh
#
# Exercises upgrade-v2.sh with a fake docker/curl so the domain overlay
# workflow is verified without touching a real deployment:
#   - valid overlay: detect -> resolve -> backup -> stage -> validate ->
#     switch -> service-scoped recreate (ai-admin ai-dev only)
#   - invalid overlay (image field): refuse before changing anything
#   - path escape (../, /etc/passwd): refuse
#   - missing jq: refuse with install instructions
#   - no overlay: base-only behavior unchanged
#   - rollback from an overlay backup: overlay file + staged base restored,
#     recreate uses base+overlay
#   - make dry-run expands base+overlay flags when staged
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
PASS=0
FAIL=0
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
pass() { PASS=$((PASS + 1)); echo -e "  ${GREEN}PASS${NC} $1"; }
fail() { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

if ! command -v jq >/dev/null 2>&1; then
    echo -e "  ${YELLOW}SKIP${NC} overlay-v2-upgrade: jq is required"
    exit 0
fi
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    echo -e "  ${YELLOW}SKIP${NC} overlay-v2-upgrade: curl or wget is required"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"

# --- fake docker: canned config JSON, logged everything else ---
cat > "$BIN/docker" <<'FAKE_DOCKER'
#!/usr/bin/env bash
log="${FAKE_DOCKER_LOG:-/dev/null}"
joined=" $* "
n_f=$(printf '%s' "$joined" | grep -o '\-f ' | wc -l)
case "$joined" in
  *" config "*)
    if [ "$n_f" -le 1 ]; then
      [ -n "${FAKE_OVERLAY_JSON:-}" ] && printf '%s' "$FAKE_OVERLAY_JSON" || printf '%s' "$DEFAULT_OVERLAY_JSON"
    else
      [ -n "${FAKE_MERGED_JSON:-}" ] && printf '%s' "$FAKE_MERGED_JSON" || printf '%s' "$DEFAULT_MERGED_JSON"
    fi
    exit 0 ;;
  *" version "*) echo "Docker Compose version v2.30.0"; exit 0 ;;
  *" ps -q "*) exit 0 ;;
  *" --status running "*) printf 'ai-engkit-v2\nai-engkit-admin-v2\n'; exit 0 ;;
  *) echo "docker $*" >> "$log"; exit 0 ;;
esac
FAKE_DOCKER
chmod +x "$BIN/docker"

# --- fake curl: serve fixture assets by URL suffix ---
cat > "$BIN/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
url=""; dest=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) dest="$2"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
[ -n "$dest" ] || exit 0
case "$url" in
  *docker-compose.v2.yml)
    base="${FAKE_BASE_YML:-}"
    [ -n "$base" ] || base='services: {}'
    printf '%s' "$base" > "$dest" ;;
  *.env.v2.example) printf 'BACKUP_RETENTION=5\n# noop\n' > "$dest" ;;
  *) : > "$dest" ;;
esac
exit 0
FAKE_CURL
chmod +x "$BIN/curl"

DEFAULT_OVERLAY_JSON='{"name":"v2","services":{"ai-dev":{"command":null,"entrypoint":null,"environment":{"EXTRA_FOO":"bar"},"labels":{"owner":"domain"},"healthcheck":{"test":["CMD","true"]}}},"networks":{"ep_interop":{"external":true}}}'
DEFAULT_MERGED_JSON='{"name":"v2","services":{"ai-dev":{"image":"new-upstream"},"ai-admin":{"volumes":[{"type":"bind","source":"/host/extensions","target":"/opt/ai-engkit/extensions","read_only":true},{"type":"bind","source":"/host/admin-data-v2/upgrade-base.yml","target":"/opt/ai-engkit/compose-upgrade-base.yml","read_only":false}]}},"networks":{}}'
BASE_YML='services:
  ai-dev:
    image: new-upstream
  ai-admin:
    image: new-upstream
    volumes:
      - type: bind
        source: /host/admin-data-v2/upgrade-base.yml
        target: /opt/ai-engkit/compose-upgrade-base.yml
        read_only: false
      - type: bind
        source: /host/extensions
        target: /opt/ai-engkit/extensions
        read_only: true
'

make_install() {
  local d="$1" overlay_env="$2"
  mkdir -p "$d/extensions" "$d/admin-data-v2"
  cp "$PROJECT_DIR/upgrade-v2.sh" "$d/upgrade-v2.sh"
  printf 'services:\n  ai-dev:\n    image: old-domain\n' > "$d/docker-compose.v2.yml"
  printf 'services:\n  ai-dev:\n    image: prior-base\n' > "$d/admin-data-v2/upgrade-base.yml"
  printf 'services:\n  ai-dev:\n    environment:\n      FOO: bar\n' > "$d/extensions/ep.yml"
  {
    printf 'BACKUP_RETENTION=5\nCHAMBER_V2_PORT=8002\n'
    [ -n "$overlay_env" ] && printf 'AI_ENGKIT_COMPOSE_OVERLAY=%s\n' "$overlay_env"
  } > "$d/.env.v2"
}

run_upgrade() {
  local d="$1"
  (
    cd "$d" || exit 1
    PATH="$BIN:$PATH" SKIP_SYSTEM_CHECK=1 UPGRADE_SELF_UPDATED=1 AI_ENGKIT_SKIP_HOST_CHECK=1 \
      FAKE_DOCKER_LOG="$d/docker.log" FAKE_BASE_YML="$BASE_YML" \
      DEFAULT_OVERLAY_JSON="$DEFAULT_OVERLAY_JSON" DEFAULT_MERGED_JSON="$DEFAULT_MERGED_JSON" \
      bash "$d/upgrade-v2.sh" > "$d/out.log" 2>&1
  )
}

echo "== Overlay-aware V2 upgrade integration =="

# ── Valid overlay: stage, validate, back up, switch, scoped recreate ──
D="$WORK/valid"; make_install "$D" "ep.yml"
if run_upgrade "$D"; then
    pass "valid overlay upgrade exits 0"
else
    fail "valid overlay upgrade failed"; tail -5 "$D/out.log"
fi
[ -f "$D/admin-data-v2/upgrade-base.yml" ] && grep -q "new-upstream" "$D/admin-data-v2/upgrade-base.yml" \
    && pass "staged base switched into admin-data-v2/upgrade-base.yml" \
    || fail "staged base not switched"
grep -q "new-upstream" "$D/docker-compose.v2.yml" \
    && fail "base-only compose file should stay untouched in overlay mode" \
    || pass "docker-compose.v2.yml untouched in overlay mode"
BACKUP=$(find "$D" -maxdepth 1 -type d -name 'backup_v2_*' | sort | tail -1)
if [ -n "$BACKUP" ] && [ -f "$BACKUP/overlay/ep.yml" ] && [ -f "$BACKUP/overlay-reference.txt" ] \
    && [ -f "$BACKUP/compose-upgrade-base.yml" ]; then
    pass "backup holds overlay file, reference, and pre-upgrade base"
else
    fail "backup missing overlay artifacts"
fi
grep -Fq "up -d --force-recreate ai-admin ai-dev" "$D/docker.log" \
    && pass "recreate is service-scoped (ai-admin ai-dev)" \
    || fail "recreate was not service-scoped"
grep -Fq -- "-f ./admin-data-v2/upgrade-base.yml -f " "$D/docker.log" \
    && pass "recreate uses staged base + overlay" \
    || fail "recreate did not use staged base + overlay"

# ── Invalid overlay (image change): refuse before changing anything ──
D="$WORK/invalid"; make_install "$D" "ep.yml"
export FAKE_OVERLAY_JSON='{"services":{"ai-dev":{"image":"evil"}}}' FAKE_MERGED_JSON="$DEFAULT_MERGED_JSON"
if (cd "$D" && PATH="$BIN:$PATH" SKIP_SYSTEM_CHECK=1 UPGRADE_SELF_UPDATED=1 AI_ENGKIT_SKIP_HOST_CHECK=1 \
    FAKE_DOCKER_LOG="$D/docker.log" FAKE_BASE_YML="$BASE_YML" \
    DEFAULT_OVERLAY_JSON="$DEFAULT_OVERLAY_JSON" DEFAULT_MERGED_JSON="$DEFAULT_MERGED_JSON" \
    bash "$D/upgrade-v2.sh" > "$D/out.log" 2>&1); then
    fail "invalid overlay should refuse"
else
    pass "invalid overlay refused"
fi
unset FAKE_OVERLAY_JSON FAKE_MERGED_JSON
grep -q "unsupported ai-dev field" "$D/out.log" \
    && pass "rejection names the allowlist violation" \
    || fail "rejection reason not surfaced"
[ -n "$(find "$D" -maxdepth 1 -type d -name 'backup_v2_*')" ] \
    && pass "pre-upgrade backup kept as evidence" \
    || fail "refused upgrade should still keep its pre-upgrade backup"
[ ! -e "$D/admin-data-v2/upgrade-base.yml.staging" ] \
    && pass "staging file cleaned up after refusal" \
    || fail "staging file left behind after refusal"
grep -q "old-domain" "$D/docker-compose.v2.yml" \
    && pass "compose file untouched by refused upgrade" \
    || fail "compose file modified by refused upgrade"

# ── Path escape: refuse ──
D="$WORK/escape"; make_install "$D" "../escape.yml"
if (cd "$D" && PATH="$BIN:$PATH" SKIP_SYSTEM_CHECK=1 UPGRADE_SELF_UPDATED=1 AI_ENGKIT_SKIP_HOST_CHECK=1 \
    FAKE_DOCKER_LOG=/dev/null FAKE_BASE_YML="$BASE_YML" \
    bash "$D/upgrade-v2.sh" > "$D/out.log" 2>&1); then
    fail "path escape should refuse"
else
    pass "path escape (../) refused"
fi
D="$WORK/abspath"; make_install "$D" "/etc/passwd"
if (cd "$D" && PATH="$BIN:$PATH" SKIP_SYSTEM_CHECK=1 UPGRADE_SELF_UPDATED=1 AI_ENGKIT_SKIP_HOST_CHECK=1 \
    FAKE_DOCKER_LOG=/dev/null FAKE_BASE_YML="$BASE_YML" \
    bash "$D/upgrade-v2.sh" > "$D/out.log" 2>&1); then
    fail "absolute path outside extensions should refuse"
else
    pass "absolute path outside extensions refused"
fi

# ── Missing jq: refuse with instructions, no changes ──
D="$WORK/nojq"; make_install "$D" "ep.yml"
HIDEPATH="$WORK/nojq-bin"
mkdir -p "$HIDEPATH"
for tool in bash sh grep sed find sort cp mkdir chmod rm mv mktemp cut head tail wc sleep seq awk tr dirname basename pwd cat printf docker curl uname id df nproc date; do
    target="$(command -v "$tool" 2>/dev/null)" || continue
    ln -sf "$target" "$HIDEPATH/$tool"
done
if (cd "$D" && PATH="$HIDEPATH" SKIP_SYSTEM_CHECK=1 UPGRADE_SELF_UPDATED=1 AI_ENGKIT_SKIP_HOST_CHECK=1 \
    FAKE_DOCKER_LOG=/dev/null FAKE_BASE_YML="$BASE_YML" \
    bash "$D/upgrade-v2.sh" > "$D/out.log" 2>&1); then
    fail "missing jq should refuse"
else
    pass "missing jq refused"
fi
grep -q "jq is required" "$D/out.log" \
    && pass "refusal tells how to install jq" \
    || fail "refusal lacks jq instructions"

# ── No overlay: base-only behavior unchanged ──
D="$WORK/base"; make_install "$D" ""
if run_upgrade "$D"; then
    pass "base-only upgrade exits 0"
else
    fail "base-only upgrade failed"; tail -5 "$D/out.log"
fi
grep -q "new-upstream" "$D/docker-compose.v2.yml" \
    && pass "base-only path updates docker-compose.v2.yml" \
    || fail "base-only path did not update compose file"

# ── Rollback from an overlay backup ──
D="$WORK/rb"; make_install "$D" "ep.yml"
BACKUP_RB="$D/backup_v2_20261201_000000"
mkdir -p "$BACKUP_RB/overlay"
printf 'services:\n  ai-dev:\n    image: old-upstream\n' > "$D/docker-compose.v2.yml"
printf 'services:\n  ai-dev:\n    image: old-staged\n' > "$BACKUP_RB/compose-upgrade-base.yml"
printf 'services:\n  ai-dev:\n    environment:\n      FROMBACKUP: "1"\n' > "$BACKUP_RB/overlay/ep.yml"
printf 'ep.yml\n%s\n' "$D/extensions/ep.yml" > "$BACKUP_RB/overlay-reference.txt"
printf 'BACKUP_RETENTION=5\n' > "$D/.env.v2"
if (cd "$D" && PATH="$BIN:$PATH" SKIP_SYSTEM_CHECK=1 UPGRADE_SELF_UPDATED=1 AI_ENGKIT_SKIP_HOST_CHECK=1 \
    FAKE_DOCKER_LOG="$D/docker.log" FAKE_BASE_YML="$BASE_YML" \
    DEFAULT_OVERLAY_JSON="$DEFAULT_OVERLAY_JSON" DEFAULT_MERGED_JSON="$DEFAULT_MERGED_JSON" \
    bash "$D/upgrade-v2.sh" --rollback "$BACKUP_RB" > "$D/rb.log" 2>&1); then
    pass "--rollback exits 0 on overlay backup"
else
    fail "--rollback failed on overlay backup"; tail -5 "$D/rb.log"
fi
grep -q "FROMBACKUP" "$D/extensions/ep.yml" \
    && pass "rollback restores overlay file to its host path" \
    || fail "rollback did not restore overlay file"
grep -q "old-staged" "$D/admin-data-v2/upgrade-base.yml" \
    && pass "rollback restores staged base" \
    || fail "rollback did not restore staged base"
grep -Fq -- "-f ./admin-data-v2/upgrade-base.yml -f " "$D/docker.log" \
    && pass "rollback recreates with base+overlay" \
    || fail "rollback recreate missed overlay flags"

# ── make dry-run: overlay COMPOSE expansion ──
if command -v make >/dev/null 2>&1; then
    MD="$WORK/make"
    mkdir -p "$MD/admin-data-v2" "$MD/extensions"
    cp "$PROJECT_DIR/Makefile.v2" "$MD/Makefile"
    printf 'BACKUP_RETENTION=5\nAI_ENGKIT_COMPOSE_OVERLAY=ep.yml\n' > "$MD/.env.v2"
    printf 'services:\n  ai-dev:\n    image: staged\n' > "$MD/admin-data-v2/upgrade-base.yml"
    printf 'services:\n  ai-dev:\n    environment:\n      FOO: bar\n' > "$MD/extensions/ep.yml"
    if make -n -C "$MD" ps 2>/dev/null | grep -Fq -- "-f ./admin-data-v2/upgrade-base.yml -f ./extensions/ep.yml ps"; then
        pass "make expands base+overlay flags when staged"
    else
        fail "make did not expand base+overlay flags"
    fi
    rm -f "$MD/admin-data-v2/upgrade-base.yml"
    if make -n -C "$MD" ps 2>/dev/null | grep -Fq -- "-f docker-compose.v2.yml ps"; then
        pass "make falls back to base-only without staged base"
    else
        fail "make fallback broken"
    fi
else
    echo -e "  ${YELLOW}SKIP${NC} make dry-run: make not installed"
fi

echo ""
echo -e "PASS: $PASS  FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
