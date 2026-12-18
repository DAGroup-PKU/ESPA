// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { AsyncLocalStorage } from "node:async_hooks";

// Helpers can also run as scheduled jobs. Only traffic caused by this chat is attributed to it.
const active = new AsyncLocalStorage();
export const withToolTraffic = (report, operation) => active.run(report, operation);
export const currentToolTraffic = () => active.getStore();
export function recordToolTraffic(upload, download) {
  if (upload > 0 || download > 0) active.getStore()?.(upload, download);
}
