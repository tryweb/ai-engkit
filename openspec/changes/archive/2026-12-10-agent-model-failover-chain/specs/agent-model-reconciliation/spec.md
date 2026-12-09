## MODIFIED Requirements

### Requirement: Fill missing chains only

Reconciliation SHALL write only agents whose chain is empty, using the active suggestion rule for the primary. Non-empty chains SHALL NOT be modified for any reason, including stale, retired, or quota-dead primaries (those surface in the list view for manual repair).

#### Scenario: Empty chain filled

- **WHEN** one agent has no chain and the catalog offers a suitable primary at startup
- **THEN** only that agent is written and all other chains remain byte-identical

#### Scenario: Stale manual chain preserved

- **WHEN** a configured primary is retired from the catalog
- **THEN** reconciliation leaves the chain unchanged and the list view reports it as not usable

## ADDED Requirements

### Requirement: Hourly fill trigger

In addition to existing triggers (managed readiness, credential mutation, Admin save), reconciliation SHALL run hourly and fill only empty chains.

#### Scenario: Hourly run fills gaps only

- **WHEN** the hourly run finds two empty chains
- **THEN** it fills at most those two and reports all other agents untouched

### Requirement: Caller-model last resort

When a session exhausts its agent chain on retryable failures, the B1 plugin SHALL resolve the calling agent's current model live from session state and attempt exactly one retry against it within the same session. It SHALL NOT persist the caller model anywhere. If the caller model cannot be resolved or also fails, the error SHALL surface with no further fallback.

#### Scenario: Caller fallback succeeds

- **WHEN** all configured entries fail retryably and the caller runs model m-x
- **THEN** one retry goes to m-x and its outcome (success log plus ledger line, or surfaced error) is recorded

#### Scenario: No infinite fallback

- **WHEN** the caller-model retry also fails
- **THEN** no further model is attempted and the original failure context is preserved in the log

### Requirement: Failover accounting

Each fallback hop (chain walk or caller retry) SHALL append one spend-ledger line (agent, event, model, reason). The ledger SHALL be pruned to the last 30 days. The Admin list SHALL show per-agent fallback counts and involved models from the ledger.

#### Scenario: Ledger visible per agent

- **WHEN** fallbacks occurred for explore in the last 30 days
- **THEN** the Admin list shows explore's fallback count and involved models with no new timestamp columns

### Requirement: Failover audit log

Every fallback hop (chain walk or caller-model retry) SHALL append one structured log line carrying session prefix, agent, hop index (`attempt->next`), selected provider/model, triggering error class, and outcome (switched, replayed, or surfaced). Skipped failovers (STOP, token-limit, unrecoverable, hold guard, max attempts, exhausted chain) SHALL log the skip reason on the same format. The prefix SHALL be stable and greppable (`[b1-routing] fallback` / `[b1-routing] caller-fallback` / `[b1-routing] fallback-skip`).

#### Scenario: Chain fallback logged

- **WHEN** a session fails over from entry 0 to entry 1
- **THEN** one line records agent, `0->1`, the selected model, the error class, and the switch outcome

#### Scenario: Caller fallback logged

- **WHEN** the chain is exhausted and one caller-model retry is attempted
- **THEN** one line records agent, caller agent, the resolved caller model, and the retry outcome

#### Scenario: Skipped failover logged

- **WHEN** a failure is STOP-class, token-limit, unrecoverable, held, or over budget
- **THEN** one line records the skip reason and the model that was NOT attempted

## REMOVED Requirements

### Requirement: Inference probing in reconciler retired

Reconciliation SHALL NOT send billable inference probes. Candidate health is judged from live catalog presence plus provider connectivity (readiness) only. Real usability is confirmed by the user running the agent once.

#### Scenario: No probe traffic on reconcile

- **WHEN** reconciliation fills an empty chain
- **THEN** no temporary-session inference request is sent and no probe cache is consulted

### Requirement: Tie-only diversity retired

Suggestion ties SHALL fall back to reference order. No reuse ledger, cross-review preference, or diversity marker SHALL be applied.

#### Scenario: Tie resolves deterministically

- **WHEN** two eligible candidates tie on all ranking keys
- **THEN** the lexicographically smaller reference wins with no marker in the reason
