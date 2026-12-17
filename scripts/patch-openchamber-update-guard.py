# allow: SIZE_OK — version-pinned patch tables for 1.24.2 and 2.3.3 are pure data and must remain inline for fail-closed auditability; splitting would hide anchor drift contract.
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# How to run:
#   OPENCHAMBER_PACKAGE_DIR=/path/to/@openchamber/web \
#   OPENCHAMBER_EXPECTED_VERSION=1.24.2 \
#   python3 scripts/patch-openchamber-update-guard.py
"""Apply AI-EngKit core update guards to a pinned OpenChamber web package.

The AI-EngKit image is the single authoritative source of the pinned core.
This build-time patcher makes the installed ``@openchamber/web`` package refuse
every self-update path so a running container cannot replace the core out from
under the image pin:

1. ``POST /api/openchamber/update-install`` -> HTTP 409 before the original
   handler runs, so no success acknowledgement and no detached installer spawn.
2. ``executeUpdate`` (the ``openchamber update`` CLI seam) -> returns
   ``{success: false, exitCode: 1}`` without spawning, so the CLI exits nonzero.
3. ``POST /api/opencode/upgrade`` (OpenChamber-managed OpenCode upgrade) -> HTTP
   409 before the original handler runs, so it never forwards ``/global/upgrade``.

The patch is version-checked and anchor-checked. It fails closed: a wrong
package version, a missing or non-unique source anchor, or an unknown/partial
already-patched state aborts with a diagnostic and writes nothing. Re-running it
against an already-patched package is a no-op.

Usage:
    OPENCHAMBER_PACKAGE_DIR=DIR OPENCHAMBER_EXPECTED_VERSION=VER \
      python3 patch-openchamber-update-guard.py
"""

from __future__ import annotations

import json
import os
import sys
from dataclasses import dataclass
from pathlib import Path

SENTINEL = "// AI-ENGKIT-UPDATE-GUARD: begin"
MANAGED_ERROR = (
    "This OpenChamber core is image-managed by AI-EngKit; self-update is refused. "
    "Deploy a new AI-EngKit image to upgrade."
)


@dataclass(frozen=True)
class Patch:
    rel_path: str
    anchor: str
    patched: str


# v1.24.2 patches — exact anchors from the pinned v1 package
PATCHES_V1: tuple[Patch, ...] = (
    Patch(
        rel_path="server/lib/opencode/openchamber-routes.js",
        anchor=(
            "export const registerOpenChamberRoutes = (app, dependencies) => {\n"
            "  const {\n"
        ),
        patched=(
            "export const registerOpenChamberRoutes = (app, dependencies) => {\n"
            "  // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse web self-update.\n"
            "  app.post('/api/openchamber/update-install', (_req, res) => {\n"
            "    res.status(409).json({\n"
            "      success: false,\n"
            "      code: 'CORE_UPDATE_MANAGED_BY_IMAGE',\n"
            f"      error: '{MANAGED_ERROR}',\n"
            "    });\n"
            "  });\n"
            "  // AI-ENGKIT-UPDATE-GUARD: end\n"
            "\n"
            "  const {\n"
        ),
    ),
    Patch(
        rel_path="server/lib/package-manager.js",
        anchor=(
            "/**\n"
            " * Execute the update (used by CLI)\n"
            " */\n"
            "export function executeUpdate(pm = detectPackageManager(), options = {}) {\n"
            "  const command = getUpdateCommand(pm);\n"
            "  if (!options?.silent) {\n"
            "    console.log(`Updating ${PACKAGE_NAME} using ${pm}...`);\n"
            "    console.log(`Running: ${command}`);\n"
            "  }\n"
            "\n"
            "  const result = spawnSync(command, {\n"
            "    stdio: 'inherit',\n"
            "    shell: true,\n"
            "    ...getSpawnSyncBaseOptions(),\n"
            "  });\n"
            "\n"
            "  return {\n"
            "    success: result.status === 0,\n"
            "    exitCode: result.status,\n"
            "  };\n"
            "}\n"
        ),
        patched=(
            "/**\n"
            " * Execute the update (used by CLI)\n"
            " */\n"
            "export function executeUpdate(_pm = detectPackageManager(), _options = {}) {\n"
            "  // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse CLI self-update.\n"
            "  console.error('This OpenChamber core is image-managed by AI-EngKit; self-update is refused. Deploy a new AI-EngKit image to upgrade.');\n"
            "  return {\n"
            "    success: false,\n"
            "    exitCode: 1,\n"
            "  };\n"
            "}\n"
        ),
    ),
    Patch(
        rel_path="server/lib/opencode/routes.js",
        anchor=(
            "  let openCodeUpgradePromise = null;\n"
            "\n"
            "  app.post('/api/opencode/upgrade', async (req, res) => {\n"
        ),
        patched=(
            "  let openCodeUpgradePromise = null;\n"
            "\n"
            "  // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse managed OpenCode upgrade.\n"
            "  app.post('/api/opencode/upgrade', (_req, res) => {\n"
            "    res.status(409).json({\n"
            "      success: false,\n"
            "      code: 'CORE_UPDATE_MANAGED_BY_IMAGE',\n"
            f"      error: '{MANAGED_ERROR}',\n"
            "    });\n"
            "  });\n"
            "  // AI-ENGKIT-UPDATE-GUARD: end\n"
            "\n"
            "  app.post('/api/opencode/upgrade', async (req, res) => {\n"
        ),
    ),
)

