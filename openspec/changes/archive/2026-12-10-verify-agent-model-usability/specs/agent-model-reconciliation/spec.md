## MODIFIED Requirements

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
