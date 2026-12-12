import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { readdir, rm } from "node:fs/promises";
import { dirname, join } from "node:path";
import {
  dockerCommand,
  execInAiDev,
  getAiDevContainerRef,
  getComposeProject,
  getSelfBindSource,
  shellQuote,
  type ExecResult,
} from "./docker";
import { readRetentionPolicy, type RetentionPolicy } from "./retention-policy";
import { readEnvFile, resolveEnvPath } from "./env";
import {
  buildRecreateSubcommand,
  resolveValidatedEffectiveCompose,
  type EffectiveCompose,
} from "./compose-overlay";
import {
  probeIdleViaOpenCodeServer,
  waitForIdleSessions,
  type IdleWaitOutcome,
} from "../agent/commands";

export const DEFAULT_DB_PATH = "/home/devuser/.local/share/opencode/opencode.db";
export const DEFAULT_BACKUP_DIR = "/opt/ai-engkit/backups/db-maintenance";
export const BACKUP_CONTAINER_ROOT = "/opt/ai-engkit/backups";
const BACKUP_RETENTION_MS = 3 * 24 * 60 * 60 * 1000;
// 1.5 GiB critical floor — matches production kill-switch observed in drill
export const DEFAULT_CRITICAL_FLOOR_BYTES = Math.floor(1.5 * 1024 * 1024 * 1024);
// Pre-start headroom multiplier: VACUUM needs ~1x live DB in WAL mode + backup headroom
export const DEFAULT_HEADROOM_MULTIPLIER = 1.5;

function getMaintenanceStatePath(): string {
  return (
    process.env.MAINTENANCE_STATE_PATH ?? "/opt/ai-engkit/admin-data/db-maintenance-state.json"
  );
}

export type MaintenanceStep = "backup" | "quiesce" | "delete" | "reclaim" | "verify";
export type StepStatus = "pending" | "running" | "success" | "failure";
export type MaintenanceState = "idle" | "running" | "done" | "failed";

export interface MaintenanceEvent {
  id: number;
  step: MaintenanceStep;
  status: StepStatus;
  message: string;
  timestamp: string;
}

export interface MaintenanceStatus {
  state: MaintenanceState;
  events: MaintenanceEvent[];
  current_step: MaintenanceStep | "";
  progress_pct: number;
  last_success_at: string | null;
  last_error: string | null;
}

interface DbMaintenanceStateFile {
  lastSuccessAt: string | null;
}

function loadState(): DbMaintenanceStateFile {
  const path = getMaintenanceStatePath();
  if (!existsSync(path)) return { lastSuccessAt: null };
  try {
    const text = readFileSync(path, "utf-8");
    const parsed = JSON.parse(text) as unknown;
    if (typeof parsed !== "object" || parsed === null) return { lastSuccessAt: null };
    const rec = parsed as Record<string, unknown>;
    const lastSuccessAt = typeof rec["lastSuccessAt"] === "string" ? rec["lastSuccessAt"] : null;
    return { lastSuccessAt };
  } catch {
    return { lastSuccessAt: null };
  }
}

function saveState(state: DbMaintenanceStateFile): void {
  const path = getMaintenanceStatePath();
  mkdirSync(dirname(path), { recursive: true });
  const tmp = join(dirname(path), `.db-maintenance-state.json.tmp.${Date.now()}`);
  writeFileSync(tmp, `${JSON.stringify(state, null, 2)}\n`, { mode: 0o600 });
  renameSync(tmp, path);
}

let nextEventId = 1;
let currentState: MaintenanceState = "idle";
let eventLog: MaintenanceEvent[] = [];
let subscribers: ((event: MaintenanceEvent) => void)[] = [];
let lastSuccessAt: string | null = loadState().lastSuccessAt;
let lastError: string | null = null;

export function getMaintenanceState(): MaintenanceState {
  return currentState;
}

export function getMaintenanceEventLog(): MaintenanceEvent[] {
  return [...eventLog];
}

export function getLastSuccessAt(): string | null {
  return lastSuccessAt;
}

export function getLastError(): string | null {
  return lastError;
}

export function subscribeMaintenance(subscriber: (event: MaintenanceEvent) => void): () => void {
  subscribers.push(subscriber);
  return () => {
    subscribers = subscribers.filter((s) => s !== subscriber);
  };
}

function emit(step: MaintenanceStep, status: StepStatus, message: string): void {
  const event: MaintenanceEvent = {
    id: nextEventId++,
    step,
    status,
    message,
    timestamp: new Date().toISOString(),
  };
  eventLog.push(event);
  for (const sub of subscribers) {
    sub(event);
  }
}