# v2.3.3 patches — adapted anchors for the v2 line (same refusal semantics)
PATCHES_V2: tuple[Patch, ...] = (
    Patch(
        rel_path="server/lib/opencode/openchamber-routes.js",
        anchor=(
            "export const registerOpenChamberRoutes = (app, dependencies) => {\n"
            "  const {\n"
        ),
        patched=(
            "export const registerOpenChamberRoutes = (app, dependencies) => {\n"
            "  // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse web self-update.\n"
            "  app.post('/api/openchamber/update-install', (_req, res) => {\n"
            "    res.status(409).json({\n"
            "      success: false,\n"
            "      code: 'CORE_UPDATE_MANAGED_BY_IMAGE',\n"
            f"      error: '{MANAGED_ERROR}',\n"
            "    });\n"
            "  });\n"
            "  // AI-ENGKIT-UPDATE-GUARD: end\n"
            "\n"
            "  const {\n"
        ),
    ),
    Patch(
        rel_path="server/lib/package-manager.js",
        anchor=(
            "/**\n"
            " * Execute the update (used by CLI).\n"
            " * When an exact target version is given, the globally installed version is\n"
            " * read back after the package manager exits: a zero exit status alone is not\n"
            " * proof the target landed (stale dist-tag resolution, pnpm release-age policy),\n"
            " * and the caller must not report success without the version matching.\n"
            " */\n"
            "export function executeUpdate(pm = detectPackageManager(), options = {}) {\n"
            "  const command = getUpdateCommand(pm, { targetVersion: options.targetVersion });\n"
            "  if (!options?.silent) {\n"
            "    console.log(`Updating ${PACKAGE_NAME} using ${pm}...`);\n"
            "    console.log(`Running: ${command}`);\n"
            "  }\n"
            "\n"
            "  const result = spawnSync(command, {\n"
            "    stdio: 'inherit',\n"
            "    shell: true,\n"
            "    ...getSpawnSyncBaseOptions(),\n"
            "  });\n"
            "\n"
            "  if (result.status !== 0) {\n"
            "    return {\n"
            "      success: false,\n"
            "      exitCode: result.status,\n"
            "      error: `Package manager exited with code ${result.status}`,\n"
            "    };\n"
            "  }\n"
            "\n"
            "  const targetVersion = normalizeTargetVersion(options.targetVersion);\n"
            "  if (!targetVersion) {\n"
            "    return {\n"
            "      success: true,\n"
            "      exitCode: result.status,\n"
            "      installedVersion: null,\n"
            "    };\n"
            "  }\n"
            "\n"
            "  const installedVersion = getInstalledGlobalVersion(pm);\n"
            "  if (!installedVersion) {\n"
            "    return {\n"
            "      success: false,\n"
            "      exitCode: result.status,\n"
            "      error: `Could not determine the globally installed ${PACKAGE_NAME} version after the update; not reporting success`,\n"
            "    };\n"
            "  }\n"
            "\n"
            "  if (compareVersions(installedVersion, targetVersion) !== 0) {\n"
            "    return {\n"
            "      success: false,\n"
            "      exitCode: result.status,\n"
            "      error: `Installed ${PACKAGE_NAME} version ${installedVersion} does not match target ${targetVersion}. The package manager may have resolved different metadata or filtered the release.`,\n"
            "    };\n"
            "  }\n"
            "\n"
            "  return {\n"
            "    success: true,\n"
            "    exitCode: result.status,\n"
            "    installedVersion,\n"
            "  };\n"
            "}\n"
        ),
        patched=(
            "/**\n"
            " * Execute the update (used by CLI).\n"
            " * When an exact target version is given, the globally installed version is\n"
            " * read back after the package manager exits: a zero exit status alone is not\n"
            " * proof the target landed (stale dist-tag resolution, pnpm release-age policy),\n"
            " * and the caller must not report success without the version matching.\n"
            " */\n"
            "export function executeUpdate(_pm = detectPackageManager(), _options = {}) {\n"
            "  // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse CLI self-update.\n"
            "  console.error('This OpenChamber core is image-managed by AI-EngKit; self-update is refused. Deploy a new AI-EngKit image to upgrade.');\n"
            "  return {\n"
            "    success: false,\n"
            "    exitCode: 1,\n"
            "  };\n"
            "}\n"
        ),
    ),
    Patch(
        rel_path="server/lib/opencode/routes.js",
        anchor=(
            "  let upgradeInFlight = null;\n"
            "  app.post('/api/opencode/upgrade', async (_req, res) => {\n"
        ),
        patched=(
            "  let upgradeInFlight = null;\n"
            "  // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse managed OpenCode upgrade.\n"
            "  app.post('/api/opencode/upgrade', (_req, res) => {\n"
            "    res.status(409).json({\n"
            "      success: false,\n"
            "      code: 'CORE_UPDATE_MANAGED_BY_IMAGE',\n"
            f"      error: '{MANAGED_ERROR}',\n"
            "    });\n"
            "  });\n"
            "  // AI-ENGKIT-UPDATE-GUARD: end\n"
            "  app.post('/api/opencode/upgrade', async (_req, res) => {\n"
        ),
    ),
)

