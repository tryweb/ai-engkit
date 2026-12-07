# Fresh-Install E2E Evidence (install-v2.sh on Bare Host)

## Context

GA gate for v2: prove a bare host goes from zero to a working V2 production
stack via `install-v2.sh`. Exercised 2026-12-08 on `root@192.168.11.199`
(hostname `ai-engkit-v2-199`, Docker 29.9.3) after full teardown of the
previous 2-week-old stack.

## Problem

All prior gates ran against live/reused stacks (v2dev) or sandboxes with fake
docker. The bare-metal path — download assets from GitHub, generate
`.env.v2`, pull `ghcr.io/tryweb/ai-engkit:v2`, first boot — had only
theoretical coverage.

## Solution

Teardown, then pristine install, then endpoint verification:

1. Teardown old stack: `docker rm -f ai-engkit-v2 ai-engkit-admin-v2`,
   `docker volume rm v2_*` (12 volumes), `docker network rm v2_default`.
   (The old install dir `/opt/ai-engkit` was already gone; containers +
   volumes were the entire install.)
2. `mkdir -p /opt/ai-engkit`, copy in `install-v2.sh` (repo `v2` @ v2.0.39),
   run with `OPENCHAMBER_UI_PASSWORD` + `ADMIN_PASSWORD` in env
   (non-interactive; shell env > file > prompt).
3. Verify: chamber `/` 200, admin `/healthz` ok + `/login` renders +
   `POST /api/login` → `{"ok":true}`, `/api/status` (both running,
   restart 0), `/api/providers` (registry shape), `/api/agent-models`
   (shape ok).

## Why It Works

`install-v2.sh` is fully non-interactive when both passwords are preset, and
`fetch_assets` pulls compose + env example from the pushed `v2` branch, so
the binary under test is exactly what CI tagged.

## Side Effects / Tradeoffs

- `catalogAvailable: false` with empty catalog on a fresh box is BY DESIGN:
  `catalogAvailable = providerSnapshot.catalog.length > 0`
  (`src/admin/lib/agent-models.ts:562`); the live probe needs user provider
  keys, which a fresh install has none of. Routes return 409 and the
  dashboard treats it as unknown, not broken.
- Test passwords were passed in cleartext over LAN SSH (single-use, rotated
  immediately after: new login 200, old login 401). For stricter handling,
  pre-seed `.env.v2` instead of env-passing.
- Password rotation requires container recreate (`docker compose up -d`
  re-reads `.env.v2`); plain `docker restart` does NOT pick up env changes.

## Evidence

- Tests: install EXIT=0; chamber 200; admin healthz/login/api-login 200;
  status/providers/agent-models shapes verified 2026-12-08.
- Diagnostics: `docker ps` both Up (admin healthy); `restart_count: 0`.
- Docs / source references: `install-v2.sh` (prompt precedence L144+);
  `src/admin/lib/agent-models.ts:562` (catalogAvailable rule).

## Related Files

- `install-v2.sh`
- `upgrade-v2.sh`
- `test/test-v2-admin-integration.sh`

## Tags

- fresh-install
- e2e-evidence
- v2-GA-gate
