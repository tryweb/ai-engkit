# V2 LeanCTX Explicit-Call Policy (No Auto-Routing)

## Context

V2 agents are native OpenCode agents (no OMO runtime). The lean-ctx MCP server
is registered in the V2 runtime config, but nothing told V2 agents to call
`ctx_search`, `ctx_shell`, or the other `ctx_*` tools: the fleet routing state
is fail-closed (`disable-routing`, task-7 G0 verdict), the V2 entrypoint even
strips lean-ctx's own steering rules (which would turn native calls into
approval prompts), and only `context7_*` carried an explicit global allow.
V1 sessions show the gap concretely — prod ledger `saved: 773,603` with
`ctx_read 729k / ctx_shell 39k / ctx_search 5k`, all from agents explicitly
calling `ctx_*` under OMO — while V2 ledgers stay near zero.

## Problem

Without an explicit allow, lean-ctx MCP tools are not exposed in the V2
session tool catalog (same mechanism as the pre-fix `context7` state:
"present in config but is not exposed as a tool"), so V2 agents cannot
discover or call them. The two naive fixes are both wrong:

- Re-enabling auto-routing (shadow/native interception) violates the G0
  `disable-routing` verdict — never an automatic toggle.
- Globally allowing everything (`lean-ctx_*`) punches through `shell: deny`
  agents (e.g. librarian's research-only posture), because `lean-ctx_ctx_shell`
  is a different action string from native `shell`.

## Solution

Explicit calls, least privilege, no routing change:

- `entrypoint.d/02-init-config.sh` (`V2_EXTRA`): global `allow` for the 8
  read-only/session-memory tools only — `lean-ctx_ctx_read`, `ctx_search`,
  `ctx_glob`, `ctx_tree`, `ctx_callgraph`, `ctx_compose`, `ctx_expand`,
  `ctx_session`. Shell-capable tools (`ctx_shell`, `shell`, `ctx_patch`,
  `ctx_call`) are intentionally absent globally.
- `.opencode/agents/explore.md`: converted to the V2 `permissions:` array
  (`edit` deny; `shell` + `bash` allow to preserve its native shell;
  `lean-ctx_ctx_shell` + `lean-ctx_shell` allow) with a LeanCTX lookup-flow
  section. Full-access agents (`sisyphus`, `atlas`, `hephaestus`,
  `sisyphus-junior` with `"*": allow`) need no change.
- `.opencode/AGENTS.md.default`: `Using LeanCTX tools (default to ctx_* for
  exploration)` subsection — V2 tool reality (no direct `lean-ctx_*` tools; `ctx_*`
  only via Code Mode `execute`), per-tool call table, routing stays disabled,
  triage off, redaction on, cache summaries are pointers. Supersedes the earlier
  `explicit calls only` wording; see `v2-leanctx-prompt-steering-limits.md` for the
  dev A/B evidence.
- `.opencode/agents/librarian.md`: project-memory pointer (`ctx_session`,
  `ctx_read`); shell tools explicitly out of scope.
- `test/test-v2.sh` cell2: asserts the 8 global allows and asserts NO global
  grant for shell-capable tools.

## Why It Works

Permission precedence is last-match-wins with agent rules appended last, so
the global read-only allow lifts every agent's catalog visibility while each
agent's own `deny` (e.g. librarian `shell: deny`) still stands — and since
`lean-ctx_ctx_shell` is never granted globally, there is nothing to override
it. `ctx_read` is triage-exempt and mid-size shell outputs are deterministically
sampled (verified: identical output triage on/off), so the newly callable tools
behave the same verified-safe way agents already observed; the triage
substitution path only engages with shadow routing on, which V2 does not use.

## Side Effects / Tradeoffs

- Explore's frontmatter moved from V1 `permission:` to the V2 `permissions:`
  array; both `shell` and `bash` actions are allowed so native shell keeps
  working regardless of which action name the runtime matches.
- `ctx_call` (meta-dispatcher over non-exposed tools) and `ctx_patch` (edits)
  stay ungranted: agents keep using native edit; revisit only with a named
  use case.
- The default MCP profile exposes 12 tools (`tools/list`, no pagination);
  `ctx_knowledge` is not among them, so memory guidance names `ctx_session`
  only.
- Agent files are also read from the workspace mirror
  (`/home/devuser/workspace/.opencode/agents/`); mirror repo agents after
  changing them, as cell1 does.

## Evidence

- `lean-ctx mcp` `tools/list` (default profile): 12 tools with one-line
  descriptions; write/execute-capable subset is exactly
  `ctx_shell`/`shell`/`ctx_patch` (+`ctx_call` dispatcher).
- v1 prod ledger (read-only probe): `ctx_shell 39,204` / `ctx_search 5,038`
  saved with triage off — the mechanisms being enabled (safety compression,
  sampling, redaction), not triage.
- v2dev probes: `seq 1 80` → identical 18-line sampling triage on/off;
  60-match grep substitution appears only with shadow on (separate finding).
- Post-change verification: cell2 `lean-ctx` assertions green;
  `GET /api/agent` shows explore resolving `lean-ctx_ctx_shell => allow`
  and librarian carrying no shell-capable grant.

## Related Files

- `entrypoint.d/02-init-config.sh` (V2_EXTRA permissions)
- `.opencode/AGENTS.md.default` (explicit-call guidance)
- `.opencode/agents/explore.md` (V2 permissions array + lookup flow)
- `.opencode/agents/librarian.md` (project-memory pointer)
- `test/test-v2.sh` (cell2 assertions)
- `docs/TOOLING.md` (lean-ctx row)
- `docs/knowledge/tooling/v2-line-context7-self-registration.md` (precedent:
  global allow, precedence, visibility rules)

## Tags

- v2
- lean-ctx
- mcp
- permissions
- explicit-call
- disable-routing
