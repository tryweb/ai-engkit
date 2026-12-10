## MODIFIED Requirements

### Requirement: List agent model configuration
The system SHALL expose a read endpoint returning, for every live subagent, its configured ordered chain from `chains.<name>.chain`, its currently resolved model from the managed OpenCode server `/agent` endpoint, and whether those values agree. Each entry SHALL report the primary (chain entry 0), the failover count (entries 1..n), and per-agent fallback activity from the spend ledger when present. The response SHALL expose explicit inference verification separately from configured and runtime-loaded state, including verification status. A schema-invalid agent chain SHALL be reported as invalid and SHALL NOT be presented as an effective configured model. Historical successful-request metadata SHALL NOT by itself mark a model as currently usable or effective.

#### Scenario: List a freshly verified configured model
- **WHEN** a configured primary is loaded by the managed server and a fresh explicit inference verification returns matching provider and model metadata
- **THEN** the response reports the model as configured, runtime-loaded, and verified usable

#### Scenario: List all agents with configured and resolved models
- **WHEN** an authenticated admin requests the agent model list and an agent has a configured chain while the managed server reports a live provider and model
- **THEN** the response contains the full ordered chain, the resolved values, their agreement state, the failover count, and the independent verification state

#### Scenario: Historical request does not prove current usability
- **WHEN** historical request metadata matches the configured model but the latest explicit verification is absent, expired, timed out, or failed
- **THEN** the response reports the historical match separately and does not mark the model as currently verified usable or effective

#### Scenario: Persisted and live models disagree
- **WHEN** the configured primary differs from the managed server's resolved model
- **THEN** the response reports both values, marks the runtime state as mismatched, and does not claim fresh usability

#### Scenario: Agent without configuration reports resolved plugin model
- **WHEN** a live subagent has no configured chain
- **THEN** its response has no configured primary, reports the live `/agent` provider and model, and identifies the source as plugin resolution without claiming inference usability

#### Scenario: Invalid agent chain is surfaced, not silently ignored
- **WHEN** an agent chain is empty when a model is expected, exceeds 5 entries, contains duplicates, or holds a malformed provider/model reference
- **THEN** the response reports the validation failure and does not claim that agent's configured model is effective or usable

### Requirement: Apply confirmation and runtime reporting after restart
 Both `PUT /api/agent-models` and `PUT /api/agent-models/:agent` SHALL accept an optional body field `verification` whose value is `"readiness"` or `"inference"`; omitted `verification` SHALL mean `"readiness"`, and any other value SHALL be rejected with HTTP 400. After an atomic write, the system SHALL restart only managed OpenCode and SHALL leave the `ai-dev` container running. It SHALL confirm that the replacement managed server is reachable and that the configured primary is loaded by the live `/agent` and provider state. The default Apply operation SHALL NOT call the pre-apply model probe, successful-request verification, post-restart model probe, or any other billable model request, including `POST /session/*/message`. Real model usability verification SHALL be available only when `verification` is `"inference"` through an explicit user-triggered action that clearly warns it may consume provider quota. A readiness Apply SHALL have a hard overall limit of 180 seconds; an inference verification SHALL have a hard overall limit of 300 seconds. The system SHALL restore the previous configuration and attempt to restore the previous managed runtime when the managed restart fails or an explicitly requested post-restart probe conclusively reports `unavailable` or `retired`. A runtime model mismatch SHALL be reported without rollback. A quota-exhausted result SHALL be represented by `ProbeStatus: quota_exceeded` during probing and by an `ApplyResult` with `ok: true`, `status: "applied_with_quota_warning"`, existing resolved/request metadata, and a non-secret warning after a successful write/restart. It SHALL not be retried automatically and SHALL not trigger rollback. HTTP 429 and provider quota markers SHALL be classified as terminal `quota_exceeded` for the current probe and SHALL not be retried automatically. Single-agent inference Apply SHALL verify only its target; batch inference Apply SHALL verify each targeted agent and return a result for each target. The system SHALL expose an authenticated `POST /api/agent-models/verify` operation that SHALL not write configuration or restart managed OpenCode. Its optional `agents` array SHALL select individual configured agents; when omitted, it SHALL verify every configured primary model. A selected agent without a configured primary SHALL return `unconfigured` without issuing inference. The verification operation SHALL deduplicate inference by provider/model/credential fingerprint while preserving per-agent results. An inference verification SHALL cancel and clean up the temporary session after timeout and return a terminal result rather than leaving the parent operation or UI indefinitely pending. Every persisted chain change (Admin Apply, suggestion-accepted write, reconciler fill, or clear) SHALL append one structured log line carrying agent, old chain, new chain, source, and the managed-restart result; rollback SHALL log as a second line with source `rollback`.

