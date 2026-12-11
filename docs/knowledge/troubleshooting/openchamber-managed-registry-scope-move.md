# OpenChamber 2.8.2 Moved the Managed OpenCode Registry, Silently Disabling Startup Reconciliation

## Context

The V2 image runs `CMD openchamber serve && /opt/ai-engkit/scripts/reconcile-agent-models.sh && exec openchamber logs`. The adapter waits for the managed OpenCode server, then invokes the shared agent-model reconciler. OpenChamber writes a pid/port registry file for every managed OpenCode process; the adapter used that file to find the endpoint.

## Problem

After bumping `@openchamber/web` from 2.8.1 to 2.8.2 (commit `b6afd23`), CI run `46822688045` failed in `V2 Integration Tests`:

```text
FAIL: b1-routing plugin did not log 'setup start' within 60s (not loaded)
```

The container log dump showed the compose command, `daemon running`, and then nothing for 60 seconds — no `[agent-models]` output at all. Locally the same image reproduced it: OpenChamber served on :3000, the managed OpenCode server started, but no plugin ever ran `setup start`.

Two independent symptoms shared one cause:

1. **Startup reconciliation never ran.** `managed_endpoint()` globbed `~/.config/openchamber/managed-opencode/*.json`. Since 2.8.2, OpenChamber writes `~/.config/openchamber/managed-opencode/<scope>/<pid>.json` (`web/` for the server runtime, `desktop[-<id>]/` for the desktop runtime) and tags each entry with a matching `scope` field. The flat glob matched nothing, so `wait_for_lifecycle` polled silently for `PROVIDER_WAIT_SECONDS` (120s) and then logged `lifecycle not ready ... skipping startup reconciliation`.
2. **Plugins never loaded.** OpenCode V2 loads global plugins lazily, per location: `opencode serve` alone does not run plugin setup, and `/api/location` or any directory-scoped endpoint does. OpenChamber 2.8.2 issues no location request at boot; the boot-time activation seen on 2.8.1 came from the reconciler's provider/agent probes. With the adapter dead, nothing activated a location, so the baked plugins stayed unloaded — and because `openchamber logs` is chained after the adapter, no log lines appeared either.

## Solution

- `scripts/reconcile-agent-models.sh`: `managed_endpoint()` now discovers registry entries across every layout the app has used — `<dir>/*.json` (<= 2.8.1) and `<dir>/*/*.json` (>= 2.8.2, any runtime scope) — sorted newest first, preferring an entry whose `pid` is still alive and falling back to a dead entry's port so a racing restart resolves on the next poll. The lifecycle-timeout message now names the directory, and a successful wait logs `[agent-models] managed OpenCode endpoint <url> ready for reconciliation`.
- `test/test-agent-model-reconcile.sh`: added unit coverage for flat layout, scoped layout, newest-wins across layouts, live-pid preference over a newer dead entry, and "no registry entry yields no endpoint".
- `test/test-v2.sh cell1`: waits for the reconciler's `[agent-models] reconciled:` line since container start, then truncates the plugin logs and activates a fresh unique directory (`mktemp -d /tmp/v2-cell1-XXXXXX`) on the managed server directly (`GET /api/location` with `x-opencode-directory`, basic auth from `OPENCODE_SERVER_PASSWORD`) before waiting for `setup start`. A fresh directory is required, not the workspace: a repeat request for an already-active location returns a cached 200 without re-running plugin setup, so re-running cell1 on the same boot against the workspace would time out. This no longer depends on an implicit boot trigger and cannot pass on a stale log line from a reused volume.

## Why It Works

The registry file is the only advertised handoff between OpenChamber and external adapters; searching both layouts keeps the adapter working across the upstream move without pinning a single version. Preferring a live pid tolerates leftovers from an earlier runtime scope (for example a stale `web/` entry after switching to the desktop runtime). The explicit location request reproduces exactly what OpenChamber does on first use, so the plugin assertion still exercises the managed server and its managed config rather than a separate CLI process.

## Side Effects / Tradeoffs

- Startup reconciliation still runs before `openchamber logs`; a genuine absence of a managed endpoint still delays log streaming up to `PROVIDER_WAIT_SECONDS` (120s). The timeout message is now diagnosable instead of silent.
- `find -printf` requires GNU find (Ubuntu-based image); the adapter is not portable to BSD/musl images as written.
- cell1 now asserts the reconciler contract too, so a future registry move fails the cell with `startup agent-model reconciliation never reported 'reconciled:'` rather than only breaking plugins.
- The wait reads the whole `docker logs` stream with `grep -c`. `grep -q` is wrong here: the container keeps writing (`openchamber logs` streams), so an early grep exit makes `docker logs` fail with SIGPIPE (141), and `set -o pipefail` turns a real match into a failure. That produced a false negative on a restart with reused volumes even though `[agent-models] reconciled:` had been logged 31s after start.

## Evidence

