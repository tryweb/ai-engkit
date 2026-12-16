# Host Disk-Full ENOSPC Crash-Loop (Small 27–77G Roots)

## Context

Prod validation hosts run on small roots (`.61/.62/.65`: 27G; `.215`: 77G).
Full disks crash-loop both V2 containers: the entrypoint runs `bun add`
(`BUN_PACKAGES`) and fails with `error: cannot write files: ENOSPC`, plus
`mkdir … /home/devuser/.config/lean-ctx: No space left on device`. Containers
show `Exited (1)` / `Restarting`, admin health goes dark, and every later
`docker pull` fails the same way.

## Problem

Two recurring space sinks, both upgrade-related:

1. **Stale version images.** Each release leaves a full ~4.6G `ai-engkit`
   image behind. Plain `docker image prune` (no `-a`) reclaims ~0B because
   tagged-but-unused images are not dangling — only `docker image prune -a`
   frees them (`.65`: 9.0G reclaimed; 91% → 57%).
2. **Duplicate pre-upgrade backups.** `backup_YYYYMMDD_*` dirs (~2.3G each on
   `.215`, ~400M each on `.65`) accumulate one per upgrade attempt on the
   same day. Same layout (`docker-compose.yml`, `openchamber-settings.json`,
   `opencode.db`, `routing.json`); only `opencode.db` differs (WAL state).

A transient variant: disk reads 100% *during* a pull (temp layers) while
settling to fine (~33–57%) right after — if `up -d` then fails, just retry
it; the temp is already gone.

## Solution

In order, stopping at the first that frees enough:

1. `docker image prune -a -f` — removes only images no container references
   (running *and* stopped containers pin theirs). Never touches volumes.
2. Dedup same-day `backup_*` dirs: `md5sum` all files, keep the **latest**,
   delete the rest (`.215`: 2 × 2.3G freed, 100% → 97% and containers
   recovered on next restart; `.65` pattern identical, left for approval).
3. `docker volume prune` / deleting `backups*` / workspace data: **ask first**
   — volumes may be V1 rollback material, backups are retention-managed.

Never `docker system prune -a` on these hosts blindly; never delete a
`backup_*` dir without comparing (keep latest).

## Why It Works

The entrypoint needs only a few MB of writable space to finish `bun add`;
once it completes, both containers stay up with no further intervention
(verified: `.215` recovered on restart count 16→running, admin healthy).
Image layers dominate because every version bump ships a full ~4.6G image
while the old tag stays referenced by nothing.

## Side Effects / Tradeoffs

- `image prune -a` also removes the previous version tag — rollback then
  needs a re-pull (network, not data loss: volumes untouched).
- Deleting older same-day backups narrows the rollback window to the kept
  copy + `backups-v2`; keep at least the latest and confirm the migration it
  covers already succeeded (check the live stack first).

## Evidence

- `.215` (77G, 100%): `du -d` showed 3 × 2.3G `backup_20261210_*` + 2.7G
  `backups-v2`; md5 identical except `opencode.db`; deleted the two older,
  kept `…034106`; containers recovered; later `df` 65%.
- `.65` (27G, 91%): images 18.2G total, 9.0G reclaimable; `prune -a` freed
  9.019G; v2.1.4 pull then succeeded.
- `.62`/`.195`: pull-time transient 100% with `Exited (1)` on both
  containers; disk already fine afterwards — plain `up -d` retry recovered
  them, no cleanup needed.
- `docker image prune -f` (no `-a`) on `.65`: `Total reclaimed space: 0B`.

## Related Files

- `upgrade.sh` — `--to-v2` backup creation (`backup_*` provenance)
- Host paths: `/opt/ai-engkit/backup_*`, `/opt/ai-engkit/backups-v2`
  (or `/home/jonathan/…` on `.215`-layout hosts)
- `docs/V1_TO_V2_UPGRADE_SOP.md` — retention notes

## Tags

- host-ops, disk, ENOSPC, crash-loop, docker-prune, backups, troubleshooting
