# V2 lean-ctx Prompt Steering Reaches Only Partial ctx_* Adoption

## Context

- V2 line runs lean-ctx 3.12.11 with `shadow_mode` unset (schema default `true`), but
  `lean-ctx status` reports `shadow_mode: not active (no host has lean-ctx hooks yet)`.
  lean-ctx's rules channel therefore writes the shadow variant into
  `~/.config/opencode/AGENTS.md`: "native read/search/shell calls auto-route to ctx_* —
  no tool-mapping needed" — a claim no V2 mechanism fulfils.
- v1 (`ghcr.io/tryweb/ai-engkit:v1.26.4`, OpenCode 1.19.6, inspected over SSH on
  `jonathan@192.168.11.196`, container `ai-engkit`) ships `shadow_mode = false` in
  `/etc/lean-ctx/config.default.toml` and in the runtime config. Its AGENTS.md carries
  lean-ctx's `<!-- lean-ctx-rules-v12 -->` block ("Tool Mapping (MANDATORY — use instead of
  native equivalents)", "NEVER use native Read/Grep/Shell when ctx_* equivalents are
  available") plus the v13 mapping list (`Shell/bash -> ctx_shell(command)`).
- v1 ledger: `usage: 109246 calls`, `last_use 2026-12-04T09:09`. v2 prod: 920 calls.
- Structural differences: v1 exposes `ctx_*` as direct MCP tools and has no permission
  gating (`opencode.json` has neither `permission` nor `permissions`), `tool_profile = power`
  (51 tools), `BASH_ENV` set. V2 reaches `ctx_*` only through Code Mode `execute`
  (`tools["lean-ctx"].ctx_*`), has 9 global read-only allows with `ctx_shell` per-agent,
  `tool_profile` minimal (prod) / lean (dev), `BASH_ENV` unset.
- v1's OMO runtime is disabled (`OMO_ENABLED=0`, `plugin: []`, agents dir empty), so v1's
  ctx_* volume comes from the AGENTS.md rules, not from OMO.

## Problem

The goal was V2 parity with v1 for `ctx_shell` / `ctx_search`. Prompt-level steering placed
in lean-ctx's own rules block produced zero `ctx_*` calls in every variant tried; steering
placed in the repo-owned authority block produced only partial adoption.

## Solution

- Steering must live in the repo-owned `<!-- ai-engkit-authority -->` block of
  `.opencode/AGENTS.md.default`, not only in lean-ctx's rules block.
- The text must state the V2 tool reality explicitly: there are no direct `lean-ctx_*`,
  `lean-ctx__ctx_*` or `mcp__lean-ctx__*` tools and no ToolSearch `select:` mechanism;
  `ctx_*` is reachable only as `tools["lean-ctx"].ctx_<name>({ ... })` inside `execute`,
  with `await search({ query: "ctx_shell" })` for signature discovery.
- It must keep the authority carve-outs: native tools for correctness claims (diagnostics,
  tests, git, writes) and out-of-root paths; CodeGraph first authority for symbols, edges,
  flow; `ctx_shell` per-agent; `ctx_call` / `ctx_knowledge` only on full-access agents.
- Durable path verified: template edit → `docker compose -f docker-compose.v2.dev.yml build ai-dev`
  → `up -d ai-dev` → entrypoint `sync_ai_engkit_agents_md` replaces the `@ai-engkit` block by
  content hash ("Updated AI-EngKit environment knowledge block in AGENTS.md"), markers 1/1,
  lean-ctx rules block preserved.
- `shadow_mode = false` added to `docker/lean-ctx/config.default.toml` (v2 baseline lacked it;
  v1 tags carry it since 269f6e2). With it top-level, `lean-ctx status` reports
  `shadow_mode: disabled (explicitly disabled via config; native tools are never denied)` —
  byte-identical to v1 — and the rules channel converges the OpenCode rules block to the v1
  mapping variant on its own (`rules diff` went DRIFTED → IN_SYNC with no manual edit of the
  block; opencode.json untouched, md5-identical).