# v2.8.0 relocates the web update route into self-update/ and ships compiled
# files under build/server. The guarded operations are unchanged; these exact
# anchors are verified against the published @openchamber/web@2.8.0 tarball.
PATCHES_V2_8_0: tuple[Patch, ...] = (
    Patch(
        rel_path="build/server/lib/self-update/openchamber-routes.js",
        anchor=(
            "export const registerOpenChamberRoutes = (app, dependencies) => {\n"
        ),
        patched=(
            "export const registerOpenChamberRoutes = (app, dependencies) => {\n"
            "    // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse web self-update.\n"
            "    app.post('/api/openchamber/update-install', (_req, res) => {\n"
            "        res.status(409).json({\n"
            "            success: false,\n"
            "            code: 'CORE_UPDATE_MANAGED_BY_IMAGE',\n"
            f"            error: '{MANAGED_ERROR}',\n"
            "        });\n"
            "    });\n"
            "    // AI-ENGKIT-UPDATE-GUARD: end\n"
        ),
    ),
    Patch(
        rel_path="build/server/lib/package-manager.js",
        anchor=(
            "export function executeUpdate(pm = detectPackageManager(), options = {}) {\n"
            "    const command = getUpdateCommand(pm, { targetVersion: options.targetVersion });\n"
            "    if (!options?.silent) {\n"
            "        console.log(`Updating ${PACKAGE_NAME} using ${pm}...`);\n"
            "        console.log(`Running: ${command}`);\n"
            "    }\n"
            "    const result = spawnSync(command, {\n"
            "        stdio: 'inherit',\n"
            "        shell: true,\n"
            "        ...getSpawnSyncBaseOptions(),\n"
            "    });\n"
            "    if (result.status !== 0) {\n"
            "        return {\n"
            "            success: false,\n"
            "            exitCode: result.status,\n"
            "            error: `Package manager exited with code ${result.status}`,\n"
            "        };\n"
            "    }\n"
            "    const targetVersion = normalizeTargetVersion(options.targetVersion);\n"
            "    if (!targetVersion) {\n"
            "        return {\n"
            "            success: true,\n"
            "            exitCode: result.status,\n"
            "            installedVersion: null,\n"
            "        };\n"
            "    }\n"
            "    const installedVersion = getInstalledGlobalVersion(pm);\n"
            "    if (!installedVersion) {\n"
            "        return {\n"
            "            success: false,\n"
            "            exitCode: result.status,\n"
            "            error: `Could not determine the globally installed ${PACKAGE_NAME} version after the update; not reporting success`,\n"
            "        };\n"
            "    }\n"
            "    if (compareVersions(installedVersion, targetVersion) !== 0) {\n"
            "        return {\n"
            "            success: false,\n"
            "            exitCode: result.status,\n"
            "            error: `Installed ${PACKAGE_NAME} version ${installedVersion} does not match target ${targetVersion}. The package manager may have resolved different metadata or filtered the release.`,\n"
            "        };\n"
            "    }\n"
            "    return {\n"
            "        success: true,\n"
            "        exitCode: result.status,\n"
            "        installedVersion,\n"
            "    };\n"
            "}\n"
        ),
        patched=(
            "export function executeUpdate(_pm = detectPackageManager(), _options = {}) {\n"
            "    // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse CLI self-update.\n"
            "    console.error('This OpenChamber core is image-managed by AI-EngKit; self-update is refused. Deploy a new AI-EngKit image to upgrade.');\n"
            "    return {\n"
            "        success: false,\n"
            "        exitCode: 1,\n"
            "    };\n"
            "}\n"
        ),
    ),
    Patch(
        rel_path="build/server/lib/opencode/routes.js",
        anchor=(
            "    let upgradeInFlight = null;\n"
            "    app.post('/api/opencode/upgrade', async (_req, res) => {\n"
        ),
        patched=(
            "    let upgradeInFlight = null;\n"
            "    // AI-ENGKIT-UPDATE-GUARD: begin - the AI-EngKit core is image-managed; refuse managed OpenCode upgrade.\n"
            "    app.post('/api/opencode/upgrade', (_req, res) => {\n"
            "        res.status(409).json({\n"
            "            success: false,\n"
            "            code: 'CORE_UPDATE_MANAGED_BY_IMAGE',\n"
            f"            error: '{MANAGED_ERROR}',\n"
            "        });\n"
            "    });\n"
            "    // AI-ENGKIT-UPDATE-GUARD: end\n"
            "    app.post('/api/opencode/upgrade', async (_req, res) => {\n"
        ),
    ),
)

