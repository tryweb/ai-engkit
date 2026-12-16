# OpenCode Go Credential Switch Stuck on Old Key Until All Keys Are Deleted and Recreated

## Context

Admin Dashboard manages OpenCode Go API keys (`integrationID: opencode-go`) through the OpenCode server credential APIs (`credential.list`, `credential.activate`). The Admin providers page marks the key whose `active` flag is true. This matters when one Go account runs out of quota and traffic must move to another account.

## Problem

Switching the active Go key in Admin updated the database flag but inference kept billing the previous key:

- `credential.list` (global scope and project-directory scope) reported `5. market@mail.everplast.net` as the only `active=true` row.
- Admin `/api/providers` agreed (`activeKeyId` pointed at `5.`).
- New chat requests after the switch still appeared under `Legacy: 6. jonathan.iii.tw@gmail.com` in opencode.ai Activity Logs, and the `6.` quota kept moving (rolling/monthly increased) while the `5.` quota stayed flat (monthly 45%, rolling 3%).
- Restarting the ai-dev container did not move traffic: the server restarted, the DB still said `5.` active, and post-restart requests still billed `6.`.

The earlier `v2.0.32` Admin fix (`cf64d81`, `2e8196a`) only corrected which key Admin *displays* as active (read `credential.list` instead of list order). It did not change which key inference actually uses.

## Solution

Delete **all** `opencode-go` credentials, then recreate them (re-add the keys). After the full delete-and-recreate cycle, the active-key switch works normally again.

Verified workaround sequence:

1. In Admin (or OpenChamber auth UI), delete every `opencode-go` key.
2. Re-add the Go keys.
3. Select the desired active key.
4. Confirm with a new request: check opencode.ai Activity Logs for the newest row's `User` field, and confirm the expected key's quota moves via `GET /api/providers/opencode-go/usage`.

Do not rely on the Admin green dot or the `active` flag alone; confirm with quota movement or Activity Logs on a fresh request.

## Why It Works

The observed behavior is consistent with stale credential-selection state on the server side: the `active` flag write lands in `opencode.db` (all six rows were rewritten at the switch timestamp with only `5.` set active), but the running inference path keeps resolving the previous key. Container restart alone did not clear it in this incident. Deleting all credentials for the integration removes whatever stale selection/mapping the server holds, so recreated rows start from a clean state. The exact server-side caching or selection mechanism was not identified from inside the container; this entry records the recovery procedure, not the root cause.

## Third Layer Found Later (2026-12-16, host .64): `auth.json` vs Store Flag

A follow-up incident showed the same symptom with a sharper cause. Three sources of "active" disagreed on one host:

- file registry `activeKeyId` = orphan file-only key (`k-mvgb63ov`, value tail `AKWu`, deleted from store by hand, kept in file as backup),
- store `active=true` = `cred_…xZME` (`4. everstar…`),
- `auth.json` `opencode-go.key` tail = `AKWu` — and **inference billed `AKWu`**, i.e. it followed `auth.json`, not the store flag.

Code reason (`src/admin/agent/commands.ts`): the V1 set-active path (`finishKeySetActive`) does `setActiveProviderKey` (file) **plus `applyKeyAndRestart`** (writes the key value into `auth.json`, clears provider cache, restarts ai-dev). The V2 set-active path (`finishKeySetActiveV2`) only calls `credential.activate` (flips the store flag) — it never touches `auth.json` and never restarts. So on V2 stacks, switching keys in Center/Admin moves the display (both UIs read the store flag) while inference keeps using the `auth.json` value until something takes the V1 path (e.g. activating a file-resident key, which is exactly how the orphan got into `auth.json`).

Related display trap: the V1 union overlay (`collectProvidersMeta`) marks a store row active only when the file `activeKeyId` is null; with an orphan file key selected, Center shows "Selected in registry" on the orphan row and unselected on every store row regardless of the store flag.

Triage shortcut: compare three tails — file `activeKeyId`, store `active=true` id, `auth.json` `opencode-go.key` last 4 chars. If `auth.json` disagrees with the store flag, no amount of re-clicking active in the UI will move inference on the V2 path.

Implemented as `f323214` (shipped in v2.1.4, verified end-to-end on host .64):
after `credential.activate`, `finishKeySetActiveV2` fetches the credential's
key value via new `readV2CredentialKey` (`credential.list` carries plaintext
values; the helper extracts only the one key and never logs raw output) and
runs it through the existing `applyActiveKey` (auth.json write + provider
cache clear) before the restart — V1-path parity. Failure handling: null
value (OAuth-style creds with no key) skips the sync and keeps the old path;
auth.json write failure rolls the store flag back to the previous active and
reports failure, so display and inference never disagree silently. Unit tests
cover all three branches (99 pass in `commands.test.ts`). Live proof: on .64,
clicking `5. market@mail.everplast.net` in Center flipped the store flag AND
`auth.json` (`…rYUg`) in one action; inference followed. Center needs no
changes (dumb renderer).

## Side Effects / Tradeoffs

- Deleting all keys is disruptive: every Go account is unusable between delete and recreate. Do it during low-traffic time and have the key values ready to re-enter.
- Recreating keys changes credential IDs (e.g. `cred_...soDL` becomes a new ID); anything referencing the old credential ID will not carry over.
- Usage history on the opencode.ai side (per-workspace rows such as `ichiai-Default` vs `5. Default`) is unaffected, but local `active` state is rebuilt from scratch.
- `credential.list` returns full plaintext credentials; when diagnosing, filter inside the container (`jq` on label/active only) and never paste raw output into chat or logs.
- Dev-stack `VERIFY-*` placeholder keys live in the dev volume only and are unrelated to prod; do not delete prod keys while intending to clean dev.

## Evidence

- `opencode.db` credential table: six `opencode-go` rows rewritten at the switch time (13:37:42), only `5.` with `active=1`.
- `credential.list` in both default and project-directory scopes agreed `5.` was active; `opencode.json` had no pinned `apiKey` and no `OPENCODE_API_KEY` env override was set.
- Post-switch, post-restart (server restarted 13:50:44) chat requests still logged as `Legacy: 6.`; `6.` quota moved (rolling 11% to 12%, monthly 25% to 26%) while `5.` stayed at monthly 45% / rolling 3%.
- User-reported recovery: after deleting all Go keys and recreating them, key switching worked normally again.
- Admin usage endpoint `GET /api/providers/opencode-go/usage` returns per-key quota and is the non-destructive way to tell which key is actually being billed.

## Related Files

- `src/admin/lib/opencode-v2.ts` — `credentialActivate`, `listCredentialActives`, CLI calls
- `src/admin/lib/provider-meta-v2.ts` — active-key marking and first-row fallback logic
- `src/admin/lib/opencode-go-usage-v2.ts` — per-credential `https://opencode.ai/zen/go/v1/usage` checks
- `src/admin/routes/providers.ts` — V2 key activation route
- `src/admin/lib/provider-meta-v2.test.ts` — active-key regression tests

## Tags

- opencode-go, credential, active-key, credential.activate, inference-routing, admin-dashboard, quota, troubleshooting