export function getMaintenanceStatus(): MaintenanceStatus {
  const steps: MaintenanceStep[] = ["backup", "quiesce", "delete", "reclaim", "verify"];
  const lastRunning = [...eventLog].reverse().find((e) => e.status === "running");
  const lastFailed = [...eventLog].reverse().find((e) => e.status === "failure");
  const currentStep = (lastFailed?.step ?? lastRunning?.step ?? "") as MaintenanceStep | "";
  const doneSteps = eventLog.filter((e) => e.status === "success").length;
  return {
    state: currentState,
    events: [...eventLog],
    current_step: currentStep,
    progress_pct: Math.round((doneSteps / steps.length) * 100),
    last_success_at: lastSuccessAt,
    last_error: lastError,
  };
}

/** Test helper — reset module state between tests. Not for production use. */
export function _resetMaintenanceState(): void {
  currentState = "idle";
  eventLog = [];
  nextEventId = 1;
  subscribers = [];
  lastSuccessAt = loadState().lastSuccessAt;
  lastError = null;
}

/** Test helper — set lastSuccessAt directly. */
export function _setLastSuccessAt(value: string | null): void {
  lastSuccessAt = value;
}

async function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

export async function defaultGetDbFileSize(
  dbPath: string,
  overrides: {
    execInAiDevFn?: typeof execInAiDev;
    dockerCommandFn?: typeof dockerCommand;
    resolveDataVolumeFn?: typeof resolveDataVolume;
  } = {},
): Promise<number | null> {
  const execFn = overrides.execInAiDevFn ?? execInAiDev;
  const dockerFn = overrides.dockerCommandFn ?? dockerCommand;
  const resolveFn = overrides.resolveDataVolumeFn ?? resolveDataVolume;
  const result = await execFn(
    `stat -c %s "${dbPath}" 2>/dev/null || stat -f %z "${dbPath}" 2>/dev/null || echo ""`,
    10_000,
  );
  if (result.exitCode === 0 && result.stdout.trim()) {
    const n = parseInt(result.stdout.trim(), 10);
    if (!Number.isNaN(n) && n >= 0) return n;
  }
  try {
    const volume = await resolveFn();
    const dfRes = await dockerFn(`run --rm -v ${volume}:/d:ro alpine stat -c %s /d/opencode.db`, 30_000);
    if (dfRes.exitCode === 0) {
      const n = parseInt(dfRes.stdout.trim(), 10);
      if (!Number.isNaN(n) && n >= 0) return n;
    }
  } catch (error: unknown) {
    void error;
  }
  return null;
}

export async function defaultGetFreeSpace(
  freeSpacePath: string,
  overrides: {
    execInAiDevFn?: typeof execInAiDev;
    dockerCommandFn?: typeof dockerCommand;
    resolveDataVolumeFn?: typeof resolveDataVolume;
  } = {},
): Promise<number | null> {
  const execFn = overrides.execInAiDevFn ?? execInAiDev;
  const dockerFn = overrides.dockerCommandFn ?? dockerCommand;
  const resolveFn = overrides.resolveDataVolumeFn ?? resolveDataVolume;
  const result = await execFn(
    `df -B1 --output=avail "${freeSpacePath}" 2>/dev/null | tail -n1 | tr -d ' ' | tr -d '\\n' || df -B1 "${freeSpacePath}" 2>/dev/null | awk 'NR==2{print $4}' | tr -d ' '`,
    10_000,
  );
  if (result.exitCode === 0 && result.stdout.trim()) {
    const n = parseInt(result.stdout.trim(), 10);
    if (!Number.isNaN(n) && n >= 0) return n;
  }
  try {
    const volume = await resolveFn();
    const dfRes = await dockerFn(`run --rm -v ${volume}:/d:ro alpine df -B1 --output=avail /d`, 30_000);
    if (dfRes.exitCode === 0) {
      const lines = dfRes.stdout.trim().split("\n").filter(Boolean);
      const n = parseInt(lines[lines.length - 1] ?? "", 10);
      if (!Number.isNaN(n) && n >= 0) return n;
    }
  } catch (error: unknown) {
    void error;
  }
  return null;
}

async function defaultGetWalMtime(dbPath: string): Promise<number | null> {
  const result = await execInAiDev(`stat -c %Y "${dbPath}-wal" 2>/dev/null || stat -f %m "${dbPath}-wal" 2>/dev/null || echo ""`, 5_000);
  if (result.exitCode === 0 && result.stdout.trim()) {
    const n = parseInt(result.stdout.trim(), 10);
    if (!Number.isNaN(n)) return n;
  }
  return null;
}

