# lean-ctx ctx_shell background tasks have no completion notification — poll on both the legacy and MCP Tasks paths

## Context

ai-engkit uses lean-ctx's `ctx_shell(run_in_background=true)` for long-running shell tasks (release push, build, tests). In the OMO environment, `task()` background tasks (`bg_...`) push a `<system-reminder>` notification on completion, but lean-ctx background jobs (`shell_...`) never push any completion notification.

lean-ctx 3.12.10 closed upstream issue #1722 by adding server-side MCP Tasks support (SEP-2663, `io.modelcontextprotocol/tasks`) for background `ctx_shell` jobs. Status changes are still not pushed (`notifications/tasks` has no delivery route in rmcp yet), so polling stays mandatory on both paths.

## Problem

Claiming "a completion notification will arrive after the background task finishes" is wrong on both paths:

- Legacy path: `ctx_shell(run_in_background=true)` returns a `shell_<hex>` job id and returns immediately; there is no notification when the task completes. An agent that waits for a notification stalls; a user who does not manually trigger the next turn leaves the task state untracked.
- MCP Tasks path (lean-ctx 3.12.10+, only when the host declares the `io.modelcontextprotocol/tasks` extension): the launch acknowledgement becomes a task (`shell_...@g<N>` — run generation, so each rerun of a command is a new task), but the server still pushes nothing; clients poll `tasks/get` at the advertised `pollIntervalMs`.

## Solution

1. **State the polling mechanism explicitly**: tell the user "this is a lean-ctx shell job, no completion notification will be pushed — I will check on the next turn".
2. **Keep the todo `in_progress`**: use OMO todo continuation as a passive wake-up channel — an incomplete todo triggers the system to wake into the next turn.
3. **Poll after waking**:
   - Legacy path: `ctx_shell(background_action="status", job_id="shell_...")` returns the exit code and output (`[background:shell_... completed, exit 0]` or an evicted error).
   - MCP Tasks path: poll `tasks/get` until terminal. The terminal result equals the legacy `status` result; a non-zero exit or a timeout (exit 124) completes with `isError: true`; cancellation settles `cancelled` (`tasks/cancel` runs the `background_action="cancel"` call through the same gates and kills the job); an evicted job or unknown task id is an explicit `-32602` error (`errorCode` `background_job_not_found_or_expired` / `task_not_found`).
4. After the poll reports completed, verify the final state with an independent command (release case: `git ls-remote --tags origin v1.18.2` confirms the remote ref really exists).

## Why It Works

A ctx_shell background job is a detached process (it lives until `timeout_ms`; after timeout or eviction it returns a structured error). Its state can only be queried actively, so the correct flow is "keep todo `in_progress` → get woken by todo continuation → poll actively". The MCP Tasks path keeps the same shape by design: `tasks/get` is the retrieval mechanism, and every `tasks/get` runs the status call under the caller's own rights with no cached result. "Claiming you will be notified and waiting for the notification" violates this mechanism and causes stalls.

## Side Effects / Tradeoffs

- Background jobs have a `timeout_ms` cap (max 3600000 ms) and an eviction lifecycle; long tasks must be split or completed within the limit.
- Neither path pushes completion; an external wake source (todo continuation / user) is always required.
- Behavior differs from `task()` background tasks (`bg_...` get system notifications); do not mix the two waiting assumptions.
- Which path is used depends on the host declaring the extension. Task ids on the MCP Tasks path carry a run-generation suffix (`shell_...@g<N>`) — do not strip or normalize it when passing the id to `tasks/get` / `tasks/cancel`.
- The `run_in_background` / `background_action` polling API is unchanged by 3.12.10; clients that do not declare the extension are unaffected. The job starts only after every gate of the ordinary call has passed, so Tasks do not bypass the shell gate.

## Evidence

- v1.18.2 release (2026-09-05): the `ctx_shell(run_in_background=true)` push task `shell_130af480ea68813d` completed with no notification; todo 6 stayed `in_progress`, todo continuation woke the next turn, `background_action="status"` returned `completed, exit 0`, and `git ls-remote --tags origin v1.18.2` confirmed `refs/tags/v1.18.2` exists → the push was confirmed successful.
- lean-ctx 3.12.10 (released 2026-12-02; upstream issue #1722 closed as completed the same day): server-side MCP Tasks support per the [v3.12.10 release notes](https://github.com/yvgude/lean-ctx/releases/tag/v3.12.10) — the task id format, terminal-state mappings, and explicit eviction errors above are taken from there.
- Host check (2026-12-02, ai-engkit OpenCode host): `ctx_shell(run_in_background=true)` returned the legacy launch acknowledgement `[background:shell_c73d093f15d43007 started — use ctx_shell(background_action="status", ...) to poll …]` with no `@g<N>` generation marker, i.e. this host does not declare `io.modelcontextprotocol/tasks`; a follow-up `background_action="status"` returned `[background:shell_c73d093f15d43007 completed, exit 0]` with the command output → legacy path B verified end-to-end on 3.12.10. Path-A end-to-end verification (cancel/eviction/isError mappings) is blocked on host-side SEP-2663 client support; re-verify when the host declares the extension.

## Related Files

- `.opencode/skills/release/` (the skill that runs the push)
- `.opencode/AGENTS.md.default` (`### lean-ctx background shell completion` — the injected agent guidance)
- `docs/CHANGELOG.md` (v1.18.2 section, df2c95b)
- Cross-reference: `docs/knowledge/tooling/run-tests-container-name.md` (another environment lesson from the same release round)

## Tags

- lean-ctx
- background-job
- orchestration
- omo
- release
- mcp-tasks
- lean-ctx-3.12.10
