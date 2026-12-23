// SPDX-License-Identifier: MIT
// These are configurable preferences, independent of the live tool inventory.
export const serviceProviders = [{
  provider: "netease",
  operations: ["mail_send"],
  normalize: value => /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}@(?:163\.com|126\.com|yeah\.net)$/i.test(value) ? value.toLowerCase() : null,
}, {
  provider: "qq",
  operations: ["mail_send"],
  normalize: value => /^[a-z0-9][a-z0-9._-]{0,63}@(?:qq\.com|vip\.qq\.com|foxmail\.com)$/i.test(value) ? value.toLowerCase() : null,
}, {
  provider: "gmail",
  operations: ["mail_send"],
  normalize: value => /^[a-z0-9][a-z0-9._-]{0,63}@(?:gmail\.com|googlemail\.com)$/i.test(value) ? value.toLowerCase() : null,
}];
