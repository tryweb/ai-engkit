import { describe, expect, test } from "bun:test";
import { isQuotaStopError, isRetryableModelError, isTokenLimitError, isUnrecoverableRequestError } from "./error-classifier";
import { appendLedger, ledgerPath, pruneLedger, summarizeLedger, claimFallbackAction, releaseFallbackClaims } from "../../admin/lib/spend-ledger";
import { rmSync } from "node:fs";

describe("quota STOP detection", () => {
  test("quota/billing names and patterns are STOP", () => {
    expect(isQuotaStopError({ name: "QuotaExceededError", message: "" })).toBe(true);
    expect(isQuotaStopError({ message: "quota exceeded for this month" })).toBe(true);
    expect(isQuotaStopError({ message: "free usage limit reached" })).toBe(true);
    expect(isQuotaStopError({ message: "insufficient credits" })).toBe(true);
    expect(isQuotaStopError({ statusCode: 429, message: "quota exceeded" })).toBe(true);
  });

  test("STOP errors are not retryable", () => {
    expect(isRetryableModelError({ name: "QuotaExceededError", message: "" })).toBe(false);
    expect(isRetryableModelError({ message: "free usage limit reached" })).toBe(false);
  });

  test("rate-limit without quota markers stays retryable and not STOP", () => {
    expect(isQuotaStopError({ name: "RateLimitError", message: "rate limit, retrying in 5s" })).toBe(false);
    expect(isRetryableModelError({ name: "RateLimitError", message: "rate limit" })).toBe(true);
  });

  test("token-limit and malformed requests are not STOP", () => {
    expect(isQuotaStopError({ message: "prompt is too long" })).toBe(false);
    expect(isTokenLimitError({ message: "prompt is too long" })).toBe(true);
    expect(isUnrecoverableRequestError({ message: "bad request", statusCode: 400 })).toBe(false);
  });
});

describe("spend ledger", () => {
  const tmpLedger = `/tmp/spend-ledger-test-${process.pid}.jsonl`;

  test("ledger path is shared with admin config", () => {
    expect(ledgerPath()).toContain("agent-spend-ledger.jsonl");
  });

  test("summarize aggregates per-agent events", () => {
    const raw = [
      JSON.stringify({ t: new Date().toISOString(), agent: "explore", event: "fallback", model: "p/a" }),
      JSON.stringify({ t: new Date().toISOString(), agent: "explore", event: "fallback-skip", reason: "quota-stop" }),
      JSON.stringify({ t: new Date().toISOString(), agent: "junior", event: "caller-fallback", model: "p/b" }),
      "not-json",
    ].join("\n");
    const summary = summarizeLedger(raw);
    const explore = summary.find((s) => s.agent === "explore");
    expect(explore).toMatchObject({ events: 2, fallbacks: 1, skips: 1, callerFallbacks: 0 });
    expect(explore?.models).toEqual(["p/a"]);
    expect(summary.find((s) => s.agent === "junior")?.callerFallbacks).toBe(1);
  });

  test("prune drops entries older than 30 days and keeps the rest", () => {
    process.env.SPEND_LEDGER_PATH = tmpLedger;
    try {
      const old = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString();
      const fresh = new Date().toISOString();
      const lines = [
        JSON.stringify({ t: old, agent: "a", event: "fallback" }),
        JSON.stringify({ t: fresh, agent: "b", event: "fallback" }),
      ].join("\n");
      require("node:fs").writeFileSync(tmpLedger, lines + "\n");
      pruneLedger();
      const kept = require("node:fs").readFileSync(tmpLedger, "utf-8") as string;
      expect(kept).not.toContain('"agent":"a"');
      expect(kept).toContain('"agent":"b"');
    } finally {
      delete process.env.SPEND_LEDGER_PATH;
      rmSync(tmpLedger, { force: true });
    }
  });

  test("claim is first-wins and released per session", () => {
    const sid = `test-sid-${process.pid}`;
    expect(claimFallbackAction(sid, "fb-1-p/a")).toBe(true);
    expect(claimFallbackAction(sid, "fb-1-p/a")).toBe(false);
    expect(claimFallbackAction(sid, "fb-2-p/b")).toBe(true);
    releaseFallbackClaims(sid);
    expect(claimFallbackAction(sid, "fb-1-p/a")).toBe(true);
    releaseFallbackClaims(sid);
  });

  test("appendLedger never throws", () => {
    process.env.SPEND_LEDGER_PATH = tmpLedger;
    try {
      expect(() => appendLedger({ agent: "explore", event: "fallback-skip", reason: "test" })).not.toThrow();
      expect(require("node:fs").readFileSync(tmpLedger, "utf-8") as string).toContain('"agent":"explore"');
    } finally {
      delete process.env.SPEND_LEDGER_PATH;
      rmSync(tmpLedger, { force: true });
    }
  });
});
