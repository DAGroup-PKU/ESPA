// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";

export function sessionKey({ workspaceId, conversationId }, { local, durableRun, device }) {
  if (local && !durableRun) return conversationId;
  return "\0" + JSON.stringify([workspaceId, durableRun ? "mac-run" : device ?? "service", conversationId]);
}

export function sessionStore(file) {
  let entries = new Map();
  try {
    const saved = JSON.parse(readFileSync(file, "utf8"));
    if (!saved || typeof saved !== "object" || Array.isArray(saved)) throw new Error("invalid_session_store");
    entries = new Map(Object.entries(saved));
  } catch (err) {
    if (err.code !== "ENOENT") throw err;
  }
  const privateTopics = new Map();
  const pendingApprovals = new Map();

  // Replace the entire index atomically so an interrupted write cannot lose unrelated sessions.
  function commit(next) {
    const tmp = file + "." + randomUUID() + ".tmp";
    try {
      writeFileSync(tmp, JSON.stringify(Object.fromEntries(next)), { mode: 0o600, flag: "wx", flush: true });
      renameSync(tmp, file);
      entries = next;
    } catch (err) {
      if (err.code !== "EEXIST") try { unlinkSync(tmp); } catch {}
      throw err;
    }
  }

  return {
    get(id) {
      if (!entries.has(id)) return;
      return { ...entries.get(id), pending: pendingApprovals.get(id) ?? null,
        ...(privateTopics.has(id) && { lastUser: privateTopics.get(id) }) };
    },
    set(id, value, { privateTopic } = {}) {
      const entry = { ...entries.get(id), ...value };
      if (privateTopic) delete entry.lastUser;
      // Restarting invalidates approvals. A previous preview can never authorize a new action.
      delete entry.pending;
      commit(new Map(entries).set(id, entry));
      if (privateTopic) privateTopics.set(id, value.lastUser);
      else if (Object.hasOwn(value, "lastUser")) privateTopics.delete(id);
      if (Object.hasOwn(value, "pending")) {
        if (value.pending) pendingApprovals.set(id, value.pending);
        else pendingApprovals.delete(id);
      }
    },
    forget(id) {
      const next = new Map(entries);
      if (next.delete(id)) commit(next);
      privateTopics.delete(id);
      pendingApprovals.delete(id);
    },
  };
}
