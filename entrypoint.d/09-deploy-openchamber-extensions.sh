#!/usr/bin/env bash
# Deploy the baked OpenChamber Git Graph extension into the OpenChamber data
# dir and register it (extensions.json) with its service capability pre-granted.
#
# The baked copy at /opt/openchamber/extensions/git-graph is authoritative for
# shipped versions: an active install is re-synced on every boot so image
# upgrades take effect on recreate. Registration is merged additively with jq
# (atomic tmp+mv) and never removes user entries.
#
# An explicit user removal (Settings -> Extensions -> Remove) is respected:
# once this script has deployed (marker file present), a later boot that finds
# git-graph absent from the store is treated as "user removed" and is not
# re-registered. Fresh installs (no marker, no registration) get the extension.
#
# Mirrors the verified-good manual install state:
#   paths: [<data>/extensions/git-graph]  (folder installs carry no `sources` entry)
#   capabilityGrants: {"git-graph": ["service"]}
#   capabilityScopes: {"git-graph": {"service": {"exec": ["git"], "sockets": []}}}
# (storageIds are left for OpenChamber's ensureGuestStorageIds to generate.)
set -euo pipefail

SRC="/opt/openchamber/extensions/git-graph"
DATA_DIR="${OPENCHAMBER_DATA_DIR:-$HOME/.config/openchamber}"
DEST="$DATA_DIR/extensions/git-graph"
STORE="$DATA_DIR/extensions.json"
DEPLOYED_MARKER="$DATA_DIR/extensions/.git-graph-baked"

if [ ! -d "$SRC" ]; then
  echo "OpenChamber extensions: $SRC missing; skipping git-graph deployment" >&2
  exit 0
fi

mkdir -p "$DATA_DIR/extensions"

store_has_git_graph() {
  [ -f "$STORE" ] && jq -e '.paths // [] | index($dest)' --arg dest "$DEST" "$STORE" >/dev/null 2>&1
}

if [ -f "$DEPLOYED_MARKER" ] && ! store_has_git_graph; then
  echo "OpenChamber extensions: git-graph was removed by the user; leaving uninstalled"
  exit 0
fi

# Sync the baked copy (rsync --delete keeps a stale data-dir copy from
# shadowing the pinned version after an image upgrade).
if command -v rsync >/dev/null 2>&1; then
  rsync -a --delete "$SRC/" "$DEST/"
else
  rm -rf "$DEST"
  cp -r "$SRC" "$DEST"
fi

# Additive registration merge; a corrupt store is left untouched (fail loudly,
# never silently ship reduced registration).
tmp="$(mktemp)"
if [ -f "$STORE" ]; then
  if ! jq -e . "$STORE" >/dev/null 2>&1; then
    echo "OpenChamber extensions: $STORE is not valid JSON; skipping registration (extension files are in place at $DEST)" >&2
    rm -f "$tmp"
    exit 1
  fi
  jq \
    --arg dest "$DEST" \
    '.paths = ((.paths // []) + [$dest] | unique)
     | .capabilityGrants = ((.capabilityGrants // {}) + {"git-graph": ["service"]})
     | .capabilityScopes = ((.capabilityScopes // {}) + {"git-graph": {"service": {"exec": ["git"], "sockets": []}}})' \
    "$STORE" > "$tmp"
else
  jq -n \
    --arg dest "$DEST" \
    '{paths: [$dest],
      capabilityGrants: {"git-graph": ["service"]},
      capabilityScopes: {"git-graph": {"service": {"exec": ["git"], "sockets": []}}}}' > "$tmp"
fi
mv "$tmp" "$STORE"
touch "$DEPLOYED_MARKER"
echo "OpenChamber extensions: git-graph deployed to $DEST and registered"
