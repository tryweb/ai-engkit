# Migrate Repair Pass Must Not Re-Assert V1-Active on Re-Runs

## Context

`upgrade.sh` `v2_migrate_credentials` migrates V1 registry keys into the
opencode v2 credential store on `--to-v2` hosts. After connecting keys it runs
a repair pass that re-activates the V1-active key per provider (connecting
auto-activates the newest key, so the pass restores V1's choice). The same
function is re-run later for prune-only cleanup (no new keys to connect).

## Problem

On host `.64`, every prune re-run flipped the user's current store-active
credential back to the V1 snapshot's choice: the V1 `auth.json` is frozen at
migration time (its active key was a hand-deleted orphan), so the repair pass
— which keys off that frozen value — reverted a deliberate user switch
(`5. market…` → orphan-value credential) each time it ran. Display (Center /
Admin) followed the flag, so the host appeared to "forget" the user's
setting after every maintenance run. `auth.json` (what inference reads) was
not touched, so inference and display disagreed.

## Solution

Gate the repair pass on the run having actually connected keys (`[ -n "$spec" ]`):

- Fresh migration (`spec` non-empty): repair runs as before — restores V1's
  active choice into the settled store.
- Prune-only re-run (`spec` empty, "No new V1 registry API keys to
  connect"): repair skipped entirely — the store's current active stands.

One-line change in `upgrade.sh`; verified on `.64` by re-running the
migrate: no "Re-activated" line, store flag stayed on the user's choice.

## Why It Works

The repair pass exists to fix ordering skew *within a single migration run*
(connect auto-activating the newest instead of V1's active). Once a run
connects nothing, there is no skew to repair — any deviation from the V1
snapshot is by definition a later deliberate change (user switch via Center /
Admin, which v2.1.4+ also syncs to `auth.json`), and "repairing" it is
reverting user intent.

## Side Effects / Tradeoffs

- If a fresh migration connects keys but the operator *wants* a different
  active than V1's, they still switch afterwards as before; the gate only
  stops *later* runs from undoing it.
- The gate keys off `$spec`, which is computed in the same function scope —
  do not refactor the connect loop to clear it before the repair block.

## Evidence

- `.64`: V1 `activeKeyId = k-mvgb63ov` (orphan value `…AKWu`, deleted from
  store by hand). Two prune runs each re-activated the `…AKWu`-value store
  credential (`W7AV`), moving display off the user's `Qyaw` (`5. market…`);
  `auth.json` stayed `…rYUg` throughout. After the gate, re-run left the
  flag on `Qyaw`.
- `bash -n upgrade.sh` clean after the edit.

## Related Files

- `upgrade.sh` — `v2_migrate_credentials`, repair-pass block after the
  connect loop
- Host state: `/opt/ai-engkit/admin-data/provider-keys.json` (V1 snapshot,
  frozen), V2 store via `opencode api credential.list`

## Tags

- upgrade, v2-migration, credential, active-key, repair-pass, prune, troubleshooting
