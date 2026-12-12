# OpenChamber Git Graph Extension (v1 Graph Replacement on 2.x)

## Context

OpenChamber 2.8.1's Git panel redesign removed the standalone History and
Graph dialogs ("no graph history any more", upstream #7763, status Backlog).
What remains built-in is recent commits + per-commit diffs inside the Git
panel. Users who miss the v1-style full graph (colored lanes, all-branch
scope, filter, fullscreen) can restore it with the community extension
**DevOps Git Graph** (`github.com/MltStephane/openchamber-git-graph`,
v1.1.0, requires OpenChamber >= 1.24.0). This entry records the install flow
verified on OpenChamber 2.8.2 (ai-engkit-v2dev) end to end, including what to
pin and what not to bake.

## Problem

- 2.8.x has no built-in full graph view; #7763 (classic layout with graph
  back) is Backlog with the graph called out as "would have to be rebuilt",
  and #7138 (graph as default view) is a different ask (change everyone's
  default, not an option).
- Waiting on upstream leaves v1 users without the graph they rely on to see
  what agents committed across branches.

## Solution

Baked into the image since ai-engkit v2 (Dockerfile `ARG GIT_GRAPH_VERSION`,
cloned to `/opt/openchamber/extensions/git-graph`; `entrypoint.d/09-deploy-
openchamber-extensions.sh` syncs it into the OpenChamber data dir and merges
the `extensions.json` registration with the `service` capability pre-granted).
Fresh installs get the panel + page with no manual steps; an explicit user
removal (Settings → Extensions → Remove) is respected and never re-registered.

Manual fallback (unchanged, still works):

1. OpenChamber → Settings → Extensions → Add extension.
2. Paste the Git URL (pin a commit with `#`, e.g.
   `https://github.com/MltStephane/openchamber-git-graph` — verified at
   commit `1cbc670` (2026-11-10, "feat(panel): use custom icon")). Folder
   installs run from the folder; URL installs are copied into OpenChamber's
   data dir (original untouched; updates offered from Settings when the repo
   moves).
3. Approve the permission dialog ("Allow and enable"). The extension declares
   a local service that runs `git` (read-only: `log`, `rev-parse`,
   `symbolic-ref`, `status`, `for-each-ref` via `execFile`, no shell, with
   `GIT_OPTIONAL_LOCKS=0` so it never locks repos agents use).
4. Open it from the new rail icon (side panel) or the Pages menu (fullscreen
   page). Tabs: All branches / Current branch; text filter on subject/author;
   500 commits per page; header shows branch (or detached HEAD) + uncommitted
   count; click/Enter opens the diff; Copy puts the full hash on the clipboard.

Verified behavior on 2.8.2: install card shows `Git Graph / Enabled /
v1.1.0`; the local service goes `stopped` → `ready` on first panel open;
the panel renders tabs, filter, status line and Retry; with a real repo open
it draws lanes, ref badges and diffs. A non-repo project dir correctly shows
the extension's not-a-repo state (proves panel → host → service → git
round-trips through OpenChamber's guest proxy).

### Which "Git Graph" listing to pick

The directory shows two cards with the same name — pick the read-only one
by MltStephane (this entry). The other card (mattv8) is the extracted graph
of upstream PR #3008, which was closed unmerged; it carries commit-menu
write operations (checkout/cherry-pick/revert/rebase/reset) and installs
from a moving branch URL that cannot be pinned. It was not verified on
2.8.2, and its write operations do not fit agent-driven repos. Write
operations remain available via terminal and the built-in Git panel.

## Why It Works

- The extension talks to git only through OpenChamber's guest service host
  (`host.serviceRequest` → local Node service on 127.0.0.1 with a token), so
  no browser or panel code touches repositories directly.
- The lane algorithm is deterministic single-pass (`src/graph.ts`); the repo
  ships its own tests including randomized-DAG lane coverage.
