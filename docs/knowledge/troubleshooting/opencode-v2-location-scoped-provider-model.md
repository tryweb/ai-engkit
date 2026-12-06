# OpenCode V2 Provider/Model Endpoints Are Location-Scoped

## Context

Admin agent-model code calls the managed OpenCode server's `/api/provider`
and `/api/model` to build the live model catalog. Calls were made without
any location, e.g. `GET /api/provider` with only basic auth.

## Problem

On OpenCode V2 these endpoints are location-scoped: without a known
`location[directory]` they return HTTP 200 with `data:[]` — indistinguishable
from "no providers connected" unless you know to look. The admin therefore
reported `catalogAvailable: false`, disabled model selection in the UI, and
startup reconciliation silently skipped (the "no provider" branch), even
though the same server with a location returned 3 providers and 62 models.

A bare `GET /api/location` without the `x-opencode-directory` header does not
activate anything; only a location request carrying a real directory boots
location services and makes subsequent provider/model reads resolve.

## Solution

- Activate a known project directory first: `GET /api/location` with header
  `x-opencode-directory: <url-encoded absolute path>` (e.g. `$HOME/workspace`).
- Pass the location on every provider/model read:
  `/api/provider?location%5Bdirectory%5D=<enc>` and the same for `/api/model`.
- The admin live-client scripts (`agent-model-live.ts`,
  `agent-model-reconciler.ts` `fetchCapabilityCatalog`) now do both steps;
  `scripts/reconcile-agent-models.sh` `wait_for_provider` does the same so
  boot no longer waits out the timeout on an empty catalog.

## Why It Works

OpenCode V2 boots location services lazily per directory. Activation registers
the directory as a known location; provider/model reads then resolve against
that location's config instead of the empty global scope. `$HOME/workspace`
always exists in the image, so it is a safe activation anchor even when the
target project directory is not yet known.

## Side Effects / Tradeoffs

- Every provider/model fetch costs one extra `/api/location` round trip (~ms).
- A cached 200 for an already-active location does not re-run plugin setup —
  test assertions that need fresh plugin `setup start` lines must activate a
  fresh unique directory per run, not reuse the workspace (see
  `openchamber-managed-registry-scope-move.md` evidence).

## Evidence

- 2026-12-06, managed OpenCode on `:46785`: `GET /api/provider` (no location)
  → `data:[]`; same endpoint with
  `?location%5Bdirectory%5D=%2Fhome%2Fdevuser%2Fworkspace%2Fai-engkit` →
  3 providers (`openai`, `opencode-go`, `opencode`), `/api/model` → 62 models.
- `/tmp`, `/home/devuser/workspace`, `/home/devuser` (unactivated at the time)
  all returned `data:[]`; after activating `$HOME/workspace`, the ai-engkit
  directory resolved.
- Fix verified by `test/test-v2-admin-integration.sh` new assertions (snapshot
  live + catalog non-empty) and `bun test src/admin/` 1498 pass.

## Related Files

- `src/admin/lib/agent-model-live.ts` (`buildManagedFetchScript` location flag)
- `src/admin/lib/agent-model-reconciler.ts` (`fetchCapabilityCatalog`)
- `scripts/reconcile-agent-models.sh` (`wait_for_provider` location activation)
- `docs/knowledge/troubleshooting/openchamber-managed-registry-scope-move.md`
  (registry half of the same outage)

## Tags

- opencode-v2
- api-location
- provider-catalog
- location-scoped
- admin
