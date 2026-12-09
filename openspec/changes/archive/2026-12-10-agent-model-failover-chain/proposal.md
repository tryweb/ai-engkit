## Why

Subagent model assignments are single-primary: when the configured model dies days later (retired, removed from catalog, quota exhausted, provider outage), the in-flight subagent call fails with no failover, and the next automatic reconciliation either keeps a pinned stale entry or has nothing to fall back to. There is also no rule against hardcoding model IDs, so every past fix re-introduced a static pin that later rotted. Admin and runtime share one `routing.json` chain with contradictory rules (Admin allows one entry, the B1 engine supports up to ten), so neither side can express "primary plus failover" today.

## What Changes

- Each agent chain becomes an ordered list: `chain[0]` is the primary, `chain[1..n]` (max 5) are explicit failover entries. All entries are complete `provider/model` references resolved against the live catalog at write time; no model ID is hardcoded in code.
- When every configured entry fails for a session, the B1 plugin falls back once to the calling agent's current model, resolved live from session state and never persisted. If that also fails, the error surfaces; there is no further recursion.
- Reconciliation keeps its existing triggers but its scope shrinks to one job: fill an empty chain with a suggested primary. It never modifies a non-empty chain. Manual entries are authoritative by presence; the separate pinned file is removed.
- The suggestion engine (free/economy/performance modes, role scoring, metadata pipeline) is kept and continues to write only `chain[0]`, preserving existing failover entries. Tie-only diversity, inference probing, and the pinned file are removed.
- Cost awareness for failover comes from a local spend ledger (appended on successful requests, no extra inference), not from hardcoded prices: order is capability gates, then same-provider preference, then cheapest observed mean cost, then catalog order. Cold start without ledger data falls back to catalog order.
- Admin UI edits primary plus failover entries per agent (add/remove/reorder, duplicate and length guards), shows failover counts, verifies only the primary on Apply, and surfaces fallback counts and observed cost from the ledger.

## Capabilities

### New Capabilities

- Per-agent ordered failover chains with a live-resolved caller-model last resort.

### Modified Capabilities

- `admin-agent-model-config`: accept up to 5 ordered entries per agent; suggestions fill only `chain[0]`; verification covers the primary.
- `agent-model-reconciliation`: fill empty chains only; never touch non-empty chains; periodic hourly fill for missing chains.

## Impact

- `routing.json` chain shape (multi-entry), Admin Agent Models API/routes/UI, reconciler, B1 routing plugin (caller-model fallback + ledger), spend ledger file, OpenSpec specs for the two capabilities above, admin and plugin test suites.