# Default alias for backwards compat (v1)
PATCHES = PATCHES_V1

# Version -> patches mapping for fail-closed selection
VERSION_PATCHES: dict[str, tuple[Patch, ...]] = {
    "1.24.2": PATCHES_V1,
    "2.3.3": PATCHES_V2,
    # 2.4.0 keeps the v2 line's source shape: the PATCHES_V2 anchors apply
    # unchanged (verified against the @openchamber/web@2.4.0 tarball). Anchor
    # drift on any future version still fails the build closed.
    "2.4.0": PATCHES_V2,
    # 2.5.0 keeps the v2 line's source shape: the three guarded files are
    # byte-identical to 2.4.0 and the update-related API surface is unchanged
    # (verified against the @openchamber/web@2.5.0 tarball with the module's
    # own check_version/classify). Anchor drift still fails the build closed.
    "2.5.0": PATCHES_V2,
    # 2.5.1 keeps the v2 line's source shape: openchamber-routes.js and
    # package-manager.js are byte-identical to 2.5.0; routes.js differs only
    # by an AbortSignal timeout constant refactor (OPENCODE_INFO_TIMEOUT_MS)
    # that leaves the /api/opencode/upgrade anchor and the surrounding
    # upgrade-status handler untouched (verified against the
    # @openchamber/web@2.5.1 tarball with the module's own
    # check_version/classify: all three classify as apply). Anchor drift
    # still fails the build closed.
    "2.5.1": PATCHES_V2,
    # 2.5.2 keeps the v2 line's source shape: openchamber-routes.js and
    # routes.js are byte-identical to 2.5.1; package-manager.js differs only
    # by a one-line detectPackageManager addition ('/pnpm-store/') outside
    # executeUpdate, whose body is byte-identical to 2.5.1 (verified against
    # the @openchamber/web@2.5.2 tarball with the module's own
    # check_version/classify: all three anchors unique, all three classify
    # as apply). Anchor drift still fails the build closed.
    "2.5.2": PATCHES_V2,
    # 2.5.3 keeps the v2 line's source shape: package-manager.js and routes.js
    # are byte-identical to 2.5.2; openchamber-routes.js differs only in the
    # detached restart spawn's env (OPENCHAMBER_UI_PASSWORD now goes through
    # withUserEnv) and one added import, both far outside the
    # registerOpenChamberRoutes anchor (verified against the
    # @openchamber/web@2.5.3 tarball with the module's own
    # check_version/classify: all three anchors unique, all three classify
    # as apply). Anchor drift still fails the build closed.
    "2.5.3": PATCHES_V2,
    # 2.6.1 adds stable/canary update checks, but retains the same install,
    # CLI executeUpdate, and managed OpenCode upgrade seams. Verified against
    # the published tarball; the existing anchors remain unique.
    "2.6.1": PATCHES_V2,
    # 2.7.0 keeps the v2 line's source shape: the install route registration,
    # CLI executeUpdate, and managed OpenCode upgrade anchors are unchanged
    # (verified against the @openchamber/web@2.7.0 tarball with the module's
    # own check_version/classify: all three classify as apply, all unique).
    # Anchor drift on any future version still fails the build closed.
    "2.7.0": PATCHES_V2,
    # 2.7.1 keeps the v2 line's source shape: all three anchors classify as
    # apply and unique. The 2.7.0 -> 2.7.1 drift sits outside the anchors:
    # openchamber-routes.js gains an OpenCode-version shortfall check
    # (readOpenCodeShortfall via engines.opencode floor >=2.2.4) plus a
    # release-notes route; package-manager.js gains a canary R2 mirror and
    # fetchRequiredOpenCodeVersion; routes.js is byte-identical to 2.7.0
    # (verified against the @openchamber/web@2.7.1 tarball with the module's
    # own check_version/classify).
    "2.7.1": PATCHES_V2,
    # 2.7.2: expected to keep the v2 line's guarded seams/anchors; build-time
    # anchor checks remain fail-closed if the published tarball drifts.
    "2.7.2": PATCHES_V2,
    "2.8.0": PATCHES_V2_8_0,
    # 2.8.1 keeps the v2.8 source shape: package-manager.js is byte-identical
    # to 2.8.0; openchamber-routes.js gains systemd service update handling and
    # routes.js gains MCP-skills config routes, both outside the guarded anchors.
    # Verified against the published @openchamber/web@2.8.1 tarball (shasum
    # 4d0aea89f2300f6af8b164f856b43adeb1401fb4) with the module's own
    # check_version/classify: all three anchors unique, all classify as apply,
    # and a second patcher run is a byte-identical no-op.
    "2.8.1": PATCHES_V2_8_0,
    # 2.8.2 keeps the v2.8 source shape: all three guarded files changed, but the
    # drift sits outside the anchors (usage-reporting / Do-Not-Track plumbing in
    # openchamber-routes.js and package-manager.js; settings set-aside and
    # provider-removal helpers in routes.js). Verified against the published
    # @openchamber/web@2.8.2 tarball (shasum
    # b28aeedc91a79130e6f312eeafefe4918391bf83) with the module's own
    # check_version/classify: all three anchors unique, all classify as apply,
    # and a second patcher run is a byte-identical no-op.
    "2.8.2": PATCHES_V2_8_0,
    # 2.9.0 keeps the v2.8 source shape: the executeUpdate anchor is
    # byte-identical to 2.8.2; openchamber-routes.js gains failure-marker file,
    # 503 update-status query and graceful-shutdown update-flow hardening;
    # package-manager.js refactors fetch to fetchWithOutboundProxy;
    # routes.js gains an outbound-proxy settings surface. All drift sits
    # outside the guarded anchors; route sets are identical to 2.8.2 (no new
    # update/upgrade endpoints) and the CLI still funnels through the guarded
    # executeUpdate. Verified against the published @openchamber/web@2.9.0
    # tarball (shasum f16d42d708de871d9c1eefb6ad374dca85b6f7a60262a5c8606637a46dd5c42b)
    # with the module's own check_version/classify: all three anchors unique,
    # all classify as apply.
    "2.9.0": PATCHES_V2_8_0,
    # 2.9.1 keeps the v2.8 source shape: all three anchors unique, all
    # classify as apply (verified against the published
    # @openchamber/web@2.9.1 tarball, shasum
    # 17b5f2ac78a53c3fe20c8dd1a91fbbdc5350fb387c1f5e3cc756528469f0be4e,
    # with the module's own check_version/classify). Route sets identical to
    # 2.9.0 (no new update/upgrade endpoints); CLI still funnels through the
    # guarded executeUpdate.
    "2.9.1": PATCHES_V2_8_0,
    # 2.10.0 keeps the v2.8 source shape: all three anchors unique, all
    # classify as apply, and the patched files parse with bun (verified against
    # the published @openchamber/web@2.10.0 tarball, sha256
    # 9731fb236941c0adc36625ea812e762b261fe950caa88e43fb8607529233f5f2,
    # with the module's own check_version/classify: a second patcher run
    # classifies every file as already). Route sets identical to 2.9.1
    # (/api/openchamber/update-check, update-install, /api/opencode/upgrade,
    # upgrade-status); CLI still funnels through the guarded executeUpdate.
    "2.10.0": PATCHES_V2_8_0,
    # 2.10.1 keeps the v2.8 source shape: all three anchors unique, all
    # classify as apply (verified against the published
    # @openchamber/web@2.10.1 tarball, sha256
    # 51e3a366c577385dfc448e21cb5645a319701fda484bcc3051435a0a37f5e7de,
    # with the module's own check_version/classify). All three guarded files
    # are byte-identical to 2.10.0; update/upgrade route endpoint sets
    # identical. The 2.10.0 -> 2.10.1 drift sits outside the anchors
    # (dispatch-results additions, heavy-runs removals, rebuilt dist assets).
    "2.10.1": PATCHES_V2_8_0,
    # 2.10.2 retains the v2.8 source shape. Verified against the published
    # @openchamber/web@2.10.2 tarball (sha256
    # 0f5016cc947fca279423bb2b4f8ce32d30057bf2fc17aaeb5cd3d16168b7cd0d)
    # with the module's own check_version/classify: all three guarded anchors
    # are unique and classify as apply. OpenChamber requires OpenCode 2.x,
    # satisfied by the pinned CLI 2.5.1. Anchor drift remains fail-closed.
    "2.10.2": PATCHES_V2_8_0,
}


