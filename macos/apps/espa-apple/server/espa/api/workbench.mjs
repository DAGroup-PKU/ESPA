// SPDX-License-Identifier: MIT
import { createWorkbenchAgent } from "../../../macos/agent/workbench.mjs";
import { createWorkbenchModelDriver } from "../../../macos/lumi/workbench.mjs";

export { workbenchEffect, workbenchOutcome } from "../../../macos/agent/workbench.mjs";

// The host supplies the model interface. The Agent never receives the manager credential.
export function createMacWorkbench({ managerToken, managerOrigin, modelDriver, ...options }) {
  return createWorkbenchAgent({ ...options, modelDriver: modelDriver ?? createWorkbenchModelDriver(managerToken, managerOrigin) });
}
