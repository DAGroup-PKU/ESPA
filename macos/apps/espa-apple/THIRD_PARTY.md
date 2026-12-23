# Sources and licensing

## LUMI macOS components

The embedded component manifest lists dependencies and their license files.
For [cobble 0.1.4](https://pypi.org/project/cobble/0.1.4/), Michael Williamson
declares the [2-Clause BSD license](https://opensource.org/license/bsd-2-clause).
The original declaration is in the package METADATA. The
[upstream repository](https://github.com/mwilliamson/python-cobble) does
not ship a separate license file for this release.

## mobileLLM

- Source: https://github.com/nanguoyu/mobileLLM
- Snapshot: `de7b465aada75cd5c0b4975b02bf56b36d067861`
- Location: `client/`
- License: MIT, Copyright (c) 2026 Dong Wang. Original license retained at `client/LICENSE`.
- ESPA changes: native mode shell; explicitly connected service workspace; origin validation and per-origin session isolation; local model loading and optional user-configured providers; offline data boundaries; application identity and storage isolation; deployment/build tooling and tests.
- Existing upstream Swift packages, source attribution and [prototype app icon](docs/archive/mobilellm/icon.png) retained. ESPA uses its own outlined wordmark and replacement robot artwork. The [upstream README](docs/archive/mobilellm/UPSTREAM_README.md), [original working instructions](docs/archive/mobilellm/UPSTREAM_AGENTS.md) and [demo captures](docs/archive/mobilellm/demo/README.md) are archived separately.

## xterm.js

The Mac terminal bundles the JavaScript, stylesheet, and MIT license from
`@xterm/xterm` 6.0.0. [Upstream](https://github.com/xtermjs/xterm.js)
and [bundled license](client/Resources/terminal-assets/LICENSE).

## Rakazo

- Source: https://github.com/elie222/rakazo
- Release: `v0.9.0`, commit `97e8677d7968ad5c6a033c0c493c07c2a975546a`
- License: Apache-2.0. The original v0.9.0 license remains at `server/vendor/LICENSE`.
- The `archive/web-workbench/` wrapper configures separately generated files in ignored `server/runtime/`.
- Archived Web workbench source is exported read-only from v0.10.0, upstream revision `174792604318c4ece47dc5a8f79723fe56c25115`, and kept in `archive/web-workbench/source/`. Its Apache-2.0 license and notices remain intact.
- `archive/web-workbench/source-baseline.json` records the original source import. The legacy Docker release builder verifies the fixed official v0.10.0 base image, freezes the Docker-filtered source tree and records its content hash before building the derivative image. Release build metadata records the exact base and resulting image IDs.
- Models and credentials are not distributed with the source.

## llama.cpp and Swift dependencies

- Source: https://github.com/ggml-org/llama.cpp
- Build commit: `956973c76466b6c791d7bdbe6eed3aa3235b2dc1` (inherited from mobileLLM).
- ESPA reuses the official framework builder at that commit, selecting only macOS or iOS+macOS sections. Code and framework are downloaded/built on the developer's Mac or CI runner.
- Swift package URLs and versions are in the individual `Package.swift` manifests. Some upstream dependencies use version ranges; successful Apple builds should retain their `Package.resolved` for reproducibility.
- Each dependency and downloaded model retains its own license. No model weights or provider credentials are bundled.

ESPA-authored files use the MIT license in the root `LICENSE`. This does not replace any upstream license.

## Complete Mac host resources

Complete host releases may include official Python, Node.js and Ollama runtimes, plus container images for the ESPA service, its browser environment, PostgreSQL and BusyBox. Their upstream licenses and notices remain applicable; bundling them does not change their ownership or license. The generated HostRuntime manifest records each distributed file's checksum and the immutable container image IDs. Resources and compiled applications are release attachments, not committed binaries or a snapshot of a user's running containers.

- Python: [Python Software Foundation license and bundled notices](https://docs.python.org/3/license.html).
- Node.js: [Node.js license and dependency notices](https://github.com/nodejs/node/blob/main/LICENSE).
- Ollama: [MIT license](https://github.com/ollama/ollama/blob/main/LICENSE), with the notices for its bundled dependencies retained.
- PostgreSQL: [PostgreSQL license](https://www.postgresql.org/about/licence/).
- BusyBox: [BusyBox licensing](https://busybox.net/license.html); the official image and its component licenses remain unchanged.
- The browser environment is derived from the official Rakazo computer image and retains its installed components' notices.

Model weights are downloaded separately and retain the model publisher's own terms. No paid service entitlement, account credential, personal database or signing identity is included.