def patches_for_version(version: str) -> tuple[Patch, ...]:
    patches = VERSION_PATCHES.get(version)
    if patches is None:
        raise PatchError(
            f"unsupported pinned version {version!r}; "
            f"supported: {', '.join(sorted(VERSION_PATCHES))}"
        )
    return patches


class PatchError(RuntimeError):
    """A fail-closed condition that must abort the build with a diagnostic."""

    def __init__(self, message: str) -> None:
        super().__init__(message)
        self.message = message


def check_version(package_dir: Path, expected_version: str) -> None:
    manifest = package_dir / "package.json"
    if not manifest.is_file():
        raise PatchError(f"missing package manifest: {manifest}")
    try:
        data = json.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise PatchError(f"unparseable package manifest {manifest}: {exc}") from exc
    if not isinstance(data, dict):
        raise PatchError(f"package manifest root must be an object: {manifest}")
    actual = data.get("version")
    if actual != expected_version:
        raise PatchError(
            f"pinned OpenChamber version mismatch: package.json has {actual!r}, "
            f"expected {expected_version!r}"
        )


def classify(patch: Patch, text: str, path: Path) -> str:
    """Return 'apply' or 'already' for a file, raising on any drift."""
    count = text.count(SENTINEL)
    if count > 1:
        raise PatchError(
            f"{path}: found {count} update-guard markers; expected at most one"
        )
    if count == 1:
        if patch.patched not in text:
            raise PatchError(
                f"{path}: partial or unknown already-patched state "
                "(guard marker present but full guard block is not intact)"
            )
        return "already"
    anchor_count = text.count(patch.anchor)
    if anchor_count == 0:
        raise PatchError(f"{path}: expected source anchor not found (anchor drift)")
    if anchor_count > 1:
        raise PatchError(
            f"{path}: source anchor is not unique ({anchor_count} matches)"
        )
    return "apply"


