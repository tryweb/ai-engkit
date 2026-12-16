import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { parse, stringify } from "smol-toml";
import type { ExecResult } from "./docker";
import {
  applyLeanCtxConfig,
  expandDottedKeys,
  type LeanCtxApplyDeps,
  mergeConfigIntoToml,
  mergeLeanCtxConfig,
  parseLeanCtxToml,
  resetLeanCtxConfig,
  serializeLeanCtxConfig,
  validateLeanCtxConfig,
  writeLeanCtxConfig,
} from "./leanctx";

function assignmentKeys(toml: string): string[] {
  return toml
    .split("\n")
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith("#") && !l.startsWith("["))
    .map((l) => l.split("=")[0].trim());
}

describe("mergeConfigIntoToml", () => {
  test("returns null when the raw TOML is non-empty but fails to parse", () => {
    // `shell_allowlist_extra = []` followed by bare array items is invalid
    // TOML, so parseTomlSafe returns {} and every key would be appended as a
    // duplicate of its original line.
    const corrupted = [
      "# lean-ctx ai-engkit tuning",
      'compression_level = "max"',
      "shell_allowlist_extra = []",
      '    "gh",',
      '    "bun",',
      "]",
      'cognitive_mode = "full"',
    ].join("\n");
    const config = {
      compression_level: "max",
      cognitive_mode: "full",
      shell_allowlist_extra: ["gh", "bun"],
    };
    expect(mergeConfigIntoToml(corrupted, config)).toBeNull();
  });

  test("preserves dotted nested settings when updating root keys", () => {
    const raw = [
      "# keep me",
      'compression_level = "lite"',
      "archive.enabled = true",
      "archive.threshold_chars = 800",
    ].join("\n");
    const config = {
      compression_level: "max",
      "archive.enabled": true,
      "archive.threshold_chars": 800,
    };
    const merged = mergeConfigIntoToml(raw, config);
    expect(parse(merged!)).toEqual({
      compression_level: "max",
      archive: { enabled: true, threshold_chars: 800 },
    });
  });

  test("preserves comments and multi-line arrays for flat assignments", () => {
    const raw = [
      "# top comment",
      'compression_level = "lite"',
      "shell_allowlist_extra = [",
      '    "gh",',
      '    "bun",',
      "]",
    ].join("\n");
    const config = {
      compression_level: "max",
      shell_allowlist_extra: ["gh", "bun", "docker"],
    };
    const merged = mergeConfigIntoToml(raw, config);
    expect(merged).not.toBeNull();
    expect((merged as string).includes("# top comment")).toBe(true);
    const occurrences =
      (merged as string).match(/shell_allowlist_extra/g) ?? [];
    expect(occurrences.length).toBe(1);
    expect(merged as string).toContain('compression_level = "max"');
    expect(merged as string).toContain(
      'shell_allowlist_extra = ["gh", "bun", "docker"]',
    );
  });

  test("updates dotted schema edits inside a table without dropping comments", () => {
    const raw = [
      "# knowledge settings",
      "[memory.knowledge]",
      "max_facts = 20",
      'future_option = "preserve"',
    ].join("\n");
    const merged = mergeConfigIntoToml(raw, {
      memory: { knowledge: { max_facts: 40, future_option: "preserve" } },
    });

    expect(merged).toContain("# knowledge settings");
    expect(parse(merged!)).toEqual({
      memory: { knowledge: { max_facts: 40, future_option: "preserve" } },
    });
  });

  test("still appends genuinely new keys", () => {
    const raw = '# only a comment\ncompression_level = "lite"\n';
    const config = { compression_level: "max", cognitive_mode: "full" };
    const merged = mergeConfigIntoToml(raw, config);
    expect(merged).not.toBeNull();
    expect((merged as string).includes('cognitive_mode = "full"')).toBe(true);
    expect(parse(merged as string)).toEqual({
      compression_level: "max",
      cognitive_mode: "full",
    });
  });

  test("comment-only raw TOML still merges instead of falling back", () => {
    const raw = "# lean-ctx ai-engkit tuning\n";
    const config = { compression_level: "max" };
    const merged = mergeConfigIntoToml(raw, config);
    expect(merged).not.toBeNull();
    expect((merged as string).includes("# lean-ctx ai-engkit tuning")).toBe(
      true,
    );
    expect((merged as string).includes('compression_level = "max"')).toBe(true);
  });
});

