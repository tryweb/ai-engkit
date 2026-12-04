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
