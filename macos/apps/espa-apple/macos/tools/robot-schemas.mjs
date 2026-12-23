// SPDX-License-Identifier: MIT
const robot = { type: "string", description: "Exact configured robot name. Required when several robots are available." };
const task_id = { type: "string", pattern: "^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$" };
function schema(name, description, properties, required) {
  return { name, description, inputSchema: { type: "object", properties: { robot, ...properties },
    required, additionalProperties: false } };
}

export const robotToolSchemas = [
  schema("robot_submit_task", "Submit one explicit user request to a configured robot. Never retry an uncertain submission.", {
    capability: { type: "string", description: "Exact allowed capability ID from the robot list." },
    instruction: { type: "string", minLength: 1, maxLength: 8000 },
    parameters: { type: "object", description: "Optional task data, without credentials." },
  }, ["capability", "instruction"]),
  schema("robot_get_task", "Check a known task ID. Only succeeded means the robot finished successfully.", { task_id }, ["task_id"]),
  schema("robot_cancel_task", "Request cancellation of a known robot task. This cannot guarantee a physical stop.", { task_id }, ["task_id"]),
];
export const robotTools = robotToolSchemas.map(tool => tool.name);