describe("LeanCTX config lifecycle", () => {
  test("reports malformed TOML instead of treating it as an empty config", () => {
    const result = parseLeanCtxToml("broken = [", "/tmp/config.toml");

    expect(result.config).toEqual({});
    expect(result.parseError).toContain("/tmp/config.toml is malformed TOML");
  });

  test("merges baseline and global values in precedence order", () => {
    const merged = mergeLeanCtxConfig(
      { compression_level: "lite", archive: { enabled: true } },
      { compression_level: "max" },
    );

    expect(merged).toEqual({
      compression_level: "max",
      archive: { enabled: true },
    });
  });
});

describe("expandDottedKeys", () => {
  test("expands flat dotted keys into nested objects", () => {
    expect(
      expandDottedKeys({
        "archive.enabled": true,
        "archive.threshold_chars": 800,
      }),
    ).toEqual({
      archive: { enabled: true, threshold_chars: 800 },
    });
  });

  test("resolves scalar/table collisions deterministically regardless of key order", () => {
    expect(expandDottedKeys({ a: 1, "a.b": 2 })).toEqual({ a: { b: 2 } });
    expect(expandDottedKeys({ "a.b": 2, a: 1 })).toEqual({ a: { b: 2 } });
  });

  test("merges dotted keys into an existing nested object without mutating the input", () => {
    const input = {
      archive: { enabled: true },
      "archive.threshold_chars": 800,
    };

    const expanded = expandDottedKeys(input);

    expect(expanded).toEqual({
      archive: { enabled: true, threshold_chars: 800 },
    });
    expect(input).toEqual({
      archive: { enabled: true },
      "archive.threshold_chars": 800,
    });
  });
});

describe("serializeLeanCtxConfig", () => {
  test("round-trips flat dotted schema keys as nested TOML tables", () => {
    const toml = serializeLeanCtxConfig({
      compression_level: "max",
      "secret_detection.enabled": true,
      "secret_detection.redact": true,
    });

    expect(toml).not.toContain('"archive.enabled"');
    expect(parse(toml)).toEqual({
      compression_level: "max",
      secret_detection: { enabled: true, redact: true },
    });
  });

  test("keeps nested input nested and drops keys outside the schema", () => {
    const toml = serializeLeanCtxConfig({
      compression_level: "max",
      secret_detection: { enabled: false },
      autonomy: { enabled: true },
    });

    expect(parse(toml)).toEqual({
      compression_level: "max",
      secret_detection: { enabled: false },
    });
  });
});

