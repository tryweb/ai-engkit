# V1 to V2 Copy-Based Switch

## Context

`upgrade.sh --to-v2` upgrades a V1 installation to the V2 line on the same host. The V2 stack uses disjoint `-v2` volumes and ports (8002/8082), so the switch copies V1 state into new volumes instead of moving it.

## Problem

An in-place upgrade risks destroying the only copy of user data (sessions, messages, routing, settings) if the V2 stack fails to boot. A failed upgrade must leave V1 restartable without a data restore.

## Solution

Copy, never move:

1. Gate on OMO→native migration (marker + `OMO_ENABLED=0` + plugin-free `opencode.json`), V2 image reachability, free V2 ports, no conflicting `v2_*-v2` volumes, sqlite3 availability, and disk headroom.
2. Back up compose/env/settings plus `routing.json` and a WAL-safe `opencode.db` snapshot (`sqlite3 .backup`, never raw `cp` of the live file).
3. Create `v2_*-v2` volumes by copying from `ai-engkit_*` (read-only bind mounts); snapshot the live DB again at switch time.
4. Bring up the V2 stack (`-p v2`), wait for admin `/healthz` and chamber `/`, then stop V1.
5. On any failure: `down` the V2 project and restart V1. V1 volumes were never written, so no data restore is needed.

Overlay-configured installs are refused (fail-closed) until overlay-aware switch lands.

## Why It Works

V1 remains the untouched source of truth throughout the switch, so rollback is a restart, not a restore. OpenCode 2.4.5 migrates V1 sessions (`session` → `session_v2`) on first boot with messages intact (verified: 3 sessions, 101 messages, `integrity_check: ok`).

## Side Effects / Tradeoffs

- Disk: needs room for a full V1 data copy plus the V2 image (~5 GB floor enforced by the gate).
- `migrate-to-native` is one-way; after rollback V1 stays on the native line.
- V1 caches and `omo-config` are intentionally not copied (V2 reseeds caches and drops the OMO mount).

## Evidence

- 195 live verification 2026-12-08: gate exit 0, V2 healthy (8002/8082 HTTP 200), all sessions/messages preserved, rollback restored V1 (8000/8080 HTTP 200).
- Fake-docker tests cover gate refuse/pass paths (OMO line, port conflict, image unreachable, volume conflict).

## Related Files

- `upgrade.sh` (`check_v2_readiness`, `v2_prepare_files`, `v2_create_volumes`, `v2_switch`, `v2_rollback`)
- `src/admin/routes/upgrade.ts` (`GET /api/upgrade/v2-readiness`)

## Tags

- v1-to-v2
- upgrade
- rollback
- opencode-db
- wal-snapshot
