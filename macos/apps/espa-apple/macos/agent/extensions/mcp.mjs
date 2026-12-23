// SPDX-License-Identifier: MIT
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const version = "2025-06-18";
export const toolIDs = ["sum", "text_length", "hf_snapshot"];

export function openLocalMCP(onClose) {
  const script = fileURLToPath(new URL("local-tools.mjs", import.meta.url));
  const reader = fileURLToPath(new URL("site-readers.mjs", import.meta.url));
  // Never inherit host credentials, shell startup files or Node preload options.
  const child = spawn(process.execPath, ["--permission", "--allow-fs-read=" + script, "--allow-fs-read=" + reader, script],
    { cwd: "/", env: { LANG: "en_US.UTF-8" }, stdio: ["pipe", "pipe", "ignore"] });
  const pending = new Map();
  let index = 0, closed = false, buffer = "", tools = [];
  function close() {
    if (closed) return;
    closed = true;
    tools = [];
    child.stdin.destroy();
    if (child.exitCode === null) child.kill();
    for (const finish of pending.values()) finish(null);
    onClose();
  }
  child.once("exit", close).once("error", close);
  child.stdin.on("error", close);
  child.stdout.setEncoding("utf8").on("error", close).on("data", chunk => {
    buffer += chunk;
    if (buffer.length > 65536) return close();
    let at;
    while ((at = buffer.indexOf("\n")) >= 0) {
      let message;
      try { message = JSON.parse(buffer.slice(0, at)); } catch { return close(); }
      buffer = buffer.slice(at + 1);
      if (message?.jsonrpc !== "2.0" || !pending.has(message.id)) return close();
      pending.get(message.id)(message.error ? null : message.result);
    }
  });
  function send(method, params, id) {
    child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
  }
  function request(method, params, signal) {
    return new Promise((resolve, reject) => {
      if (closed || signal?.aborted) return reject(new Error("mcp_closed"));
      const id = ++index;
      const timer = setTimeout(close, 5000);
      signal?.addEventListener("abort", close, { once: true });
      pending.set(id, result => {
        clearTimeout(timer);
        pending.delete(id);
        signal?.removeEventListener("abort", close);
        result ? resolve(result) : reject(new Error("mcp_request_failed"));
      });
      send(method, params, id);
    });
  }
  return {
    close,
    get tools() { return tools; },
    async start() {
      const result = await request("initialize", { protocolVersion: version, capabilities: {}, clientInfo: { name: "ESPA2", version: "2.0" } });
      if (result.protocolVersion !== version || !result.capabilities?.tools || result.serverInfo?.name !== "espa-local")
        throw new Error("mcp_protocol");
      send("notifications/initialized", {});
      const list = await request("tools/list", {});
      if (list.tools?.length !== toolIDs.length || !list.tools.every((tool, i) =>
        tool.name === toolIDs[i] && tool.annotations?.readOnlyHint && tool.inputSchema?.type === "object"))
        throw new Error("mcp_catalog");
      tools = list.tools.map(tool => tool.name);
    },
    async call(name, args, signal) {
      if (!tools.includes(name)) throw new Error("mcp_unknown");
      const result = await request("tools/call", { name, arguments: args }, signal);
      const [item] = result.content ?? [];
      if (result.isError || item?.type !== "text" || typeof item.text !== "string" || item.text.length > 2048)
        throw new Error("mcp_invalid_result");
      return item.text;
    },
  };
}
