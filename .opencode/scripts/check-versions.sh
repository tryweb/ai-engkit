#!/usr/bin/env bash
# check-versions.sh — Compare Dockerfile pinned ARGs against latest upstream releases.
#
# Usage:
#   check-versions.sh [check|outdated|json] [--latest] [--apt] [--snapshot] [DOCKERFILE]
#
# Subcommands:
#   check     (default) full table with status per pin
#   outdated  only show pins with newer upstream (exit 1 if any)
#   json      machine-readable JSON output
#
# Flags (only affect check output):
#   --latest    include latest-tracked npm packages (codegraph, openspec)
#   --apt       check ubuntu:24.04 base image APT updates (requires docker)
#   --snapshot  diff against version-snapshot.json (saved with --snapshot-save)
#   --all       enable --latest + --apt + --snapshot
#   --snapshot-save  write version-snapshot.json after check
#
# Sources (kept in sync with .github/workflows/dependency-update.yml):
#   DOCKER_VERSION         → github:docker/docker             (strip "docker-" prefix)
#   COMPOSE_VERSION        → github:docker/compose
#   BUILDX_VERSION         → github:docker/buildx
#   GH_VERSION             → github:cli/cli
#   MARKSMAN_VERSION       → github:artempyanykh/marksman
#   LEANCTX_VERSION        → github:yvgude/lean-ctx
#   OPENCODE_VERSION       → npm:opencode-ai
#   OPENCODE_CLI_VERSION   → npm:<OPENCODE_CLI_PACKAGE> (cross-major switch;
#                            package selector ARG OPENCODE_CLI_PACKAGE,
#                            defaults to "opencode-ai"; e.g. "@opencode/cli").
#                            When a Dockerfile carries OPENCODE_CLI_VERSION,
#                            it SUPERSEDES the OPENCODE_VERSION row (skipped,
#                            never double-reported) — V1 Dockerfiles without it
#                            behave exactly as before.
#   OPENCHAMBER_VERSION    → npm:@openchamber/web
#
# Locked pair: OpenCode and OpenChamber majors must match (OpenChamber N.x runs
# only on OpenCode N.x — web@2.0.0 hard-pins @opencode/client@2.0.15 and shows a
# forced "update to OpenCode 2" screen when it finds a 1.x CLI). A pin may move
# to a NEW major only when the partner's candidate carries the SAME new major;
# otherwise the row is reported "blocked" (see pairing_blocked) and never counts
# as outdated, so the auto-update cannot ship a mispaired stack.
#   BUN_VERSION            → github:openchamber/openchamber  (derived: packageManager
#                            "bun@X.Y.Z" of package.json at the pinned OPENCHAMBER_VERSION
#                            git tag; "latest" means "required", never Bun's newest release)
#   PLAYWRIGHT_VERSION     → npm:playwright
#   PLAYWRIGHT_MCP_VERSION → npm:@playwright/mcp
#   GLAB_VERSION           → gitlab:gitlab-org/cli
#   GIT_GRAPH_VERSION      → github:MltStephane/openchamber-git-graph (tag-only:
#                            release view with tag fallback; Dockerfile pins the
#                            v-prefixed tag for `git clone --branch`, the checker
#                            compares with the v stripped)
#
# Note: set -u only (no -e). Individual lookup failures must not abort the run;
# each missing value is reported as "check_failed" and the script continues.
set -uo pipefail

DOCKERFILE="${DOCKERFILE:-Dockerfile}"
TIMEOUT="${CHECK_VERSIONS_TIMEOUT:-15}"

# V2-line mode: CHECK_V2_LINE=1 drops the OMO pin (D1: v2 carries no OMO
# runtime). Version pins stay single-sourced from the Dockerfile ARG defaults:
# the v2 compose file forwards bare build-arg keys, so compose_arg() returns
# empty for them and every lookup falls back to the Dockerfile (a host env
# override still wins at build time, but the checked-in default lives in one
# place). Default (unset/empty) = V1 behavior, byte-identical output to before.
V2_LINE="${CHECK_V2_LINE:-}"
COMPOSE_V2="${CHECK_COMPOSE_FILE:-docker-compose.v2.dev.yml}"