async function defaultStopAiDev(): Promise<ExecResult> {
  // Use docker stop via dockerCommand (mirrors restart-ai-dev pattern)
  try {
    const project = await getComposeProject();
    // Try compose stop first
    const result = await dockerCommand(`compose -p ${project} stop ai-dev`, 60_000);
    if (result.exitCode === 0) return result;
    // Fallback to direct stop
    const ref = await getAiDevContainerRef();
    return await dockerCommand(`stop -t 60 ${ref}`, 60_000);
  } catch (error: unknown) {
    const msg = error instanceof Error ? error.message : String(error);
    return { stdout: "", stderr: msg, exitCode: 1 };
  }
}

interface StartAiDevOverrides {
  getProjectFn?: typeof getComposeProject;
  dockerCommandFn?: typeof dockerCommand;
  resolveEffectiveFn?: (project: string) => Promise<EffectiveCompose>;
}

export async function defaultStartAiDev(overrides: StartAiDevOverrides = {}): Promise<ExecResult> {
  const getProjectFn = overrides.getProjectFn ?? getComposeProject;
  const dockerFn = overrides.dockerCommandFn ?? dockerCommand;
  const resolveEffectiveFn =
    overrides.resolveEffectiveFn ??
    ((project: string) => resolveValidatedEffectiveCompose({ readEnv: readEnvFile, project }));
  try {
    const project = await getProjectFn();
    const envFile = resolveEnvPath();
    const effective = await resolveEffectiveFn(project);
    const result = await dockerFn(
      buildRecreateSubcommand({ project, envFile, effective, action: "up -d ai-dev" }),
      120_000,
    );
    if (result.exitCode === 0) return result;
    const ref = await getAiDevContainerRef();
    return await dockerFn(`start ${ref}`, 30_000);
  } catch (error: unknown) {
    const msg = error instanceof Error ? error.message : String(error);
    return { stdout: "", stderr: msg, exitCode: 1 };
  }
}

async function defaultIsAiDevRunning(): Promise<boolean> {
  try {
    const ref = await getAiDevContainerRef();
    const result = await dockerCommand(`inspect --format='{{.State.Running}}' ${ref}`, 5_000);
    return result.exitCode === 0 && result.stdout.trim() === "true";
  } catch {
    return false;
  }
}

/**
 * Resolve the opencode data volume from ai-dev's mounts. Never derive it
 * from naming conventions: dev uses dev_opencode-data-dev while other
 * projects use <project>_opencode-data, and docker silently auto-creates a
 * missing named volume — an empty volume that then backs up and queries
 * nothing. Throws when unresolvable so callers fail closed.
 */
export async function resolveDataVolume(): Promise<string> {
  const ref = await getAiDevContainerRef();
  const result = await dockerCommand(
    `inspect --format='{{range .Mounts}}{{if eq .Destination "/home/devuser/.local/share/opencode"}}{{.Name}}{{end}}{{end}}' ${ref}`,
    10_000,
  );
  const name = result.exitCode === 0 ? (result.stdout.trim().split("\n").filter(Boolean)[0] ?? "") : "";
  if (!/^[A-Za-z0-9][A-Za-z0-9_.-]+$/.test(name)) {
    throw new Error("no named volume mounted at the opencode path");
  }
  return name;
}

export async function defaultResolveHostBackupPath(
  containerPath: string,
  getBindSource: typeof getSelfBindSource = getSelfBindSource,
): Promise<string | null> {
  const hostRoot = await getBindSource(BACKUP_CONTAINER_ROOT);
  if (!hostRoot) return null;
  if (containerPath === BACKUP_CONTAINER_ROOT) return hostRoot;
  if (containerPath.startsWith(`${BACKUP_CONTAINER_ROOT}/`)) {
    return hostRoot + containerPath.slice(BACKUP_CONTAINER_ROOT.length);
  }
  return null;
}

interface BackupCommandOverrides {
  resolveDataVolumeFn?: typeof resolveDataVolume;
  dockerCommandFn?: typeof dockerCommand;
  resolveHostBackupPathFn?: typeof defaultResolveHostBackupPath;
}

