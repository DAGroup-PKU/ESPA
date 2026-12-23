// SPDX-License-Identifier: MIT
const count = n => Number.isSafeInteger(n) && n >= 0 && n <= 1_048_576;

// Send cumulative, measured totals. An absent counter must not turn into a reported zero.
export function createRunUsage() {
  let previous = { steps: 0 };
  return tokens => {
    if (!count(tokens?.output)) return;
    const counters = { input: tokens.input, output: tokens.output, reasoning: tokens.reasoning,
      cacheRead: tokens.cache?.read, cacheWrite: tokens.cache?.write };
    const usage = { steps: previous.steps + 1 };
    for (const [key, n] of Object.entries(counters)) {
      if (count(n) && (!previous.steps || key in previous)) usage[key] = (previous[key] ?? 0) + n;
    }
    previous = usage;
    return { type: "usage", usage };
  };
}
