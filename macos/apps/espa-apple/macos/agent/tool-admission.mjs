// SPDX-License-Identifier: MIT

// Bot profiles can contain either the host tool ID or its fully qualified MCP name.
export function disabledBotTools(bot) {
  return (bot.disabledBuiltinTools ?? []).map(id => id.replace(/^espa-(?:web|browser)_/, ""));
}

// Once a pending call loses its grant, a later re-enable must not revive its card.
export function liveToolGrant(admission, operation, signal, session) {
  let revoked = false;
  return () => {
    if (revoked) return false;
    try {
      if (!signal?.aborted && admission.allows(operation) && (!session || session.current())) return true;
    } catch {}
    revoked = true;
    return false;
  };
}

export function createToolAdmission(owner, { offered, allowed, signal }) {
  // A later grant cannot expand the offer attached to this model request.
  const initial = new Set(offered);
  const { workspaceId, runId, conversationId, botId, deviceId } = owner;
  return {
    allows(name) {
      return !signal?.aborted && initial.has(name) && allowed(name) === true;
    },
    receipt({ callId, operation, effect, args }) {
      return { workspaceId, runId, conversationId, botId, deviceId, callId, operation, effect, args };
    },
  };
}
