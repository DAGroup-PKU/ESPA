// SPDX-License-Identifier: MIT
import { projectPermissions } from "../../project-approval.mjs";

export const work = {
  accepts: (turn, local) => local && turn.projectApprovalVersion === 1 &&
    ["build", "plan"].includes(turn.coding?.mode) && !turn.publicWebSearchEnabled,
  offers: () => false,
  permissions: project => project?.enabled ? projectPermissions(project) : [],
};
