# Run `bun test src/` on the host, not inside v2dev

## Context

The `ai-engkit-v2dev` container carries a workspace copy at
`/home/devuser/workspace/ai-engkit` used for V2 cell checks
(`test/test-v2.sh`). The check-updates V2 gate also requires `bun test src/`.

## Problem

Running the suite via `docker exec` inside the container fails with
dependency-resolution errors even from the correct directory:

```
error: Cannot find package 'hono' from '/home/devuser/workspace/ai-engkit/src/admin/server.ts'
error: Cannot find package 'smol-toml' from '/home/devuser/workspace/ai-engkit/src/admin/lib/leanctx.test.ts'
```

39 tests fail / 39 errors — the container's workspace copy has no
`node_modules` (`package.json` is absent at that path), so every `hono`
route import fails to resolve. The failure looks like broken code but is
purely a stale-mount environment issue.

## Solution

Run the suite on the host checkout, where dependencies are installed:

```bash
cd /home/devuser/workspace/ai-engkit && bun test src/
```

Keep `docker exec ai-engkit-v2dev ...` for container-specific assertions
only (Chromium launch, `pw-mcp` resolution, OpenChamber HTTP) — i.e. the
`test/test-v2.sh` cells — never for the `bun test` suites.

## Why It Works

`bun test` resolves imports from `node_modules` relative to the checkout.
Only the host checkout has a complete install; the container's workspace
copy is a baked/stale snapshot without one. Testing where the dependencies
live removes the false failures without changing any source.

## Side Effects / Tradeoffs

- Host and container Bun versions can differ; if a failure reproduces only
  on one side, compare `bun --version` before blaming the code.
- The in-container failure mode (all `Cannot find package` errors, zero
  assertion failures) is the signature of this pitfall — assertion failures
  without import errors are real and must be investigated.

## Evidence

2026-12-16 check-updates run (glab 1.140.0, lean-ctx 3.12.20, openspec 2.4.1):

- `docker exec ai-engkit-v2dev ... bun test src/`: **767 pass, 39 fail,
  39 errors** — all `Cannot find package` import errors.
- Host `bun test src/`: **1522 pass, 10 skip, 0 fail** across 110 files.

## Related Files

- `test/test-v2.sh` (container-side V2 cells)
- `src/admin/server.ts` (first import to fail without `node_modules`)

## Tags

`testing` `bun` `v2` `v2dev` `dood` `environment`
