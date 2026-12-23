// SPDX-License-Identifier: MIT
import { createInterface } from "node:readline";
import { readerFor, runReader } from "./site-readers.mjs";

const tools = [
  { name: "sum", description: "Add safe integers", inputSchema: { type: "object", additionalProperties: false,
    required: ["values"], properties: { values: { type: "array", items: { type: "integer" }, minItems: 1, maxItems: 64 } } } },
  { name: "text_length", description: "Count Unicode code points", inputSchema: { type: "object", additionalProperties: false,
    required: ["text"], properties: { text: { type: "string", maxLength: 2048 } } } },
  { name: "hf_snapshot", description: "Format a supplied Hugging Face API snapshot offline",
    inputSchema: { type: "object", additionalProperties: false, required: ["url", "data"],
      properties: { url: { type: "string" }, data: { type: "object" } } } },
];

async function call(name, args) {
  const keys = Object.keys(args).sort().join(",");
  if (name === "sum" && keys === "values" && Array.isArray(args.values) && args.values.length > 0 &&
      args.values.length <= 64 && args.values.every(x => Number.isSafeInteger(x) && Math.abs(x) <= 1e12))
    return String(args.values.reduce((sum, value) => sum + value, 0));
  if (name === "text_length" && keys === "text" && typeof args.text === "string" && args.text.length <= 2048)
    return String([...args.text].length);
  if (name === "hf_snapshot" && keys === "data,url" && typeof args.url === "string" && args.data && typeof args.data === "object") {
    const reader = readerFor(args.url);
    if (reader && reader.kind !== "hf-daily" && args.data.id === reader.id) {
      const result = await runReader(reader, async () => ({ ok: true, json: args.data }));
      if (result.text) return result.text.slice(0, 2048);
    }
  }
  throw new Error("invalid_arguments");
}

let initialized = false;
for await (const line of createInterface({ input: process.stdin })) {
  let id;
  try {
    const msg = JSON.parse(line);
    if (msg.jsonrpc !== "2.0") continue;
    if (msg.method === "notifications/initialized") { initialized = true; continue; }
    id = msg.id;
    if (!Number.isSafeInteger(id)) continue;
    let result;
    if (msg.method === "initialize") {
      result = { protocolVersion: "2025-06-18", serverInfo: { name: "espa-local", version: "1.0.0" },
        capabilities: { tools: { listChanged: false } } };
    } else if (initialized && msg.method === "tools/list") {
      result = { tools: tools.map(tool => ({ ...tool, annotations: { readOnlyHint: true, openWorldHint: false } })) };
    } else if (initialized && msg.method === "tools/call") {
      result = { content: [{ type: "text", text: await call(msg.params.name, msg.params.arguments) }] };
    } else throw new Error();
    process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n");
  } catch {
    if (id != null) process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32602, message: "Invalid request" } }) + "\n");
  }
}
