#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# V2 Test Script — isolated V2 cells
# Usage: ./test/test-v2.sh [cell1|cell2|cell3|cell4|cell5|cell6|cell7|all]
# ============================================================

CHAMBER_V2DEV_PORT="${CHAMBER_V2DEV_PORT:-8003}"
ADMIN_V2DEV_PORT="${ADMIN_V2DEV_PORT:-8083}"
# Host that publishes the compose ports. CI runs on the Docker host itself, so
# "localhost" is correct there; a Docker-out-of-Docker shell must point this at
# the host (host.docker.internal) because published ports bind on the host
# namespace, not the dev container's.
CHAMBER_V2DEV_HOST="${CHAMBER_V2DEV_HOST:-localhost}"

# --------------------------------------------------
# Cell stubs — real assertions come later
# --------------------------------------------------

cell1() {
  echo "CELL cell1: no-OMO baseline"
  local repo_root compose
  repo_root="$(cd "$(dirname "$0")/.." && pwd)"
  compose="docker compose -f ${repo_root}/docker-compose.v2.dev.yml"

  $compose ps --status running --format '{{.Name}}' | grep -q '^ai-engkit-v2dev$'
  $compose ps --status running --format '{{.Name}}' | grep -q '^ai-engkit-admin-v2dev$'
  echo "PASS: V2 containers running"

  # Seed workspace through the daemon: host-path writes are invisible to the
  # V2 container under DooD, so `docker cp` (not cp into a bind) is required
  docker exec ai-engkit-v2dev rm -rf /home/devuser/workspace/.opencode/agents
  docker cp "${repo_root}/.opencode/agents" ai-engkit-v2dev:/home/devuser/workspace/.opencode/agents

  # Derive the expected CLI version from the Dockerfile default (the V2
  # compose file forwards bare build-arg keys, so the Dockerfile ARG is the
  # single source of truth; an explicit host env override still wins at build
  # time, but the test asserts the default path). Resolve one level of
  # ${OTHER_ARG} indirection the same way Docker does.
  local expected_cli _ref
  expected_cli="$(awk -F= '/^ARG OPENCODE_CLI_VERSION=/{print $2; exit}' "${repo_root}/Dockerfile")"
  case "$expected_cli" in
    '${'*'}')
      _ref="${expected_cli#\$\{}"; _ref="${_ref%\}}"
      expected_cli="$(awk -F= -v k="$_ref" '$0 ~ "^ARG "k"=" {print $2; exit}' "${repo_root}/Dockerfile")"
      ;;
  esac
  test -n "$expected_cli"
  docker exec ai-engkit-v2dev opencode --version 2>&1 | grep -qF "$expected_cli"
  echo "PASS: opencode ${expected_cli} in V2 container"
  docker exec ai-engkit-v2dev test ! -e /home/devuser/.bun/install/global/node_modules/7zip-bin/win
  echo "PASS: Windows-only 7-Zip executables excluded from Linux image"

  [ "$(docker exec ai-engkit-v2dev jq -c '.plugin' /home/devuser/.config/opencode/opencode.json)" = "[]" ]
  echo "PASS: opencode.json plugin-free"
  [ "$(docker exec ai-engkit-v2dev jq -r '.default_agent' /home/devuser/.config/opencode/opencode.json)" = "sisyphus" ]
  echo "PASS: opencode.json default_agent is sisyphus"
  docker exec ai-engkit-v2dev test ! -f /home/devuser/.omo/omo.jsonc
  echo "PASS: fresh V2 config did not create a legacy ~/.omo/omo.jsonc file"
  [ "$(docker exec ai-engkit-v2dev find /home/devuser/workspace/.opencode/agents -name '*.md' | wc -l)" -eq 12 ]
  echo "PASS: 12 native agents visible in V2 workspace"

  # librarian is the agent that looks up third-party docs; the entrypoint
  # registers context7 and allows it globally (see the cell2 config
  # assertions) — librarian uses the V2 `permissions` array and never mixes it
  # with the legacy V1 `permission` map.
  docker exec ai-engkit-v2dev grep -q 'action: context7_' /home/devuser/workspace/.opencode/agents/librarian.md
  echo "PASS: seeded librarian grants context7_* (v2 permissions array)"

  # Startup reconciliation is what activates an OpenCode location at boot on
  # 2.8.2+ (it also keeps agent models in sync). It went silent when OpenChamber
  # moved the managed process registry from
  # ~/.config/openchamber/managed-opencode/<pid>.json to .../web/<pid>.json
  # (2026-12-02): the reconciler waited out PROVIDER_WAIT_SECONDS and skipped,
  # which also starved the plugin-load check below. Guard the contract directly.
  local started count=0
  started="$(docker inspect -f '{{.State.StartedAt}}' ai-engkit-v2dev)"
  for _ in $(seq 1 30); do
    # grep -c, not grep -q: docker logs keeps streaming while we poll, so an
    # early grep exit sends SIGPIPE (exit 141) and `set -o pipefail` would
    # report a match as a failure. Let grep read to the end instead.
    count="$(docker logs --since "$started" ai-engkit-v2dev 2>&1 | grep -c '^\[agent-models\] reconciled:' || true)"
    if [ "${count:-0}" -ge 1 ]; then break; fi
    sleep 2
  done
  if [ "${count:-0}" -lt 1 ]; then
    echo "FAIL: startup agent-model reconciliation never reported 'reconciled:' since container start" >&2
    docker logs --since "$started" ai-engkit-v2dev 2>&1 | grep '\[agent-models\]' | tail -5 >&2 || true
    return 1
  fi
  echo "PASS: startup agent-model reconciliation ran (managed registry discovered)"

  # Baked V2 plugins: self-contained bundles shipped in the image and deployed
  # to the global OpenCode config plugins dir at boot (v2-plugin-bake.md).
  docker exec ai-engkit-v2dev test -f /opt/opencode/v2-plugins/b1-routing.js
  docker exec ai-engkit-v2dev test -f /opt/opencode/v2-plugins/m3-enforcer.js
  echo "PASS: baked v2 plugins present in image"
  for p in b1-routing m3-enforcer; do
    docker exec ai-engkit-v2dev test -f "/home/devuser/.config/opencode/plugins/$p.js"
  done
  echo "PASS: v2 plugins deployed to global plugins dir"

  # Prove they actually LOAD, not just deploy: each baked plugin appends
  # "setup start" to its log when OpenCode boots a location. OpenChamber
  # 2.8.2 stopped requesting a location at boot by itself, so request one on the
  # managed server exactly as OpenChamber does (GET /api/location with
  # x-opencode-directory) instead of racing boot. Truncate first so a volume
  # reused across boots cannot pass on a stale line.
  # NOTE: activate a FRESH unique directory every run, not the workspace. A
  # repeat request for an already-active location returns a cached 200 without
  # re-running plugin setup (observed: second activation of
  # /home/devuser/workspace in the same boot logged nothing for 60s), which
  # would make a re-run on the same boot fail. Every new location boots
  # location services and loads the global plugins, so a unique dir keeps the
  # assertion deterministic across re-runs.
  docker exec ai-engkit-v2dev sh -c '
    logdir=/home/devuser/.local/share/opencode/log
    : > "$logdir/b1-routing.log" 2>/dev/null || true
    : > "$logdir/m3-enforcer.log" 2>/dev/null || true
    registry=/home/devuser/.config/openchamber/managed-opencode
    port=""
    for f in $(find "$registry" -maxdepth 2 -type f -name "*.json" -printf "%T@ %p\n" 2>/dev/null | sort -rn | cut -d" " -f2-); do
      pid=$(jq -r ".pid // empty" "$f" 2>/dev/null)
      candidate=$(jq -r ".port // empty" "$f" 2>/dev/null)
      if [ -n "$candidate" ] && [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        port=$candidate
        break
      fi
    done
    [ -n "$port" ] || { echo "FAIL: no live managed OpenCode registry entry under $registry" >&2; exit 1; }
    freshdir=$(mktemp -d /tmp/v2-cell1-XXXXXX)
    encdir=$(printf "%s" "$freshdir" | sed "s|/|%2F|g")
    pw=$(printenv OPENCODE_SERVER_PASSWORD 2>/dev/null || true)
    [ -n "$pw" ] || pw=$(sed -n "s/^OPENCODE_SERVER_PASSWORD=//p" /home/devuser/.env 2>/dev/null | tail -1)
    if [ -n "$pw" ]; then
      curl -fsS -m 10 -H "Authorization: Basic $(printf "opencode:%s" "$pw" | base64 -w0)" \
        -H "x-opencode-directory: $encdir" \
        "http://127.0.0.1:$port/api/location" >/dev/null
    else
      curl -fsS -m 10 -H "x-opencode-directory: $encdir" \
        "http://127.0.0.1:$port/api/location" >/dev/null
    fi
    echo "activated fresh location $freshdir on managed OpenCode :$port"
  '
  echo "PASS: activated a fresh location on the managed OpenCode server"
  for p in b1-routing m3-enforcer; do
    loaded=0
    for _ in $(seq 1 30); do
      if docker exec ai-engkit-v2dev grep -q 'setup start' "/home/devuser/.local/share/opencode/log/$p.log" 2>/dev/null; then
        loaded=1
        break
      fi
      sleep 2
    done
    if [ "$loaded" -ne 1 ]; then
      echo "FAIL: $p plugin did not log 'setup start' within 60s of location activation (not loaded)" >&2
      return 1
    fi
    echo "PASS: $p plugin loaded (setup start logged)"
  done

  # Reachable base: the compose ports are published on the Docker host — that is
  # the local shell in CI, or $CHAMBER_V2DEV_HOST under Docker-out-of-Docker.
  # From a sibling container (DooD) the compose bridge gateway also answers.
  local base="" gw
  # Derive the gateway from ai-dev's own network attachment: the compose
  # project name (v2dev here, v2 for prod) decides the network name, so a
  # hardcoded name drifts. Fall back to the known project networks.
  gw="$(docker inspect ai-engkit-v2dev --format '{{range $k, $v := .NetworkSettings.Networks}}{{$v.Gateway}}{{end}}' 2>/dev/null | head -1)" || gw=""
  if [ -z "$gw" ]; then
    for net in v2dev_default v2_default; do
      gw="$(docker network inspect "$net" --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null)" || gw=""
      [ -n "$gw" ] && break
    done
  fi
  # Containers can be running before OpenChamber finishes starting.
  for _ in $(seq 1 30); do
    if curl -sf -m 2 -o /dev/null "http://${CHAMBER_V2DEV_HOST}:${CHAMBER_V2DEV_PORT}/"; then
      base="http://${CHAMBER_V2DEV_HOST}:${CHAMBER_V2DEV_PORT}"
      break
    elif [ -n "$gw" ] && curl -sf -m 2 -o /dev/null "http://${gw}:${CHAMBER_V2DEV_PORT}/"; then
      base="http://${gw}:${CHAMBER_V2DEV_PORT}"
      break
    fi
    sleep 1
  done
  if [ -n "$base" ]; then
    echo "PASS: OpenChamber responds at $base"
  else
    echo "FAIL: OpenChamber unreachable on ${CHAMBER_V2DEV_PORT}" >&2
    return 1
  fi

  # Browser payload: pw-mcp resolves the bundled Chromium at runtime and exits
  # 127 without it, so a browserless image must fail the gate. The image build
  # has its own fail-closed gate; this is the independent runtime check (mirrors
  # run-tests.sh's chromium assertions on the V1 line).
  local chromium
  chromium="$(docker exec ai-engkit-v2dev sh -c 'find /ms-playwright -type f -name chrome -path "*/chrome-linux64/*" 2>/dev/null | head -1')"
  [ -n "$chromium" ]
  echo "PASS: chromium binary present in /ms-playwright"

  docker exec ai-engkit-v2dev sh -c '
    chrome=$(find /ms-playwright -type f -name chrome -path "*/chrome-linux64/*" 2>/dev/null | head -1)
    [ -n "$chrome" ] && timeout 15 "$chrome" --headless --no-sandbox --disable-gpu --dump-dom about:blank 2>/dev/null | grep -q html
  '
  echo "PASS: chromium launches headless in V2 container"

  docker exec ai-engkit-v2dev pw-mcp --version >/dev/null 2>&1
  echo "PASS: pw-mcp resolves the bundled Chromium (exit 0)"
}

cell2() {
  echo "CELL cell2: v2 diagnostics without LSP (see trial/CELL2.md)"
  local repo_root compose
  repo_root="$(cd "$(dirname "$0")/.." && pwd)"
  compose="docker compose -f ${repo_root}/docker-compose.v2.dev.yml"

  $compose ps --status running --format '{{.Name}}' | grep -q '^ai-engkit-v2dev$'
  echo "PASS: ai-engkit-v2dev running"

  # 1. LSP block is marksman-only: v2 configures no language servers.
  # Upstream V2 accepts lsp but runs none, so this posture needs no entrypoint change.
  [ "$(docker exec ai-engkit-v2dev jq -c '.lsp | keys' /home/devuser/.config/opencode/opencode.json)" = '["marksman"]' ]
  echo "PASS: v2 lsp block is marksman-only (no language servers)"

  # 2. MCP config intact (presence, not runtime).
  [ "$(docker exec ai-engkit-v2dev jq -c '.mcp | keys | sort' /home/devuser/.config/opencode/opencode.json)" = '["codegraph","lean-ctx","playwright","servers"]' ]
  echo "PASS: v2 mcp block has codegraph/lean-ctx/playwright (+ servers)"

  # 2b. context7 is self-registered on the V2 line (no OMO to inject it):
  # remote transport, OAuth off, and allowed for every agent.
  docker exec ai-engkit-v2dev jq -e '.mcp.servers.context7 == {"type":"remote","url":"https://mcp.context7.com/mcp","oauth":false}' /home/devuser/.config/opencode/opencode.json >/dev/null
  echo "PASS: v2 registers mcp.servers.context7 (remote, oauth off)"
  docker exec ai-engkit-v2dev jq -e '.permissions | any(.action == "context7_*" and .effect == "allow")' /home/devuser/.config/opencode/opencode.json >/dev/null
  echo "PASS: v2 allows context7_* globally (no rule hides the tools)"

  # 2c. lean-ctx read-only tools are allowed for every agent (v2 has no OMO
  # runtime to steer sessions, so without an explicit allow the ctx_* tools
  # are not exposed in the session catalog). Shell-capable tools stay
  # per-agent (explore/sisyphus-class); assert they are NOT globally allowed
  # so research-only agents keep their posture.
  for tool in ctx_read ctx_search ctx_glob ctx_tree ctx_callgraph ctx_compose ctx_expand ctx_session; do
    docker exec ai-engkit-v2dev jq -e --arg t "lean-ctx_${tool}" '.permissions | any(.action == $t and .effect == "allow")' /home/devuser/.config/opencode/opencode.json >/dev/null
  done
  echo "PASS: v2 allows lean-ctx read-only tools globally (8 rules)"
  docker exec ai-engkit-v2dev jq -e '.permissions | any(.action == "lean-ctx_ctx_shell" or .action == "lean-ctx_shell" or .action == "lean-ctx_ctx_patch" or .action == "lean-ctx_ctx_call")' /home/devuser/.config/opencode/opencode.json >/dev/null && {
    echo "FAIL: shell-capable lean-ctx tools must not be globally allowed" >&2
    return 1
  } || true
  echo "PASS: v2 keeps lean-ctx shell-capable tools per-agent (no global grant)"

  # 3. Baked skills intact — karpathy-guidelines files ARE present in v2;
  # the v2 skill thread is scope/UI, not missing files.
  docker exec ai-engkit-v2dev test -f /home/devuser/.config/opencode/skills/karpathy-guidelines/SKILL.md
  echo "PASS: karpathy-guidelines symlinked in v2 global skills"

  # 4. Zero-install fallbacks present (yaml格 + Dockerfile格).
  docker exec ai-engkit-v2dev python3 -c 'import yaml' 2>/dev/null
  echo "PASS: python3+pyyaml present (yaml fallback)"
  docker exec ai-engkit-v2dev docker --version >/dev/null 2>&1
  echo "PASS: docker CLI present (docker build --check path)"

  # 5. E2E: seed minimal fixtures through the daemon (DooD-safe, same as cell1
  # agents seeding) and prove detection works without any language server.
  docker exec ai-engkit-v2dev mkdir -p /tmp/lsp-cell2
  printf 'key: value\n\tbad_indent: 1\n' | docker exec -i ai-engkit-v2dev sh -c 'cat > /tmp/lsp-cell2/sample.yaml'
  printf 'FROM ubuntu:24.04\nRUN apt-get update && apt-get install -y curl\n' | docker exec -i ai-engkit-v2dev sh -c 'cat > /tmp/lsp-cell2/Dockerfile'
  if docker exec ai-engkit-v2dev python3 -c "import yaml; yaml.safe_load(open('/tmp/lsp-cell2/sample.yaml'))" 2>/dev/null; then
    echo "FAIL: bad yaml parsed without error" >&2
    return 1
  fi
  echo "PASS: bad yaml detected (ScannerError path, no LSP server)"
  if ! docker exec ai-engkit-v2dev docker build --check -f /tmp/lsp-cell2/Dockerfile /tmp/lsp-cell2/ >/dev/null 2>&1; then
    echo "FAIL: docker build --check failed on clean fixture" >&2
    return 1
  fi
  echo "PASS: docker build --check runs in v2"

  # 6. Known gaps — recorded, not failed (CELL3.md §5 decides on demand).
  # NOTE: `command -v` is a shell builtin; probes MUST run under `sh -c`
  # (bare `docker exec ... command -v` always fails and would fake a SKIP).
  if docker exec ai-engkit-v2dev sh -c 'command -v biome' >/dev/null 2>&1; then
    echo "NOTE: biome present in v2 (covered by catalog, CELL3.md §5)"
  else
    echo "SKIP: biome absent in v2 (on-demand via BUN_PACKAGES, CELL3.md §5)"
  fi
  if docker exec ai-engkit-v2dev sh -c 'command -v pyright' >/dev/null 2>&1; then
    echo "NOTE: pyright present in v2 (covered by catalog, CELL3.md §5)"
  else
    echo "SKIP: pyright absent in v2 (on-demand via BUN_PACKAGES, CELL3.md §5)"
  fi
}

cell3() {
  echo "CELL cell3: v2 site diagnostics catalog (see trial/CELL3.md)"
  local repo_root compose catalog key check
  repo_root="$(cd "$(dirname "$0")/.." && pwd)"
  compose="docker compose -f ${repo_root}/docker-compose.v2.dev.yml"
  catalog="${repo_root}/.opencode/v2-diagnostics-catalog.json"

  $compose ps --status running --format '{{.Name}}' | grep -q '^ai-engkit-v2dev$'
  echo "PASS: ai-engkit-v2dev running"

  # 1. Catalog shape: 8 keys, every entry carries a valid kind.
  [ "$(jq -r '.tools | keys | length' "$catalog")" = "8" ]
  echo "PASS: catalog has 8 keys"
  [ "$(jq -r '[.tools[] | select(.kind != "global-executor" and .kind != "project-managed")] | length' "$catalog")" = "0" ]
  echo "PASS: every catalog entry has a valid kind"

  # 2. Enabled global-executors probe green in v2; checks driven by catalog itself.
  for key in $(jq -r '.tools | to_entries[] | select(.value.kind == "global-executor" and .value.enabled == true) | .key' "$catalog"); do
    check="$(jq -r ".tools[\"$key\"].check" "$catalog")"
    if ! docker exec ai-engkit-v2dev sh -c "$check" >/dev/null 2>&1; then
      echo "FAIL: catalog tool '$key' check failed: $check" >&2
      return 1
    fi
    echo "PASS: catalog tool '$key' present in v2"
  done

  # 3. Pinned version holds (typescript@5.8.3 — classic tsserver, NOT 7.x).
  if ! docker exec ai-engkit-v2dev tsc --version 2>&1 | grep -q "5.8.3"; then
    echo "FAIL: tsc version drift (expected 5.8.3)" >&2
    return 1
  fi
  echo "PASS: tsc pinned at 5.8.3 in v2"

  # 4. Default-OFF absent is a recorded decision, not a failure (cell2 SKIP idiom).
  for key in $(jq -r '.tools | to_entries[] | select(.value.kind == "global-executor" and .value.enabled == false) | .key' "$catalog"); do
    check="$(jq -r ".tools[\"$key\"].check" "$catalog")"
    if docker exec ai-engkit-v2dev sh -c "$check" >/dev/null 2>&1; then
      echo "NOTE: default-OFF tool '$key' present (unexpected)"
    else
      echo "SKIP: default-OFF tool '$key' absent in v2 (CELL3.md §5)"
    fi
  done

  # 5. ruff is project-managed: kind asserted, never installed globally by Apply.
  [ "$(jq -r '.tools.ruff.kind' "$catalog")" = "project-managed" ]
  echo "PASS: ruff is project-managed in catalog"
  if docker exec ai-engkit-v2dev command -v ruff >/dev/null 2>&1; then
    echo "NOTE: ruff present globally (unexpected)"
  else
    echo "SKIP: ruff not global in v2 (repo venv owns it, CELL3.md §2)"
  fi
}

cell4() {
  echo "CELL cell4 NOT-IMPLEMENTED"
}

cell5() {
  echo "CELL cell5 NOT-IMPLEMENTED"
}

cell6() {
  echo "CELL cell6 NOT-IMPLEMENTED"
}

cell7() {
  echo "CELL cell7 NOT-IMPLEMENTED"
}

# --------------------------------------------------
# Main — case dispatch
# --------------------------------------------------

main() {
  local target="${1:-all}"
  case "$target" in
    cell1) cell1 ;;
    cell2) cell2 ;;
    cell3) cell3 ;;
    cell4) cell4 ;;
    cell5) cell5 ;;
    cell6) cell6 ;;
    cell7) cell7 ;;
    all) cell1; cell2; cell3; cell4; cell5; cell6; cell7 ;;
    *) echo "Usage: $0 [cell1|cell2|cell3|cell4|cell5|cell6|cell7|all]" >&2; exit 1 ;;
  esac
}

main "$@"
