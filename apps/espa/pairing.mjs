// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { homedir } from "node:os";
import { join } from "node:path";
import { existsSync } from "node:fs";
import { cli } from "./mobile-gateway/gateway.mjs";

const directory = join(process.env.LUMI_ESPA_DATA || join(process.env.XDG_DATA_HOME || (process.platform === "win32" ? process.env.LOCALAPPDATA : null) || join(homedir(), ".local/share"), "lumi/espa"), "nearby");
const args = process.argv.slice(2);
if (!["status", "pair", "devices", "revoke", "allow-bot-editor", "deny-bot-editor"].includes(args[0]))
  throw new Error("Choose status, pair, devices, revoke, allow-bot-editor or deny-bot-editor");
if (!existsSync(directory)) throw new Error("Start ESPA with LUMI_ESPA_NEARBY_ADDRESS before managing paired devices");
await cli(args, { directory, profile:"nearby" });
