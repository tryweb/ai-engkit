# lean-ctx `config validate` Segfaults on Symlinked config.toml (3.12.14; fixed in 3.12.15)

## Context

`entrypoint.d/02-init-config.sh` decides whether to wipe-and-reseed the
lean-ctx runtime config via `leanctx_runtime_config_is_malformed()`, which
runs `lean-ctx config validate`. The accompanying test
(`entrypoint.d/02-init-config.test.sh` `run_ensure`) pointed `XDG_CONFIG_HOME`
at a sandbox where `lean-ctx/config.toml` was a **symlink** to the fixture.

## Problem

`lean-ctx 3.12.14` segfaults on a symlinked config: **exit 139, stdout and
stderr completely empty**. A regular file with identical content validates
fine (`[OK] All 2 keys validated successfully`). The crash is
indistinguishable from a validation failure to callers that only check the
exit code — so the entrypoint treated healthy fixtures as "malformed" and
reseeded (wiping) them, and the test failed 3 of its lean-ctx asserts with no
diagnostic output.

Repro (verified in-container):

```sh
printf '%s\n' 'compression_level = "lite"' 'graph_index_max_files = 5000' > /tmp/real.toml
mkdir -p /tmp/lxtest/lean-ctx
ln -s /tmp/real.toml /tmp/lxtest/lean-ctx/config.toml
XDG_CONFIG_HOME=/tmp/lxtest lean-ctx config validate; echo "EXIT=$?"
# EXIT=139, no output at all
cp /tmp/real.toml /tmp/lxtest/lean-ctx/config.toml
XDG_CONFIG_HOME=/tmp/lxtest lean-ctx config validate; echo "EXIT=$?"
# [OK] All 2 keys validated successfully (...) EXIT=0
```

Layout pin present or not makes no difference (`layout pin: unpinned`
still validates OK for real files).

## Solution

- Product fail-safe (`02-init-config.sh`): an **empty-output** validate
  failure now returns 2 ("cannot determine") instead of 0 ("malformed"), so
  `ensure_leanctx_config` falls through to cleanup+backfill instead of
  backup+reseed. Genuine validation errors still carry message text and
  still trigger reseed.
- Test sandbox (`02-init-config.test.sh` `run_ensure`): use `cp` instead of
  `ln -sf` for the XDG config. Validate only predicates on that snapshot;
  all mutations use `LEANCTX_RUNTIME_CONFIG`, so the copy never goes stale.
- Upstream: filed as `yvgude/lean-ctx#2309` (open, no response at time of
  writing — fixed upstream in `3.12.15` (2026-12-08); the local fail-safe
  stands regardless as defense-in-depth.

## Why It Works

- A crashed validator proves nothing about the file; "cannot determine" is
  the only honest verdict, and backfill (line-deletes + append-missing-keys)
  is non-destructive on a file that may in fact be fine.
- The symlink was incidental test scaffolding, not a requirement — copying
  preserves the sandbox isolation the symlink was there for.

## Side Effects / Tradeoffs

- If `smol-toml` pre-parse is absent AND validate segfaults on a genuinely
  malformed file, the file now proceeds to backfill instead of reseed and
  stays malformed (but no data is wiped). The common path (bun parse catches
  malformed TOML first when `/opt/admin/node_modules/smol-toml` exists) is
  unaffected.
- If upstream fixes the segfault, the empty-output branch simply never
  fires; no cleanup needed. (Confirmed: fixed in 3.12.15 — migration-inside-
  migration recursion; fixed releases print a one-time "config migration
  paused" notice for out-of-$HOME symlink targets instead of crashing.
  Keep the branch: a silent crash is still "cannot determine", per upstream.)

## Upstream Fix (3.12.15, 2026-12-08)

- Root cause: config load runs a one-time format migration + write-back; the
  `allow_symlink_roots` lookup before writing through an out-of-$HOME symlink
  re-loaded the config and re-entered the same migration → stack overflow
  (Linux: bare SIGSEGV exit 139; macOS: "thread 'main' has overflowed its stack").
- Coordinated action: bump `Dockerfile` `ARG LEANCTX_VERSION` to `3.12.15`;
  no entrypoint logic change needed — fail-safe + `cp`-in-test stay as
  defense-in-depth. `LEAN_CTX_ALLOW_SYMLINK_ROOTS` / `allow_symlink_roots`
  only become usable for write-through from the fixed release on.

## Evidence

- Tests: `entrypoint.d/02-init-config.test.sh` green after the fix
  (previously failed silently in `assert_lite_config_is_valid_and_idempotent`
  with 7 reseed notices vs 4 expected); full `test-full.sh` 116 passed.
- Diagnostics: in-container A/B (symlink → 139 silent; copy → OK, 2 keys);
  `lean-ctx config validate -` also ignores stdin in 3.12.14 (validates the
  real config instead) — related stdin-contract change, same version.
- Docs / source references: `entrypoint.d/02-init-config.sh`
  `leanctx_runtime_config_is_malformed`; `yvgude/lean-ctx#2309`.

## Related Files

- `entrypoint.d/02-init-config.sh`
- `entrypoint.d/02-init-config.test.sh`
- `docs/knowledge/tooling/lean-ctx-3.12.14-shell-verification.md`
- `docs/knowledge/tooling/lean-ctx-config-validated-defaults.md`

## Tags

- lean-ctx
- segfault
- config-validate
- symlink
- upstream-bug
