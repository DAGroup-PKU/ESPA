// SPDX-License-Identifier: MIT
import { chat } from "./chat/policy.mjs";
import { work } from "./work/policy.mjs";
import { epsa } from "./epsa/policy.mjs";

const modes = new Map(Object.entries({ chat, work, epsa }));
export const isAssistant = mode => mode === undefined || mode === "epsa";
export const modePolicy = (mode = "epsa") => modes.get(mode);

export function validWorkspaceMode(turn, local) {
  // Paired clients and pre-mode Mac builds still use the original contract.
  if (turn.workspaceMode === undefined) return true;
  if (!modePolicy(turn.workspaceMode)?.accepts(turn, local)) return false;
  if (isAssistant(turn.workspaceMode)) return true;
  if (turn.botId != null || Object.keys(turn).some(k => /^chat(Mail|Task|Operations)/.test(k))) return false;
  return turn.localActions === undefined || (Array.isArray(turn.localActions) &&
    turn.localActions.every(name => ["chat-app", "text-tools", "source-answer"].includes(name)));
}