- 2.8.1 (same container, same volumes, same settings) loaded both plugins ~4s after boot: `[b1-routing] 2026-12-02T07:02:35.928Z setup start`, with OpenCode log `location services booted directory=/home/devuser`.
- 2.8.2 boot produced no plugin log lines and no `location services booted` for the managed server; `docker inspect` showed the registry at `~/.config/openchamber/managed-opencode/web/449.json`.
- 2.8.2 with only the registry glob widened: `[agent-models] reconciled: changed=0 applied=0 failed=0` and both plugins loaded again.
- Forcing a location on 2.8.2 without the reconciler fix: `GET /api/location` (header `x-opencode-directory: %2Fhome%2Fdevuser%2Fworkspace`) returned 200 and wrote 28 `b1-routing` / 6 `m3-enforcer` log lines.
- `bash test/test-agent-model-reconcile.sh`: `pass=14 fail=0`.
- Fixed in CI run `46833017608` (`dafd5dd`): `V2 Integration Tests` green, cell log shows
  `PASS: startup agent-model reconciliation ran (managed registry discovered)`,
  `PASS: activated workspace location on the managed OpenCode server`, and both
  `PASS: <id> plugin loaded (setup start logged)`. Follow-up: the workspace
  activation was replaced with a fresh unique directory per run, because a
  repeat request for the already-active workspace location returns a cached
  200 without setup — re-running cell1 on the same boot timed out. Verified
  with two consecutive same-boot cell1 runs plus a fresh-restart run.

## Related Files

- `scripts/reconcile-agent-models.sh`
- `test/test-agent-model-reconcile.sh`
- `test/test-v2.sh` (cell1)
- `docs/knowledge/tooling/v2-plugin-bake.md`
- `docs/knowledge/tooling/openchamber-project-data-architecture.md`

## Tags

- openchamber-2.8.2
- managed-opencode
- process-registry
- startup-reconciliation
- plugin-load
- ci-cell1

## Follow-up 2026-12-06: shared discovery helper + location scoping + a third failure surface

The 2.8.2 fix covered only `scripts/reconcile-agent-models.sh`. The same flat
glob lived in five admin TS files that generate shell scripts at runtime —
all silently broken, but masked because startup reconciliation (now working)
kept pins fresh:

- `src/admin/lib/agent-model-live.ts` (`buildManagedFetchScript`,
  `buildRequestVerificationScript`, `buildRecentRequestScript`)
- `src/admin/lib/agent-model-history.ts`
- `src/admin/lib/model-probe.ts`
- `src/admin/lib/agent-model-reconciler.ts` (`fetchCapabilityCatalog`)
- `src/admin/lib/restart-ai-dev.ts` (kill path AND no-restart health wait)

A second, independent break hid behind the first: `/api/provider` and
`/api/model` are location-scoped and return `data:[]` for unknown locations,
so even a correct registry lookup yielded an empty catalog until the scripts
activate `$HOME/workspace` (`GET /api/location` with `x-opencode-directory`)
and pass `location[directory]` on every provider/model read.

A third surface surfaced during verification: `resolveEnvPath()` unconditionally
returned `/opt/ai-engkit/.env.v2`, which is not mounted on the v2dev compose
stack (it hard-requires `.env`). Every `getServerPassword()` returned null, so
the Admin API reported `catalogAvailable: false` even with a healthy managed
server. Fixed with a `.env` fallback plus an injectable `resolveEnvFile` dep in
the restart paths (`routes/admin`, `agent/commands`) so tests pin the file
instead of depending on the host FS.

All registry enumeration now flows through one helper family in
`src/admin/lib/agent-model-types.ts`: `managedRegistryFindShell(dir)` (raw
shell for `scripts/` reference), `managedRegistryFindTS(dir)` (escaped for TS
template literals), `managedRegistryLatestTS(dirExpr)` (newest-first + head).
The registry layout contract is asserted by
`test/test-v2-admin-integration.sh` (snapshot live + non-empty catalog + every
configured pin resolves in it), and `src/admin/lib/agent-model-reconciler.ts`
emits a `[agent-models] WARNING` line for `not_in_catalog` /
`provider_not_connected` / `no_usable_model` so the next retired model
(e.g. `opencode/beam-free`, replaced by policy with `opencode/tinsel-alpha-free`
on 2026-12-06) surfaces in startup logs instead of silently breaking a subagent.

## Follow-up 2026-12-12: `tinsel-alpha-free` retired, gate failed on the persisted pin

The next rotation arrived: `opencode/tinsel-alpha-free` disappeared from the
live catalog, so `test/test-v2-admin-integration.sh` failed with
`multimodal-looker: opencode/tinsel-alpha-free not in live catalog` while
`catalogAvailable` stayed true (41 models). This is upstream model data, not a
pinning regression — `OPENCODE_CLI_VERSION` was unchanged.

Repair path (dev volume only; no repo change):

1. `POST /api/agent-models` suggestions return no `multimodal-looker` entry
   while the catalog reports `incomplete_metadata`, so the policy cannot pick a
   vision model automatically.
2. Read capabilities from the managed server before choosing:
   `GET /api/model` (with `location[directory]`) and check
   `capabilities.input` includes `image`. `opencode-go/gpt-6-luna` qualifies.
3. `PUT /api/agent-models/multimodal-looker` with
   `{"chain":[{"model":"opencode-go/gpt-6-luna"}]}`. The write lands in
   `~/.config/opencode/opencode.json` + `routing.json` even when the response is
   `status: unverified` — the readiness probe races the managed-server restart
   and can report `provider opencode-go is not connected` transiently; re-read
   `/api/agent-models` and confirm `resolved.modelID` before retrying.
4. Re-run the gate; all Admin live checks pass.

Note: the `openai` provider is not connected on the V2 dev stack — the registry
exposes only `opencode` and `opencode-go`, so `openai/gpt-6-luna` must be
expressed as `opencode-go/gpt-6-luna` here.
