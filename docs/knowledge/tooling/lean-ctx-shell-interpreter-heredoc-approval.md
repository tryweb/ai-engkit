# Interpreter heredocs in ctx_shell need ctx_execute approval — write script files instead

## Context

ai-engkit guidance tells agents to write multi-step scripts to a file and execute the file. An alternative some agents reach for is a heredoc fed to an interpreter inline (`python3 <<'EOF' ...`). Since lean-ctx 3.12.10, that hand-off goes through the `ctx_execute` approval check.

## Problem

`python3 <<'EOF' ... EOF` via `ctx_shell` no longer runs silently: it is judged as a `ctx_execute` call for that language and is refused unless the language is approved. An agent that inlines interpreter code via heredoc stalls on approval instead of getting output.

## Solution

1. Prefer the documented pattern: write the script to a file and run the file (see `### Executing Shell Commands` in `.opencode/AGENTS.md.default`; the repo gitignores `.tmp/`, so workspace-local scratch stays out of git).
2. If inline interpreter use is genuinely needed, ask the user to approve the language once (`execute_allowed_languages = ["python"]` in the global lean-ctx config).
3. Heredocs into data readers (e.g. `cat <<'EOF'`) are unaffected and still run.

## Why It Works

Since 3.12.10 (GHSA-hqgc-cjh7-q3w4), `ctx_shell` hands an interpreter heredoc to `ctx_execute`, applying the session rights profile and (under `shell_security = "enforce"`) the per-language approval through one shared check; the approval prompt names the language. When the language is not approved, the command is judged as a shell command instead and refused unless inline scripts are allowed. Data-reader heredocs never took this path, so they are unchanged.

## Side Effects / Tradeoffs

- One more approval surface for agents that inline Python/Node; file-based scripts avoid it entirely.
- The refusal message tells the user exactly how to allow the language, so recovery is a single config line.

## Evidence

- Upstream: 3.12.10 release notes, "An interpreter heredoc sent to ctx_shell now needs the same approval as ctx_execute" (GHSA-hqgc-cjh7-q3w4). The v1-line verification (2026-12-02, lean-ctx 3.12.10 container) showed `cat <<'EOF'` printing normally while `python3 <<'EOF'` returned the `[BLOCKED] ctx_execute runs python code only after the user approves it ...` refusal.
- V2 pin: `Dockerfile` pins `ARG LEANCTX_VERSION=3.12.10`; on 2026-12-02 both the built `ai-engkit-ai-v2dev` image and the running `ai-engkit-v2dev` container reported `3.12.10`. MCP-level live re-verification on a V2 session is still pending — this agent shell itself still reports an older binary until its container is recreated.

## Related Files

- `.opencode/AGENTS.md.default` (`### Executing Shell Commands` — file-based script pattern)
- `docs/knowledge/tooling/lean-ctx-bash-c-permanent-block.md` (companion: shell gating)

## Tags

- lean-ctx
- ctx-shell
- heredoc
- approval
- ctx-execute
- lean-ctx-3.12.10
