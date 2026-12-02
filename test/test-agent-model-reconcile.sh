#!/usr/bin/env bash
# Run: bash test/test-agent-model-reconcile.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/reconcile-agent-models.sh
source "${SCRIPT_DIR}/scripts/reconcile-agent-models.sh"

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "PASS $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
assert_eq() { # assert_eq <name> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected [$2] got [$3])"; fi
}

# Fixture: openai is in the catalog but NOT connected; opencode is connected.
FIXTURE="$(mktemp)"
cat >"$FIXTURE" <<'JSON'
{
  "all": [
    {"id": "openai", "models": {"gpt-5.6-luna-fast": {}, "gpt-5.6-sol": {}}},
    {"id": "opencode", "models": {"big-pickle": {}, "x-preview-f-free": {}, "hy3-free": {}}}
  ],
  "connected": ["opencode"]
}
JSON

# 1. Catalog must contain ONLY models from connected providers.
catalog_out="$(catalog_from_provider_json "$FIXTURE" | sort)"
expected_catalog="$(printf '%s\n' 'opencode/big-pickle' 'opencode/hy3-free' 'opencode/x-preview-f-free')"
assert_eq "connected-only catalog" "$expected_catalog" "$catalog_out"

available="$catalog_out"

for function_name in choose_model write_omo_model verify_runtime restart_managed_server; do
  if grep -q "^${function_name}()" "${SCRIPT_DIR}/scripts/reconcile-agent-models.sh"; then
    bad "removed ${function_name} definition"
  else
    ok "removed ${function_name} definition"
  fi
done

unset OPENCODE_SERVER_PASSWORD
skip_log="$(reconcile 2>&1)"
assert_eq "unset password skips reconciliation" \
  "0" "$?"
if [[ "$skip_log" == *"OPENCODE_SERVER_PASSWORD is not set; skipping startup reconciliation"* ]]; then
  ok "unset password logs skip"
else
  bad "unset password logs skip"
fi

if grep -q 'bun run /opt/admin/lib/agent-model-reconcile-cli.ts' \
  "${SCRIPT_DIR}/scripts/reconcile-agent-models.sh"; then
  ok "adapter references reconciler CLI"
else
  bad "adapter references reconciler CLI"
fi

if grep -q 'global/health' "${SCRIPT_DIR}/scripts/reconcile-agent-models.sh"; then
  ok "adapter waits for explicit lifecycle health"
else
  bad "adapter waits for explicit lifecycle health"
fi

# Managed registry discovery must survive OpenChamber layout changes:
# <= 2.8.1 wrote $MANAGED_DIR/<pid>.json, 2.8.2 writes
# $MANAGED_DIR/web/<pid>.json (and desktop*/... for the desktop runtime).
registry_home="$(mktemp -d)"
REG_DIR="$registry_home/.config/openchamber/managed-opencode"
mkdir -p "$REG_DIR/web"
live_pid=$$
dead_pid="$(sh -c 'echo $$')"

endpoint_for() { # endpoint_for <home>
  HOME="$1" bash -c 'source "$1" >/dev/null 2>&1; managed_endpoint' _ \
    "${SCRIPT_DIR}/scripts/reconcile-agent-models.sh" 2>/dev/null
}

write_entry() { # write_entry <path> <pid> <port>
  printf '{"pid": %s, "port": %s}\n' "$2" "$3" >"$1"
}

write_entry "$REG_DIR/flat.json" "$live_pid" 4567
assert_eq "flat registry (<= 2.8.1)" \
  "http://127.0.0.1:4567" "$(endpoint_for "$registry_home")"

rm -f "$REG_DIR/flat.json"
write_entry "$REG_DIR/web/scoped.json" "$live_pid" 4568
assert_eq "scoped registry (>= 2.8.2)" \
  "http://127.0.0.1:4568" "$(endpoint_for "$registry_home")"

write_entry "$REG_DIR/flat.json" "$live_pid" 4569
touch -d '2020-01-01 00:00:00' "$REG_DIR/flat.json"
assert_eq "newest entry wins across layouts" \
  "http://127.0.0.1:4568" "$(endpoint_for "$registry_home")"

write_entry "$REG_DIR/web/newer-dead.json" "$dead_pid" 4570
touch "$REG_DIR/web/newer-dead.json"
assert_eq "live pid preferred over newer dead entry" \
  "http://127.0.0.1:4568" "$(endpoint_for "$registry_home")"

rm -rf "$REG_DIR"
assert_eq "no registry entry yields no endpoint" \
  "" "$(endpoint_for "$registry_home")"
rm -rf "$registry_home"

rm -f "$FIXTURE"
echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