- Read-only by construction: no checkout/commit/push/rebase code paths, no
  network in the panel iframe.

## Side Effects / Tradeoffs

- **Bake decision (revisited 2026-12-07): now baked.** The original
  do-not-bake call rested on three conditions, all met: upstream added the
  MIT license (`LICENSE` + `"license": "MIT"`, issue #5, closed 2026-12-06),
  ships release tags (`v1.2.0` pinned via `GIT_GRAPH_VERSION`), and declares
  `engines.openchamber >= 1.24.0`, compatible with the OpenChamber 2.x in this
  image. The license gate in the Dockerfile (`LICENSE` file
  + MIT field check) fails the build on anchor drift instead of silently
  shipping reduced coverage.
- Single-maintainer side project ("personal extension, no
  third-party users" per its own docs): pin the verified commit, re-verify
  after any OpenChamber minor bump (the 2.8.1→2.8.2 managed-registry move is
  a reminder that guest-adjacent internals do shift).
- While the panel is visible it polls `/head` every 3 s (log re-read only
  when refs/HEAD/branch change; pauses on error until Retry). Negligible
  when closed (service stays stopped until opened).
- URL installs are copied into OpenChamber's data dir; remove via Settings
  → Extensions → Remove (deletes the copy). Folder installs run in place.
- Verification leftovers in ai-engkit-v2dev (2026-12-04): extension installed
  + enabled, demo repo at `/tmp/demorepo` (main/feature/hotfix + merge +
  tag), `/tmp/cdp*` driver scripts on the host checkout (not committed).

## Evidence

- Live UI automation on 2.8.2 (headless Chromium + CDP, screenshots per
  step): password gate → Settings → Extensions → Add (URL pre-filled) →
  "Added Git Graph" toast + `Needs approval` card → Allow and enable →
  card `Git Graph / Enabled / v1.1.0` → `GET /api/guests` returns
  `[{"id":"git-graph","enabled":true,"version":"1.1.0"}]` → service status
  `stopped` → `ready` after panel open → panel renders with tabs/filter.
- Standalone service check (extension README's documented method):
  `OPENCHAMBER_SERVICE_PORT=47999 node service/main.js` → `/health ok`;
  `/head` + `/log?scope=all` on the ai-engkit repo returned parents + refs
  (`v2`, `origin/v2`, `v1.26.4`, `origin/main`, `v2.0.30`…) with `hasMore`.
- Extension's own suite at the pinned commit: `bun test` 271/271
  (incl. lane determinism over random DAGs; one file needs `bun install`
  first for `@openchamber/sdk` types).
- Upstream: #7763 (Backlog, bot confirms "no graph component remains, just
  the unused `gitView.graph.title` string"), #7138 (open, graph-by-default).
- v1 baseline: 1.24.2 bundle contains the lane renderer
  (`GitView-*` with `fromLane`/`toLane`/`totalLanes`) and separate
  `onOpenHistory`/`onOpenGraph` entries — i.e. what was removed.

## Related Files

- `Dockerfile` (`ARG GIT_GRAPH_VERSION`, baked source at `/opt/openchamber/extensions/git-graph`)
- `entrypoint.d/09-deploy-openchamber-extensions.sh` (data-dir sync + `extensions.json` registration)
- `THIRD-PARTY-NOTICES.md` (MIT attribution row)
- `docs/knowledge/tooling/v2-plugin-bake.md` (contrast: first-party baked
  bundles vs third-party UI extensions)
- `docs/knowledge/architecture/openchamber-git-graph-removal-rationale.md`
  (why upstream removed the built-in graph in 2.8.1 and the decision trail)
- Upstream: `https://github.com/MltStephane/openchamber-git-graph`
- Upstream tracking: `https://github.com/openchamber/openchamber/issues/7763`
  (Backlog), `.../issues/7138` (open)

## Tags

- openchamber-2.8
- git-graph
- extensions
- guest-service
- v1-parity
- baked
