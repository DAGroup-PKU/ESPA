// SPDX-License-Identifier: MIT
import { isNativeWeightFormat } from "./catalog.mjs";
import { isTextToolModel, runnerHistoryWindow } from "./text-tools.mjs";

export const LUMI_PREFIX = "lumi-managed:";

// ESPA "lumi-managed:dapa/qwen3.8-flash-next" <-> OpenCode { providerID: "lumi", id: "qwen3.8-flash-next" }
export function openCodeModel(espaModelId) {
  if (typeof espaModelId !== "string" || !espaModelId.startsWith(LUMI_PREFIX + "dapa/")) return null;
  const id = espaModelId.slice((LUMI_PREFIX + "dapa/").length);
  return /^[A-Za-z0-9._-]{1,128}$/.test(id) ? { providerID: "lumi", id } : null;
}

// textToolsURL: ESPA's translator for frontier runners (text-tools.mjs); those models get their own provider.
// How much history OpenCode keeps for a frontier runner before it compacts (the translator fits what is sent).
const TEXT_TOOL_HISTORY = 131072;
// OpenCode counts its own coding prompt before the relay can unwrap it. With a
// smaller history budget it sends a summarization job even for the first message.
const MIN_HARNESS_HISTORY = 4096;

export function openCodeProviders(lumiModels, tokenFile, textToolsURL, baseURL) {
  const models = {};
  const textModels = {};
  for (const row of lumiModels) {
    if (!isNativeWeightFormat(row?.weight_format)) continue;
    if (typeof row?.id !== "string" || !row.id.startsWith("dapa/")) continue;
    const key = row.id.slice(5);
    if (!/^[A-Za-z0-9._-]{1,128}$/.test(key)) continue;
    const text = Boolean(textToolsURL && isTextToolModel(row));
    const context = runnerHistoryWindow(row, 8192);
    // Older Apple managers only report the context, even though sampling is capped at 8192 tokens.
    const fallback = row.weight_format === "SafeTensors" ? 8192 : 32768;
    const maxOutput = Number.isSafeInteger(row.max_output_tokens) && row.max_output_tokens > 0
      ? row.max_output_tokens : fallback;
    // Frontier runners get a compact prompt from the translator, which also drops the oldest turns to fit the real
    // limit. OpenCode measures its own, much longer harness prompt: with the real 4K/8K it compacted at the first
    // message, costing a whole extra generation (~15 minutes on DeepSeek V4 Pro) before the reply even started.
    (text ? textModels : models)[key] = {
      modelID: row.id,
      name: row.display_name || key,
      capabilities: { tools: row.supports_tools !== false, input: row.vision === true ? ["text", "image"] : ["text"], output: ["text"] },
      limit: { context: Math.max(context, text ? TEXT_TOOL_HISTORY : MIN_HARNESS_HISTORY),
        output: Math.min(maxOutput, Math.max(256, Math.min(32768, Math.floor(context / 4)))) },
    };
  }
  const first = Object.keys(models)[0];
  const firstText = Object.keys(textModels)[0];
  return {
    ...(first ? { model: "lumi/" + first } : firstText ? { model: "lumitext/" + firstText } : {}),
    providers: {
      lumi: {
        name: "LUMI (ESPA local)",
        package: "@opencode/ai/providers/openai-compatible",
        settings: { baseURL, apiKey: "{file:" + tokenFile + "}" },
        models,
      },
      ...(Object.keys(textModels).length ? { lumitext: {
        name: "LUMI frontier (ESPA text tools)",
        package: "@opencode/ai/providers/openai-compatible",
        settings: { baseURL: textToolsURL, apiKey: "{file:" + tokenFile + "}" },
        models: textModels,
      } } : {}),
    },
  };
}
