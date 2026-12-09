import { readEnvFile } from "./env";

const REGISTRY_IMAGE = "ghcr.io/tryweb/ai-engkit";

/**
 * Stable channel for the running line.
 *
 * The V2 line promotes to its own `:v2` tag; V1 keeps `:latest`. Falling back
 * to `:latest` on the V2 line would silently pull and deploy the V1 image into
 * a V2 stack (whose volumes are disjoint and whose runtime is OpenCode 2).
 */
export function resolveStableChannel(): string {
  return "v2";
}

/**
 * Resolve the deployable image reference.
 *
 * Production environments can pin a version via AI_ENGKIT_VERSION in
 * /opt/ai-engkit/.env (e.g. v2.0.0); unset falls back to the running line's
 * stable channel, which only moves on explicit promotion through the
 * Promote stable workflow.
 */
export function resolveImageRef(): string {
  const version = resolvePinnedVersion();
  return version ? `${REGISTRY_IMAGE}:${version}` : `${REGISTRY_IMAGE}:${resolveStableChannel()}`;
}

/**
 * Resolve the pinned version tag, or "" when following the stable channel.
 *
 * Restart helpers propagate this as `-e AI_ENGKIT_VERSION=<pin>` so the inner
 * `docker compose up` interpolates `${AI_ENGKIT_VERSION:-v2}` to the same
 * tag the helper image was resolved from. Without it the inner compose
 * re-resolves the tag from `--env-file` alone, which can disagree with the
 * helper image and recreate the service on `:v2` in a pinned environment.
 */
export function resolvePinnedVersion(): string {
  return readEnvFile().AI_ENGKIT_VERSION?.trim() ?? "";
}