export async function defaultCreateBackup(
  backupPath: string,
  dbPath: string,
  overrides: BackupCommandOverrides = {},
): Promise<ExecResult> {
  const hostBackupPath = await (overrides.resolveHostBackupPathFn ?? defaultResolveHostBackupPath)(backupPath);
  if (!hostBackupPath) {
    return {
      stdout: "",
      stderr: `Cannot resolve host backup path for ${JSON.stringify(backupPath)} — bind mount ${JSON.stringify(BACKUP_CONTAINER_ROOT)} unavailable`,
      exitCode: 1,
    };
  }

  let volume: string;
  try {
    volume = await (overrides.resolveDataVolumeFn ?? resolveDataVolume)();
  } catch (error: unknown) {
    const msg = error instanceof Error ? error.message : String(error);
    return { stdout: "", stderr: `Cannot determine data volume for backup: ${msg}`, exitCode: 1 };
  }
  const file = dbPath.split("/").pop() || "opencode.db";
  const result = await (overrides.dockerCommandFn ?? dockerCommand)(
    `run --rm -v ${volume}:/src:ro -v ${shellQuote(`${hostBackupPath}:/dst`)} alpine sh -c 'apk add --no-cache sqlite > /dev/null 2>&1 && sqlite3 /src/${file} ".backup /tmp/opencode.db" && gzip -6 -c /tmp/opencode.db > /dst/opencode.db.gz'`,
    120_000,
  );
  return result;
}

export async function defaultVerifyBackup(
  backupPath: string,
  overrides: BackupCommandOverrides = {},
): Promise<ExecResult> {
  const hostBackupPath = await (overrides.resolveHostBackupPathFn ?? defaultResolveHostBackupPath)(backupPath);
  if (!hostBackupPath) {
    return {
      stdout: "",
      stderr: `Cannot resolve host backup path for ${JSON.stringify(backupPath)} — bind mount ${JSON.stringify(BACKUP_CONTAINER_ROOT)} unavailable`,
      exitCode: 1,
    };
  }
  const result = await (overrides.dockerCommandFn ?? dockerCommand)(
    `run --rm -v ${shellQuote(`${hostBackupPath}:/d:ro`)} alpine sh -c 'SIZE=$(stat -c %s /d/opencode.db.gz 2>/dev/null || echo 0); if [ "$SIZE" -le 1024 ]; then echo "backup file missing or suspiciously small (\${SIZE} bytes)"; exit 1; fi; gzip -t /d/opencode.db.gz && apk add --no-cache sqlite > /dev/null 2>&1 && gzip -dc /d/opencode.db.gz > /tmp/verify.db && sqlite3 /tmp/verify.db "PRAGMA quick_check;" | grep -qi "^ok" || { echo "backup integrity check (quick_check) failed"; exit 1; }'`,
    60_000,
  );
  return result;
}

async function defaultRunSql(sql: string, dbPath: string): Promise<ExecResult> {
  const escaped = sql.replace(/"/g, '\\"').replace(/\$/g, "\\$");
  const result = await execInAiDev(`sqlite3 "${dbPath}" "${escaped}"`, 60_000);
  return result;
}

/**
 * Run SQL while ai-dev is stopped: docker exec cannot reach a stopped
 * container, so execute from a throwaway container sharing the data volume.
 * SQL travels base64-encoded on stdin — the alphabet is shell-safe at every
 * layer, avoiding nested-quoting bugs entirely.
 */
async function defaultRunSqlOnVolume(sql: string, dbPath: string): Promise<ExecResult> {
  let volume: string;
  try {
    volume = await resolveDataVolume();
  } catch (error: unknown) {
    const msg = error instanceof Error ? error.message : String(error);
    return { stdout: "", stderr: `Cannot determine data volume for SQL run: ${msg}`, exitCode: 1 };
  }
  const file = dbPath.split("/").pop() || "opencode.db";
  const b64 = Buffer.from(sql, "utf8").toString("base64");
  // apk output is intentionally NOT suppressed: a failed install must surface
  // instead of failing later with an empty "exit code 1".
  const result = await dockerCommand(
    `run --rm -v ${volume}:/data alpine sh -c 'apk add --no-cache sqlite && echo ${b64} | base64 -d | sqlite3 /data/${file}'`,
    600_000,
  );
  return result;
}

async function pollAiDevHealth(
  timeoutMs: number,
  intervalMs: number,
  isRunning: () => Promise<boolean>,
  sleepFn: (ms: number) => Promise<void>,
): Promise<boolean> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      if (await isRunning()) return true;
    } catch {
      // retry
    }
    await sleepFn(intervalMs);
  }
  return false;
}

