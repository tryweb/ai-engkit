# SOP: V1 to V2 Upgrade

Version: 1.0 | Applies to: V1 `v1.27.0`+ → V2 `v2.0.40`+ | Last verified: 2026-12-08 (hosts 195, 199)

## 1. Purpose

Move a production V1 installation (OpenCode 1.x, OMO or native line) to the
V2 line (OpenCode 2.x) on the same host with a verified rollback path.

## 2. Roles and responsibilities

| Role | Responsibility |
|---|---|
| Operator | Executes every step below on the Docker host; decides upgrade vs rollback |
| Approver | Approves the maintenance window (downtime only for `--reuse-ports`) and the final cutover |

The Admin UI only **reports** eligibility. It never performs the switch.

## 3. Prerequisites

- [ ] V1 installation healthy (`docker compose ps`, chamber + admin answering).
- [ ] Host has ≥ 5 GB free disk (upgrade copies all V1 data plus the V2 image).
- [ ] V2 image reachable: `docker manifest inspect ghcr.io/tryweb/ai-engkit:v2`.
- [ ] A host-level restore point exists (PVE/VM snapshot) for disasters the
      script cannot roll back (e.g. host disk failure mid-copy).
- [ ] Client impact assessed: default V2 ports are 8002/8082 (bookmarks,
      reverse proxy, firewall rules must move), unless `--reuse-ports` keeps
      8000/8080 with downtime.

## 4. Procedure

### Step 1 — Upgrade V1 to the bridge release

```bash
cd /opt/ai-engkit
./upgrade.sh   # normal V1 upgrade; brings --to-v2 capability (v1.27.0+)
```

### Step 2 — Migrate OMO to native (required, one-way)

1. Open Admin → agent line status. If it reports the OMO line, run the
   migration (`POST /api/openchamber/migrate-to-native` with `{confirm:true}`).
2. Confirm it reports `migrated: true`. This cannot be undone; the persisted
   model assignments carry over to `routing.json`.

Do NOT proceed on the OMO line: a V2 boot would silently drop every OMO model
assignment. `upgrade.sh --to-v2` refuses this state.

### Step 3 — Check eligibility

In Admin, `GET /api/upgrade/v2-readiness` must report `eligible: true`.
It blocks on: unmigrated line, unreachable V2 image, occupied V2 ports,
conflicting `v2_*-v2` volumes, or low disk.

### Step 4 — Run the switch (host only)

```bash
cd /opt/ai-engkit
./upgrade.sh --to-v2                                    # zero downtime (V1 stops after V2 is healthy)
./upgrade.sh --to-v2 --reuse-ports                      # V2 keeps 8000/8080; V1 stops first (downtime)
./upgrade.sh --to-v2 --auto-migrate                     # also run Step 2 automatically when needed
```
Flags combine: `--to-v2 --reuse-ports --auto-migrate` runs the whole flow
unattended (migration restarts ai-dev; sessions interrupt).

What the script does, in order:

1. Readiness gate (Step 3 checks, enforced).
2. Backup: compose/env/settings + `routing.json` + WAL-safe `opencode.db`
   snapshot into `backup_<TIMESTAMP>/`.
3. Copy (never move) V1 state into `v2_*-v2` volumes. A configured single
   overlay is validated against the V2 base and carried over.
4. Start the V2 stack (`-p v2`), wait for admin `/healthz` and chamber `/`
   (up to ~5 min), then stop V1.
5. On any failure: take V2 down and restart V1. V1 volumes were never
   written, so no data restore is needed.

### Step 5 — Verify (do not skip)

- [ ] `docker ps`: `ai-engkit-v2` + `ai-engkit-admin-v2` on the V2 image, healthy.
- [ ] Chamber + admin URLs answer HTTP 200.
- [ ] `opencode.db` opens cleanly; spot-check that recent sessions/messages
      are readable (V2 migrates `session` → `session_v2` on first boot).
- [ ] Agent models resolve to the expected (previously migrated) models.
- [ ] Point clients at the V2 ports (skip for `--reuse-ports`).

## 5. Rollback

**Automatic (switch failure):** the script stops V2 and restarts V1 itself.

**Manual (post-cutover problem):**

```bash
cd /opt/ai-engkit
docker compose --env-file .env.v2 -f docker-compose.v2.yml -p v2 down
docker compose up -d   # V1 restarts on untouched volumes
```

Then verify Step 5 checks against the V1 ports. V1 config/data were never
modified by the switch (except the one-way OMO→native migration in Step 2,
which stays migrated). If the host itself is damaged, restore the VM snapshot.

## 6. Troubleshooting

| Symptom | Cause | Action |
|---|---|---|
| `--to-v2` refuses: OMO line | Step 2 skipped | Complete migration first |
| `--to-v2` refuses: ports busy | V1 or another stack holds them | Default mode: free 8002/8082; reuse mode: ensure V1 stopped |
| `--to-v2` refuses: `v2_*-v2` volumes exist | Leftover half-created V2 stack | Verify no container uses them (`docker ps -a --filter volume=`), then remove |
| DB snapshot skipped/warned | ai-dev lacks sqlite3 | Helper-container fallback runs automatically (needs V2 image); if both fail, the switch refuses rather than proceed without a consistent copy |
| Overlay rejected | Violates single-overlay allowlist | Fix the overlay file; never bypass the allowlist |
| V2 unhealthy after switch | App/config issue | Script auto-rolls back; investigate logs before retrying |

## 7. Records

- Keep the `backup_<TIMESTAMP>/` directory until the next successful upgrade.
- Record: date, operator, V1→V2 versions, ports mode, verification results.
