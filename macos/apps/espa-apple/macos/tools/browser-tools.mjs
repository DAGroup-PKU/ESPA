// SPDX-License-Identifier: MIT
// espa-browser: stdio MCP server that opencode starts. It owns no browser itself: every call goes to the ESPA
// server over loopback (ESPA_INTERNAL_URL + ESPA_INTERNAL_TOKEN), which drives Chromium and the user's takeover panel.
import { createHash, randomUUID } from "node:crypto";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";
import { browserToolSchemas } from "./agent-browser.mjs";
import { robotToolSchemas } from "./robot-schemas.mjs";

const appSchemas = [...browserToolSchemas, ...robotToolSchemas];

export function serve({ input = process.stdin, output = process.stdout, url = process.env.ESPA_INTERNAL_URL,
  token = process.env.ESPA_INTERNAL_TOKEN, fetchImpl = fetch, name = "espa-browser", schemas = appSchemas } = {}) {
  const transport = randomUUID();
  const pending = new Map();
  const send = (message) => output.write(JSON.stringify(message) + "\n");
  createInterface({ input }).on("line", async (line) => {
    let msg;
    try { msg = JSON.parse(line); } catch { return; }
    const { id, method, params } = msg ?? {};
    if (method === "notifications/cancelled" && id === undefined) {
      pending.get(params?.requestId)?.abort();
      return;
    }
    if (id === undefined || id === null) return;
    try {
      if (method === "initialize") {
        return send({ jsonrpc: "2.0", id, result: { protocolVersion: params?.protocolVersion ?? "2025-06-18",
          capabilities: { tools: { listChanged: false } }, serverInfo: { name, version: "1.0.0" } } });
      }
      if (method === "ping") return send({ jsonrpc: "2.0", id, result: {} });
      if (method === "tools/list") return send({ jsonrpc: "2.0", id, result: { tools: schemas } });
      if (method === "tools/call") {
        if (!schemas.some(tool => tool.name === params?.name)) return send({ jsonrpc: "2.0", id,
          result: { content: [{ type: "text", text: "本服务未注册这个工具。" }], isError: true } });
        if (pending.has(id)) return;
        const controller = new AbortController();
        pending.set(id, controller);
        let result;
        try {
          const { _espaStep: step, ...args } = params?.arguments ?? {};
          // Handoffs wait for the user (up to ~5 minutes); everything else is bounded by the server.
          const timeout = AbortSignal.timeout(name === "espa-web" ? 340_000 : 330_000);
          const response = await fetchImpl(url, { method: "POST", signal: AbortSignal.any([controller.signal, timeout]),
            headers: { "Content-Type": "application/json", "X-ESPA-Internal": token },
            body: JSON.stringify({ tool: params?.name, args, step,
              callId: createHash("sha256").update(JSON.stringify([transport, id])).digest("hex"),
              sessionId: params?._meta?.["ai.opencode/sessionID"] }) });
          result = response.ok ? await response.json() : { isError: true, text: "ESPA 工具服务返回 " + response.status };
        } catch (error) {
          result = { isError: true, text: "ESPA 工具服务不可用。" };
        } finally {
          pending.delete(id);
        }
        if (controller.signal.aborted) return;
        return send({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text: String(result.text ?? "") }], isError: Boolean(result.isError) } });
      }
      send({ jsonrpc: "2.0", id, error: { code: -32601, message: "method not found" } });
    } catch (error) {
      send({ jsonrpc: "2.0", id, error: { code: -32603, message: "Tool call failed" } });
    }
  });
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) serve();