describe("validateLeanCtxConfig", () => {
  test("validates a candidate from an isolated XDG config file", async () => {
    const commands: string[] = [];
    const config = { compression_level: "max" };
    const result = await validateLeanCtxConfig(config, {
      exec: async (command) => {
        commands.push(command);
        return { stdout: "", stderr: "", exitCode: 0 };
      },
      readFile: async () => null,
    });
    expect(result.ok).toBe(true);
    expect(commands).toHaveLength(1);
    expect(commands[0]).toContain("mktemp -d");
    expect(commands[0]).toContain('"$validation_dir/lean-ctx/config.toml"');
    expect(commands[0]).toContain(
      'XDG_CONFIG_HOME="$validation_dir" lean-ctx config validate',
    );
    expect(commands[0]).toContain(`rm -rf "$validation_dir"`);
    expect(commands[0]).not.toContain("validate -");
    const encoded = /printf '%s' '([A-Za-z0-9+/=]+)'/.exec(commands[0])?.[1];
    expect(encoded).toBeDefined();
    expect(parse(Buffer.from(encoded!, "base64").toString("utf8"))).toEqual(
      config,
    );
  });

  test("validates the same candidate that saving persists, including saved unknown settings", async () => {
    const raw =
      '# keep this comment\nfuture_option = "saved"\ncompression_level = "lite"\n';
    const commands: string[] = [];
    const result = await validateLeanCtxConfig(
      { compression_level: "max", injected_option: "ignored" },
      {
        exec: async (command) => {
          commands.push(command);
          return { stdout: "", stderr: "", exitCode: 0 };
        },
        readFile: async () => raw,
      },
    );

    expect(result.ok).toBe(true);
    const encoded = /printf '%s' '([A-Za-z0-9+/=]+)'/.exec(commands[0])?.[1];
    expect(encoded).toBeDefined();
    expect(parse(Buffer.from(encoded!, "base64").toString("utf8"))).toEqual({
      future_option: "saved",
      compression_level: "max",
    });
  });

  test("returns validation errors for invalid candidates", async () => {
    const result = await validateLeanCtxConfig(
      { compression_level: "not-a-level" },
      {
        exec: async (command) => {
          expect(command).toContain('XDG_CONFIG_HOME="$validation_dir"');
          return {
            stdout: "",
            stderr: "invalid compression_level",
            exitCode: 1,
          };
        },
        readFile: async () => null,
      },
    );
    expect(result).toEqual({
      ok: false,
      error: "invalid compression_level",
      warnings: ["invalid compression_level"],
    });
  });

  test("runs the generated command with the real lean-ctx binary and cleans its temp config", async () => {
    const found = spawnSync("sh", ["-c", "command -v lean-ctx"], {
      encoding: "utf8",
    });
    if (found.status !== 0 || !found.stdout.trim()) {
      console.warn(
        "Skipping lean-ctx integration test: lean-ctx binary not found on PATH",
      );
      return;
    }
    const binaryPath = found.stdout.trim();
    const executeGeneratedCommand = async (
      candidate: Record<string, unknown>,
    ) => {
      let command = "";
      const result = await validateLeanCtxConfig(candidate, {
        readFile: async () => null,
        exec: async (generatedCommand) => {
          command = generatedCommand
            .replace(
              "mktemp -d",
              'mktemp -d "/tmp/opencode/leanctx-validation-test.XXXXXX"',
            )
            .replace(
              "lean-ctx config validate",
              `${JSON.stringify(binaryPath)} config validate`,
            );
          const executed = spawnSync("sh", ["-c", command], {
            encoding: "utf8",
            env: {
              ...process.env,
              PATH: `${process.env.HOME}/.bun/bin:${process.env.PATH}`,
            },
          });
          return {
            stdout: executed.stdout,
            stderr: executed.stderr,
            exitCode: executed.status ?? 1,
          };
        },
      });
      return { result, command };
    };

    const valid = await executeGeneratedCommand({ compression_level: "max" });
    expect(valid.result.ok).toBe(true);
    expect(valid.command).toContain(JSON.stringify(binaryPath));

    const invalid = await executeGeneratedCommand({
      compression_level: "not-a-level",
    });
    expect(invalid.result.ok).toBe(false);
    expect(invalid.result.error).toBeTruthy();
    expect(invalid.command).toContain("XDG_CONFIG_HOME");
  });
});

