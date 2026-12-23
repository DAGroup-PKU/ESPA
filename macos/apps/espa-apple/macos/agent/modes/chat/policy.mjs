// SPDX-License-Identifier: MIT
const webReads = new Set(["web_search", "web_fetch", "find_in_page"]);

export const chat = {
  accepts: turn => turn.coding == null && turn.projectApprovalVersion === undefined,
  offers: (name, online) => online === true && webReads.has(name),
  permissions: () => [],
};
