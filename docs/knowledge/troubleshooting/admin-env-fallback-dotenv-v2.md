# Admin resolveEnvPath Must Fall Back to .env When .env.v2 Is Not Mounted

## Context

The V2 line unified the admin env path on `/opt/ai-engkit/.env.v2`
(`resolveEnvPath()` in `src/admin/lib/env.ts`; see
`architecture/v2-env-file-routing.md`). The v2dev compose stack
(`docker-compose.v2.dev.yml`), however, hard-requires `.env` for both
services and mounts no `.env.v2` into the admin container.

## Problem

`resolveEnvPath()` returned `/opt/ai-engkit/.env.v2` unconditionally. On the
v2dev stack that file does not exist, so `readEnvFile()` returned `{}`, every
`getServerPassword()` returned null, and `GET /api/agent-models` reported
`catalogAvailable: false` with an empty catalog — even with a healthy managed
server, correct registry discovery, and correct location scoping. The UI
showed the same "model catalog unavailable" banner as a genuinely dead
provider path, masking a pure env-file routing bug. The integration log gave
no hint: login, `/api/status`, `/api/providers` all passed.

## Solution

- `resolveEnvPath()` prefers `/opt/ai-engkit/.env.v2` when it exists (regular
  file check via `envPathIsFile`), otherwise falls back to
  `/opt/ai-engkit/.env` — the file compose actually injected.
- Restart paths take the resolution through an injectable `resolveEnvFile`
  dep (`AdminRoutesDeps`, `RealRestartDeps` in `agent/commands.ts`) defaulting
  to `resolveEnvPath`, so tests pin the file explicitly instead of depending
  on which files exist on the host running the suite.

## Why It Works

Prod V2 mounts `.env.v2`, so the preferred path wins there unchanged. Dev/CI
checkouts carry only `.env`, so the fallback reads the same file compose
injected into the container — the single-filename-end-to-end property from
`v2-env-file-routing.md` holds in both contexts without an alias mount.

## Side Effects / Tradeoffs

- If both files exist (e.g. a stale `.env` beside a live `.env.v2`), `.env.v2`
  wins silently. That matches the documented V2 precedence.
- `envPathIsFile` returns false for DooD auto-created directory mounts
  (EISDIR guard), so a missing-file bind still falls back instead of crashing.

## Evidence

- 2026-12-06: admin container had `/opt/ai-engkit/.env` (with
  `OPENCODE_SERVER_PASSWORD`) but no `.env.v2`; `GET /api/agent-models`
  returned `{"catalogAvailable":false,"catalog":0}` while direct curls with
  the same password returned 3 providers / 62 models.
- After the fallback: integration test asserts snapshot live + catalog
  non-empty, all green; `bun test src/admin/` 1498 pass, 0 fail (including
  the two restart tests that previously depended on host FS state).

## Related Files

- `src/admin/lib/env.ts` (`resolveEnvPath`, `envPathIsFile`)
- `src/admin/routes/admin.ts` (`resolveEnvFile` dep)
- `src/admin/agent/commands.ts` (`RealRestartDeps.resolveEnvFile`)
- `src/admin/routes/admin.test.ts`, `src/admin/agent/commands-restart.test.ts`
  (pinned-file tests)
- `docs/knowledge/architecture/v2-env-file-routing.md` (uniform `.env.v2` design)

## Tags

- admin
- env-file-routing
- v2dev
- resolveEnvPath
- test-isolation
