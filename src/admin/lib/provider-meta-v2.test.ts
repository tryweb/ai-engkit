import { afterEach, beforeEach, describe, expect, mock, test } from "bun:test";
import { __resetExecForTest, __setExecForTest } from "./opencode-v2";
import { collectProvidersMetaV2 } from "./provider-meta-v2";
import type { ExecResult } from "./docker";

/**
 * Regression: Admin once used keyCreds[0] as activeKeyId, so it reported
 * 5. market@… as selected while inference (and credential.list) said
 * 6. jonathan.iii.tw@… was active. The collector must follow the server-side
 * active flag, not list order.
 */
function mockExec(integrationOrder: Array<{ id: string; label: string }>, activeId: string | null, credentialListFails = false) {
  return mock(async (cmd: string): Promise<ExecResult> => {
    if (cmd.includes("credential.list")) {
      if (credentialListFails) return { stdout: "", stderr: "boom", exitCode: 1 };
      return {
        stdout: JSON.stringify({
          data: integrationOrder.map((k) => ({
            id: k.id,
            integrationID: "opencode-go",
            label: k.label,
            active: k.id === activeId,
            value: { type: "key", key: "oc_sk_SECRET" },
          })),
        }),
        stderr: "",
        exitCode: 0,
      };
    }
    if (cmd.includes("integration.list")) {
      return {
        stdout: JSON.stringify({
          location: { directory: "/home/devuser" },
          data: [{
            id: "opencode-go",
            name: "OpenCode Go",
            methods: [{ type: "key" }],
            connections: integrationOrder.map((k) => ({ type: "credential", id: k.id, label: k.label, method: "key" })),
          }],
        }),
        stderr: "",
        exitCode: 0,
      };
    }
    if (cmd.includes("provider.list")) {
      return { stdout: JSON.stringify({ data: [] }), stderr: "", exitCode: 0 };
    }
    throw new Error(`unexpected command: ${cmd}`);
  });
}

describe("collectProvidersMetaV2 active key", () => {
  beforeEach(() => {
    __resetExecForTest();
  });

  afterEach(() => {
    __resetExecForTest();
  });

  test("follows credential.list active flag, not list order", async () => {
    __setExecForTest(mockExec(
      [{ id: "cred_aaa", label: "5." }, { id: "cred_bbb", label: "6." }],
      "cred_bbb",
    ));
    const meta = await collectProvidersMetaV2();
    const go = meta.providers.find((p) => p.name === "opencode-go");
    expect(go?.registry.activeKeyId).toBe("cred_bbb");
    expect(go?.registry.keys.find((k) => k.id === "cred_bbb")?.active).toBe(true);
    expect(go?.registry.keys.find((k) => k.id === "cred_aaa")?.active).toBe(false);
  });

  test("falls back to list order when credential.list fails", async () => {
    __setExecForTest(mockExec(
      [{ id: "cred_aaa", label: "5." }, { id: "cred_bbb", label: "6." }],
      "cred_bbb",
      true,
    ));
    const meta = await collectProvidersMetaV2();
    expect(meta.providers.find((p) => p.name === "opencode-go")?.registry.activeKeyId).toBe("cred_aaa");
  });
});