describe("writeLeanCtxConfig", () => {
  test("preserves existing unknown settings and comments while updating supported values", async () => {
    let written = "";
    const result = await writeLeanCtxConfig(
      { compression_level: "max" },
      {
        readFile: async () =>
          '# retain\ncompression_level = "lite"\n# future setting\nfuture_option = "keep"\n',
        writeFile: async (_path, content) => {
          written = content;
          return true;
        },
      },
    );
    expect(result).toEqual({ ok: true });
    expect(parse(written)).toEqual({
      compression_level: "max",
      future_option: "keep",
    });
    expect(written).toContain("# retain");
    expect(written).toContain("# future setting");
  });

  test("updates nested table values while preserving comments and unknown settings", async () => {
    const raw = [
      "# memory comment",
      "[secret_detection]",
      "enabled = true",
      'future_option = "preserve"',
    ].join("\n");
    let written = "";
    const saved = await writeLeanCtxConfig(
      { "secret_detection.enabled": false },
      {
        readFile: async () => raw,
        writeFile: async (_path, content) => {
          written = content;
          return true;
        },
      },
    );
    const validated = await validateLeanCtxConfig(
      { "secret_detection.enabled": false },
      {
        readFile: async () => raw,
        exec: async (generated) => {
          const encoded = /printf '%s' '([A-Za-z0-9+/=]+)'/.exec(
            generated,
          )?.[1];
          expect(
            parse(Buffer.from(encoded!, "base64").toString("utf8")),
          ).toEqual(parse(written));
          return { stdout: "", stderr: "", exitCode: 0 };
        },
      },
    );

    expect(saved.ok).toBe(true);
    expect(validated.ok).toBe(true);
    expect(written).toContain("# memory comment");
    expect(parse(written)).toEqual({
      secret_detection: { enabled: false, future_option: "preserve" },
    });
  });

  test("supports consecutive nested saves including dotted secret_detection values", async () => {
    const raw = [
      "# memory heading",
      "[memory.knowledge]",
      "# retain future setting",
      'future_option = "preserve"',
      "max_facts = 20",
    ].join("\n");
    let written = "";
    const saved = await writeLeanCtxConfig(
      { "memory.knowledge.max_facts": 20 },
      {
        readFile: async () => raw,
        writeFile: async (_path, content) => {
          written = content;
          return true;
        },
      },
    );
    const validated = await validateLeanCtxConfig(
      { "memory.knowledge.max_facts": 20 },
      {
        readFile: async () => raw,
        exec: async (generated) => {
          const encoded = /printf '%s' '([A-Za-z0-9+/=]+)'/.exec(
            generated,
          )?.[1];
          expect(
            parse(Buffer.from(encoded!, "base64").toString("utf8")),
          ).toEqual(parse(written));
          return { stdout: "", stderr: "", exitCode: 0 };
        },
      },
    );

    expect(saved.ok).toBe(true);
    expect(validated.ok).toBe(true);
    const second = await writeLeanCtxConfig(
      { "secret_detection.enabled": false },
      {
        readFile: async () => written,
        writeFile: async (_path, content) => {
          written = content;
          return true;
        },
      },
    );
    expect(second.ok).toBe(true);
    expect(written).toContain("# retain future setting");
    expect(parse(written)).toEqual({
      memory: { knowledge: { future_option: "preserve", max_facts: 20 } },
      secret_detection: { enabled: false },
    });
  });

  test("safely refuses edits to inline tables without changing the original TOML", async () => {
    const raw = "secret_detection = { enabled = true }\n";
    let writeCalls = 0;
    const result = await writeLeanCtxConfig(
      { "secret_detection.enabled": false },
      {
        readFile: async () => raw,
        writeFile: async () => {
          writeCalls++;
          return true;
        },
      },
    );
    expect(result.ok).toBe(false);
    expect(result.error).toContain("cannot be safely updated");
    expect(writeCalls).toBe(0);
    expect(parse(raw)).toEqual({ secret_detection: { enabled: true } });
  });

  test("refuses unsafe TOML without calling it malformed or overwriting it", async () => {
    let writeCalls = 0;
    const raw = "broken = [\n# keep untouched\n";
    const saved = await writeLeanCtxConfig(
      { compression_level: "max" },
      {
        readFile: async () => raw,
        writeFile: async () => {
          writeCalls++;
          return true;
        },
      },
    );
    const validated = await validateLeanCtxConfig(
      { compression_level: "max" },
      {
        readFile: async () => raw,
        exec: async () => {
          throw new Error("must not validate an unsafe candidate");
        },
      },
    );

    expect(saved.ok).toBe(false);
    expect(saved.error).toContain("cannot be safely updated");
    expect(saved.error).not.toContain("malformed");
    expect(validated.ok).toBe(false);
    expect(validated.error).toContain("cannot be safely updated");
    expect(validated.error).not.toContain("malformed");
    expect(writeCalls).toBe(0);
  });

  test("does not allow client-supplied unknown keys into the saved config", async () => {
    let written = "";
    await writeLeanCtxConfig(
      { compression_level: "max", injected_option: "client-value" },
      {
        readFile: async () => 'future_option = "keep"\n',
        writeFile: async (_path, content) => {
          written = content;
          return true;
        },
      },
    );
    expect(parse(written)).toEqual({
      future_option: "keep",
      compression_level: "max",
    });
  });

  test("preserves unknown settings during Reset, then preserves them during Save", async () => {
    const baseline = {
      compression_level: "lite",
      shell_allowlist_extra: ["gh"],
      graph_index_max_files: 5000,
      savings_footer: "auto",
      secret_detection: { enabled: true, redact: true },
    };
    let written = "";
    await resetLeanCtxConfig(baseline, {
      writeFile: async (_path, content) => {
        written = content;
        return true;
      },
    });
    const afterReset = parse(written);
    expect(afterReset).toEqual(baseline);
    written = "";
    const saved = await writeLeanCtxConfig(
      { compression_level: "max" },
      {
        readFile: async () =>
          '# keep advanced\ncompression_level = "lite"\nadvanced_override = "enabled"\n',
        writeFile: async (_path, content) => {
          written = content;
          return true;
        },
      },
    );
    expect(saved.ok).toBe(true);
    expect(parse(written)).toEqual({
      compression_level: "max",
      advanced_override: "enabled",
    });
  });
});

