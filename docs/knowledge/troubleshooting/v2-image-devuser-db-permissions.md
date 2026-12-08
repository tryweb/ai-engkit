# V2 Image Runs as devuser (DB Check Permissions)

## Context

The V2 runtime image (`ghcr.io/tryweb/ai-engkit:v2`) runs processes as `devuser` (uid 1000), not root. This matters whenever sqlite3 inside the image must open a database file supplied from the host or another volume.

## Problem

`docker run --rm --entrypoint sqlite3 -v <vol>:/d ... /d/b.db` fails with `unable to open database file` or `attempt to write a readonly database`, even when the volume mount itself is read-write.

## Solution

WAL mode needs write access to sibling `-wal`/`-shm` files, as the *image user*:

1. Ensure the DB file is readable by uid 1000 (e.g. `chmod 644` after copying out of a root-owned backup).
2. Ensure the containing directory is writable by uid 1000 (e.g. `chmod 777` on a scratch dir) so `-wal`/`-shm` can be created.
3. Prefer a scratch named volume over a host bind mount to avoid owner mismatch.

## Why It Works

The failure is never the mount — it is unix ownership: root-owned `0600` files (typical for backups) plus a root-owned directory block the devuser sqlite3 process twice (open, then WAL sidecars). Fixing both layers makes the check work without changing the backup.

## Side Effects / Tradeoffs

- The scratch copy must be deleted after the check; never loosen permissions on the real backup or live DB.
- `PRAGMA integrity_check` on a WAL snapshot is valid only because the snapshot came from `sqlite3 .backup`, not raw `cp`.

## Evidence

- 195 verification 2026-12-08: three successive failures (`unable to open`, then `readonly database`) resolved by file+dir permission fix; backup DB then reported `ok`, 3 sessions.

## Related Files

- `upgrade.sh` (`v2_create_volumes`, `backup_files` — snapshot path runs sqlite3 as the container user, unaffected)

## Tags

- v2
- sqlite
- opencode-db
- docker
- permissions
- troubleshooting
