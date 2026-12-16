# Upgrade Engine: Throwing Subscriber Breaks Upgrade State Machine

## Context

AI-EngKit Admin Dashboard's Upgrade Engine runs a 7-step pipeline (`digest_compare` → `backup` → `merge_env` → `recreate` → `poll_health` → `reconcile` → `cleanup`) and emits progress via SSE (`GET /api/upgrade/log`). Subscribers include browser SSE clients and the center-agent event bridge (`createUpgradeEventBridge`), which forwards upgrade events to a remote center over a websocket.

The pipeline state is held in a module-level `currentState` variable (`idle` / `running` / `completed` / `failed`). `emit()` notifies all subscribers synchronously.

## Problem

An upgrade triggered via the Admin UI failed at `digest_compare` with message `Failed to pull image: ` (empty stderr) and the admin state stayed `running` forever. Subsequent upgrade requests were rejected with `Upgrade already in progress`, requiring a manual `docker restart ai-engkit-admin-v2` to recover.

Root cause had two layers:

1. **Operational**: `docker pull` of the ~1.5 GB v2.1.5 image exceeded the admin's 180 s `pullImage` timeout on the target host's network (a layer kept retrying `Retrying in N seconds`). The pull itself never completed within the budget.
2. **Code bug (the real defect)**: When a subscriber threw during `emit()` — e.g. an SSE client whose controller was already closed (`Invalid state: Controller is already closed`), or a center-agent bridge whose `send()` failed on a dropped websocket — the exception propagated out of `emit()` into `runUpgrade()`'s `try` block. The `catch` block's `emit(failedStep, "failure", ...)` then threw again, so `currentState = "failed"` was never executed and the state stayed `running`.

The first layer was masked/recoverable (re-pull + re-trigger). The second layer is what made the failure sticky and is the reusable defect.

## Solution

Make `emit()` resilient: wrap each subscriber invocation in try/catch and drop throwing subscribers instead of propagating.

```ts
// src/admin/lib/upgrade.ts
function emit(step, status, message): void {
  const event = { ... };
  eventLog.push(event);
  const dead: ((event: UpgradeEvent) => void)[] = [];
  for (const sub of [...logSubscribers]) {
    try { sub(event); }
    catch { dead.push(sub); }
  }
  if (dead.length > 0) {
    logSubscribers = logSubscribers.filter((s) => !dead.includes(s));
  }
}
```

Defense-in-depth in the center bridge, so a dead sink detaches cleanly rather than lingering:

```ts
// src/admin/lib/upgrade-event-bridge.ts
function onEvent(event): void {
  try { send(event); }
  catch { detach(); return; }
  if (event.step === "cleanup" && (event.status === "success" || event.status === "failure")) {
    detach();
  }
}
```

## Why It Works

- `emit()` is the single choke point through which every subscriber is notified, so guarding it once protects all subscriber kinds (SSE clients, center bridge) without touching each call site.
- Dropping a dead subscriber on first throw means subsequent emits no longer attempt to notify it; the client can still recover progress by polling `GET /api/upgrade/status`, which does not use SSE.
- With `emit()` non-throwing, `runUpgrade()`'s `catch` block reaches `currentState = "failed"`, so the state machine always transitions and future upgrades are not blocked.

## Side Effects / Tradeoffs

- A client whose subscriber is dropped mid-upgrade stops receiving live SSE events for the remainder of that run; it must poll `/api/upgrade/status` (or reconnect) to see final state. Acceptable, since status is authoritative.
- The operational 180 s pull timeout is unchanged; large images on slow networks may still require a manual pre-pull (`docker pull ghcr.io/tryweb/ai-engkit:<tag>`) before triggering the upgrade. Consider raising the timeout or pre-pulling as part of the runbook.
- Admin container image must be rebuilt/redeployed for this fix to take effect in production; until then, the manual recovery remains `docker restart ai-engkit-admin-v2`.

## Evidence

- Reproduced: triggering an upgrade on 192.168.11.198 with `CENTER_URL` set failed at `digest_compare` and left state `running`; `/api/upgrade/status` showed event `digest_compare` / `failure` / `Invalid state: Controller is already closed`.
- After fix: added regression test `runUpgrade with a throwing subscriber` (injects `subscribe(() => { throw new Error("Controller is already closed"); })`), asserts `getState() === "failed"` and `result === false`. Passes.
- Full suite: `bun test src/admin` → 1498 pass, 0 fail; `bunx tsc --noEmit` clean (aside from pre-existing unrelated error, now also fixed).

## Related Files

- `src/admin/lib/upgrade.ts` — `emit()`, `runUpgrade()` catch block, `subscribe()`
- `src/admin/lib/upgrade-event-bridge.ts` — `onEvent()`, `createUpgradeEventBridge()`
- `src/admin/routes/upgrade.ts` — `/api/upgrade/log` SSE endpoint
- `src/admin/lib/upgrade.test.ts` — regression test
- Related knowledge: `docs/knowledge/troubleshooting/upgrade-engine-sse-and-compose-pitfalls.md`

## Tags

upgrade, sse, state-machine, subscriber, center-agent, event-bridge, controller-closed, stuck-running