- `entrypoint.d/02-init-config.sh` backfill fix (required for the above): missing baseline keys
  were appended to EOF, so `shadow_mode` landed inside `[decision_loop]` and stayed inert
  (status kept `not active`). The fix judges presence in the top-level region only and inserts
  missing keys before the first `[table]` header; verified by a focused harness that extracts
  the real functions (`assertions: top-level placement, table preserved, idempotent,
  no duplicates`).
- Follow-ups evaluated and declined in dev (see Side Effects): exposing more tools via
  `tool_profile` (no lift, permission friction), forking the upstream SKILL.md (no lift,
  file owned by `init --agent opencode`). Remaining structural gap, not yet addressed:
  making `ctx_*` cover the full loop on V2 the way `ctx_edit`/`ctx_knowledge` do on v1 —
  once steered, v1 agents stay in ctx_* land; V2 agents constantly switch back to native
  for edits, and the switching cost keeps whole sessions native.

## Why It Works

- The authority block is repo-owned and re-synced on boot; the lean-ctx rules block is owned
  by lean-ctx's rules channel, and its variant is not switchable through config in practice:
  `LEAN_CTX_SHADOW_MODE=0/1` plus `lean-ctx rules diff` reported `[IN_SYNC]` in both the v1
  and v2dev containers. The exact selection cause is unproven (host/hook detection is the
  likely driver).
- Explicit Code Mode syntax removes a concrete failure mode: before the "V2 tool reality"
  text, agents attempted nonexistent `lean-ctx__ctx_search` / `lean-ctx__ctx_read` (taken from
  the skill's ToolSearch example) and fell back to native tools.
- Reachability is not the blocker: lean-ctx MCP `connected`, sisyphus `permission: "*": allow`,
  and an explicit instruction produced `mcp ctx_shell(command="wc -l src/admin/lib/leanctx.ts") -> 439`.

## Side Effects / Tradeoffs

- Adoption stays partial and no wording dominates: rules-block-only steering = 0/11
  across all variants (A/B/C/D); authority-section steering across eight batches
  (E–F–corrected–converged–skill–profile) totals 8/31 on exploration prompts, with no
  batch outside noise of the others (best single batch 2/2 at n=2, since not reproduced).
  Correctness-flavoured prompts stay 0 by design (native tools stay authoritative).
  v1 parity is not reached — the remaining gap is structural (see below).
- The section grew from 21 to ~50 lines in every V2 agent's system prompt (fixed per-turn
  injection cost).
- `tool_profile` deliberately unchanged: standard (15 tools) showed no lift (1/3, same
  rate) and would advertise `ctx_patch` / `ctx_knowledge` that no agent is granted —
  deny friction for explore/librarian with no benefit. Dev was reverted to lean.
- Upstream `lean-ctx` SKILL.md deliberately unforked: a V2-name rewrite showed no lift
  (1/3, skill never loaded in any of the three runs), no wrong-name tool attempt was ever
  observed in 30+ runs, and `init --agent opencode` owns that file (verified idempotent —
  it rewrites nothing when in sync, but a future lean-ctx refresh could silently diverge
  a fork). Naming accuracy for V2 lives in the repo-owned AGENTS.md section instead.
- Minimal-profile (prod parity) probe: `lean-ctx.ctx_session` is not advertised, and the
  agent reached it through 10 fumbling `lean-ctx.ctx_call` attempts before succeeding
  ("Finding added"). The committed table now carries the gateway fallback line; efficiency
  on small profiles stays poor but functional for full-access agents.
- No routing state change: `disable-routing` stands, native tools are never denied, and
  `test/test-v2.sh` cell2's "shell-capable lean-ctx tools must not be globally allowed"
  assertion is untouched.
