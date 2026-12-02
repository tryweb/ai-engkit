# ctx_shell cwd and cd are scoped to a single call — pass cwd every time

## Context

ai-engkit agents run shell commands through lean-ctx's `ctx_shell`, often across worktrees or subdirectories. Before lean-ctx 3.12.10, a `cwd` argument or a leading `cd` on one call leaked into the session: later calls (including other agents' calls sharing the connection) ran in the moved directory, and relative `ctx_read` / `ctx_patch` paths could resolve under the wrong directory.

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
- `cwd` outside the project root is refused by the path jail — use a project-relative path or `lean-ctx allow-path` (the user runs it in their own terminal). Note the asymmetry observed: a leading `cd /tmp` inside the command still ran, while the `cwd=/tmp` parameter was refused.
- Reinforces the repo rule: scratch work goes under workspace-local `.tmp/`, never `/tmp` (outside the project root, rejected as `cwd`).

## Evidence

- 2026-12-02, ai-engkit container, lean-ctx 3.12.10: `pwd` → `/home/devuser/workspace/ai-engkit`; `cd /tmp && pwd` → `/tmp`; next `pwd` → repo root (no leak). `pwd` with `cwd=.../docs` → `.../docs`; next `pwd` → repo root. `cwd=/tmp` refused verbatim: `working directory rejected, command not run: path escapes project root: /tmp (root: /home/devuser/workspace/ai-engkit). ... To allow it: lean-ctx allow-path /tmp ... Until then every call on this path is refused the same way`.
- Upstream: 3.12.10 release notes, "A `cwd` or `cd` in one ctx_shell call no longer moves every agent sharing the connection" (#2262).

## Related Files

- `.opencode/AGENTS.md.default` (`### Executing Shell Commands`, `### Workspace Scratch Space`)
- `docs/knowledge/tooling/lean-ctx-bash-c-permanent-block.md` (companion: shell gating)

## Tags

- lean-ctx
- ctx-shell
- cwd
- session-isolation
- lean-ctx-3.12.10