# compose_arg NAME → value from "- NAME=value" / "- NAME=${NAME:-default}"
# lines in the v2 compose file; empty for bare "- NAME" passthrough keys
# (intentional: the Dockerfile default is authoritative) or when absent.
compose_arg() {
    local name="$1" line val
    line=$(grep -E "^[[:space:]]*-[[:space:]]*${name}=" "$COMPOSE_V2" 2>/dev/null | head -1) || true
    [[ -z "$line" ]] && return 0
    val="${line#*=}"
    val="$(printf '%s' "$val" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    if [[ "$val" =~ ^\$\{${name}:-(.*)\}$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf '%s' "$val"
    fi
}

# Effective pin: v2-overridden ARGs resolve from the compose file first.
effective_pinned() {
    local name="$1" val=""
    if [[ -n "$V2_LINE" ]]; then
        case "$name" in
            OPENCODE_CLI_PACKAGE|OPENCODE_CLI_VERSION|OPENCHAMBER_VERSION)
                val="$(compose_arg "$name")" ;;
        esac
    fi
    if [[ -z "$val" ]]; then
        val=$(awk -F= -v k="$name" '$0 ~ "^ARG "k"=" {print $2; exit}' "$DOCKERFILE") || true
    fi
    printf '%s' "$val"
}

# --- Flags ---
DO_LATEST=false
DO_APT=false
DO_SNAPSHOT=false
DO_SNAPSHOT_SAVE=false
SNAPSHOT_FILE="${CHECK_VERSIONS_SNAPSHOT:-version-snapshot.json}"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo " * $*"; }
ok()   { echo " + $*"; }
warn() { echo " ! $*"; }

strip_tag() {
    # Strip prefix twice: docker/docker tags look like "docker-v29.6.0" and need
    # both the "docker-" and the "v" stripped.
    printf '%s' "$1" | sed -E 's/^(docker-|v|client\/|api\/)//; s/^v//'
}

get_github_latest() {
    local repo="$1"
    if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
        echo "unknown"; return 0
    fi
    local tag
    tag=$(gh release view --repo "$repo" --json tagName --jq '.tagName' 2>/dev/null | head -1) || true
    [[ -z "$tag" ]] && { echo "unknown"; return 0; }
    strip_tag "$tag"
}

# Tag-only repos (no GitHub Releases, e.g. MltStephane/openchamber-git-graph):
# release view first, fall back to the newest tag.
get_github_tag_latest() {
    local repo="$1"
    if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
        echo "unknown"; return 0
    fi
    local tag
    tag=$(gh release view --repo "$repo" --json tagName --jq '.tagName' 2>/dev/null | head -1) || true
    if [[ -z "$tag" ]]; then
        tag=$(gh api "repos/${repo}/tags" --jq '.[0].name' 2>/dev/null | head -1) || true
    fi
    [[ -z "$tag" ]] && { echo "unknown"; return 0; }
    strip_tag "$tag"
}

get_npm_latest() {
    local pkg="$1"
    local ver
    ver=$(curl -fsSL --max-time "$TIMEOUT" "https://registry.npmjs.org/${pkg}/latest" 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get("version",""))' 2>/dev/null) || true
    [[ -z "$ver" ]] && { echo "unknown"; return 0; }
    echo "$ver"
}

get_gitlab_latest() {
    local project_path="$1"
    local encoded
    encoded=$(printf '%s' "$project_path" \
        | python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.stdin.read().rstrip(),safe=""))' 2>/dev/null) || { echo "unknown"; return 0; }
    local tag
    tag=$(curl -fsSL --max-time "$TIMEOUT" "https://gitlab.com/api/v4/projects/${encoded}/releases/permalink/latest" 2>/dev/null \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name",""))' 2>/dev/null) || true
    [[ -z "$tag" ]] && { echo "unknown"; return 0; }
    strip_tag "$tag"
}

