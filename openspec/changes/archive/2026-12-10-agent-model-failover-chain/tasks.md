## 1. Config shape and validation (backend)

- [x] 1.1 Relax chain validation to 1..5 ordered entries (`validateAgentChain`, `validateFallbackModels`, `validateChainEntry` untouched per-entry); reject duplicates inside one chain and over-length chains with 400 without mutation.
- [x] 1.2 Update `AgentModelChange`/apply/batch paths to persist full ordered chains; suggestions continue to replace only `chain[0]`.
- [x] 1.3 Reconciler: replace per-agent health-prove logic with "empty chain -> suggest primary -> write; non-empty chain -> untouched"; keep existing triggers plus hourly fill for missing chains only.
- [x] 1.4 Delete `agent-model-pinned.ts` reads/writes; archive `agent-model-pinned.json` on first run; remove diversity tie-break from `suggestForMode` (ties fall back to reference order).
- [x] 1.5 Remove inference probing from reconciler paths (keep readiness); keep STOP/terminal semantics for quota in classifier only.

## 2. Runtime failover (B1 plugin)

- [x] 2.1 Keep existing chain walk; after chain exhaustion, resolve the calling agent's current model live from session state and attempt exactly one caller-model retry per session, then surface the error.
- [x] 2.2 Keep hold guard, max attempts, and classifier behavior (STOP/token-limit/unrecoverable never fail over); log each fallback hop plus caller-fallback with provider/model.
- [x] 2.3 Append spend-ledger JSONL line on each fallback hop/caller-retry/skip (agent, event, model, reason); prune entries older than 30 days (probabilistic on append).
- [x] 2.4 Walk the configured chain in order (explicit user order wins); skip STOP-marked models in-session; ledger records hops for Admin visibility (cost ordering deferred: usage metadata is unavailable in the B1 event stream).

## 3. Admin API

- [x] 3.1 Multi-entry CRUD responses include ordered chains, failover counts, and per-agent ledger summary (uses, mean cost, fallback count).
- [x] 3.2 Suggestion endpoints unchanged in ranking; writes apply to `chain[0]` only; document that failover entries are manual.
- [x] 3.3 Verification on Apply covers the primary only; failover entries labeled unverified-standby in responses.

## 4. Admin UI

- [x] 4.1 Agent editor supports primary plus failover list: add/remove/reorder up to 5, duplicate guard, empty-chain "unconfigured" state with one-click suggestion fill.
- [x] 4.2 List rows show primary status plus failover count and last fallback activity from the ledger; no new timestamp columns.
- [x] 4.3 Apply/verify messaging distinguishes primary result from standby entries; failures name the entry index that failed.

## 5. Tests and rollout

- [x] 5.1 Unit tests: validation (duplicates, length), reconciler fill-only behavior, caller-fallback single-hop, classifier STOP/skip paths, ledger ordering with cold start.
- [x] 5.2 Log contract tests: failover hop/caller/skip lines match the stable prefixes with agent, hop, model, and outcome; chain-change lines carry old/new/source/restart result; rollback emits its own line.
- [x] 5.3 Delete or rewrite diversity/pinned/probe tests made obsolete; keep three-mode suggestion tests green.
- [x] 5.4 Run Admin suite plus typecheck; document pre-existing unrelated failures if any.

## 6. Manual verification (human, front+back together)

- [x] 6.1 Set explore chain to `[valid-primary, bogus-model-does-not-exist]`; run an explore task; verify the log shows fallback hop 0->1 and the task succeeds on the second entry.
- [x] 6.2 Set junior chain to a single bogus model; run a junior task from sisyphus; verify one caller-model retry to the caller's live model, then success or a loud single error (no loops).
- [ ] 6.3 Set a quota-dead model as primary; run the agent; verify NO failover attempt and a terminal quota message.
  BLOCKED 2026-12-10: no quota-exhausted model exists in the dev catalog (probed deepseek/mimo free models: both healthy; no historical quota events in b1 logs). STOP path is covered by unit tests (isQuotaStopError, classifier skip branches) and shares the verified skip log/ledger path (6.6). Do NOT burn quota hunting for one; run opportunistically when a real quota event occurs.
- [x] 6.4 Restart managed OpenCode with one agent chain emptied; verify reconciler refills only that agent and leaves other chains byte-identical.
- [x] 6.5 Open Agent Models UI; verify editor add/remove/reorder works, duplicates blocked, Apply verifies primary only, ledger counts visible.
- [x] 6.6 Grep runtime logs for a failover run (`fallback`/`caller-fallback`) and an Apply run (`chain-change`); verify each line carries agent, hop or old/new, model, and outcome with no secrets.
