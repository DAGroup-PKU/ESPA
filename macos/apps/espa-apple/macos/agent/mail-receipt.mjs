// SPDX-License-Identifier: MIT
export function mailSendOutcome(result) {
  const status = result?.status;
  if (status === "submitted") return "accepted";
  if (["blocked", "failed", "refused", "authorization_required", "not_found"].includes(status)) return "failed";
  if (["cancelled", "stopped"].includes(status)) return "cancelled";
  return "uncertain";
}

export function taskMailSendOutcome(text) {
  if (typeof text !== "string") return "uncertain";
  const prefix = "Application tool failed: ";
  const bridgeError = text.startsWith(prefix);
  let result;
  try { result = JSON.parse(bridgeError ? text.slice(prefix.length) : text); } catch { return "uncertain"; }
  // An MCP error can carry an explicit refusal. Other error text cannot confirm a submission.
  if (bridgeError && !["refused", "authorization_required"].includes(result?.status)) return "uncertain";
  return mailSendOutcome(result);
}
