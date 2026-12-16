import {
  execInAiDev,
  dockerCommand,
  getAiDevContainerRef,
  getComposeProject,
  getSiblingDevContainerName,
  isAiDevRunning,
  type ExecResult,
} from "./docker";
import {
  chmodSync,
  closeSync,
  constants as fsConstants,
  cpSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { basename, dirname, join } from "node:path";
import { readEnvFile, writeEnvFile, resolveEnvPath, type EnvVars } from "./env";
import { DEFAULT_DB_PATH } from "./db-health";
import { KEYS_PATH } from "./provider-keys";
import { resolveImageRef } from "./image-ref";
import {
  UPGRADE_BASE_FILE,
  UPGRADE_STAGING_FILE,
  buildRecreateSubcommand,
  getOverlayStatus,
  overlayLabel,
  resolveEffectiveCompose,
  resolveOverlay,
  validateEffectiveCompose,
  type EffectiveCompose,
  type OverlayConfigDeps,
  type OverlayResolution,
  type ValidateEffectiveOptions,
  type ValidationResult,
} from "./compose-overlay";

const BACKUP_DIR = "/opt/ai-engkit/backups";
const COMPOSE_FILE = "/opt/ai-engkit/compose.yml";
const UPSTREAM_REPO = "https://raw.githubusercontent.com/tryweb/ai-engkit";
// The V2 line's assets (docker-compose.v2.yml, .env.v2.example) live on this
// branch; main carries only the V1 assets.
const V2_ASSET_REF = "v2";

/**
 * Upstream ref for upgrade assets. Pinned releases use their matching tag;
 * rolling channels use the line's asset branch (`main` for V1, `v2` for V2).
 */
function upstreamRef(version = readEnvFile().AI_ENGKIT_VERSION?.trim()): string {
  if (version === "v2-dev") return V2_ASSET_REF;
  if (version) return version;
  return V2_ASSET_REF;
}

// Exported for tests: the line-aware asset resolution is the guard that keeps a
// V2 upgrade from fetching (and overwriting itself with) V1 assets.
export function upstreamBase(version?: string): string {
  return `${UPSTREAM_REPO}/${upstreamRef(version)}`;
}

// The two lines ship differently-named assets. Fetching the other line's compose
// would overwrite the running one with an incompatible file.
export function upstreamComposePath(): string {
  return "docker-compose.v2.yml";
}

export function upstreamEnvExamplePath(): string {
  return ".env.v2.example";
}

/** BACKUP_RETENTION from .env: positive integer, default 5 (mirrors upgrade.sh). */
export function resolveBackupRetention(env: EnvVars): number {
  const raw = env.BACKUP_RETENTION;
  if (raw === undefined || !/^[0-9]+$/.test(raw)) return 5;
  const n = Number(raw);
  return n >= 1 ? n : 5;
}

/** Delete oldest pre-* backup dirs beyond retention; returns the removed names. */
export function pruneOldBackups(backupRoot: string, retention: number): string[] {
  if (retention < 1) return [];
  let dirs: string[];
  try {
    dirs = readdirSync(backupRoot).filter((d: string) => d.startsWith("pre-")).sort();
  } catch {
    return [];
  }
  const toRemove = dirs.length - retention;
  if (toRemove <= 0) return [];
  const removed: string[] = [];
  for (const d of dirs.slice(0, toRemove)) {
    rmSync(join(backupRoot, d), { recursive: true, force: true });
    removed.push(d);
  }
  return removed;
}

/** Parse the reconcile script's {"added":N} output; null when not parseable. */
export function parseReconcileOutput(stdout: string): { added: number } | null {
  const trimmed = stdout.trim();
  if (!trimmed) return null;
  try {
    const parsed = JSON.parse(trimmed) as unknown;
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return null;
    const added = (parsed as Record<string, unknown>).added;
    if (typeof added !== "number" || !Number.isInteger(added) || added < 0) return null;
    return { added };
  } catch {
    return null;
  }
}

export type UpgradeStep =
  | "digest_compare"
  | "backup"
  | "merge_env"
  | "recreate"
  | "poll_health"
  | "reconcile"
  | "cleanup";

export type StepStatus = "pending" | "running" | "success" | "failure";

export interface UpgradeEvent {
  id: number;
  step: UpgradeStep;
  status: StepStatus;
  message: string;
  timestamp: string;
}

let nextEventId = 1;

export type UpgradeState = "idle" | "running" | "completed" | "failed";

let currentState: UpgradeState = "idle";
let eventLog: UpgradeEvent[] = [];
let logSubscribers: ((event: UpgradeEvent) => void)[] = [];

export function getState(): UpgradeState {
  return currentState;
}

export function getEventLog(): UpgradeEvent[] {
  return [...eventLog];
}

export function subscribe(subscriber: (event: UpgradeEvent) => void): () => void {
  logSubscribers.push(subscriber);
  return () => {
    logSubscribers = logSubscribers.filter((s) => s !== subscriber);
  };
}

function emit(step: UpgradeStep, status: StepStatus, message: string): void {
  const event: UpgradeEvent = {
    id: nextEventId++,
    step,
    status,
    message,
    timestamp: new Date().toISOString(),
  };
  eventLog.push(event);
  // Subscribers (SSE clients, center-agent bridge) must never be able to
  // break the upgrade state machine: a throwing subscriber (e.g. a closed
  // SSE controller or a dropped center connection) is dropped instead of
  // propagating the error into runUpgrade().
  const dead: ((event: UpgradeEvent) => void)[] = [];
  for (const sub of [...logSubscribers]) {
    try {
      sub(event);
    } catch {
      dead.push(sub);
    }
  }
  if (dead.length > 0) {
    logSubscribers = logSubscribers.filter((s) => !dead.includes(s));
  }
}

export function getStatus(
  overlayDeps: OverlayConfigDeps = {},
): {
  state: UpgradeState;
  events: UpgradeEvent[];
  current_step: UpgradeStep | "";
  progress_pct: number;
  overlay: ReturnType<typeof getOverlayStatus>;
} {
  const steps: UpgradeStep[] = ["digest_compare", "backup", "merge_env", "recreate", "poll_health", "reconcile", "cleanup"];
  const lastRunning = [...eventLog].reverse().find((e) => e.status === "running");
  const lastFailed = [...eventLog].reverse().find((e) => e.status === "failure");
  const currentStep = lastFailed?.step || lastRunning?.step || "";
  const doneSteps = eventLog.filter((e) => e.status === "success").length;
  const totalSteps = steps.length;
  return {
    state: currentState,
    events: [...eventLog],
    current_step: currentStep,
    progress_pct: Math.round((doneSteps / totalSteps) * 100),
    overlay: getOverlayStatus({ readEnv: readEnvFile, ...overlayDeps }),
  };
}

async function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

async function fetchLatestCompose(): Promise<string | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 30_000);
  try {
    const res = await fetch(`${upstreamBase()}/${upstreamComposePath()}`, { signal: controller.signal });
    if (!res.ok) return null;
    return await res.text();
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Deterministic seams for the upgrade pipeline. Every field is optional and
 * defaults to the real production implementation, so `runUpgrade()` with no
 * arguments behaves exactly as before. Tests inject fakes here instead of
 * touching Docker, the network, or host paths.
 */
export interface MergeEnvDeps {
  readEnv?: () => EnvVars;
  writeEnv?: (vars: EnvVars) => void;
  fetchEnvExample?: () => Promise<string | null>;
}

export interface PollHealthDeps {
  isRunning?: () => Promise<boolean>;
  sleepMs?: (ms: number) => Promise<void>;
  intervalMs?: number;
}

export interface UpgradeDeps extends MergeEnvDeps, PollHealthDeps {
  backupDir?: string;
  composeFile?: string;
  stagedBaseFile?: string;
  stagedValidationFile?: string;
  envFile?: string;
  keysFile?: string;
  versionFile?: string;
  resolveImage?: () => string;
  readLocalVersion?: () => string | null;
  ensureComposeFile?: () => Promise<void>;
  pullImage?: (imageRef: string) => Promise<ExecResult>;
  getContainerRef?: () => Promise<string>;
  snapshotSettings?: (containerRef: string, destPath: string) => Promise<ExecResult>;
  /** Online sqlite backup of opencode.db out of ai-dev (WAL-safe); skipped gracefully when ai-dev is down. */
  snapshotDatabase?: (containerRef: string, destPath: string) => Promise<ExecResult>;
  /** Restore opencode.db from a backup (stops ai-dev, atomic swap, WAL cleanup). */
  restoreDatabase?: (backupDbPath: string) => Promise<DbRestoreResult>;
  fetchComposeText?: () => Promise<string | null>;
  writeComposeText?: (content: string) => void;
  writeStagedBase?: (content: string) => void;
  getProject?: () => Promise<string>;
  composeUp?: (subcommand: string) => Promise<ExecResult>;
  resolveOverlayState?: () => OverlayResolution;
  validateOverlay?: (options: ValidateEffectiveOptions) => Promise<ValidationResult>;
  reconcile?: () => Promise<ExecResult>;
  pruneOld?: (backupRoot: string, retention: number) => string[];
  pruneImages?: () => Promise<ExecResult>;
  healthTimeoutMs?: number;
}

async function defaultFetchEnvExample(): Promise<string | null> {
  const result = await execInAiDev(`curl -sS ${upstreamBase()}/${upstreamEnvExamplePath()} 2>/dev/null || true`, 30_000);
  if (result.exitCode !== 0 || !result.stdout) return null;
  return result.stdout;
}

async function defaultEnsureComposeFile(composeFile: string, resolveImage: () => string): Promise<void> {
  try {
    const st = statSync(composeFile);
    if (!st.isDirectory()) return;
    rmSync(composeFile, { recursive: true });
  } catch (err: unknown) {
    if (existsSync(composeFile)) {
      void err;
      return;
    }
    void err;
  }
  let siblingName = "ai-engkit-dev";
  try {
    siblingName = await getSiblingDevContainerName();
  } catch (err: unknown) {
    void err;
  }
  writeFileSync(
    composeFile,
    `services:\n  ai-dev:\n    image: ${resolveImage()}\n    container_name: ${siblingName}\n    restart: unless-stopped\n`,
  );
}

function defaultReadLocalVersion(versionFile: string): string | null {
  try {
    return readFileSync(versionFile, "utf-8").trim();
  } catch (err: unknown) {
    void err;
    return null;
  }
}

export async function runUpgrade(deps: UpgradeDeps = {}): Promise<boolean> {
  if (currentState === "running") {
    throw new Error("Upgrade already in progress");
  }

  const backupDir = deps.backupDir ?? BACKUP_DIR;
  const composeFile = deps.composeFile ?? COMPOSE_FILE;
  const stagedBaseFile = deps.stagedBaseFile ?? UPGRADE_BASE_FILE;
  const stagedValidationFile = deps.stagedValidationFile ?? UPGRADE_STAGING_FILE;
  const envFile = deps.envFile ?? resolveEnvPath();
  const keysFile = deps.keysFile ?? KEYS_PATH;
  const versionFile = deps.versionFile ?? "/opt/ai-engkit/VERSION";
  const resolveImage = deps.resolveImage ?? resolveImageRef;
  const readLocalVersion = deps.readLocalVersion ?? (() => defaultReadLocalVersion(versionFile));
  const ensureComposeFile = deps.ensureComposeFile ?? (() => defaultEnsureComposeFile(composeFile, resolveImage));
  const pullImage = deps.pullImage ?? ((ref: string) => dockerCommand(`pull ${ref}`, 180_000));
  const getContainerRef = deps.getContainerRef ?? getAiDevContainerRef;
  const snapshotSettings =
    deps.snapshotSettings ??
    ((ref: string, dest: string) =>
      dockerCommand(`cp ${ref}:/home/devuser/.config/openchamber/settings.json ${dest}`, 30_000));
  const snapshotDatabase = deps.snapshotDatabase ?? defaultSnapshotDatabase;
  const restoreDatabase = deps.restoreDatabase ?? defaultRestoreDatabase;
  const fetchComposeText = deps.fetchComposeText ?? fetchLatestCompose;
  const writeComposeText = deps.writeComposeText ?? ((content: string) => writeFileSync(composeFile, content));
  const writeStagedBase = deps.writeStagedBase ?? ((content: string) => writeFileSync(stagedBaseFile, content));
  const getProject = deps.getProject ?? getComposeProject;
  const composeUp = deps.composeUp ?? ((subcommand: string) => dockerCommand(subcommand, 300_000));
  const resolveOverlayState =
    deps.resolveOverlayState ?? (() => resolveOverlay({ readEnv: deps.readEnv ?? readEnvFile }));
  const validateOverlay = deps.validateOverlay ?? validateEffectiveCompose;
  const reconcile =
    deps.reconcile ?? (() => execInAiDev("/opt/ai-engkit/scripts/reconcile-openchamber-projects.sh", 60_000));
  const pruneOld = deps.pruneOld ?? pruneOldBackups;
  const pruneImages = deps.pruneImages ?? (() => dockerCommand("image prune -f", 60_000));
  const healthTimeoutMs = deps.healthTimeoutMs ?? 120_000;

  // Pre-flight: ensure compose file is a regular file (not a DooD-empty directory)
  await ensureComposeFile();

  // Dev build guard: version=dev indicates a locally-built image, skip upgrade
  const localVersion = readLocalVersion();
  if (localVersion === "dev") {
    throw new Error("Dev build detected. Upgrade is only available for production releases (ghcr.io/tryweb/ai-engkit:latest).");
  }

  currentState = "running";
  eventLog = [];

  // Rollback tracking: only recreate/poll_health failures roll back, using the
  // backup created by this run. Digest/backup/merge failures never roll back.
  let backupPath: string | null = null;
  let overlay: OverlayResolution = { active: false };
  let validationFailed = false;

  try {
    try {
      overlay = resolveOverlayState();
    } catch (err: unknown) {
      const detail = err instanceof Error ? err.message : String(err);
      emit("backup", "failure", `Domain overlay configuration is invalid: ${detail}`);
      currentState = "failed";
      return false;
    }

    // Step 1: Digest compare
    emit("digest_compare", "running", "Fetching latest image digest...");
    const pullResult = await pullImage(resolveImage());
    if (pullResult.exitCode !== 0) {
      throw new Error(`Failed to pull image: ${pullResult.stderr}`);
    }
    emit("digest_compare", "success", "Latest image pulled successfully");

    // Step 2: Backup
    emit("backup", "running", "Creating pre-upgrade backup...");
    const timestamp = new Date().toISOString().replace(/[:.]/g, "-");
    backupPath = join(backupDir, `pre-${timestamp}`);
    mkdirSync(backupPath, { recursive: true, mode: 0o700 });
    chmodSync(backupPath, 0o700);
    if (existsSync(envFile)) {
      copySensitive(envFile, join(backupPath, ".env"));
    }
    if (existsSync(composeFile)) {
      try {
        const st = statSync(composeFile);
        if (!st.isDirectory()) copySensitive(composeFile, join(backupPath, "compose.yml"));
      } catch (err: unknown) {
        void err;
      }
    }
    if (overlay.active) {
      try {
        const st = statSync(stagedBaseFile);
        if (!st.isDirectory()) copySensitive(stagedBaseFile, join(backupPath, "compose-upgrade-base.yml"));
      } catch (err: unknown) {
        void err;
      }
      const overlayBackupDir = join(backupPath, "overlay");
      mkdirSync(overlayBackupDir, { recursive: true, mode: 0o700 });
      chmodSync(overlayBackupDir, 0o700);
      try {
        copySensitive(overlay.canonicalPath, join(overlayBackupDir, basename(overlay.canonicalPath)));
      } catch (err: unknown) {
        void err;
      }
      writeSensitive(join(backupPath, "overlay-reference.txt"), `${overlay.reference}\n${overlay.canonicalPath}\n`);
    }
    if (existsSync(keysFile)) {
      copySensitive(keysFile, join(backupPath, "provider-keys.json"));
    }
    const backupNotes: string[] = [];
    // Snapshot the registration list while the old image still runs; the new
    // image may start with a fresh list that needs reconciling against it.
    const devRef = await getContainerRef();
    const snapshot = await snapshotSettings(devRef, join(backupPath, "openchamber-settings.json"));
    if (snapshot.exitCode === 0) {
      try {
        chmodSync(join(backupPath, "openchamber-settings.json"), 0o600);
      } catch (err: unknown) {
        void err;
      }
    }
    backupNotes.push(
      snapshot.exitCode === 0 ? "OpenChamber settings snapshot saved" : "OpenChamber settings not found, snapshot skipped",
    );
    // Snapshot opencode.db while the old image still runs: a new image may
    // migrate the schema in place, and without this a rollback would boot the
    // old binary on a migrated database with no way back.
    const dbDest = join(backupPath, "opencode.db");
    const dbSnapshot = await snapshotDatabase(devRef, dbDest);
    if (dbSnapshot.exitCode === 0) {
      try {
        chmodSync(dbDest, 0o600);
      } catch (err: unknown) {
        void err;
      }
      backupNotes.push("opencode.db snapshot saved");
    } else {
      backupNotes.push("opencode.db snapshot skipped (ai-dev unavailable or sqlite missing)");
    }
    if (overlay.active) backupNotes.push(`domain overlay ${overlayLabel(overlay)} preserved`);
    emit(
      "backup",
      "success",
      `Backup saved to ${backupPath}${backupNotes.length > 0 ? ` (${backupNotes.join("; ")})` : ""}`,
    );

    // Step 3: Merge .env
    emit("merge_env", "running", "Merging new environment variables...");
    await mergeEnvFromUpstream(deps);
    emit("merge_env", "success", "Environment variables merged");

    // Step 4: Recreate ai-dev
    emit(
      "recreate",
      "running",
      overlay.active
        ? `Domain overlay ${overlayLabel(overlay)} active: staging upstream base and validating the effective configuration before recreating ai-dev...`
        : `Fetching latest ${upstreamComposePath()}, then recreating ai-dev with new image...`,
    );
    // Apply the latest compose file from upstream so services added since the
    // last deploy take effect. Fail closed when unreachable: throwing before
    // writeComposeText/composeUp leaves the live compose file untouched, and
    // rollback below restores the backed-up file, so forward progress must
    // never run on stale compose content. Cleanup/pruning only runs on success.
    // With an overlay the upstream content is staged as the base file instead of
    // overwriting the domain-owned active file, then the effective base+overlay
    // configuration is validated before any container is recreated.
    const latestCompose = await fetchComposeText();
    if (latestCompose === null) throw new Error(`Failed to fetch latest ${upstreamComposePath()}`);
    const project = await getProject();
    let effective: EffectiveCompose = {
      overlayActive: false,
      files: [composeFile],
      overlayReference: null,
    };
    if (overlay.active) {
      // Validate the new upstream base against the overlay before committing it,
      // so a validation failure never replaces the effective configuration.
      const stagingPath = stagedValidationFile;
      let validationError: string | null = null;
      let stagingFd: number | null = null;
      let stagingCreated = false;
      try {
        stagingFd = openSync(
          stagingPath,
          fsConstants.O_CREAT | fsConstants.O_EXCL | fsConstants.O_WRONLY | fsConstants.O_NOFOLLOW,
          0o600,
        );
        stagingCreated = true;
        writeFileSync(stagingFd, latestCompose);
        const validation = await validateOverlay({ overlay, baseFile: stagingPath, project, envFile });
        if (!validation.ok) {
          validationError = "error" in validation ? validation.error : "unknown validation failure";
        }
      } finally {
        if (stagingFd !== null) closeSync(stagingFd);
        if (stagingCreated) rmSync(stagingPath, { force: true });
      }
      if (validationError !== null) {
        validationFailed = true;
        throw new Error(`Effective Compose validation failed: ${validationError}`);
      }
      writeStagedBase(latestCompose);
      effective = resolveEffectiveCompose(overlay, {
        paths: { activeFile: composeFile, stagedBaseFile },
      });
      emit("recreate", "running", `Effective base+overlay configuration validated (${overlayLabel(overlay)}); recreating ai-dev...`);
    } else {
      writeComposeText(latestCompose);
    }
    const recreateSubcommand = buildRecreateSubcommand({
      project,
      envFile,
      effective,
      action: "up -d --force-recreate ai-dev",
    });
    const recreateResult = await composeUp(recreateSubcommand);
    if (recreateResult.exitCode !== 0) {
      throw new Error(
        `Failed to recreate ai-dev: ${recreateResult.stderr || recreateResult.stdout || `exit code ${recreateResult.exitCode}`}`,
      );
    }
    emit("recreate", "success", overlay.active ? "ai-dev recreated with base+overlay configuration" : "ai-dev container recreated");

    // Step 5: Poll health
    emit("poll_health", "running", "Waiting for ai-dev to become healthy...");
    const healthy = await pollAiDevHealth(healthTimeoutMs, deps);
    if (!healthy) {
      throw new Error("ai-dev did not become healthy within timeout");
    }
    emit("poll_health", "success", "ai-dev is healthy");

    // Step 6: Reconcile OpenChamber registrations. Soft step on purpose:
    // a reconcile failure must not fail the upgrade; the manual
    // Projects → Sync flow stays available as the fallback.
    emit("reconcile", "running", "Reconciling OpenChamber project registrations...");
    const reconcileResult = await reconcile();
    if (reconcileResult.exitCode === 0) {
      const parsed = parseReconcileOutput(reconcileResult.stdout);
      if (parsed !== null && parsed.added > 0) {
        emit("reconcile", "success", `${parsed.added} project registration${parsed.added === 1 ? "" : "s"} restored`);
      } else if (parsed !== null) {
        emit("reconcile", "success", "Registration list is consistent; nothing needed restoring");
      } else {
        emit("reconcile", "success", `Reconcile finished: ${reconcileResult.stdout.trim() || "no output"}`);
      }
    } else {
      const detail = reconcileResult.stderr.trim() || reconcileResult.stdout.trim() || `exit code ${reconcileResult.exitCode}`;
      emit("reconcile", "success", `Reconcile skipped: ${detail} (manual sync remains available)`);
    }

    // Step 7: Cleanup. Old backups are pruned only on the success path so a
    // failed upgrade never deletes history it might need for recovery.
    emit("cleanup", "running", "Cleaning up old images...");
    await pruneImages();
    const pruned = pruneOld(backupDir, resolveBackupRetention((deps.readEnv ?? readEnvFile)()));
    emit("cleanup", "success", pruned.length > 0 ? `Upgrade complete (${pruned.length} old backup(s) pruned)` : "Upgrade complete");

    currentState = "completed";
    return true;
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    // Determine which step failed
    const failedStep = eventLog
      .filter((e) => e.status === "running")
      .pop()?.step;
    if (failedStep) {
      let failureMessage = msg;
      if (backupPath !== null && (failedStep === "recreate" || failedStep === "poll_health")) {
        const rollbackSummary = await rollbackToBackup(backupPath, {
          envFile,
          composeFile,
          stagedBaseFile,
          overlay,
          getProject,
          composeUp,
          restoreDatabase,
          skipCompose: validationFailed,
        });
        failureMessage = `${msg} (rollback: ${rollbackSummary})`;
      }
      emit(failedStep, "failure", failureMessage);
    }
    currentState = "failed";
    return false;
  }
}

/** Copy one configuration input into a backup directory with owner-only mode. */
function copySensitive(source: string, destination: string): void {
  cpSync(source, destination);
  chmodSync(destination, 0o600);
}

/** Write sensitive backup metadata with owner-only mode. */
function writeSensitive(destination: string, content: string): void {
  writeFileSync(destination, content, { mode: 0o600 });
  chmodSync(destination, 0o600);
}

export interface DbRestoreResult {
  readonly restored: boolean;
  readonly note: string;
}

/**
 * Shell fragment (run inside a helper container that shares ai-dev's volumes)
 * that atomically swaps in the restored database and removes WAL/SHM
 * sidecars that could otherwise shadow the restored main file. Pure string
 * builder so it is unit-testable without Docker; see live verification
 * (host 199) for the end-to-end path.
 */
export function buildDbRestoreShell(dbPath: string = DEFAULT_DB_PATH): string {
  return `cp /backup/opencode.db ${dbPath}.new && mv ${dbPath}.new ${dbPath} && rm -f ${dbPath}-wal ${dbPath}-shm`;
}

/**
 * Online sqlite backup of opencode.db out of the ai-dev container.
 * Uses sqlite's own .backup (WAL-safe: a raw cp of the live main file can
 * catch a torn page), then docker-copies the snapshot to the host.
 * Never throws for missing containers/binaries: callers treat any nonzero
 * exit as "snapshot skipped".
 */
export async function defaultSnapshotDatabase(containerRef: string, destPath: string): Promise<ExecResult> {
  const tmp = `/tmp/opencode.db.backup.${Date.now()}`;
  const dumped = await execInAiDev(`sqlite3 ${DEFAULT_DB_PATH} .backup ${tmp}`, 60_000);
  if (dumped.exitCode !== 0) return dumped;
  const copied = await dockerCommand(`cp ${containerRef}:${tmp} ${destPath}`, 60_000);
  await execInAiDev(`rm -f ${tmp}`, 15_000);
  return copied;
}

/**
 * Restore a previously snapshotted opencode.db into the ai-dev volume.
 * Stops ai-dev first (no writer may hold the db), swaps the file atomically
 * inside a helper container that shares ai-dev's volumes (so no host bind
 * mounts are needed), and deletes stale WAL/SHM sidecars that could otherwise
 * shadow the restored main file. The recreate step that follows brings ai-dev
 * back up on the restored database.
 */
export async function defaultRestoreDatabase(backupDbPath: string): Promise<DbRestoreResult> {
  const ref = await getAiDevContainerRef();
  if (!ref) return { restored: false, note: "ai-dev container not found; opencode.db left untouched" };
  const stop = await dockerCommand(`stop ${ref}`, 60_000);
  if (stop.exitCode !== 0) {
    return { restored: false, note: `could not stop ai-dev (${stop.stderr || stop.stdout || `exit code ${stop.exitCode}`})` };
  }
  const img = await dockerCommand(`inspect -f '{{.Config.Image}}' ${ref}`, 30_000);
  const image = img.stdout.trim().split("\n")[0] ?? "";
  if (img.exitCode !== 0 || !image) {
    return { restored: false, note: "could not resolve ai-dev image for the db restore helper" };
  }
  const run = await dockerCommand(
    `run --rm --volumes-from ${ref} -v ${dirname(backupDbPath)}:/backup:ro ${image} ` +
      `sh -c '${buildDbRestoreShell()}'`,
    120_000,
  );
  if (run.exitCode !== 0) {
    return { restored: false, note: `opencode.db restore failed (${run.stderr || run.stdout || `exit code ${run.exitCode}`})` };
  }
  return { restored: true, note: "opencode.db restored (stale WAL/SHM cleared)" };
}

interface RollbackOps {
  readonly envFile: string;
  readonly composeFile: string;
  readonly stagedBaseFile: string;
  readonly overlay: OverlayResolution;
  readonly getProject: () => Promise<string>;
  readonly composeUp: (subcommand: string) => Promise<ExecResult>;
  /** True when validation failed before compose up, so nothing needs re-running. */
  readonly skipCompose?: boolean;
  /** Restore opencode.db from the backup (stops ai-dev, atomic swap, WAL cleanup). */
  readonly restoreDatabase?: (backupDbPath: string) => Promise<DbRestoreResult>;
}

/** Same usable-base rule as resolveEffectiveCompose: exists, a regular file, size > 0. */
function isUsableComposeBase(path: string): boolean {
  try {
    const st = statSync(path);
    return st.isFile() && st.size > 0;
  } catch (err: unknown) {
    void err;
    return false;
  }
}

function effectiveAfterRestore(
  ops: RollbackOps,
  stagedBaseRestored: boolean,
): { readonly effective: EffectiveCompose; readonly note: string } {
  if (ops.overlay.active) {
    if (stagedBaseRestored && isUsableComposeBase(ops.stagedBaseFile)) {
      return {
        effective: {
          overlayActive: true,
          files: [ops.stagedBaseFile, ops.overlay.canonicalPath],
          overlayReference: ops.overlay.reference,
        },
        note: "",
      };
    }
    // Fresh installs stage a zero-byte base: a restored-but-empty staged file
    // is unusable, so fall back to the active Compose file as the overlay base
    // (matching resolveEffectiveCompose) instead of recomposing against it.
    if (isUsableComposeBase(ops.composeFile)) {
      return {
        effective: {
          overlayActive: true,
          files: [ops.composeFile, ops.overlay.canonicalPath],
          overlayReference: ops.overlay.reference,
        },
        note: "",
      };
    }
    return {
      effective: { overlayActive: false, files: [ops.composeFile], overlayReference: null },
      note: "overlay was not previously staged, restored base-only configuration",
    };
  }
  return { effective: { overlayActive: false, files: [ops.composeFile], overlayReference: null }, note: "" };
}

/**
 * Restore the prior effective configuration inputs from this run's backup and
 * re-run Compose so the previous deployment is live again. Returns a short
 * summary and never throws, so the original failure stays visible. Overlay
 * content lives on a read-only mount and is never modified, so it is not
 * rewritten; an incompletely restorable overlay is reported as a partial result.
 */
async function rollbackToBackup(backupPath: string, ops: RollbackOps): Promise<string> {
  const restored: string[] = [];
  const errors: string[] = [];
  const pairs: Array<readonly [string, string]> = [
    [".env", ops.envFile],
    ["compose.yml", ops.composeFile],
    ["compose-upgrade-base.yml", ops.stagedBaseFile],
  ];
  let stagedBaseRestored = false;
  for (const [backupName, target] of pairs) {
    const source = join(backupPath, backupName);
    try {
      if (!existsSync(source)) continue;
      const bytes = readFileSync(source);
      writeFileSync(target, bytes);
      restored.push(backupName);
      if (backupName === "compose-upgrade-base.yml") stagedBaseRestored = true;
    } catch (err: unknown) {
      errors.push(`${backupName}: ${err instanceof Error ? err.message : String(err)}`);
    }
  }
  const { effective, note } = effectiveAfterRestore(ops, stagedBaseRestored);
  if (note) errors.push(`overlay restore incomplete (${note})`);
  // Restore opencode.db before recreating: the failed upgrade may have started
  // (and migrated) with the new image, so the old binary must boot the schema
  // it understands. Skipped when validation failed before any recreate (the
  // database was never touched by a new image) and when the backup predates
  // database snapshots.
  if (ops.skipCompose !== true) {
    const backupDb = join(backupPath, "opencode.db");
    if (existsSync(backupDb)) {
      const restore = ops.restoreDatabase ?? defaultRestoreDatabase;
      try {
        const result = await restore(backupDb);
        if (result.restored) {
          restored.push("opencode.db");
        } else {
          errors.push(`opencode.db: ${result.note}`);
        }
      } catch (err: unknown) {
        errors.push(`opencode.db: ${err instanceof Error ? err.message : String(err)}`);
      }
    }
  }
  if (ops.skipCompose === true) {
    if (errors.length > 0) {
      return `partial (restored: ${restored.length > 0 ? restored.join(", ") : "none"}; errors: ${errors.join("; ")})`;
    }
    return `restored ${restored.length > 0 ? restored.join(", ") : "nothing to restore"}; validation failed before recreate, running configuration unchanged`;
  }
  try {
    const project = await ops.getProject();
    const subcommand = buildRecreateSubcommand({
      project,
      envFile: ops.envFile,
      effective,
      action: "up -d --force-recreate ai-dev",
    });
    const recompose = await ops.composeUp(subcommand);
    if (recompose.exitCode !== 0) {
      errors.push(
        `compose up: ${recompose.stderr || recompose.stdout || `exit code ${recompose.exitCode}`}`,
      );
    }
  } catch (err: unknown) {
    errors.push(`compose up: ${err instanceof Error ? err.message : String(err)}`);
  }
  if (errors.length > 0) {
    return `partial (restored: ${restored.length > 0 ? restored.join(", ") : "none"}; errors: ${errors.join("; ")})`;
  }
  return `restored ${restored.length > 0 ? restored.join(", ") : "nothing to restore"} and re-ran compose up`;
}

export async function mergeEnvFromUpstream(deps: MergeEnvDeps = {}): Promise<void> {
  const readEnv = deps.readEnv ?? readEnvFile;
  const writeEnv = deps.writeEnv ?? writeEnvFile;
  const fetchExample = deps.fetchEnvExample ?? defaultFetchEnvExample;
  const currentEnv = readEnv();
  // Fetch .env.example from upstream
  const example = await fetchExample();
  if (!example) return;
  for (const line of example.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eqIdx = trimmed.indexOf("=");
    if (eqIdx === -1) continue;
    const key = trimmed.slice(0, eqIdx).trim();
    if (!key || key in currentEnv) continue;
    // Preserve the upstream default (substring after the first '=').
    currentEnv[key] = trimmed.slice(eqIdx + 1).trim();
  }
  writeEnv(currentEnv);
}

export async function pollAiDevHealth(timeoutMs: number, deps: PollHealthDeps = {}): Promise<boolean> {
  const isRunning = deps.isRunning ?? isAiDevRunning;
  const sleepFn = deps.sleepMs ?? sleep;
  const intervalMs = deps.intervalMs ?? 3000;
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (await isRunning()) {
      return true;
    }
    await sleepFn(intervalMs);
  }
  return false;
}
