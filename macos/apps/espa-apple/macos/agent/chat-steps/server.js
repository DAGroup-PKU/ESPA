// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";

export default {
  id: "espa.chat.steps",
  async setup(context) {
    await context.tool.transform(registry => {
      const { projectTools, tools, url, token } = context.options;
      // Auxiliary tools can share the edit permission even with a deny-by-default session.
      for (const { id } of registry.list()) if (!projectTools.includes(id) && !tools.includes(id)) registry.remove(id);
      for (const tool of projectTools) registry.update(tool, registration => {
        const execute = registration.execute;
        registration.execute = async (args, execution) => {
          const { sessionID, messageID, id } = execution;
          const deadline = AbortSignal.timeout(310_000);
          const signal = execution.signal ? AbortSignal.any([deadline, execution.signal]) : deadline;
          const response = await fetch(url, { method: "POST", redirect: "error", signal,
            headers: { "X-ESPA-Internal": token, "Content-Type": "application/json" },
            body: JSON.stringify({ projectTool: true, tool, args, callId: randomUUID(), sessionId: sessionID,
              step: { sessionID, messageID, id } }) });
          if (!response.ok || (await response.json()).allowed !== true) throw new Error("Project operation not approved");
          signal.throwIfAborted();
          return execute(args, execution);
        };
      });
      // Attach MCP IDs after schema validation. They never become model arguments or tool output.
      for (const name of tools) registry.update(name, registration => {
        const execute = registration.execute;
        registration.execute = (input, execution) => {
          const { sessionID, messageID, id } = execution;
          if (!sessionID || !messageID || !id) throw new Error("Missing ESPA tool identity");
          return execute({ ...input, _espaStep: { sessionID, messageID, id } }, execution);
        };
      });
    });
  },
};
