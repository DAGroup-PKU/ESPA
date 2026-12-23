// SPDX-License-Identifier: MIT
import { projectPermissions } from "../../project-approval.mjs";

export const epsa = {
  accepts: () => true,
  offers: () => true,
  permissions: project => project?.enabled ? projectPermissions(project) : [],
};

export function requestedAction(text) {
  return /^(浏览器操作|微信发送|腾讯会议|预约会议并转微信)[：:]\s*\S/u.exec(text.trim())?.[1];
}
