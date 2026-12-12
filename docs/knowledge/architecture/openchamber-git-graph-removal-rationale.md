# OpenChamber Git Graph Removal: Why 2.8.1 Dropped It

## Context

OpenChamber 2.8.1 (released 2026-11-26) redesigned the Git panel: it merged
Git and Diffs into one surface and removed the standalone **History** and
**Graph** dialogs. ai-engkit v2 compensates by baking the community
`DevOps Git Graph` extension (`docs/knowledge/tooling/openchamber-git-graph-extension.md`).

This entry records **why** upstream removed the built-in graph, so future
tasks do not wait for a built-in restore that is not planned in the 2.x line.
There is no single official "we removed the graph" announcement; the decision
is reconstructable from GitHub issues and pull requests.

## Problem

The removal reads like an unexplained regression (users had just asked for the
graph to become the default in #7138, opened 2026-11-17, nine days before it
was deleted). Without the decision trail, it is unclear whether to:

- wait for upstream to restore the built-in graph, or
- treat the extension as the durable path and pin/verify it.

## Solution

The documented decision trail:

1. **Motivation — issue #2704** ("Combined Git and Changes View", 2026-08-05):
   users asked to fold the Changes view into Git and add a collapsible mini
   graph, because the two surfaces were redundant.
2. **Two large implementations were rejected unmerged** — PR #2759
   ("Combine Git and Changes into one VS Code-style surface", 2026-08-07) and
   PR #3008 ("integrated Git workspace with graph and side-by-side diffs",
   2026-08-19, ~130 files).
3. **Maintainer rationale — btriapitsyn on #3008, 2026-09-21:**
   > "I don't think this is the right fit for OpenChamber. It brings more Git
   > UI and implementation complexity than I want to maintain here. I'd like to
   > solve the navigation problem with a smaller change that fits the app's
   > existing layout."
4. **The full feature was redirected to extensions/SDK** — closing #2704 on
   2026-10-05: "the SDK now has what your Git extension needs, so that's where
   this lives now." (Earlier, #2759 was closed 2026-08-28 with "merging Git and
   Changes into one surface is not the direction we are taking.")
5. **What shipped instead — 2.8.1:** the "smaller change" merged Git + Diffs
   into one panel with inline diffs and Branch/Commit history scopes, but it did
   **not** port the graph. The graph component was deleted rather than moved.
6. **Upstream confirmation — issue #7763** (opened 2026-11-27, one day after
   2.8.1): the maintainer bot states "no graph component remains, just the
   unused `gitView.graph.title` string" and "the graph view is the piece that
   would have to be rebuilt." Status: **Backlog**. #7138 (graph as default)
   remains **open**.

In short: the graph was removed as collateral of a deliberately smaller
Git/Diffs unification, driven by **maintenance-cost avoidance**, with the
complete Git workspace pushed to the extension/SDK layer. Upstream did not
intend to keep an in-core graph in 2.x.

## Why It Works

- It separates product intent (reduce Changes/Git redundancy) from the
  maintenance cost of a full branch-graph renderer (lanes, ref badges,
  pagination, `.git` watchers).
- The extension path is real, not speculative: the SDK gained the hooks PR
  #3008's author needed, and the community extension `DevOps Git Graph` exists
  and is verified on 2.8.x (see the tooling entry).
- Treating the extension as durable — pin a release tag and re-verify on each
  OpenChamber minor bump — is the evidence-backed strategy.

## Side Effects / Tradeoffs

- `DevOps Git Graph` is single-maintainer; guest-adjacent internals can shift
  between minors (the 2.8.1→2.8.2 managed-registry move is precedent).
- #7763 (Backlog) and #7138 (open) mean the situation can change; re-check
  both before assuming "no built-in graph" is permanent.
- Community pushback is documented in #7763 (a 2026-12-10 comment calls the
  change "deeply concerning" and asks for a layout toggle), but no maintainer
  commitment to restore the in-core graph was made.

## Evidence

- Issue #2704 (motivation): https://github.com/openchamber/openchamber/issues/2704
- PR #2759 (rejected direction): https://github.com/openchamber/openchamber/pull/2759
- PR #3008 (full graph workspace closed; maintainer rationale): https://github.com/openchamber/openchamber/pull/3008
- Issue #7138 (graph-as-default request, open): https://github.com/openchamber/openchamber/issues/7138
- Issue #7763 (graph gone, Backlog; bot says it must be rebuilt): https://github.com/openchamber/openchamber/issues/7763
- Release v2.8.1 notes ("Git: one panel for changes, staging and history"): https://github.com/openchamber/openchamber/releases/tag/v2.8.1
- Verified as of 2026-12-12; 2.9.0 still has no built-in graph.

## Related Files

- `docs/knowledge/tooling/openchamber-git-graph-extension.md` (install flow and verification of the replacement extension)
- `Dockerfile` (`ARG GIT_GRAPH_VERSION`, baked extension source)
- `entrypoint.d/09-deploy-openchamber-extensions.sh` (extension registration)

## Tags

- openchamber-2.8
- git-graph
- upstream-rationale
- maintenance-cost
- extensions
- design-decision
