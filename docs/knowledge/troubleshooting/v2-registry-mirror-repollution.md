# V2 Registry File Re-Pollution by the Auth-Store Mirror

## Context

After `--to-v2` migration moves API keys from `provider-keys.json` into the
opencode v2 credential store, `upgrade.sh` prunes the migrated rows from the
V2 file copy. `collectProvidersMeta` (V1 path, `src/admin/lib/provider-meta.ts`)
contains a write-on-read "auth-store mirror": when the file registry is empty
for a provider but `auth.json` holds a key, it writes that key back into the
file (`note: "imported from auth store"`). On V2 stacks the store is the source
of truth, so every such write re-creates the duplicate rows Center shows.

## Problem

Pruned V2 registry files re-grew one row per Center/agent query cycle:

- v2.1.2 added a gate: skip the mirror when the store already holds creds for
  the provider. Shipped to hosts; files pruned to empty.
- Within an hour, `.61`/`.62` each re-grew exactly one `imported from auth store`
  row — created **after** the v2.1.2 upgrade (file `createdAt` 09:14/09:21 vs
  admin start 08:12/08:19). After the v2.1.3 rollout the same thing recurred
  on `.61`/`.62`/`.195` ~30s after restart, three rows at once on `.195`.

## Solution

Fail the mirror closed in stages:

1. v2.1.2: store reachable and non-empty for the provider → skip mirror.
   Covers the steady state, not the failure mode.
2. v2.1.3 (released, deployed to all six hosts): store unreachable (`null`
   map) + docker-socket volume marker (`hasV2DataVolume`) → skip mirror.
   **This failed on the actual write path** (see below) and was superseded.
3. v2.1.4 (released, deployed to all six hosts): null map → always skip
   (the v2 line only ever runs on V2 stacks, so null is transient; the
   docker-socket marker experiment was dropped). **Proved insufficient the
   same day**: `.61` re-grew one row **2s after an ai-dev start** — the store
   read had *succeeded* but returned *empty* data (server up, integrations
   not loaded yet), so the map was empty-but-non-null and walked through
   the gate.
4. Follow-up fix (committed locally as "treat empty store as unreachable",
   **not released** — hotfixed directly into `.61`/`.64` containers instead):
   `storeUnusable = readerWired && (v2map === null || v2map.size === 0)`.
   Empty store is treated exactly like unreachable store. Verified live:
   `.61`/`.64` restarted through the exact +2s window, file stayed 0 for
   3+ minutes with Center polling. Suite now 14 pass.

## Why It Works

Two stacked causes, both verified live:

- The writer is Center's `providers.list` polling, which runs `collectProvidersMeta()`
  with default deps **on ai-dev** (`src/admin/agent/commands.ts` dispatchQuery).
  Right after a restart the opencode API isn't ready, so the store read throws
  (or returns empty) → gate sees `null`/empty → legacy mirror fires. One
  transient window = one permanent file row.
- The v2.1.3 docker-socket marker cannot work on that path: the agent runs as
  uid 1000 (`devuser`), which is not in the `docker` group, so
  `docker volume ls` fails with `permission denied` on `unix:///var/run/docker.sock`
  (verified: exit 1 as uid 1000, `1` match as root on the same host). The marker
  misfires exactly when it is needed most. Any future liveness/stack check that
  must work agent-side has to avoid the docker socket (filesystem marker or
  no marker at all).

## Side Effects / Tradeoffs

- With fail-closed, a genuinely new key added to `auth.json` on a V2 stack
  will no longer auto-appear via the mirror while the store is unreachable;
  it appears on the next successful query (union) or after connecting it to
  the store, which is the correct V2 flow anyway.
- The pruned-orphan case (file key whose value is NOT in the store, e.g. a
  hand-deleted credential) is intentionally never pruned and never mirrored
  over: it stays file-only as a backup and stays selectable via the V1 path.
- `credential.list` returns plaintext values; the prune matcher compares by
  `(provider, value)` so only migrated rows are removed. Scope any manual
  prune the same way — never match by id or note alone (both namespaces
  collide across file/store: `k-*` vs `cred_*`).

## Evidence

- `.61`: file key `k-mxpx7j15` created 2026-12-16T09:21:00Z, admin v2.1.2
  started 08:19:26Z; `.62`: `k-mxpwyqpf` 09:14:10Z vs 08:12:58Z. Both values
  already in store → pruned again, back to 0, no regrowth since.
- v2.1.3 re-pollution: `.61` `k-mxpykgqv` 09:59:03Z vs admin start 09:58:39Z;
  `.62` +38s; `.195` three rows +34s after start. Local repro of the gate
  logic returns 6-row union correctly, proving the code path — not the merge
  logic — was at fault.
- v2.1.4 empty-map hole: `.61` `k-mxq287tr` created 11:41:30Z, ai-dev started
  11:41:28Z (+2s). Both running containers verified to contain the v2.1.4
  gate (`grep -c storeUnreachable` = 1, `storeUnusable` = 0) — the write went
  through the empty-map branch, not stale code.
- `docker exec ai-engkit-v2 id` → `uid=1000(devuser)`; `docker volume ls` as
  uid 1000 → `permission denied`; as root → lists `v2_opencode-data-v2`.
- Provider-meta suite 14/14 (incl. empty-map test) + `tsc --noEmit` clean.
- Hotfix drill (`.61`, `.64`): `docker cp` the fixed `provider-meta.ts` into
  **both** `ai-engkit-v2` and `ai-engkit-admin-v2` (both execute it), then
  plain `docker compose restart` — **never `recreate`/`up -d --force-recreate`**,
  which drops the container filesystem and loses the hotfix. Restart doubles
  as the verification: 3+ min through the post-start window, file stayed 0.

## Related Files

- `src/admin/lib/provider-meta.ts` — mirror gate, union overlay
- `src/admin/lib/provider-meta.test.ts` — fail-closed / legacy-mirror tests
- `src/admin/agent/commands.ts` — `providers.list` dispatch (agent-side writer),
  `beginProviderKeyCommand`, `finishKeySetActiveV2`
- `src/admin/lib/docker.ts` — socket client (admin-container scope only)
- `upgrade.sh` — `v2_migrate_credentials` prune (value-matched, `.bak` kept)

## Tags

- v2-migration, provider-keys, auth-store-mirror, fail-closed, union-overlay, center-duplicates, docker-socket-permissions, troubleshooting