# BUN_VERSION is a derived pin: the Bun release the pinned OPENCHAMBER_VERSION
# declares as packageManager ("bun@X.Y.Z") in its package.json. Fetch the raw
# package.json from github.com/openchamber/openchamber at that git tag, trying
# the bare tag first and the "v"-prefixed tag as fallback. Strict semver only;
# any fetch/parse/validation failure yields "unknown" (reported check_failed).
get_bun_required() {
    local oc_version
    oc_version="$(effective_pinned OPENCHAMBER_VERSION)" || true
    [[ -z "$oc_version" ]] && { echo "unknown"; return 0; }
    local base="https://raw.githubusercontent.com/openchamber/openchamber"
    local ver="" tag
    for tag in "$oc_version" "v$oc_version"; do
        ver=$(curl -fsSL --max-time "$TIMEOUT" "${base}/${tag}/package.json" 2>/dev/null \
            | python3 -c '
import json, sys, re
try:
    pm = json.load(sys.stdin).get("packageManager", "")
except Exception:
    pm = ""
if not isinstance(pm, str):
    pm = ""
m = re.fullmatch(r"bun@((?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)", pm)
print(m.group(1) if m else "")
' 2>/dev/null) || true
        [[ -n "$ver" ]] && break
    done
    [[ -z "$ver" ]] && { echo "unknown"; return 0; }
    echo "$ver"
}

# version_gt "current" "latest" → returns 0 if latest > current (i.e., outdated)
version_gt() {
    local current="$1" latest="$2"
    [[ -n "$current" && -n "$latest" && "$current" != "unknown" && "$latest" != "unknown" ]] || return 1
    [[ "$current" == "$latest" ]] && return 1
    local max
    max=$(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n1)
    [[ "$max" == "$latest" ]]
}

# major_of "2.0.0" → "2"; "1.18.32" → "1"; unparseable (empty/"unknown") → "unknown"
major_of() {
    local v="$1"
    [[ "$v" =~ ^[0-9]+ ]] && { printf '%s' "${BASH_REMATCH[0]}"; return 0; }
    printf '%s' "unknown"
}

# pairing_blocked <candidate> <pinned> <partner_candidate> → 0 when blocked
# The OpenCode/OpenChamber locked-pair guard: a pin may move to a NEW major only
# when the partner's candidate carries the SAME new major (a 2.x web frontend
# against a 1.x CLI is a broken stack). A candidate that stays within its own
# pinned major (patch/minor bump) is never blocked. An unverifiable partner
# ("unknown") is treated as absent — conservatively blocking a new-major candidate.
pairing_blocked() {
    local cand="$1" pinned="$2" partner="$3" cm pm sm
    cm="$(major_of "$cand")"
    pm="$(major_of "$partner")"
    [[ "$cm" == "$pm" ]] && return 1
    sm="$(major_of "$pinned")"
    [[ "$cm" != "$sm" ]]
}

# Effective OpenCode pin: OPENCODE_CLI_VERSION supersedes OPENCODE_VERSION
# when present (cross-major switch — the v2 flip is then a Dockerfile ARG
# change, not a script change). OPENCODE_CLI_PACKAGE selects the npm package
# (defaults to "opencode-ai"); OPENCODE_CLI_PACKAGE itself is never reported.
opencode_effective_row() {
    if awk '/^ARG OPENCODE_CLI_VERSION=/{found=1} END{exit !found}' "$DOCKERFILE" 2>/dev/null; then
        printf '%s' "OPENCODE_CLI_VERSION"
    else
        printf '%s' "OPENCODE_VERSION"
    fi
}

cli_package() {
    local pkg
    pkg="$(effective_pinned OPENCODE_CLI_PACKAGE)" || true
    [[ -z "$pkg" ]] && pkg="opencode-ai"
    printf '%s' "$pkg"
}

cli_package_for_row() {
    if [[ "${1:-}" == "OPENCODE_CLI_VERSION" ]]; then cli_package; else printf '%s' "opencode-ai"; fi
}

lookup() {
    case "$1" in
        DOCKER_VERSION)         get_github_latest "docker/docker" ;;
        COMPOSE_VERSION)        get_github_latest "docker/compose" ;;
        BUILDX_VERSION)         get_github_latest "docker/buildx" ;;
        GH_VERSION)             get_github_latest "cli/cli" ;;
        MARKSMAN_VERSION)       get_github_latest "artempyanykh/marksman" ;;
        OPENCODE_VERSION)       get_npm_latest "opencode-ai" ;;
        OPENCODE_CLI_VERSION)   get_npm_latest "$(cli_package)" ;;
        OPENCHAMBER_VERSION)    get_npm_latest "@openchamber/web" ;;
        BUN_VERSION)            get_bun_required ;;
        PLAYWRIGHT_VERSION)     get_npm_latest "playwright" ;;
        PLAYWRIGHT_MCP_VERSION) get_npm_latest "@playwright/mcp" ;;
        GLAB_VERSION)           get_gitlab_latest "gitlab-org/cli" ;;
        LEANCTX_VERSION)        get_github_latest "yvgude/lean-ctx" ;;
        GIT_GRAPH_VERSION)       get_github_tag_latest "MltStephane/openchamber-git-graph" ;;
        OPENSPEC_VERSION)        get_npm_latest "@fission-ai/openspec" ;;
        CODEGRAPH_VERSION)       get_npm_latest "@colbymchenry/codegraph" ;;
        *)                      echo "unknown" ;;
    esac
}

