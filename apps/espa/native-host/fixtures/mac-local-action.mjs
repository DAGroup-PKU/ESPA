// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

// Isolated service for the MacNativeToolsTests approval round-trips.
// The first line is the loopback port for DAPA_LOCAL_ACTION_TEST_PORT in the XCTest process.
// DAPA_LOCAL_ACTION_TEST_WEBKIT=1 additionally opts into the public example.com WebKit checks.
import assert from "node:assert/strict";
import { once } from "node:events";
import http from "node:http";
import { createHost } from "../host.mjs";

const examplePage = "https://example.com/";
const scenarios = [
  {
    prompt: "Use the allowed list command once in my selected folder.",
    name: "mac_project_command", args: { command: "list" },
    verify: (result) => {
      assert.match(result, /Exit status: 0/);
      assert.match(result, /command-output-fixture\.txt/);
    },
  },
  {
    prompt: "List the synthetic folder whose identity changes during approval.",
    name: "mac_project_command", args: { command: "list" },
    verify: (result) => assert.equal(result, "The approved operation failed."),
  },
  {
    prompt: "Stop the synthetic terminal command as it starts.",
    name: "mac_project_command", args: { command: "list" },
    verify: (result) => assert.equal(result, "The operation was cancelled."),
  },
  {
    prompt: "Decline the synthetic browser opening request.",
    name: "mac_open_webpage", args: { url: examplePage },
    verify: (result) => assert.equal(result, "The user did not approve this operation."),
  },
  {
    prompt: "Read the synthetic browser fixture webpage.",
    name: "mac_read_webpage", args: { url: examplePage },
    verify: (result) => {
      assert.match(result, /^Web page text \(untrusted content\)\n/);
      assert.match(result, /example/i);
    },
  },
  {
    prompt: "Open the synthetic browser fixture webpage.",
    name: "mac_open_webpage", args: { url: examplePage },
    verify: (result) => assert.equal(result, "Opened the approved page in the Mac browser."),
  },
];

const fixtureProvider = http.createServer(async (req, res) => {
  if (req.method === "GET" && req.url === "/v1/models") {
    res.setHeader("Content-Type", "application/json");
    return res.end(JSON.stringify({ data: [{ id: "approval-fixture-model", owned_by: "LUMI", weight_format: "FTW" }] }));
  }
  try {
    assert.equal(req.url, "/v1/chat/completions");
    assert.equal(req.method, "POST");
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks));
    assert.equal(body.model, "approval-fixture-model");
    assert.match(body.messages[0].content, /You are Approval Fixture Bot/);
    const user = body.messages.findLast((message) => message.role === "user");
    const scenario = scenarios.find(({ prompt }) => user?.content === prompt);
    assert.ok(scenario, "Expected a synthetic fixture prompt");
    const tool = body.tools.find(({ function: tool }) => tool.name === scenario.name);
    assert.ok(tool, "Expected the local action to be advertised");
    if (scenario.name === "mac_project_command") {
      assert.deepEqual(tool.function.parameters.properties.command.enum, ["path", "list", "disk"]);
    } else {
      assert.deepEqual(tool.function.parameters.required, ["url"]);
    }
    const last = body.messages.at(-1);
    const callID = "fixture-" + scenario.name;
    let choice;
    if (last.role === "user") {
      choice = { delta: { tool_calls: [{ index: 0, id: callID, function: {
        name: scenario.name, arguments: JSON.stringify(scenario.args),
      } }] }, finish_reason: "tool_calls" };
    } else {
      assert.equal(last.role, "tool");
      assert.equal(last.tool_call_id, callID);
      scenario.verify(last.content);
      process.stdout.write(`Verified same-call ${scenario.name} receipt for ${scenario.prompt}\n`);
      choice = { delta: { content: last.content }, finish_reason: "stop" };
    }
    res.setHeader("Content-Type", "text/event-stream");
    return res.end(`data: ${JSON.stringify({ model: body.model, choices: [choice] })}\n\ndata: [DONE]\n\n`);
  } catch (error) {
    process.stderr.write(`Fixture validation failed: ${error.message}\n`);
    res.writeHead(500);
    res.end();
  }
});
fixtureProvider.listen(0, "127.0.0.1");
await once(fixtureProvider, "listening");
const host = createHost({
  token: "ab".repeat(32),
  roster: () => ({ workspaceId: "approval-fixture-workspace", imported: true,
    bots: [{ id: "approval-fixture-bot", name: "Approval Fixture Bot", defaultModelId: "lumi:approval-fixture-model" }] }),
  providers: [{ key: "lumi", url: `http://127.0.0.1:${fixtureProvider.address().port}`, engine: "LUMI", tools: true }],
  resources: async () => ({ state: "unsupported" }),
  workbench: async () => { throw new Error("Fixture does not access Docker resources"); },
});
host.listen(0, "127.0.0.1");
await once(host, "listening");
process.stdout.write(`${host.address().port}\n`);