describe("resetLeanCtxConfig", () => {
  test("writes the baseline as a full replacement, dropping prior global keys", async () => {
    // A prior global holding archive.enabled/autonomy.* overrides must not
    // survive: reset serializes the baseline alone instead of merging into
    // the existing file the way writeLeanCtxConfig does.
    const written: string[] = [];

    const result = await resetLeanCtxConfig(
      { compression_level: "lite" },
      {
        writeFile: async (_path, content) => {
          written.push(content);
          return true;
        },
      },
    );

    expect(result).toEqual({ ok: true });
    expect(parse(written[0])).toEqual({ compression_level: "lite" });
    expect(written[0]).not.toContain("archive");
    expect(written[0]).not.toContain("autonomy");
  });

  test("serializes baseline dotted keys as nested tables", async () => {
    const written: string[] = [];

    await resetLeanCtxConfig(
      { "secret_detection.enabled": true },
      {
        writeFile: async (_path, content) => {
          written.push(content);
          return true;
        },
      },
    );

    expect(written[0]).not.toContain('"secret_detection.enabled"');
    expect(parse(written[0])).toEqual({ secret_detection: { enabled: true } });
  });

  test("reports a write failure", async () => {
    const result = await resetLeanCtxConfig(
      {},
      { writeFile: async () => false },
    );

    expect(result).toEqual({
      ok: false,
      error: "Failed to write lean-ctx config in ai-dev",
    });
  });
});

// The fixture deliberately hands applyLeanCtxConfig a restart-capable object:
// the exec-only contract is proven by asserting restart and sleep are never
// invoked even though they are available.
function createApplyFixture(options: { readonly apply?: ExecResult } = {}): {
  readonly deps: LeanCtxApplyDeps;
  readonly calls: readonly string[];
  readonly sleepCalls: readonly number[];
  readonly restartCalls: () => number;
} {
  const calls: string[] = [];
  const sleepCalls: number[] = [];
  let restartCalls = 0;

  const deps = {
    exec: async (command: string, _timeoutMs?: number): Promise<ExecResult> => {
      calls.push(command);
      return options.apply ?? { stdout: "applied", stderr: "", exitCode: 0 };
    },
    restart: async () => {
      restartCalls += 1;
      return { ok: true };
    },
    sleep: async (delayMs: number) => {
      sleepCalls.push(delayMs);
    },
  };

  return {
    deps,
    calls,
    sleepCalls,
    restartCalls: () => restartCalls,
  };
}

describe("applyLeanCtxConfig", () => {
  test("runs lean-ctx config apply exec-only and reports success", async () => {
    const fixture = createApplyFixture();

    const result = await applyLeanCtxConfig(fixture.deps);

    expect(result).toEqual({ ok: true, output: "applied" });
    expect(fixture.calls).toEqual(["lean-ctx config apply 2>&1"]);
    expect(fixture.restartCalls()).toBe(0);
    expect(fixture.sleepCalls).toEqual([]);
  });

  test("reports the failure output without restarting or sleeping", async () => {
    const fixture = createApplyFixture({
      apply: { stdout: "", stderr: "apply boom", exitCode: 1 },
    });

    const result = await applyLeanCtxConfig(fixture.deps);

    expect(result).toEqual({
      ok: false,
      output: "apply boom",
      error: "apply boom",
    });
    expect(fixture.calls).toEqual(["lean-ctx config apply 2>&1"]);
    expect(fixture.restartCalls()).toBe(0);
    expect(fixture.sleepCalls).toEqual([]);
  });
});