source_label() {
    case "$1" in
        DOCKER_VERSION)         echo "github:docker/docker" ;;
        COMPOSE_VERSION)        echo "github:docker/compose" ;;
        BUILDX_VERSION)         echo "github:docker/buildx" ;;
        GH_VERSION)             echo "github:cli/cli" ;;
        MARKSMAN_VERSION)       echo "github:artempyanykh/marksman" ;;
        OPENCODE_VERSION)       echo "npm:opencode-ai" ;;
        OPENCODE_CLI_VERSION)   echo "npm:$(cli_package)" ;;
        OPENCHAMBER_VERSION)    echo "npm:@openchamber/web" ;;
        BUN_VERSION)            echo "github:openchamber/openchamber" ;;
        PLAYWRIGHT_VERSION)     echo "npm:playwright" ;;
        PLAYWRIGHT_MCP_VERSION) echo "npm:@playwright/mcp" ;;
        GLAB_VERSION)           echo "gitlab:gitlab-org/cli" ;;
        LEANCTX_VERSION)        echo "github:yvgude/lean-ctx" ;;
        GIT_GRAPH_VERSION)       echo "github:MltStephane/openchamber-git-graph" ;;
        OPENSPEC_VERSION)        echo "npm:@fission-ai/openspec" ;;
        CODEGRAPH_VERSION)       echo "npm:@colbymchenry/codegraph" ;;
        *)                      echo "?" ;;
    esac
}

# Dockerfile ARG values may reference other ARGs (${OTHER_ARG}, as Docker
# itself resolves at build time). Resolve them against the file's own ARGs
# (depth-guarded) so pins like OPENCODE_CLI_VERSION=${OPENCODE_VERSION}
# compare as real versions instead of literal "${...}" strings.
declare -A DOCKER_ARGS=()
while IFS='=' read -r _ak _av; do
    DOCKER_ARGS["$_ak"]="${_av:-}"
done < <(awk '/^ARG [A-Z_]+=/ { sub(/^ARG /, ""); print }' "$DOCKERFILE")
if [[ -n "$V2_LINE" ]]; then
    for _vk in OPENCODE_CLI_PACKAGE OPENCODE_CLI_VERSION OPENCHAMBER_VERSION; do
        _vv="$(compose_arg "$_vk")"
        [[ -n "$_vv" ]] && DOCKER_ARGS["$_vk"]="$_vv"
    done
    unset _vk _vv
fi
resolve_arg_refs() {
    local v="$1" guard=10
    while [[ "$v" =~ \$\{([A-Z_]+)\} ]] && (( guard-- > 0 )); do
        v="${v//\$\{${BASH_REMATCH[1]}\}/${DOCKER_ARGS[${BASH_REMATCH[1]}]:-}}"
    done
    printf '%s' "$v"
}