def main() -> int:
    package_dir_value = os.environ.get("OPENCHAMBER_PACKAGE_DIR")
    expected_version = os.environ.get("OPENCHAMBER_EXPECTED_VERSION")
    if not package_dir_value or not expected_version:
        print(
            "[update-guard] ERROR: OPENCHAMBER_PACKAGE_DIR and "
            "OPENCHAMBER_EXPECTED_VERSION are required",
            file=sys.stderr,
        )
        return 1

    package_dir = Path(package_dir_value).resolve()
    try:
        check_version(package_dir, expected_version)
        patches = patches_for_version(expected_version)

        # Validate every file before writing any of them, so a mismatch can
        # never leave a partially patched package behind.
        pending: list[tuple[Path, str]] = []
        for patch in patches:
            path = package_dir / patch.rel_path
            if not path.is_file():
                raise PatchError(f"missing target file: {path}")
            text = path.read_text(encoding="utf-8")
            state = classify(patch, text, path)
            if state == "apply":
                pending.append((path, text.replace(patch.anchor, patch.patched, 1)))
            else:
                print(f"[update-guard] already patched: {patch.rel_path}")
    except PatchError as exc:
        print(f"[update-guard] ERROR: {exc}", file=sys.stderr)
        return 1

    for path, updated in pending:
        path.write_text(updated, encoding="utf-8")
        print(f"[update-guard] patched: {path.relative_to(package_dir)}")

    if pending:
        print(f"[update-guard] applied {len(pending)} guard(s)")
    else:
        print("[update-guard] no changes required")
    return 0


if __name__ == "__main__":
    sys.exit(main())
