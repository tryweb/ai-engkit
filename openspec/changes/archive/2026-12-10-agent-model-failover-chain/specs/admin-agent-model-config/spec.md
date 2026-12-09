## MODIFIED Requirements

### Requirement: Ordered multi-entry chains

The system SHALL accept between 1 and 5 ordered entries per agent chain. Entry 0 SHALL be the primary, entries 1..n SHALL be explicit failover in walk order. Duplicate model references inside one chain SHALL be rejected.

#### Scenario: Primary plus failover persists in order

- **WHEN** an admin submits `[m-a, m-b]` for explore
- **THEN** the persisted chain is exactly `[m-a, m-b]` and the list endpoint returns them in order with a failover count of 1

#### Scenario: Duplicate entry rejected

- **WHEN** an admin submits `[m-a, m-a]` for any agent
- **THEN** the request is rejected with 400 and the persisted chain is unchanged

#### Scenario: Over-length chain rejected

- **WHEN** an admin submits 6 entries for any agent
- **THEN** the request is rejected with 400 and the persisted chain is unchanged

#### Scenario: Single entry remains valid

- **WHEN** an admin submits exactly one entry
- **THEN** it persists as the primary with zero failover, preserving current single-model behavior

### Requirement: Suggestions fill the primary only

Suggestion generation (free/economy/performance) SHALL rank as today but its accepted write SHALL replace only `chain[0]`, preserving entries 1..n unchanged. An empty chain SHALL be created with the suggestion as its primary.

#### Scenario: Accepted suggestion preserves failover

- **WHEN** explore has chain `[m-a, m-b]` and the admin accepts suggestion `m-c`
- **THEN** the chain becomes `[m-c, m-b]`

### Requirement: Verification covers the primary

Apply-time verification SHALL exercise only `chain[0]`; failover entries SHALL be reported as unverified standby and SHALL NOT trigger inference.

#### Scenario: Apply reports standby entries

- **WHEN** Apply succeeds for a two-entry chain
- **THEN** the response identifies the primary result and marks the second entry unverified standby

## ADDED Requirements

### Requirement: Admin UI chain editor

The Admin UI SHALL edit ordered chains per agent with add, remove, and reorder up to 5 entries, duplicate and length guards with explanatory errors, an unconfigured empty state with one-click suggestion fill, and per-row failover counts plus fallback activity from the ledger. No timestamp columns SHALL be added.

#### Scenario: Editor round-trips order

- **WHEN** an admin reorders failover entries and applies
- **THEN** the persisted chain order matches the editor and the list view shows the same order and count

### Requirement: Config change effective log

Every persisted chain change (Admin Apply, suggestion-accepted write, reconciler fill, or clear) SHALL append one structured log line carrying agent, old chain, new chain, source (admin-apply / suggestion-apply / reconciler-fill / clear / rollback), and the managed-restart result that made it effective (or the failure that prevented effect). The prefix SHALL be stable and greppable (`[agent-models] chain-change`). Rollback, when it occurs, SHALL log as a second line with source `rollback` and the restored chain.

#### Scenario: Admin apply logged

- **WHEN** an admin changes explore from `[m-a]` to `[m-c, m-b]` and the restart succeeds
- **THEN** one line records `explore`, old `[m-a]`, new `[m-c, m-b]`, source `admin-apply`, and restart ok

#### Scenario: Reconciler fill logged

- **WHEN** the hourly run fills an empty librarian chain
- **THEN** one line records source `reconciler-fill` with old empty and the new chain

#### Scenario: Failed effect logged

- **WHEN** a write succeeds but the managed restart fails
- **THEN** one line records the write plus restart failure, followed by the rollback line when rollback runs

## REMOVED Requirements

### Requirement: Pinned file retired

The separate pinned-agent record SHALL NOT exist. A non-empty chain is the manual record; reconciliation SHALL treat every non-empty chain as manual and leave it untouched. The legacy `agent-model-pinned.json` file SHALL be archived on first run and never read.

#### Scenario: Legacy pin file ignored

- **WHEN** a stale `agent-model-pinned.json` lists an agent whose chain is non-empty
- **THEN** the file is archived and the chain is left untouched regardless of its contents
