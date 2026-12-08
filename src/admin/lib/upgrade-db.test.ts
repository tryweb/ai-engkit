import { describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  buildDbRestoreShell,
  runUpgrade,
  type UpgradeDeps,
} from "./upgrade";
import { DEFAULT_DB_PATH } from "./db-health";
import type { ExecResult } from "./docker";

const OK: ExecResult = { stdout: "", stderr: "", exitCode: 0 };
const FAIL: ExecResult = { stdout: "", stderr: "boom", exitCode: 1 };

function parseEnv(path: string): Record<string, string> {
  const vars: Record<string, string> = {};
  for (const line of readFileSync(path, "utf-8").split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const eq = trimmed.indexOf("=");
    if (eq === -1) continue;
    vars[trimmed.slice(0, eq).trim()] = trimmed.slice(eq + 1).trim();
  }
  return vars;
}

interface DbWorld {
  readonly dir: string;
  readonly backupDir: string;
  readonly deps: UpgradeDeps;
  readonly composeUpCommands: string[];
  readonly restoreCalls: string[];
  readonly snapshotCalls: number;
  firstBackupDir: () => string;
  cleanup: () => void;
}

function makeDbWorld(overrides: UpgradeDeps = {}, composeResults: ExecResult[] = []): DbWorld {
  const dir = mkdtempSync(join(tmpdir(), "upgrade-db-"));
  const envFile = join(dir, ".env");
  const composeFile = join(dir, "compose.yml");
  const backupDir = join(dir, "backups");
  writeFileSync(envFile, "BACKUP_RETENTION=5\n");
  writeFileSync(composeFile, "services:\n  ai-dev:\n    image: old\n");
  const composeUpCommands: string[] = [];
  const restoreCalls: string[] = [];
  let snapshotCalls = 0;
  const results = [...composeResults];
  const deps: UpgradeDeps = {
    backupDir,
    composeFile,
    envFile,
    keysFile: join(dir, "provider-keys.json"),
    versionFile: join(dir, "VERSION"),
    resolveImage: () => "ghcr.io/tryweb/ai-engkit:test",
    readLocalVersion: () => "v2.0.0",
    ensureComposeFile: async () => {},
    pullImage: async () => OK,
    getContainerRef: async () => "fake-container",
    snapshotSettings: async () => OK,
    snapshotDatabase: async (_ref, dest) => {
      snapshotCalls++;
      writeFileSync(dest, "DB-BYTES");
      return OK;
    },
    restoreDatabase: async (backupDbPath) => {
      restoreCalls.push(backupDbPath);
      return { restored: true, note: "restored by test double" };
    },
    fetchComposeText: async () => "services:\n  ai-dev:\n    image: new\n",
    getProject: async () => "testproj",
    composeUp: async (subcommand) => {
      composeUpCommands.push(subcommand);
      return results.shift() ?? OK;
    },
    reconcile: async () => OK,
    pruneOld: () => [],
    pruneImages: async () => OK,
    readEnv: () => parseEnv(envFile),
    writeEnv: (vars) => {
      writeFileSync(envFile, Object.entries(vars).map(([k, v]) => `${k}=${v}`).join("\n") + "\n");
    },
    fetchEnvExample: async () => null,
    isRunning: async () => true,
    sleepMs: async () => {},
    ...overrides,
  };
  return {
    dir,
    backupDir,
    deps,
    composeUpCommands,
    restoreCalls,
    get snapshotCalls() {
      return snapshotCalls;
    },
    firstBackupDir: () => {
      const entry = readdirSync(backupDir).find((n) => n.startsWith("pre-"));
      if (!entry) throw new Error("no backup directory created");
      return join(backupDir, entry);
    },
    cleanup: () => rmSync(dir, { recursive: true, force: true }),
  };
}