#### Scenario: Apply confirms configuration without inference
- **WHEN** the atomic write and managed restart succeed and the replacement server reports the configured model through readiness and live configuration endpoints
- **THEN** the system reports the apply as successful without sending a temporary-session inference request, and the `ai-dev` container remains running

#### Scenario: Apply is effective after restart
- **WHEN** the atomic write and managed restart succeed and readiness/configuration metadata confirms the configured provider and model
- **THEN** the system reports the apply as successful and the `ai-dev` container remains running

#### Scenario: Explicit usability verification succeeds
- **WHEN** an admin explicitly requests model usability verification and the temporary-session inference response metadata matches the configured provider and model
- **THEN** the system reports the model as verified and identifies that the verification may consume provider quota

#### Scenario: Verify one configured agent without changing configuration
- **WHEN** an admin requests `POST /api/agent-models/verify` with one configured agent
- **THEN** the system verifies only that agent, returns its result, and leaves routing configuration and the managed server unchanged

#### Scenario: Verify all configured agents
- **WHEN** an admin requests `POST /api/agent-models/verify` without an `agents` list
- **THEN** the system returns one result for every configured primary model, deduplicates identical provider/model/credential probes, and leaves configuration unchanged

#### Scenario: Verify an unconfigured agent
- **WHEN** an admin requests verification for an agent without a configured primary model
- **THEN** the system returns `unconfigured` for that agent without issuing an inference request

#### Scenario: Persisted chain change is audit-logged
- **WHEN** an Apply, suggestion accept, reconciler fill, or clear persists a chain change and the managed restart completes
- **THEN** one structured log line records agent, old chain, new chain, source, and the restart result; a rollback logs a second line with source `rollback`

#### Scenario: Apply persists but runtime differs
- **WHEN** the top-level model remains present after restart but live model metadata reports another model
- **THEN** the system reports both models as `runtime_mismatch` and does not roll back the persisted value

#### Scenario: Restart failure restores snapshot
- **WHEN** the atomic write succeeds but the managed restart fails
- **THEN** the system restores the previous routing snapshot, attempts to restart managed OpenCode with that configuration, and reports `restart_failed`

#### Scenario: Conclusive unavailable probe restores snapshot
- **WHEN** an explicitly requested post-restart probe reports `unavailable` or `retired`
- **THEN** the system restores the previous routing snapshot, restarts managed OpenCode with that configuration, and reports `probe_failed`

#### Scenario: Inconclusive probe keeps applied configuration
- **WHEN** an explicitly requested probe reports `retryable` or `unreachable`
- **THEN** the system keeps the applied configuration and reports `unverified` without rollback

#### Scenario: Provider quota is exhausted
- **WHEN** the provider reports free-usage exhaustion, insufficient quota, or an equivalent terminal billing limit during an explicit verification
- **THEN** the system keeps the applied configuration, stops further automatic verification for that provider/model, and reports `applied_with_quota_warning` without rollback

#### Scenario: Verification request reaches its bound
- **WHEN** readiness Apply exceeds 180 seconds or inference verification exceeds 300 seconds
- **THEN** the backend stops waiting, the frontend uses a 190-second readiness deadline or 310-second inference deadline, reports an actionable timeout state, and SHALL NOT leave the UI in an indefinite applying state

#### Scenario: Rollback recovery failure is surfaced
- **WHEN** the system cannot restore the snapshot or cannot recover managed OpenCode after a rollback-triggering failure
- **THEN** the system reports `rollback_failed` and does not claim the new configuration is effective