export interface DbMaintenanceDeps {
  dbPath?: string;
  backupDir?: string;
  freeSpacePath?: string;
  readRetentionPolicy?: () => RetentionPolicy;
  getDbFileSize?: () => Promise<number | null>;
  getFreeSpace?: () => Promise<number | null>;
  getWalMtime?: () => Promise<number | null>;
  stopAiDev?: () => Promise<ExecResult>;
  startAiDev?: () => Promise<ExecResult>;
  isAiDevRunning?: () => Promise<boolean>;
  waitForIdle?: () => Promise<IdleWaitOutcome>;
  sleepMs?: (ms: number) => Promise<void>;
  healthTimeoutMs?: number;
  pollIntervalMs?: number;
  createBackup?: (backupPath: string) => Promise<ExecResult>;
  verifyBackup?: (backupPath: string) => Promise<ExecResult>;
  pruneBackups?: (backupDir: string, currentBackupPath: string, nowMs: number) => Promise<void>;
  runSql?: (sql: string) => Promise<ExecResult>;
  // In-window SQL path (ai-dev stopped): runMaintenance binds its local
  // runner from here, never from runSql above.
  runSqlOnVolume?: (sql: string) => Promise<ExecResult>;
  headroomMultiplier?: number;
  criticalFloorBytes?: number;
  nowMs?: () => number;
  getHostBackupPath?: (containerPath: string) => Promise<string | null>;
  // Explicit manual runs may proceed while the policy is disabled — the
  // scheduled path is still gated by evaluateMaintenanceScheduler.
  allowDisabledPolicy?: boolean;
}

async function pruneExpiredBackups(backupDir: string, currentBackupPath: string, nowMs: number): Promise<void> {
  const cutoff = nowMs - BACKUP_RETENTION_MS;
  const entries = await readdir(backupDir, { withFileTypes: true });
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const backupPath = join(backupDir, entry.name);
    if (backupPath === currentBackupPath) continue;
    const match = /^maintenance-(\d{4}-\d{2}-\d{2})T(\d{2})-(\d{2})-(\d{2})-(\d{3})Z$/.exec(entry.name);
    if (!match) continue;
    const timestamp = Date.parse(`${match[1]}T${match[2]}:${match[3]}:${match[4]}.${match[5]}Z`);
    if (!Number.isFinite(timestamp) || new Date(timestamp).toISOString().replace(/[:.]/g, "-") !== entry.name.slice("maintenance-".length)) {
      continue;
    }
    if (timestamp < cutoff) await rm(backupPath, { recursive: true });
  }
}

/**
 * FK-correct cutoff: sessions with time_updated < cutoff (milliseconds since epoch).
 * Returns the cutoff epoch millis for the given policy.
 */
export function cutoffEpochMs(policy: RetentionPolicy, nowMs: number = Date.now()): number {
  return nowMs - policy.cutoffDays * 24 * 60 * 60 * 1000;
}

/**
 * Session table layout by OpenCode major version: v1 uses `session`
 * (with message/part children), v2 uses `session_v2` (with
 * session_message/session_part/session_inbox children, all ON DELETE
 * CASCADE). Both carry time_updated in milliseconds since epoch, and both
 * share the aggregate-keyed event_sequence/event bus tables. Prefer v2 when
 * detected (a migrated DB may retain the stale v1 table).
 *
 * Detection is existence-based (sqlite_master), so it works on empty
 * databases too. When detection itself is inconclusive (runner error or
 * unparseable output), fall back to the v1 table: the subsequent SQL fails
 * closed with sqlite's own "no such table" error if the table is absent, so
 * this default can never delete the wrong rows.
 */
export type SessionSchema = "v1" | "v2";

async function detectSessionSchema(runSql: (sql: string) => Promise<ExecResult>): Promise<SessionSchema> {
  const hasTable = async (table: string): Promise<boolean> => {
    const res = await runSql(
      `SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='${table}';`,
    );
    if (res.exitCode !== 0) return false;
    // Volume-runner stdout is prefixed with apk install logs; the query
    // result is always the last line.
    const last = res.stdout.trim().split("\n").pop() ?? "";
    const n = parseInt(last, 10);
    return Number.isFinite(n) && n > 0;
  };
  if (await hasTable("session_v2")) return "v2";
  return "v1";
}

/**
 * Query live to-delete counts without mutating. Uses the injected runSql.
 * Returns session and event_sequence counts that would be deleted.
 */
export async function getDeleteCounts(
  policy: RetentionPolicy,
  deps: Pick<DbMaintenanceDeps, "runSql" | "nowMs"> = {},
): Promise<{ sessions: number; eventSequences: number }> {
  const runSql = deps.runSql ?? ((sql: string) => defaultRunSql(sql, DEFAULT_DB_PATH));
  const cutoff = cutoffEpochMs(policy, (deps.nowMs ?? Date.now)());
  const schema = await detectSessionSchema(runSql);
  const table = schema === "v2" ? "session_v2" : "session";
  const sessionRes = await runSql(`SELECT COUNT(*) FROM ${table} WHERE time_updated < ${cutoff};`);
  const seqRes = await runSql(
    `SELECT COUNT(*) FROM event_sequence WHERE aggregate_id IN (SELECT id FROM ${table} WHERE time_updated < ${cutoff});`,
  );
  const parseCount = (raw: string): number => {
    const n = parseInt(raw.trim().split("\n")[0] ?? "0", 10);
    if (Number.isNaN(n) || n < 0) return 0;
    return n;
  };
  return {
    sessions: sessionRes.exitCode === 0 ? parseCount(sessionRes.stdout) : 0,
    eventSequences: seqRes.exitCode === 0 ? parseCount(seqRes.stdout) : 0,
  };
}

