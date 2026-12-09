## Context

The V2 effective model is the B1 routing chain head (`head-enforcement.ts`), not `/api/agent` and not `opencode.json` heads. The engine already walks multi-entry chains on retryable failures (`index.ts handleFailure`: classify via `error-classifier.ts`, hold guard, `cursor/attemptCount`, `switchModel`, prompt replay), but Admin caps chains at one entry (`validateFallbackModels`), so fallback never triggers (`exhausted chain ... len=1`). Reconciliation mixes config management with health proving (565-line `agent-model-reconciler.ts`, 501-line suggestion policy, metadata pipeline, diversity ledger, probe cache). This change separates the two concerns: config holds an ordered chain, runtime walks it, and the caller's live model is the implicit terminator.

## Decisions

- **Chain length max 5, not 10.** The engine allows 10; 5 is enough for primary plus cheap fallbacks and keeps the Admin editor and review burden small. Validation clamps at 5 on both API and UI.
- **Suggestions write chain[0] only.** The three modes keep their ranking; existing failover entries are preserved untouched. Rationale: auto-ranking a primary is useful, auto-inventing someone's failover order is not.
- **Caller-model fallback resolves live per session** via the existing `session.get` path already used by head enforcement. It is never written to disk, never counted in the 5, and attempted at most once per session. Rationale: satisfies "no hardcoded IDs" while guaranteeing a terminator that exists in the current environment.
- **Cost from local ledger, not network.** Each fallback hop appends one JSONL line (agent, event, model, reason). The configured chain order wins for failover sequencing (explicit user order over heuristics); STOP-marked models are skipped in-session. Mean-cost ordering is deferred: token usage metadata is unavailable in the B1 event stream, and no network metadata dependency is introduced. The metadata pipeline stays only for the suggestion modes the user asked to keep.
- **No inference probing in the new paths.** Reconciliation fill and failover selection use catalog presence plus connectivity (readiness). Real usability is confirmed by the user running the agent once. Rationale: probing burns quota and duplicates the failure signal the runtime already produces for free.
- **Pinned file deleted.** "Manual exists" is expressed by a non-empty chain. Migration: ignore and archive the file; no behavior reads it.

## Risks / Tradeoffs

- **Failover can select an expensive model.** Mitigated by ledger ordering (cheapest observed first) and visible fallback counts plus cost in Admin; cold start may still pick expensive once. Accepted: availability first, cost visible second.
- **Caller-model fallback shares fate with the caller.** If the caller's model is also dead, the session fails loud after one extra attempt. No chaining beyond one caller hop, preventing retry storms.
- **Retry amplification on 429s.** Mitigated by keeping the existing hold guard and cooldown semantics, and by treating STOP-class errors (quota/billing) as terminal with no failover attempt.
- **Token-limit and malformed-request errors never fail over** (a different model fails the same way). Existing classifier behavior kept.

## Non-goals

- No new timestamp/snapshot columns in Admin (explicitly out per user request).
- No periodic health probing with inference; the hourly job only fills missing chains.
- No cross-agent model-diversity guarantees; review independence stays a manual concern.
