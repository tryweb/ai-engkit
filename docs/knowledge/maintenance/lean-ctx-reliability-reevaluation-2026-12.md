# lean-ctx Reliability Re-evaluation (2026-12-04, V2 Fleet)

## Context

- The standing `disable-routing` verdict dates to the 2026-08-25 G0 run, which enforced the
  old rule (baseline/global `compression_level` must be `off`). The v1.15.6 fleet baked
  `lite`, so G0 failed, the campaign never executed (`campaignExecuted=false`), and task-8
  consumed the deterministic verdict without override. No runtime toggle exists by design.
- On 2026-08-28 (`15f708c`) the checker was realigned to a `lite` baseline, but the fleet
  was never re-evaluated — the old verdict kept standing.
- This entry records a fresh evaluation of the CURRENT fleet (lean-ctx 3.12.11, profiles
  lean/minimal, `decision_loop.max_filter_level = 0`). All work ran in disposable
  containers against `ai-engkit-ai-v2dev:latest`; prod/preprod were read-only sources.
  Evidence lives in `/tmp/opencode/` (gates-repro, campaign-*, probe scripts and logs);
  the repo tree was not modified.

## Problem

Answer with evidence: is the G0 block still valid, and if not, what exactly still stands
between the fleet and a `retain` verdict?

## Solution

- `--gates` equivalent replicated manually (the stock script only discovers
  `compose project=dev`, absent here; its image fallback would test stale v2.0.32):
  live capture from `ai-engkit-v2dev` + `check-gates` + disposable selfcheck.
  - G0 PASS (baseline `lite` explicit, global `lite`, no project override,
    33-byte sentinel byte-identical direct-vs-through).
  - G1 PASS (all six drift statuses distinguished).
  - G2 FAILS in this container only (repo-root `AGENTS.md` is the gitignored
    security-audit stub without authority markers; template guards pass standalone,
    so CI without that file passes).
  - G3/G4 PASS in disposable (72/72 unit tests).
- Real 40-record campaign executed (20 scenarios x lossless/off + comparison/lite,
  read-only repo volume with before/after tree-hash guard): **0 incidents** —
  every direct-vs-through pair byte-identical with exit contracts satisfied.
- Verdict is still `disable-routing`, for exactly one reason: `metricsComplete=false`.
  `live.ts runProfile` hardcodes `tokenMetrics: null` and no trusted verifier exists
  in the repo, so the >=20% savings bar is UNEVALUABLE, not failed.

## Why It Works

- The campaign machinery itself is proven working: an early run WITHOUT `.git` in the
  disposable correctly flagged 8 incidents on `git-log`/`git-show-stat`, and inspection
  showed a genuine divergence — `lean-ctx -c` surfaces a failing command's stderr text
  on stdout, while direct execution keeps it on stderr (exit codes equal). That is the
  exact failure class the gates guard, and the evaluator caught it. With `.git` present
  and ownership fixed, all 40 records are clean.
- The G0 sentinel path is healthy on the current fleet; the 2026-08-25 failure mode
  (baked `lite` vs required `off`) no longer applies under the realigned rule.

## Side Effects / Tradeoffs

- The stock gate script (`test/leanctx-reliability-gate.sh`) cannot run as-is today:
  1. discovers only `project=dev` (v2/v2dev hosts have no such project);
  2. `configure_profile` greps `config show` for the TOML line `compression_level = "off"`,
     but lean-ctx 3.12 prints a table row — always fails;
  3. staging `docker cp dir -> existing dir` nests (`docker/docker`, `docs/docs`,
     `src/admin/src/admin`) — latent, never exercised (`campaignCommandCount=0`);
  4. repo-hash guard runs `find` without `-w /repo` on relative `%P` paths and pipes
     NUL-delimited names to `xargs` without `-0` — vacuous empty==empty pass;
  5. `docker cp` out of `--read-only` disposables fails on this daemon
     ("Could not find the file"); `exec cat` retrieval works;
  6. `live.ts runProfile` hardcodes `tokenMetrics: null` — `retain` is unreachable
     through the checked-in tooling (see Solution).
  Items 1-5 were worked around in the /tmp replication; item 6 needs real design work
  (daemon stats-delta per capture + independent verifier).
- Even a future `retain` changes nothing automatically: V2 OpenCode has no auto-routing
  mechanism (lean-ctx hooks cover Claude/Cursor/Copilot/Codex/Vibe, not OpenCode;
  shadow is `not active`). Lifting = permission to build one + an explicit repo guidance
  decision, never a toggle flip.
- Strategic note: v1's 109k-call volume came from prompt steering + direct tools, both
  achievable without routing (current steering: ~1/4 of exploration tasks). Routing buys
  convenience at the cost of the exact failure modes proven real above (stderr merging).

## Evidence

- Gates replication log + outputs: `/tmp/opencode/gates-repro/` (`check-gates.json`:
  g0+g1 healthy; `selfcheck-gates.json`: g3+g4 passed; synthetic verdict correctly
  `disable-routing` on null metrics).
- Campaign runs: `/tmp/opencode/campaign-20261204T153820` (8 incidents, missing `.git`
  artifact), `/tmp/opencode/campaign-20261204T153902` (same, with `.git` but root-owned),
  `/tmp/opencode/campaign-20261204T153925` (**0 incidents**, metrics incomplete).
  Final verdict: `incidents: 0, metricsComplete: False, netBenefit: None` ->
  `disable-routing` for lack of metrics alone.
- Failing-pair forensics: `records.json` `git-log/lossless` — direct stderr vs
  leanctx stdout, exit 128 both (dubious-ownership artifact of root-copied `.git`;
  fixed via stager-side chown for fidelity).
- Harness scripts (not committed): `/tmp/opencode/run-campaign.sh`,
  `gates-repro-1.sh`, `gates-repro-2.sh`, `dbg-*.sh`, `probe-*.sh`, `*-final.sh`.
- No leftover containers/volumes (`leanctx-*` count 0); repo `git status` clean.

## Related Files

- `test/leanctx-reliability-gate.sh` (stock harness; issues listed above)
- `test/lib/leanctx-eval/{gate-checker,evaluate,live,parse-records}.ts`
- `test/fixtures/leanctx-{evaluation-scenarios,drift-vectors}.json`
- `docs/knowledge/maintenance/lean-ctx-reliability-evaluation.md` (2026-08-25 run)
- `docs/knowledge/tooling/v2-leanctx-prompt-steering-limits.md` (steering A/B)

## Tags

- lean-ctx
- reliability
- G0
- disable-routing
- campaign
- verification
