#!/usr/bin/env bash
# Trigger-only startup adapter for the shared TypeScript agent-model reconciler.
# Policy lives in /opt/admin/lib/agent-model-reconciler.ts; this script only
# waits for provider readiness and invokes its CLI without breaking startup.
set -u

MANAGED_DIR="${HOME}/.config/openchamber/managed-opencode"
PROVIDER_WAIT_SECONDS="${PROVIDER_WAIT_SECONDS:-120}"

log() { echo "[agent-models] $*" >&2; }

basic_auth() {
  printf 'opencode:%s' "${OPENCODE_SERVER_PASSWORD:-}" | base64 -w0
}

# registry_entries - managed pid/port files, newest first, across every layout
# OpenChamber has used. <= 2.8.1 wrote a flat registry
# ($MANAGED_DIR/<pid>.json); 2.8.2 scopes entries per runtime
# ($MANAGED_DIR/web/<pid>.json, $MANAGED_DIR/desktop[-<id>]/<pid>.json), so a
# flat-only glob finds nothing and startup reconciliation silently waits out
# PROVIDER_WAIT_SECONDS (openchamber#2.8.2 registry move, 2026-12-02).
registry_entries() {
  local -a entries=()
  mapfile -t entries < <(
    find "${MANAGED_DIR}" -maxdepth 2 -type f -name '*.json' -printf '%T@ %p\n' 2>/dev/null \
      | sort -rn | cut -d' ' -f2-
  )
  printf '%s\n' "${entries[@]}"
}

# managed_endpoint - URL of the newest managed OpenCode server instance whose
# pid is still alive; falls back to a dead entry's port so a racing restart
# still resolves on the next poll.
managed_endpoint() {
  local file port pid fallback=""
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    port="$(jq -r '.port // empty' "$file" 2>/dev/null)" || continue
    [ -n "$port" ] || continue
    pid="$(jq -r '.pid // empty' "$file" 2>/dev/null)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      printf '%s\n' "http://127.0.0.1:${port}"
      return 0
    fi
    [ -n "$fallback" ] || fallback="http://127.0.0.1:${port}"
  done < <(registry_entries)
  [ -n "$fallback" ] || return 1
  printf '%s\n' "$fallback"
}

# wait_for_provider <timeout_seconds> - poll until provider endpoint answers (V2 /api/provider, V1 /provider); saves
# the JSON body to a temp file and echoes the endpoint on success.
wait_for_provider() {
  local timeout="${1:-120}" waited=0 endpoint provider_json auth
  auth="$(basic_auth)"
  while [ "$waited" -le "$timeout" ]; do
    if endpoint="$(managed_endpoint)"; then
      # /api/provider is location-scoped: activate $HOME/workspace first and
      # pass it, otherwise data:[] even when providers exist (2.8.2+).
      loc="$(printf '%s' "${HOME}/workspace" | jq -sRr @uri 2>/dev/null)" || loc=""
      if [ -n "$loc" ]; then
        curl -fsS -m 3 -H "Authorization: Basic ${auth}" -H "x-opencode-directory: ${loc}" "${endpoint}/api/location" >/dev/null 2>&1 || true
        provider_json="$(curl -fsS -m 3 -H "Authorization: Basic ${auth}" "${endpoint}/api/provider?location%5Bdirectory%5D=${loc}" 2>/dev/null || true)"
      else
        provider_json="$(curl -fsS -m 3 -H "Authorization: Basic ${auth}" "${endpoint}/api/provider" 2>/dev/null || true)"
      fi
      if [ -z "$provider_json" ]; then
        provider_json="$(curl -fsS -m 3 -H "Authorization: Basic ${auth}" "${endpoint}/provider" 2>/dev/null || true)"
      fi
      if [ -n "$provider_json" ] \
        && printf '%s' "$provider_json" | jq -e '((.data // .connected // []) | length) > 0' >/dev/null 2>&1; then
        printf '%s\n' "$provider_json" > "${TMPDIR:-/tmp}/agent-model-provider.$$.json"
        printf '%s\n' "$endpoint"
        return 0
      fi
    fi
    sleep 3
    waited=$((waited + 3))
  done
  return 1
}

