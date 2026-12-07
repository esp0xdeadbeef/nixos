/**
 * xfield provider - discover models live from the endpoint.
 *
 * The xfield catalog changes (models are added and retired), so pinning a
 * model list in models.json goes stale immediately: the hand-written list had
 * already drifted to a subset of what the endpoint serves. This provider asks
 * the endpoint for its own catalog on every model refresh and maps it, so the
 * only thing written down here is how to READ the catalog, not the catalog.
 *
 * xfield speaks OpenAI-compatible chat completions, so requests are delegated
 * to pi's openai-completions implementation; only discovery is custom. Models
 * that do not take a text prompt and return text (the image/video endpoints
 * such as pinkcherry or qwen-image-edit) are skipped: they are not chat models
 * and cannot be selected for a coding session.
 *
 * The API key comes from XFIELD_API_KEY, which the deepseek home-manager
 * profile exports from the xfield-api sops secret, so this file carries no
 * credential and is safe to keep in the store.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

// Shape of the subset of the xfield /v1/models response this reads. Kept local
// and permissive so a new optional field on the server never breaks discovery.
type XfieldPrice = {
  prompt?: string;
  completion?: string;
  input_cache_read?: string;
};

type XfieldModel = {
  id?: string;
  name?: string;
  context_length?: number | null;
  pricing?: XfieldPrice;
  architecture?: { output_modalities?: string[]; input_modalities?: string[] };
  top_provider?: { context_length?: number | null; max_completion_tokens?: number | null };
  reasoning?: {
    mandatory?: boolean;
    effort_mapping?: Record<string, string>;
  };
  xfield?: {
    kind?: string;
    capabilities?: { thinking?: boolean; images_per_message?: number };
    defaults?: { max_tokens?: number | null };
  };
};

type ChatModel = {
  id: string;
  name: string;
  reasoning: boolean;
  input: Array<"text" | "image">;
  cost: { input: number; output: number; cacheRead: number; cacheWrite: number };
  contextWindow: number;
  maxTokens: number;
  thinkingLevelMap?: Record<string, string | null>;
};

// Prices travel as USD per token; pi wants USD per million tokens.
function perMillion(value: string | undefined): number {
  const n = Number(value ?? 0);
  return Number.isFinite(n) ? n * 1_000_000 : 0;
}

// Build pi's thinkingLevelMap from the server's effort_mapping. The server's
// map is keyed by pi's level names already; a level it drops is hidden (null)
// so /thinking never offers a level the model cannot honour.
function thinkingLevelMap(model: XfieldModel): Record<string, string | null> | undefined {
  const mapping = model.reasoning?.effort_mapping;
  if (!mapping) return undefined;
  const levels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"] as const;
  const out: Record<string, string | null> = {};
  for (const level of levels) {
    // "off" has no effort value; it is only offered when the model can skip
    // reasoning, i.e. when it is not mandatory.
    if (level === "off") {
      out.off = model.reasoning?.mandatory ? null : "none";
      continue;
    }
    out[level] = mapping[level] ?? null;
  }
  // Hide trailing levels the server does not map instead of inventing values.
  for (const level of ["xhigh", "max"] as const) {
    if (!mapping[level]) delete out[level];
  }
  return out;
}

function toChatModel(model: XfieldModel): ChatModel | undefined {
  const id = model.id;
  if (!id) return undefined;

  // Only text-in / text-out chat models are usable in a coding session.
  if (model.xfield?.kind && model.xfield.kind !== "text") return undefined;
  const outputs = model.architecture?.output_modalities ?? ["text"];
  if (!outputs.includes("text")) return undefined;
  if (outputs.some((m) => m === "image" || m === "video")) return undefined;

  const inputModalities = model.architecture?.input_modalities ?? ["text"];
  const input: Array<"text" | "image"> = inputModalities.includes("image")
    ? ["text", "image"]
    : ["text"];

  const contextWindow = model.context_length ?? model.top_provider?.context_length ?? 128000;
  const maxTokens = model.xfield?.defaults?.max_tokens ?? model.top_provider?.max_completion_tokens ?? 8192;

  const chat: ChatModel = {
    id,
    name: model.name ?? id,
    reasoning: Boolean(model.xfield?.capabilities?.thinking ?? model.reasoning),
    input,
    cost: {
      input: perMillion(model.pricing?.prompt),
      output: perMillion(model.pricing?.completion),
      cacheRead: perMillion(model.pricing?.input_cache_read),
      cacheWrite: perMillion(model.pricing?.prompt),
    },
    contextWindow,
    maxTokens,
  };

  const map = thinkingLevelMap(model);
  if (chat.reasoning && map) chat.thinkingLevelMap = map;
  return chat;
}

export default function (pi: ExtensionAPI) {
  pi.registerProvider("xfield", {
    name: "XField",
    baseUrl: "https://xfield.cloud.brutal.ai/api/v1",
    apiKey: "$XFIELD_API_KEY",
    authHeader: true,
    api: "openai-completions",
    async refreshModels({ signal }) {
      const response = await fetch("https://xfield.cloud.brutal.ai/api/v1/models", {
        headers: { Authorization: `Bearer ${process.env.XFIELD_API_KEY ?? ""}` },
        signal,
      });
      if (!response.ok) {
        throw new Error(`xfield model discovery failed: HTTP ${response.status}`);
      }
      const body = (await response.json()) as { data?: XfieldModel[] };
      const models = (body.data ?? [])
        .map(toChatModel)
        .filter((m): m is ChatModel => m !== undefined);
      return models;
    },
  });
}
