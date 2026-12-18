# Sources and licensing

ESPA's own code uses the [PolyForm Noncommercial License 1.0.0](LICENSE) unless a file or component specifies different terms. The [repository notice](../../NOTICE) preserves earlier grants and credits.

## mobileLLM

The client derives from [mobileLLM](https://github.com/nanguoyu/mobileLLM/tree/de7b465aada75cd5c0b4975b02bf56b36d067861) (copyright 2026 Dong Wang). The [client MIT license](client/LICENSE) covers that upstream code. Files marked MIT retain those terms.

ESPA adds the native shell, workspace connections, origin and session isolation, model loading, provider configuration, offline storage boundaries, build tooling and tests. Additions marked `PolyForm-Noncommercial-1.0.0` use the [ESPA license](LICENSE).

## Phone control

- [PhoneAgent](https://github.com/rounak/PhoneAgent) at `4f0e201` provided code for the simulator bridge, control tests and accessibility tree compression. See the [MIT license](client/ThirdParty/PhoneAgent/LICENSE).
- [iCTRL](https://github.com/OpenMinis/iCTRL) at `v1.98.16` provided OCR code for [PhoneScreenText.swift](client/ESPAControl/PhoneScreenText.swift). See its [Apache-2.0 license](client/ThirdParty/iCTRL/LICENSE) and [notices](client/ThirdParty/iCTRL/NOTICE.md).

## OpenCode and Croner

The server uses [OpenCode](server/espa/LICENSE-OpenCode.txt). The native host bundles [Croner](server/native-host/vendor/croner-LICENSE). Both retain their MIT licenses.

## xterm.js

The Mac terminal bundles the JavaScript, stylesheet, and MIT license from
`@xterm/xterm` 6.0.0. [Upstream](https://github.com/xtermjs/xterm.js)
and [bundled license](server/source/apps/web/src/terminal-assets/LICENSE).

## Rakazo

The historical combined distribution included [Rakazo](https://github.com/elie222/rakazo) v0.9.0 (`97e8677d7968ad5c6a033c0c493c07c2a975546a`) and v0.10.0 (`174792604318c4ece47dc5a8f79723fe56c25115`). This snapshot omits the full server imports. The [web filter](../espa/web/sensitive.js) adapted from the Rakazo workbench retains its [Apache-2.0 license](../espa/web/LICENSE-sensitive-text).

## llama.cpp and Swift dependencies

The preview used the official [llama.cpp framework builder](https://github.com/ggml-org/llama.cpp/tree/956973c76466b6c791d7bdbe6eed3aa3235b2dc1) inherited from mobileLLM. See the individual `Package.swift` manifests for Swift dependencies. The current snapshot omits some local engine packages. Each dependency and downloaded model retains its own license.

## Complete Mac host resources

Complete host releases may include official Python, Node.js and Ollama runtimes, plus container images for the ESPA service, its browser environment, PostgreSQL and BusyBox. Their upstream licenses and notices remain applicable; bundling them does not change their ownership or license. The generated HostRuntime manifest records each distributed file's checksum and the immutable container image IDs. Resources and compiled applications are release attachments, not committed binaries or a snapshot of a user's running containers.

- Python: [Python Software Foundation license and bundled notices](https://docs.python.org/3/license.html).
- Node.js: [Node.js license and dependency notices](https://github.com/nodejs/node/blob/main/LICENSE).
- Ollama: [MIT license](https://github.com/ollama/ollama/blob/main/LICENSE), with the notices for its bundled dependencies retained.
- PostgreSQL: [PostgreSQL license](https://www.postgresql.org/about/licence/).
- BusyBox: [BusyBox licensing](https://busybox.net/license.html); the official image and its component licenses remain unchanged.
- The browser environment is derived from the official Rakazo computer image and retains its installed components' notices.

Model weights are downloaded separately and retain the model publisher's own terms. Use your own accounts and signing identities.
