// SPDX-License-Identifier: MIT
import { pathToFileURL } from "node:url";
import { serve } from "../../macos/tools/web-tools.mjs";

export * from "../../macos/tools/web-tools.mjs";
if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) serve();