# Emit TSV rows: <NAME>\t<PINNED>\t<LATEST>\t<SOURCE>\t<STATUS>
# STATUS ∈ { current, outdated, blocked, check_failed }
#   blocked = OpenCode/OpenChamber major-parity guard held the bump back
#             (pairing_blocked); never counted as outdated.
collect_rows() {
    # The locked pair's statuses depend on each other's candidate, so resolve
    # both latest values and both candidates (latest-if-bumped, else pinned)
    # up front. BUN_VERSION derives from the PINNED OpenChamber tag and is
    # unaffected.
    local oc_latest op_latest oc_pinned op_pinned oc_cand op_cand op_row
    op_row="$(opencode_effective_row)"
    oc_latest="$(lookup OPENCHAMBER_VERSION)"
    op_latest="$(lookup "$op_row")"
    oc_pinned="$(awk '/^ARG OPENCHAMBER_VERSION=/{ sub(/^ARG OPENCHAMBER_VERSION=/, ""); print; exit }' "$DOCKERFILE")"
    op_pinned="$(awk '/^ARG OPENCODE_VERSION=/{ sub(/^ARG OPENCODE_VERSION=/, ""); print; exit }' "$DOCKERFILE")"
    if [[ -n "$V2_LINE" && -n "${DOCKER_ARGS[OPENCODE_CLI_VERSION]:-}" ]]; then
        op_pinned="$(resolve_arg_refs "${DOCKER_ARGS[OPENCODE_CLI_VERSION]}")"
    fi
    oc_cand="$oc_pinned"; version_gt "$oc_pinned" "$oc_latest" && oc_cand="$oc_latest"
    op_cand="$op_pinned"; version_gt "$op_pinned" "$op_latest" && op_cand="$op_latest"

    while IFS=$'\t' read -r name pinned; do
        case "$name" in
            DOCKER_VERSION|COMPOSE_VERSION|BUILDX_VERSION|GH_VERSION|MARKSMAN_VERSION|OPENCODE_VERSION|OPENCODE_CLI_VERSION|OPENCHAMBER_VERSION|BUN_VERSION|PLAYWRIGHT_VERSION|PLAYWRIGHT_MCP_VERSION|GLAB_VERSION|LEANCTX_VERSION|OPENSPEC_VERSION|CODEGRAPH_VERSION|GIT_GRAPH_VERSION) ;;
            *) continue ;;
        esac
        # Superseded legacy row: only the effective OpenCode pin is reported.
        if [[ "$name" == "OPENCODE_VERSION" && "$op_row" == "OPENCODE_CLI_VERSION" ]]; then
            continue
        fi
        [[ -z "${pinned:-}" ]] && continue
        pinned="$(resolve_arg_refs "$pinned")"
        if [[ -n "$V2_LINE" ]]; then
            case "$name" in
                OPENCODE_CLI_VERSION|OPENCHAMBER_VERSION)
                    [[ -n "${DOCKER_ARGS[$name]:-}" ]] && pinned="$(resolve_arg_refs "${DOCKER_ARGS[$name]}")" ;;
            esac
        fi
        [[ -z "${pinned:-}" ]] && continue
        # GIT_GRAPH_VERSION pins the git tag verbatim (v-prefixed, e.g. v1.2.0)
        # because `git clone --branch` needs it; upstream lookups strip the v.
        # Compare on the stripped form so v1.2.0 vs 1.2.0 reports current.
        local pinned_cmp="$pinned"
        [[ "$name" == "GIT_GRAPH_VERSION" ]] && pinned_cmp="${pinned#v}"
        local latest source status partner_cand
        case "$name" in
            OPENCODE_VERSION|OPENCODE_CLI_VERSION) latest="$op_latest"; source="npm:$(cli_package_for_row "$name")" ;;
            OPENCHAMBER_VERSION) latest="$oc_latest"; source="npm:@openchamber/web" ;;
            *) latest="$(lookup "$name")"; source="$(source_label "$name")" ;;
        esac
        partner_cand=""
        [[ "$name" == "$op_row" ]] && partner_cand="$oc_cand"
        [[ "$name" == "OPENCHAMBER_VERSION" ]] && partner_cand="$op_cand"
        if [[ "$latest" == "unknown" ]]; then
            status="check_failed"
        elif [[ "$pinned_cmp" == "$latest" ]]; then
            status="current"
        elif [[ "$name" == "BUN_VERSION" ]]; then
            # Derived pin: exact match required — behind OR ahead is outdated.
            status="outdated"
        elif version_gt "$pinned_cmp" "$latest"; then
            if [[ -n "$partner_cand" ]] && pairing_blocked "$latest" "$pinned" "$partner_cand"; then
                status="blocked"
            else
                status="outdated"
            fi
        else
            status="current"
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$name" "$pinned" "$latest" "$source" "$status"
    done < <(awk '/^ARG [A-Z_]+=/ { sub(/^ARG /, ""); split($0, kv, "="); print kv[1] "\t" kv[2] }' "$DOCKERFILE")
}

