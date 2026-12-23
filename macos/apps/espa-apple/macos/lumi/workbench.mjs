// SPDX-License-Identifier: MIT
import { createManagedTaskDriver } from "../../server/shared/model-protocol.mjs";
import { isNativeWeightFormat } from "./catalog.mjs";
import { MANAGER_ORIGIN } from "./transport.mjs";

export function createWorkbenchModelDriver(managerToken, origin = MANAGER_ORIGIN) {
  const driver = createManagedTaskDriver(managerToken, origin);
  return {
    ...driver,
    async models() {
      return (await driver.models()).filter(model => isNativeWeightFormat(model.weightFormat));
    },
  };
}
