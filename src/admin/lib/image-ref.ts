import { readEnvFile } from "./env";

const REGISTRY_IMAGE = "ghcr.io/tryweb/ai-engkit";

/**
 * Resolve the deployable image reference.
 *
 * Production environments can pin a version via AI_ENGKIT_VERSION in
 * /opt/ai-engkit/.env (e.g. v0.4.1); unset falls back to the stable
 * channel (:latest), which only moves on explicit promotion through the
 * Promote stable workflow.
 */
export function resolveImageRef(): string {
  const version = resolvePinnedVersion();
  return version ? `${REGISTRY_IMAGE}:${version}` : `${REGISTRY_IMAGE}:latest`;
}

/**
 * Resolve the pinned version tag, or "" when following the stable channel.
 *
 * Restart helpers propagate this as `-e AI_ENGKIT_VERSION=<pin>` so the inner
 * `docker compose up` interpolates `${AI_ENGKIT_VERSION:-latest}` to the same
 * tag the helper image was resolved from. Without it the inner compose
 * re-resolves the tag from `--env-file` alone, which can disagree with the
 * helper image and recreate the service on `:latest` in a pinned environment.
 */
export function resolvePinnedVersion(): string {
  return readEnvFile().AI_ENGKIT_VERSION?.trim() ?? "";
}
