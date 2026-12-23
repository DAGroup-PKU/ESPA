// SPDX-License-Identifier: MIT
export const basicTools = {
  datetime: {
    description: "Read the current date and time on this Mac.",
    parameters: { type: "object", properties: {}, additionalProperties: false },
  },
  calculator: {
    description: "Calculate one basic arithmetic operation.",
    parameters: {
      type: "object",
      properties: {
        operation: { type: "string", enum: ["add", "subtract", "multiply", "divide"] },
        a: { type: "number" },
        b: { type: "number" },
      },
      required: ["operation", "a", "b"],
      additionalProperties: false,
    },
  },
};

export function basicResult(name, args) {
  if (name === "datetime") return new Date().toString();
  const { operation, a, b } = args;
  if (!Number.isFinite(a) || !Number.isFinite(b)) return "Invalid operands";
  const operations = { add: () => a + b, subtract: () => a - b, multiply: () => a * b, divide: () => a / b };
  const value = Object.hasOwn(operations, operation) ? operations[operation]() : NaN;
  return Number.isFinite(value) ? String(value) : "Undefined result";
}
