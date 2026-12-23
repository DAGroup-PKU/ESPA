// SPDX-License-Identifier: MIT
import { lockWorker, probe } from "./guards.mjs";

const attempts = lockWorker();
probe(attempts);
const { run } = await import("./run.mjs");
const output = await run(process.argv.slice(2));
if (attempts.length) throw new Error("Offline boundary violation: " + attempts.join(", "));
process.stdout.write(output);