describe("opencode.db backup", () => {
  test("snapshot is stored alongside the backup and marked owner-only", async () => {
    const w = makeDbWorld();
    try {
      expect(await runUpgrade(w.deps)).toBe(true);
      const backup = w.firstBackupDir();
      expect(existsSync(join(backup, "opencode.db"))).toBe(true);
      expect(readFileSync(join(backup, "opencode.db"), "utf-8")).toBe("DB-BYTES");
      expect(statMode(join(backup, "opencode.db"))).toBe(0o600);
    } finally {
      w.cleanup();
    }
  });

  test("a failed snapshot does not fail the upgrade", async () => {
    const w = makeDbWorld({
      snapshotDatabase: async () => FAIL,
    });
    try {
      expect(await runUpgrade(w.deps)).toBe(true);
      const backup = w.firstBackupDir();
      expect(existsSync(join(backup, "opencode.db"))).toBe(false);
    } finally {
      w.cleanup();
    }
  });
});

describe("opencode.db rollback", () => {
  test("failed recreate restores the database and reports it", async () => {
    const w = makeDbWorld({}, [FAIL]);
    try {
      expect(await runUpgrade(w.deps)).toBe(false);
      const backup = w.firstBackupDir();
      expect(w.restoreCalls).toEqual([join(backup, "opencode.db")]);
    } finally {
      w.cleanup();
    }
  });

  test("rollback skips the database when the backup predates snapshots", async () => {
    const w = makeDbWorld(
      {
        snapshotDatabase: async () => FAIL,
      },
      [FAIL],
    );
    try {
      expect(await runUpgrade(w.deps)).toBe(false);
      expect(w.restoreCalls).toEqual([]);
    } finally {
      w.cleanup();
    }
  });

  test("validation-failure rollback leaves the database alone", async () => {
    const stagingDir = mkdtempSync(join(tmpdir(), "upgrade-db-staging-"));
    try {
      const overlayFile = join(stagingDir, "ep.yml");
      writeFileSync(overlayFile, "services:\n  ai-dev:\n    environment:\n      FOO: bar\n");
      const w = makeDbWorld({
        stagedValidationFile: join(stagingDir, "upgrade-base.yml.staging"),
        resolveOverlayState: () => ({ active: true as const, reference: "ep.yml", canonicalPath: overlayFile }),
        validateOverlay: async () => ({ ok: false as const, error: "staged base invalid" }),
      });
      try {
        expect(await runUpgrade(w.deps)).toBe(false);
        // Backup ran (snapshot included), but validation failed before any
        // recreate, so the database was never touched by a new image.
        expect(w.restoreCalls).toEqual([]);
      } finally {
        w.cleanup();
      }
    } finally {
      rmSync(stagingDir, { recursive: true, force: true });
    }
  });
});

function statMode(path: string): number {
  return statSync(path).mode & 0o777;
}

describe("buildDbRestoreShell", () => {
  // NOTE: no subprocesses, no PATH mutation here. Earlier revisions drove a
  // fake `docker` binary via process.env.PATH and repeatedly wedged the
  // runner; on this host the shell also reaches the REAL docker daemon
  // (DooD socket), so a fake that fails open can stop real containers.
  // Real-path coverage lives on the live V2 host instead; unit tests stay
  // hermetic by construction.
  test("swaps atomically and clears WAL/SHM sidecars", () => {
    expect(buildDbRestoreShell()).toBe(
      `cp /backup/opencode.db ${DEFAULT_DB_PATH}.new && ` +
        `mv ${DEFAULT_DB_PATH}.new ${DEFAULT_DB_PATH} && ` +
        `rm -f ${DEFAULT_DB_PATH}-wal ${DEFAULT_DB_PATH}-shm`,
    );
  });

  test("never deletes the main file itself, only the swap temp and sidecars", () => {
    const script = buildDbRestoreShell();
    expect(script).not.toContain(`rm -f ${DEFAULT_DB_PATH} `);
    expect(script).not.toContain(`rm -f ${DEFAULT_DB_PATH}\n`);
    expect(script).toContain(".new");
    expect(script).toContain("-wal");
    expect(script).toContain("-shm");
  });

  test("restores from the fixed backup mount path", () => {
    expect(buildDbRestoreShell()).toContain("cp /backup/opencode.db ");
  });
});