cmd_check() {
    info "Dockerfile: ${DOCKERFILE}"
    info "Source: upstream releases (GitHub / npm / GitLab)"
    echo ""
    printf '%-22s %-12s %-12s %-32s %s\n' "PACKAGE" "PINNED" "LATEST" "SOURCE" "STATUS"
    printf '%-22s %-12s %-12s %-32s %s\n' "-------" "------" "------" "------" "------"

    local outdated=0 unknown=0 blocked=0
    while IFS=$'\t' read -r name pinned latest source status; do
        case "$status" in
            current)      marker="OK current" ;;
            outdated)     marker="UPDATE"; outdated=$((outdated + 1)) ;;
            blocked)      marker="BLOCKED"; blocked=$((blocked + 1)) ;;
            check_failed) marker="? check_failed"; unknown=$((unknown + 1)) ;;
            *)            marker="? unknown" ;;
        esac
        printf '%-22s %-12s %-12s %-32s %s\n' "$name" "$pinned" "$latest" "$source" "$marker"
    done < <(collect_rows)

    echo ""
    info "outdated: ${outdated}    blocked: ${blocked}    check_failed: ${unknown}"
}

cmd_outdated() {
    local count=0
    while IFS=$'\t' read -r name pinned latest source status; do
        [[ "$status" == "outdated" ]] || continue
        printf '%-22s %s → %s (%s)\n' "$name" "$pinned" "$latest" "$source"
        count=$((count + 1))
    done < <(collect_rows)
    if [[ "$count" -gt 0 ]]; then
        exit 1
    fi
    exit 0
}

cmd_json() {
    python3 -c '
import json, sys
out = {}
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line:
        continue
    parts = line.split("\t")
    if len(parts) != 5:
        continue
    name, pinned, latest, source, status = parts
    out[name] = {
        "pinned": pinned,
        "latest": latest,
        "source": source,
        "status": status,
    }
print(json.dumps(out, indent=2, ensure_ascii=False))
' < <(collect_rows)
}

# ── Latest-tracked packages (not in Dockerfile ARGs) ──

read_snapshot() {
    if [[ ! -f "$SNAPSHOT_FILE" ]]; then echo "{}"; return; fi
    cat "$SNAPSHOT_FILE" 2>/dev/null || echo "{}"
}



cmd_latest() {
    echo ""
    echo "--- Latest-tracked packages ---"
    printf '%-28s %-12s %-12s %-24s %s\n' "PACKAGE" "CURRENT" "PREVIOUS" "SOURCE" "STATUS"
    printf '%-28s %-12s %-12s %-24s %s\n' "-------" "-------" "--------" "------" "------"
    while IFS=$'\t' read -r name current prev source status; do
        [[ -z "$name" ]] && continue
        case "$status" in
            current)      marker="OK current" ;;
            changed)      marker="CHANGED" ;;
            check_failed) marker="? failed" ;;
            *)            marker="? unknown" ;;
        esac
        if [[ "$prev" == "-" || -z "$prev" ]]; then prev_display="--"; else prev_display="$prev"; fi
        printf '%-28s %-12s %-12s %-24s %s\n' "$name" "$current" "$prev_display" "$source" "$marker"
    done < <(check_latest_packages)
}

# ── APT updates (ubuntu:24.04 base image) ──

check_apt_updates() {
    if ! command -v docker >/dev/null 2>&1; then
        printf 'skipped\t0\tdocker not available\n'
        return
    fi
    docker pull ubuntu:24.04 --quiet >/dev/null 2>&1 || true
    local updates
    updates=$(docker run --rm ubuntu:24.04 bash -c 'apt-get update -qq 2>/dev/null && apt-get upgrade --just-print 2>/dev/null' 2>/dev/null | grep '^Inst ' || true)
    local count
    count=$(printf '%s\n' "$updates" | grep -c '^Inst ' 2>/dev/null || true)
    if [[ "${count:-0}" -eq 0 ]]; then
        printf 'up-to-date\t0\tAll packages are up to date\n'
        return
    fi
    local names
    names=$(printf '%s\n' "$updates" | awk '{print $2}' | head -20 | tr '\n' ', ' | sed 's/, $//')
    printf 'updates-available\t%s\t%s\n' "$count" "$names"
}

cmd_apt() {
    echo ""
    echo "--- APT updates (ubuntu:24.04 base image) ---"
    if ! command -v docker >/dev/null 2>&1; then
        warn "docker not available; skipping APT check"
        return
    fi
    printf '%-20s %-6s %s\n' "STATUS" "COUNT" "DETAILS"
    printf '%-20s %-6s %s\n' "------" "-----" "-------"
    while IFS=$'\t' read -r status count details; do
        [[ -z "$status" ]] && continue
        printf '%-20s %-6s %s\n' "$status" "$count" "$details"
    done < <(check_apt_updates)
}

