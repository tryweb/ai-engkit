## Purpose

Keep Agent Model assignments usable at startup, after provider credential changes, and after an Admin model save by combining deterministic selection with real inference proof and provider-scoped health caching.

## Requirements

### Requirement: Reconciliation triggers
The system SHALL trigger Agent Model reconciliation when managed OpenCode becomes ready during startup, after a successful provider credential mutation, when an Admin saves an Agent Model, or hourly for missing chains. Provider credential mutations SHALL include API-key add, activate, and delete, plus OAuth apply and disconnect. Provider-definition edits and runtime request errors SHALL NOT trigger reconciliation under this capability.

#### Scenario: Startup readiness triggers reconciliation
- **WHEN** managed OpenCode first becomes ready during container startup
- **THEN** the system runs Agent Model reconciliation once for all configurable Agents

#### Scenario: API-key mutation triggers reconciliation
- **WHEN** an Admin successfully adds, activates, or deletes a provider API key
- **THEN** the system invalidates health results for that provider and runs reconciliation after managed OpenCode is ready with the changed credential

#### Scenario: OAuth mutation triggers reconciliation
- **WHEN** an Admin successfully applies or disconnects a provider OAuth credential
- **THEN** the system invalidates health results for that provider and runs reconciliation after managed OpenCode is ready with the changed credential

#### Scenario: Agent Model save triggers reconciliation
- **WHEN** an Admin submits a valid `PUT /api/agent-models/:agent` request
- **THEN** the system applies and verifies that Agent's requested primary through the reconciliation policy

#### Scenario: Hourly run fills missing chains only
- **WHEN** the hourly reconciliation run finds agents with empty chains
- **THEN** it fills at most those agents from the active policy ranking and reports all other agents untouched

### Requirement: Serialized reconciliation
The system SHALL permit only one reconciliation writer at a time across all trigger sources. If one or more triggers arrive while reconciliation is running, the system SHALL retain pending work and run reconciliation again after the active run completes. It MAY coalesce redundant pending triggers that affect the same scope.

#### Scenario: Trigger arrives during active reconciliation
- **WHEN** a provider credential mutation occurs while startup reconciliation holds the write lock
- **THEN** the active run completes before a subsequent run evaluates the changed provider credential

#### Scenario: Redundant pending triggers are coalesced
- **WHEN** multiple Agent Model saves for the same Agent arrive while one run is active
- **THEN** the system MAY process them in one subsequent run using the latest accepted configuration request

### Requirement: Real usability proof
The system SHALL distinguish catalog visibility, provider connectivity, and real model usability. Automatic assignment (reconciler fill of an empty chain) SHALL require only presence in the connected-provider catalog and a connected provider; it SHALL NOT send inference probes. Real usability proof SHALL come only from explicit user-triggered inference verification: a model is verified only when a bounded temporary-session inference returns a non-empty response whose metadata matches the requested provider and model. Catalog visibility, connectivity, `/agent` resolution, or historical request metadata alone SHALL NOT mark a model healthy. Provider quota exhaustion, gateway timeout, request timeout, cancellation, or aborted child execution SHALL be treated as inability to prove usability and SHALL NOT authorize automatic replacement or selection.

#### Scenario: Fill uses catalog presence without inference
- **WHEN** an agent has no configured chain and a policy-ranked candidate exists in the connected-provider catalog
- **THEN** reconciliation persists it as the primary without sending any inference request

#### Scenario: Explicit inference confirms requested model
- **WHEN** bounded temporary-session inference returns a non-empty assistant response with metadata matching the requested provider and model
- **THEN** the system classifies that model as verified for the current provider credential

#### Scenario: Provider quota prevents proof
- **WHEN** temporary-session inference reports free-usage exhaustion, insufficient quota, or an equivalent terminal billing limit
- **THEN** the system does not classify the model as healthy, does not automatically replace the current configuration, and reports a quota-limited result

#### Scenario: Gateway timeout prevents proof
- **WHEN** temporary-session inference reaches its hard deadline or the provider returns a gateway timeout
- **THEN** the system classifies the result as timeout/unverified and does not leave the verification task running indefinitely
### Requirement: Provider-scoped probe cache
The system SHALL scope each cached probe result to the provider ID, the model reference, and a fingerprint derived only from that provider's canonical auth-store entry. A credential change SHALL cause cache misses for the affected provider without invalidating unrelated providers. The system SHALL eagerly remove affected-provider entries after a successful API-key or OAuth mutation and SHALL also reject a cached result when the current provider fingerprint differs. Credentials and fingerprints SHALL NOT be exposed through logs or APIs.