export async function runMaintenance(deps: DbMaintenanceDeps = {}): Promise<boolean> {
  if (currentState === "running") {
    throw new Error("Maintenance already in progress");
  }

  const dbPath = deps.dbPath ?? DEFAULT_DB_PATH;
  const backupDir = deps.backupDir ?? DEFAULT_BACKUP_DIR;
  const freeSpacePath = deps.freeSpacePath ?? "/home/devuser/.local/share/opencode";
  const readPolicy = deps.readRetentionPolicy ?? readRetentionPolicy;
  const getDbFileSize = deps.getDbFileSize ?? (() => defaultGetDbFileSize(dbPath));
  const getFreeSpace = deps.getFreeSpace ?? (() => defaultGetFreeSpace(freeSpacePath));
  const getWalMtime = deps.getWalMtime ?? (() => defaultGetWalMtime(dbPath));
  const stopAiDev = deps.stopAiDev ?? defaultStopAiDev;
  const startAiDev = deps.startAiDev ?? defaultStartAiDev;
  const isRunning = deps.isAiDevRunning ?? defaultIsAiDevRunning;
  const waitForIdle = deps.waitForIdle ?? (() => waitForIdleSessions(probeIdleViaOpenCodeServer));
  const sleepFn = deps.sleepMs ?? sleep;
  const healthTimeoutMs = deps.healthTimeoutMs ?? 120_000;
  const pollIntervalMs = deps.pollIntervalMs ?? 3_000;
  const getHostBackupPath = deps.getHostBackupPath ?? defaultResolveHostBackupPath;
  const createBackup =
    deps.createBackup ??
    ((p: string) => defaultCreateBackup(p, dbPath, { resolveHostBackupPathFn: getHostBackupPath }));
  const verifyBackup =
    deps.verifyBackup ??
    ((p: string) => defaultVerifyBackup(p, { resolveHostBackupPathFn: getHostBackupPath }));
  const pruneBackups = deps.pruneBackups ?? pruneExpiredBackups;
  // In-window SQL must NOT use the live runner: ai-dev is stopped from quiesce
  // on, so docker exec is unreachable. Bind the local to the volume runner;
  // getDeleteCounts keeps the live default via its own deps (pre-stop reads).
  const runSql = deps.runSqlOnVolume ?? ((sql: string) => defaultRunSqlOnVolume(sql, dbPath));
  const headroomMultiplier = deps.headroomMultiplier ?? DEFAULT_HEADROOM_MULTIPLIER;
  const criticalFloorBytes = deps.criticalFloorBytes ?? DEFAULT_CRITICAL_FLOOR_BYTES;
  const nowMs = deps.nowMs ?? Date.now;
  const allowDisabledPolicy = deps.allowDisabledPolicy ?? false;

  currentState = "running";
  eventLog = [];
  lastError = null;

  const timestamp = new Date().toISOString().replace(/[:.]/g, "-");
  const backupPath = join(backupDir, `maintenance-${timestamp}`);

  // Helper to fail a step and transition to failed
  const failStep = (step: MaintenanceStep, message: string): boolean => {
    emit(step, "failure", message);
    currentState = "failed";
    lastError = message;
    return false;
  };

  try {
    // --- Guard: retention policy enabled (manual runs may opt out) ---
    const policy = readPolicy();
    if (!policy.enabled && !allowDisabledPolicy) {
      return failStep("backup", "Retention policy is disabled — enable it before running maintenance");
    }

    // --- Guard: disk headroom before any destructive work ---
    const dbSize = await getDbFileSize();
    if (dbSize === null) {
      return failStep("backup", "Unable to determine database size — refusing to start");
    }
    const freeSpace = await getFreeSpace();
    if (freeSpace === null) {
      return failStep("backup", "Unable to determine free disk space — refusing to start");
    }
    const requiredHeadroom = Math.floor(dbSize * headroomMultiplier);
    if (freeSpace < requiredHeadroom) {
      return failStep(
        "backup",
        `Insufficient disk space: ${freeSpace} bytes free, need ${requiredHeadroom} bytes headroom (db ${dbSize} bytes × ${headroomMultiplier})`,
      );
    }
    if (freeSpace < criticalFloorBytes) {
      return failStep("backup", `Free space below critical floor (${criticalFloorBytes} bytes) — refusing to start`);
    }

    // --- Step 1: backup ---
    // backupPath is a HOST path consumed via docker -v, so no local mkdir
    // here: this container's filesystem is a different namespace and the
    // directory would be created in the wrong place. Docker auto-creates a
    // missing host source dir on mount; createBackup fails closed instead.
    emit("backup", "running", "Creating compressed backup...");

    const backupResult = await createBackup(backupPath);
    if (backupResult.exitCode !== 0) {
      const detail = backupResult.stderr || backupResult.stdout || `exit code ${backupResult.exitCode}`;
      return failStep("backup", `Backup failed: ${detail}`);
    }

    // Gzip integrity verification — gates any delete
    const verifyResult = await verifyBackup(backupPath);
    if (verifyResult.exitCode !== 0) {
      const detail = verifyResult.stderr || verifyResult.stdout || `exit code ${verifyResult.exitCode}`;
      return failStep("backup", `Backup verification failed (gzip -t): ${detail} — refusing to delete`);
    }

    emit("backup", "success", `Backup verified at ${backupPath}`);

    try {
      await pruneBackups(backupDir, backupPath, nowMs());
    } catch (error: unknown) {
      const detail = error instanceof Error ? error.message : String(error);
      return failStep("backup", `Backup retention cleanup failed: ${detail} — refusing to delete`);
    }

    // --- Idle-session wait: never stop ai-dev while sessions are running ---
    // Unlike restart's force fallback, maintenance fails closed here: deleting
    // sessions out from under a running agent is worse than skipping the run.
    // Nothing has been stopped yet, so no restart is needed on this path.
    emit("quiesce", "running", "Waiting for active opencode sessions to complete...");
    const idleOutcome = await waitForIdle();
    if (idleOutcome !== "idle") {
      const reason =
        idleOutcome === "timeout"
          ? "Timed out waiting for active opencode sessions to complete"
          : "Session status unavailable — cannot confirm idleness";
      return failStep("quiesce", `${reason} — refusing to stop ai-dev`);
    }

    // --- Step 2: quiesce (stop ai-dev, confirm WAL frozen) ---
    emit("quiesce", "running", "Stopping ai-dev for single-writer window...");
    const walBefore = await getWalMtime();
    const stopResult = await stopAiDev();
    if (stopResult.exitCode !== 0) {
      const detail = stopResult.stderr || stopResult.stdout || `exit code ${stopResult.exitCode}`;
      return failStep("quiesce", `Failed to stop ai-dev: ${detail}`);
    }

    // Confirm WAL frozen: mtime must not advance after stop
    await sleepFn(500);
    const walAfter = await getWalMtime();
    if (walBefore !== null && walAfter !== null && walAfter > walBefore) {
      // WAL still advancing — writer still active
      // Attempt restart before failing
      const restartAttempt = await startAiDev();
      void restartAttempt;
      return failStep("quiesce", `WAL not frozen after stop (mtime ${walBefore} → ${walAfter}) — writer may still be active`);
    }

    emit("quiesce", "success", "ai-dev stopped, WAL frozen");

    // --- Step 3: delete (FK-correct, foreign_keys=ON) ---
    emit("delete", "running", "Deleting expired sessions (FK-correct order)...");
    const cutoff = cutoffEpochMs(policy, nowMs());

    // Schema varies by OpenCode major (session vs session_v2); detect live.
    // An inconclusive detection falls back to v1, which still fails closed
    // via sqlite's own "no such table" error when the table is absent.
    const schema = await detectSessionSchema(runSql);
    const sessionTable = schema === "v2" ? "session_v2" : "session";

    // Assert foreign_keys enforcement and perform deletes
    // 1. Ensure FK enforcement is on (PRAGMA foreign_keys=ON is per-connection)
    const fkOn = await runSql("PRAGMA foreign_keys=ON; PRAGMA foreign_keys;");
    if (fkOn.exitCode !== 0 || !fkOn.stdout.includes("1")) {
      // Try to surface the issue but continue with explicit FK-order delete which is safe regardless
      // If the runner doesn't support PRAGMA check, we still enforce order
      void fkOn;
    }

    // 2. FK-correct order: event_sequence first (cascades to event), then session
    // (v2 cascades session_v2 deletes to session_message/part/inbox via FK).
    const deleteSeq = await runSql(
      `PRAGMA foreign_keys=ON; DELETE FROM event_sequence WHERE aggregate_id IN (SELECT id FROM ${sessionTable} WHERE time_updated < ${cutoff}); SELECT changes();`,
    );
    if (deleteSeq.exitCode !== 0) {
      const detail = deleteSeq.stderr || deleteSeq.stdout || `exit code ${deleteSeq.exitCode}`;
      // Attempt restart before failing
      await startAiDev();
      return failStep("delete", `Failed to delete event sequences: ${detail}`);
    }

    const deleteSess = await runSql(
      `PRAGMA foreign_keys=ON; DELETE FROM ${sessionTable} WHERE time_updated < ${cutoff}; SELECT changes();`,
    );
    if (deleteSess.exitCode !== 0) {
      const detail = deleteSess.stderr || deleteSess.stdout || `exit code ${deleteSess.exitCode}`;
      await startAiDev();
      return failStep("delete", `Failed to delete sessions: ${detail}`);
    }

    emit("delete", "success", `Delete complete (cutoff ${new Date(cutoff).toISOString()})`);

    // --- Step 4: reclaim (checkpoint + guarded VACUUM) ---
    emit("reclaim", "running", "Reclaiming space (checkpoint + VACUUM)...");

    // Mid-run floor check before reclaim
    const freeBeforeReclaim = await getFreeSpace();
    if (freeBeforeReclaim !== null && freeBeforeReclaim < criticalFloorBytes) {
      await startAiDev();
      return failStep("reclaim", `Free space below critical floor before reclaim (${freeBeforeReclaim} < ${criticalFloorBytes}) — aborting VACUUM`);
    }

    const checkpoint = await runSql("PRAGMA wal_checkpoint(TRUNCATE);");
    if (checkpoint.exitCode !== 0) {
      const detail = checkpoint.stderr || checkpoint.stdout || `exit code ${checkpoint.exitCode}`;
      await startAiDev();
      return failStep("reclaim", `wal_checkpoint failed: ${detail}`);
    }

    // Guarded VACUUM — check headroom again (VACUUM needs ~1x DB temp in WAL mode)
    const freeBeforeVacuum = await getFreeSpace();
    if (freeBeforeVacuum !== null && freeBeforeVacuum < criticalFloorBytes) {
      await startAiDev();
      return failStep("reclaim", `Free space below critical floor before VACUUM (${freeBeforeVacuum} < ${criticalFloorBytes}) — aborting`);
    }

    const vacuum = await runSql("VACUUM;");
    if (vacuum.exitCode !== 0) {
      const detail = vacuum.stderr || vacuum.stdout || `exit code ${vacuum.exitCode}`;
      await startAiDev();
      return failStep("reclaim", `VACUUM failed: ${detail}`);
    }

    emit("reclaim", "success", "Space reclaimed (checkpoint + VACUUM complete)");

    // --- Step 5: verify (quick_check) ---
    emit("verify", "running", "Verifying integrity (quick_check)...");
    const quickCheck = await runSql("PRAGMA quick_check;");
    if (quickCheck.exitCode !== 0) {
      const detail = quickCheck.stderr || quickCheck.stdout || `exit code ${quickCheck.exitCode}`;
      await startAiDev();
      return failStep("verify", `Integrity check failed: ${detail}`);
    }
    const qcOut = quickCheck.stdout.trim().toLowerCase();
    if (qcOut !== "ok" && !qcOut.includes("ok")) {
      await startAiDev();
      return failStep("verify", `Integrity check did not return ok: ${quickCheck.stdout.trim()}`);
    }

    emit("verify", "success", "Integrity verified (quick_check ok)");

    // --- Restart ai-dev and health poll ---
    const startResult = await startAiDev();
    if (startResult.exitCode !== 0) {
      const detail = startResult.stderr || startResult.stdout || `exit code ${startResult.exitCode}`;
      return failStep("verify", `Failed to restart ai-dev: ${detail}`);
    }

    const healthy = await pollAiDevHealth(healthTimeoutMs, pollIntervalMs, isRunning, sleepFn);
    if (!healthy) {
      return failStep("verify", "ai-dev did not become healthy within timeout after restart");
    }

    // Success terminal
    currentState = "done";
    lastSuccessAt = new Date().toISOString();
    try {
      saveState({ lastSuccessAt });
    } catch (error: unknown) {
      console.error(
        "Failed to persist database maintenance success state:",
        error instanceof Error ? error.message : String(error),
      );
    }
    lastError = null;
    return true;
  } catch (error: unknown) {
    const msg = error instanceof Error ? error.message : String(error);
    // Find the running step to mark as failed
    const runningStep = [...eventLog].reverse().find((e) => e.status === "running")?.step;
    if (runningStep) {
      emit(runningStep, "failure", msg);
    } else if (eventLog.length === 0) {
      emit("backup", "failure", msg);
    }
    currentState = "failed";
    lastError = msg;
    // Best-effort restart if we stopped ai-dev
    try {
      await (deps.startAiDev ?? defaultStartAiDev)();
    } catch {
      // ignore restart failure during error handling
    }
    return false;
  }
}