# ── Snapshot diff & save ──

cmd_snapshot_diff() {
    local snapshot
    snapshot=$(read_snapshot)
    echo ""
    echo "--- Snapshot diff (${SNAPSHOT_FILE}) ---"
    if [[ "$snapshot" == "{}" ]]; then
        info "No previous snapshot found; use --snapshot-save to create one"
        return
    fi
    local ts
    ts=$(echo "$snapshot" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("timestamp","unknown"))' 2>/dev/null)
    info "Previous snapshot: $ts"
    local changed=false
    while IFS=$'\t' read -r name pinned latest source status; do
        [[ "$status" == "outdated" ]] || continue
        echo "  ! $name: $pinned -> $latest ($source)"
        changed=true
    done < <(collect_rows)
    if [[ "$DO_LATEST" == true ]]; then
        while IFS=$'\t' read -r name current prev source status; do
            [[ "$status" == "changed" ]] || continue
            if [[ "$prev" == "-" || -z "$prev" ]]; then prev_display="--"; else prev_display="$prev"; fi
            echo "  ~ $name: $prev_display -> $current (npm)"
            changed=true
        done < <(check_latest_packages)
    fi
    if [[ "$changed" == false ]]; then
        ok "No changes since last snapshot"
    fi
}

build_and_save_snapshot() {
    python3 -c '
import json, subprocess
dockerfile = "'"$DOCKERFILE"'"
pinned = {}
with open(dockerfile) as f:
    for line in f:
        if line.startswith("ARG "):
            line = line[4:].strip()
            if "=" in line:
                name, val = line.split("=", 1)
                pinned[name] = val
import urllib.request
def npm_latest(pkg):
    try:
        url = f"https://registry.npmjs.org/{pkg}/latest"
        resp = urllib.request.urlopen(url, timeout=10)
        data = json.loads(resp.read())
        return data.get("version", "unknown")
    except:
        return "unknown"
latest = {
    "CODEGRAPH_VERSION": npm_latest("@colbymchenry/codegraph"),
}
snapshot = {
    "timestamp": __import__("datetime").datetime.now(__import__("datetime").timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "pinned": pinned,
    "latest": latest,
}
with open("'"$SNAPSHOT_FILE"'", "w") as f:
    json.dump(snapshot, f, indent=2, ensure_ascii=False)
'
    info "Snapshot saved to $SNAPSHOT_FILE"
}

# ── Combined check output with optional sections ──

cmd_check_all() {
    cmd_check
    if [[ "$DO_LATEST" == true ]]; then cmd_latest; fi
    if [[ "$DO_APT" == true ]]; then cmd_apt; fi
    if [[ "$DO_SNAPSHOT" == true ]]; then cmd_snapshot_diff; fi
    if [[ "$DO_SNAPSHOT_SAVE" == true ]]; then build_and_save_snapshot; fi
}

# ── Main entry point ──

main() {
    local positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            check|outdated|json) cmd="$1"; shift ;;
            --latest) DO_LATEST=true; shift ;;
            --apt) DO_APT=true; shift ;;
            --snapshot) DO_SNAPSHOT=true; shift ;;
            --snapshot-save) DO_SNAPSHOT_SAVE=true; DO_SNAPSHOT=true; shift ;;
            --all) DO_LATEST=true; DO_APT=true; DO_SNAPSHOT=true; shift ;;
            -h|--help|help) sed -n '2,18p' "$0"; exit 0 ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    if [[ ${#positional[@]} -ge 1 ]]; then
        DOCKERFILE="${positional[0]}"
    fi
    if [[ ! -f "$DOCKERFILE" ]]; then
        die "Dockerfile not found: $DOCKERFILE"
    fi
    case "${cmd:-check}" in
        check)    cmd_check_all ;;
        outdated) cmd_outdated ;;
        json)     cmd_json ;;
        *)
            echo "Usage: $(basename "$0") [check|outdated|json] [--latest] [--apt] [--snapshot] [DOCKERFILE]" >&2
            exit 1
            ;;
    esac
}

main "$@"
