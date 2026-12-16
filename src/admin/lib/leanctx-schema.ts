export type LeanCtxConfigType =
  "string" | "number" | "boolean" | "select" | "json" | "textarea";

export interface LeanCtxSchemaEntry {
  key: string;
  type: LeanCtxConfigType;
  description: string;
  default?: unknown;
  options?: string[];
  min?: number;
  max?: number;
  section?: string;
  deprecated?: boolean;
}

export const LEANCTX_SCHEMA: LeanCtxSchemaEntry[] = [
  // Explicit project baseline keys only. shadow_mode is intentionally omitted
  // from the UI because the existing Admin safety policy keeps it disabled.
  {
    key: "compression_level",
    type: "select",
    description:
      "Master compression dial controlling agent prompt density, output density, CRP mode, and token-model tuning",
    default: "lite",
    options: ["off", "lite", "standard", "max"],
    section: "Core",
  },
  {
    key: "permission_inheritance",
    type: "select",
    description: "Shell permission inheritance behavior",
    default: "on",
    options: ["on", "off"],
    section: "Core",
  },
  {
    key: "shell_allowlist_extra",
    type: "json",
    description: "Extra allowed shell commands (JSON array of strings)",
    default: [],
    section: "Core",
  },
  {
    key: "graph_index_max_files",
    type: "number",
    description: "Maximum files for codegraph indexing",
    default: 5000,
    min: 100,
    max: 50000,
    section: "Core",
  },
  {
    key: "savings_footer",
    type: "select",
    description: "Show savings footer in tool output",
    default: "auto",
    options: ["auto", "always", "never"],
    section: "Core",
  },
  {
    key: "secret_detection.enabled",
    type: "boolean",
    description: "Enable secret redaction in output",
    default: true,
    section: "Core",
  },
  {
    key: "secret_detection.redact",
    type: "boolean",
    description: "Redact detected secrets from output",
    default: true,
    section: "Core",
  },
];

export function getSchemaBySection(
  schema: LeanCtxSchemaEntry[] = LEANCTX_SCHEMA,
): Record<string, LeanCtxSchemaEntry[]> {
  const sections: Record<string, LeanCtxSchemaEntry[]> = {};
  for (const entry of schema) {
    const section = entry.section || "Other";
    if (!sections[section]) sections[section] = [];
    sections[section].push(entry);
  }
  return sections;
}

export function getSchemaEntry(key: string): LeanCtxSchemaEntry | undefined {
  return LEANCTX_SCHEMA.find((e) => e.key === key);
}

export function resolveSchemaDefaults(
  baseline: Record<string, unknown> = {},
): LeanCtxSchemaEntry[] {
  return LEANCTX_SCHEMA.map((entry) => {
    const baselineValue = getDottedValue(baseline, entry.key);
    return baselineValue.found
      ? { ...entry, default: baselineValue.value }
      : entry;
  });
}

function getDottedValue(
  value: Record<string, unknown>,
  key: string,
): { found: true; value: unknown } | { found: false } {
  let current: unknown = value;
  for (const segment of key.split(".")) {
    if (
      current === null ||
      typeof current !== "object" ||
      !Object.hasOwn(current, segment)
    ) {
      return { found: false };
    }
    current = (current as Record<string, unknown>)[segment];
  }
  return { found: true, value: current };
}

export function getDefaultConfig(
  baseline: Record<string, unknown> = {},
): Record<string, unknown> {
  const defaults: Record<string, unknown> = {};
  for (const entry of resolveSchemaDefaults(baseline)) {
    if (entry.default !== undefined) {
      defaults[entry.key] = entry.default;
    }
  }
  return defaults;
}

export function filterToSchema(
  config: Record<string, unknown>,
  schema: readonly LeanCtxSchemaEntry[] = LEANCTX_SCHEMA,
): Record<string, unknown> {
  const supported = new Set(schema.map((entry) => entry.key));

  function isRecord(value: unknown): value is Record<string, unknown> {
    return value !== null && typeof value === "object" && !Array.isArray(value);
  }

  function filter(
    value: Record<string, unknown>,
    prefix = "",
  ): Record<string, unknown> {
    const result: Record<string, unknown> = {};
    for (const [key, entryValue] of Object.entries(value)) {
      const fullKey = prefix ? `${prefix}.${key}` : key;
      if (supported.has(fullKey)) {
        result[key] = entryValue;
        continue;
      }
      if (isRecord(entryValue)) {
        const nested = filter(entryValue, fullKey);
        if (Object.keys(nested).length > 0) result[key] = nested;
      }
    }
    return result;
  }

  return filter(config);
}
