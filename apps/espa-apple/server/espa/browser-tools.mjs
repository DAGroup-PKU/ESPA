// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// espa-browser: stdio MCP server that opencode starts. It owns no browser itself: every call goes to the ESPA
// server over loopback (ESPA_INTERNAL_URL + ESPA_INTERNAL_TOKEN), which drives Chromium and the user's takeover panel.
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";
import { browserToolSchemas } from "./agent-browser.mjs";

export function serve({ input = process.stdin, output = process.stdout, url = process.env.ESPA_INTERNAL_URL,
  token = process.env.ESPA_INTERNAL_TOKEN, fetchImpl = fetch } = {}) {
  const send = (message) => output.write(JSON.stringify(message) + "\n");
  createInterface({ input }).on("line", async (line) => {
    let msg;
    try { msg = JSON.parse(line); } catch { return; }
    const { id, method, params } = msg ?? {};
    if (id === undefined || id === null) return;
    try {
      if (method === "initialize") {
        return send({ jsonrpc: "2.0", id, result: { protocolVersion: params?.protocolVersion ?? "2025-06-18",
          capabilities: { tools: { listChanged: false } }, serverInfo: { name: "espa-browser", version: "1.0.0" } } });
      }
      if (method === "ping") return send({ jsonrpc: "2.0", id, result: {} });
      if (method === "tools/list") return send({ jsonrpc: "2.0", id, result: { tools: browserToolSchemas } });
      if (method === "tools/call") {
        let result;
        try {
          // Handoffs wait for the user (up to ~5 minutes); everything else is bounded by the server.
          const response = await fetchImpl(url, { method: "POST", signal: AbortSignal.timeout(330_000),
            headers: { "Content-Type": "application/json", "X-ESPA-Internal": token },
            body: JSON.stringify({ tool: params?.name, args: params?.arguments ?? {} }) });
          result = response.ok ? await response.json() : { isError: true, text: "ESPA 浏览器服务返回 " + response.status };
        } catch (error) {
          result = { isError: true, text: "ESPA 浏览器服务不可用：" + String(error?.message ?? error).slice(0, 120) };
        }
        return send({ jsonrpc: "2.0", id, result: { content: [{ type: "text", text: String(result.text ?? "") }], isError: Boolean(result.isError) } });
      }
      send({ jsonrpc: "2.0", id, error: { code: -32601, message: "method not found" } });
    } catch (error) {
      send({ jsonrpc: "2.0", id, error: { code: -32603, message: String(error?.message ?? error).slice(0, 200) } });
    }
  });
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) serve();
