// SPDX-License-Identifier: MIT
import { pathToFileURL } from "node:url";
import { serve } from "./browser-tools.mjs";
import { chatWebTools } from "./web-tools.mjs";

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  serve({ name: "espa-web", schemas: chatWebTools });
}