#### Scenario: Key rotation invalidates one provider
- **WHEN** provider A's active API key changes while provider B is unchanged
- **THEN** provider A's models require new probes and provider B's unexpired cached results remain reusable

#### Scenario: OAuth credential change invalidates cached proof
- **WHEN** an OAuth apply or disconnect changes a provider's canonical auth-store entry
- **THEN** the next reconciliation does not reuse probe results created with the previous fingerprint

#### Scenario: Unchanged provider reuses valid proof
- **WHEN** the provider credential fingerprint and model reference are unchanged and the cached result has not expired
- **THEN** reconciliation MAY reuse that cached result without another inference request

### Requirement: Deterministic fill selection
Reconciliation SHALL write only agents whose chain is empty. For each empty chain, the system SHALL rank connected-catalog models by the active policy mode for the Agent's role profile and SHALL use the complete model reference as an ascending stable tie-breaker. It SHALL persist the top-ranked candidate as a single-entry chain without inference probing. Non-empty chains SHALL NOT be modified for any reason.

#### Scenario: Empty chain is filled deterministically
- **WHEN** an agent has no configured chain and two connected candidates tie on all ranking keys
- **THEN** reconciliation persists the lexicographically smaller complete model reference

#### Scenario: Non-empty chain is untouched
- **WHEN** an agent has a configured chain, including a stale or retired primary
- **THEN** reconciliation leaves that chain unchanged; staleness surfaces in the list view for manual repair

### Requirement: Conclusive replacement and fail-open behavior
The system SHALL NOT automatically replace or remove a configured chain, including when its primary is retired, quota-exhausted, or unresolvable. Stale primaries SHALL surface in the list view as not usable for manual repair. In-session model failures SHALL be handled by runtime failover (ordered chain walk, then one caller-model retry), never by rewriting configuration. The system SHALL NOT change configuration on `retryable`, `unreachable`, `timeout`, `quota_exceeded`, or `mismatch` outcomes, when any budget is exhausted, or when no candidate is available.

#### Scenario: Stale configured primary is preserved for manual repair
- **WHEN** an Agent's configured primary is retired from the catalog or its provider reports quota exhaustion
- **THEN** reconciliation leaves that chain unchanged and the list view reports it as not usable

#### Scenario: In-session failure does not rewrite configuration
- **WHEN** a session's configured entries fail retryably and the runtime falls over to a failover entry or the caller model
- **THEN** the persisted chain is unchanged; the hop is recorded in the fallback audit log and spend ledger only

#### Scenario: No candidate preserves configuration
- **WHEN** no policy-ranked candidate exists for an empty chain
- **THEN** reconciliation makes no change for that Agent

#### Scenario: Invalid configured reference preserved
- **WHEN** an Agent's configured chain head is not a valid provider/model reference
- **THEN** the entry fails validation at read time, the chain counts as empty for fill purposes, and no invalid reference is written back
### Requirement: Bounded probing
Reconciliation fills and runtime failover SHALL NOT send inference probes. Probing SHALL occur only in the legacy suggestion path and in explicit user-triggered verification, bounded by at most 12 distinct provider/model probes per run with a hard 90-second per-request deadline and a hard 300-second total deadline. A transient HTTP 429 MAY be retried once after honoring `Retry-After` up to 60 seconds; gateway timeout, timeout, quota, cancellation, and aborted results SHALL NOT be retried automatically. When a provider/model returns a terminal quota-exhausted result, the system SHALL record a provider/model/credential-fingerprint-scoped cooldown of 900 seconds and start no equivalent probes until it expires. A successful credential mutation for that provider SHALL invalidate the cached quota result.

#### Scenario: Probing stays out of reconciler fills
- **WHEN** the hourly or triggered run fills an empty chain
- **THEN** no inference request is sent and no probe budget is consumed

#### Scenario: Run reaches probe limit
- **WHEN** candidate evaluation reaches the configured distinct-probe limit or total deadline
- **THEN** the system starts no additional probes during that run and leaves unevaluated Agents unchanged

#### Scenario: Quota result stops equivalent probing
- **WHEN** a provider/model probe reports a terminal quota limit
- **THEN** the system starts no additional equivalent inference probes during that run and records a provider/model/credential-fingerprint-scoped cooldown result for 900 seconds