wait_for_lifecycle() {
  local timeout="${1:-120}" waited=0 endpoint health_json auth
  auth="$(basic_auth)"
  while [ "$waited" -le "$timeout" ]; do
    if endpoint="$(managed_endpoint)"; then
      health_json="$(curl -fsS -m 3 -H "Authorization: Basic ${auth}" "${endpoint}/api/provider" 2>/dev/null || true)"
      if [ -n "$health_json" ] && printf '%s' "$health_json" | jq -e 'has("data") or has("connected")' >/dev/null 2>&1; then
        return 0
      fi
      health_json="$(curl -fsS -m 3 -H "Authorization: Basic ${auth}" "${endpoint}/global/health" 2>/dev/null || true)"
      if [ -n "$health_json" ] && printf '%s' "$health_json" | jq -e '.healthy == true' >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 3
    waited=$((waited + 3))
  done
  return 1
}

reconcile() {
  [ -n "${OPENCODE_SERVER_PASSWORD:-}" ] || {
    log "OPENCODE_SERVER_PASSWORD is not set; skipping startup reconciliation"
    return 0
  }

  # Container restarts kill the lock owner but preserve this volume-backed path.
  rm -rf "${HOME}/.cache/openchamber/agent-model-reconcile.lock"

  wait_for_lifecycle "$PROVIDER_WAIT_SECONDS" || {
    log "managed OpenCode lifecycle not ready after ${PROVIDER_WAIT_SECONDS}s (no registry entry with a port under ${MANAGED_DIR}); skipping startup reconciliation"
    return 0
  }

  local endpoint
  endpoint="$(wait_for_provider "$PROVIDER_WAIT_SECONDS")" || {
    log "/provider unavailable after ${PROVIDER_WAIT_SECONDS}s; skipping startup reconciliation"
    return 0
  }
  log "managed OpenCode endpoint ${endpoint} ready for reconciliation"

  if command -v bun >/dev/null 2>&1 \
    && [ -f /opt/admin/lib/agent-model-reconcile-cli.ts ]; then
    # Retry loop for transient restart/health failures (lifecycle is ~60s)
    attempts=0
    max_attempts=3
    while [ "$attempts" -lt "$max_attempts" ]; do
      if RECONCILE_STARTUP_NO_RESTART=1 bun run /opt/admin/lib/agent-model-reconcile-cli.ts; then
        return 0
      fi
      attempts=$((attempts + 1))
      if [ "$attempts" -lt "$max_attempts" ]; then
        log "reconciliation attempt $attempts failed, retrying in 30s..."
        sleep 30
        wait_for_lifecycle "$PROVIDER_WAIT_SECONDS" || log "lifecycle not ready before retry $((attempts+1))"
        wait_for_provider "$PROVIDER_WAIT_SECONDS" >/dev/null || log "provider not ready before retry $((attempts+1))"
      fi
    done
    log "reconciliation failed after $max_attempts attempts; scheduling deferred background retry in 60s"
    (
      sleep 60
      wait_for_lifecycle "$PROVIDER_WAIT_SECONDS" 2>/dev/null || true
      wait_for_provider "$PROVIDER_WAIT_SECONDS" >/dev/null 2>/dev/null || true
      # NOTE (v2 line): no post-reconcile sync — native heads are written
      # directly by Admin/routing (U1); the old sync_native_agent_overrides
      # OMO→native copy was deleted with the OMO path.
      if ! RECONCILE_STARTUP_NO_RESTART=1 bun run /opt/admin/lib/agent-model-reconcile-cli.ts; then
        log "deferred reconciliation also failed"
      fi
    ) &
    disown 2>/dev/null || true
  else
    log "reconciler CLI unavailable; skipping startup reconciliation"
  fi
  return 0
}

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/agent-model-health.sh"

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  reconcile || true
fi