- `test/authority-guidance.test.sh` guards all pass on the modified template (13 required
  tokens, obsolete-mandatory-routing regex, both fail-closed lines, automatic-mandatory-routing
  regex). The script as a whole exits 1 in this container both before and after the change,
  because repo-root `AGENTS.md` is the security-audit stub without
  `<!-- ai-engkit-authority -->` markers — pre-existing, not caused by the template edit.
- `entrypoint.d/02-init-config.test.sh` exits 1 in this container both with and without the
  backfill change: it aborts inside `assert_normal_sync_is_atomic_and_idempotent` at
  `test '!' -s .../second.err`, identically on the pristine checkout. Pre-existing, unrelated
  to the backfill fix (the focused harness covers the changed code path directly).
- Rollback: image tag `ai-engkit-ai-v2dev:pre-agents-md-e` (`dfcb8742f7fe`) predates all three
  changes; the repo diff is three files, all uncommitted.

## Evidence

- Dev A/B in `ai-engkit-v2dev` (agent sisyphus, model `opencode-go/gpt-6-luna`,
  `opencode run --standalone --auto --archived --format json`):
  - baseline + v1-verbatim mapping + mapping-with-V2-hint + v1-strength MANDATORY
    (rules block) = 11 runs, 0 `ctx_*` calls;
  - E (English, authority block, per-tool V2 syntax) after rebuild = 0/5;
  - F (E + "V2 tool reality") = 1/5 manual and 1/5 after rebuild; the successful run used
    `ctx_compose` + `ctx_search` + `ctx_shell` with zero native tools;
  - an earlier Chinese wording of E applied manually scored 2/2 on the exploration prompt —
    at n=2 this is not separable from run-to-run variance.
- `lean-ctx debug-log list` for the successful runs, e.g.
  `mcp ctx_search(action="regex", max_results=1000, path="/home/devuser/workspace/ai-engkit", pattern="TODO") -> 4 matches in 4 files (scanned 858)`.
- All successful `ctx_*` invocations in headless v2dev sessions are DIRECT MCP calls
  (`tool: "lean-ctx.ctx_search"` with plain args, confirmed in session JSON) — never
  through Code Mode `execute`. An earlier draft of the steering text wrongly claimed no
  direct tools exist; corrected after this finding. In proxied sessions (e.g. OpenChamber
  agent-tool), only the `execute` form exists — the committed text teaches direct-first
  with `execute` fallback.
- v2dev `stats.json` `total_commands` 25 → 51 across the session (9 exploration batches +
  reachability + session-memory probes, all from these experiments).
- v1 comparison: `lean-ctx status` → `shadow_mode: disabled (explicitly disabled via config;
  native tools are never denied)`, `usage: 109246 calls`; `/etc/lean-ctx/config.default.toml`
  contains `shadow_mode = false`; `lean-ctx tools` → `Tool Profile: power / Tools exposed: 51`;
  `opencode.json` keys `["$schema","agent","lsp","mcp","plugin"]` with `plugin: []`.

## Related Files

- `.opencode/AGENTS.md.default` (working-tree change, uncommitted — variant F)
- `docker/lean-ctx/config.default.toml` (working-tree change, uncommitted — `shadow_mode = false`)
- `entrypoint.d/02-init-config.sh` (working-tree change, uncommitted — top-level backfill fix)
- `docs/knowledge/tooling/v2-leanctx-explicit-call.md` (committed c7ab68e policy this extends;
  its §Solution line 42 still describes the old `explicit calls only` heading — update on commit)
- `docs/knowledge/tooling/v2-leanctx-explicit-call.md` (committed c7ab68e policy this extends)
- `entrypoint.d/02-init-config.sh` (`V2_EXTRA` permissions, `sync_ai_engkit_agents_md`,
  lean-ctx native-tool permission normalisation)
- `test/authority-guidance.test.sh`, `test/test-v2.sh`
- `docs/TOOLING.md`

## Tags

- v2
- lean-ctx
- mcp
- code-mode
- prompt-steering
- disable-routing
- verification
