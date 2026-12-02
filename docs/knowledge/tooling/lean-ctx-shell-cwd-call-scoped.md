# ctx_shell cwd and cd are scoped to a single call — pass cwd every time

## Context

ai-engkit agents run shell commands through lean-ctx's `ctx_shell`, often across worktrees or subdirectories. Before lean-ctx 3.12.10, a `cwd` argument or a leading `cd` on one call leaked into the session: later calls (including other agents' calls sharing the connection) ran in the moved directory, and relative `ctx_read` / `ctx_patch` paths could resolve under the wrong directory.

This V2 environment does not load OMO; the isolation fix still applies to every `ctx_shell` caller sharing a connection.

## Problem

Relying on a "remembered directory" breaks: one agent's `ctx_shell(cwd=<worktree>)` (or leading `cd <worktree> && ...`) silently changed where the next command — yours or another agent's — ran. A path that worked a moment earlier could come back doubled (resolved under the worktree instead of the project root).

## Solution

1. Treat every `ctx_shell` call as directory-independent: pass `cwd` on each call that needs a non-default directory.
2. Reach another checkout by absolute path, or by a path relative to the project root.
3. Never `cd` in one call and assume the next call starts there.

## Why It Works

Since 3.12.10 (upstream #2262), the `cwd` argument and any leading `cd` apply to that call only; a call without `cwd` runs in the session's start directory, and relative read/patch paths always resolve under the project root. Directory state is no longer shared, so concurrent agents cannot move each other.

## Side Effects / Tradeoffs

- More verbose calls (repeat `cwd`), but deterministic.
- `cwd` outside the project root is refused by the path jail — use a project-relative path or `lean-ctx allow-path` (the user runs it in their own terminal). Upstream notes an asymmetry worth knowing: a leading `cd /tmp` inside the command can still run while the `cwd=/tmp` parameter is refused.
- Keep scratch work inside the workspace (the repo gitignores `.tmp/`, so workspace-local scratch files stay out of git); see the file-based script pattern in `.opencode/AGENTS.md.default`.

## Evidence

- Upstream: 3.12.10 release notes, "A `cwd` or `cd` in one ctx_shell call no longer moves every agent sharing the connection" (#2262).
- V2 pin: `Dockerfile` pins `ARG LEANCTX_VERSION=3.12.10`; on 2026-12-02 both `docker run --rm --entrypoint lean-ctx ai-engkit-ai-v2dev --version` and `docker exec ai-engkit-v2dev lean-ctx --version` reported `3.12.10`.
- MCP-level live verification (per-call `cwd` isolation across shared connections) is still pending on a 3.12.10-backed session in this environment — this agent shell itself still reports an older binary until its container is recreated.

## Related Files

- `.opencode/AGENTS.md.default` (`### Executing Shell Commands` — file-based script pattern)
- `docs/knowledge/tooling/lean-ctx-bash-c-permanent-block.md` (companion: shell gating)

## Tags

- lean-ctx
- ctx-shell
- cwd
- session-isolation
- lean-ctx-3.12.10
