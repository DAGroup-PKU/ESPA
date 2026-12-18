# ESPA personal assistant and automation workbench

Tell ESPA what you want to do. The personal assistant (PA) selects the tools, carries out the task, and reports the result. The Mac hosts the models and app connections. Pair an iPhone to follow a task or continue it on the same workbench.

The **0.3.0 preview** includes a complete workbench installer for Apple silicon Macs and a separate iPhone simulator build. The Mac package includes the workbench image, model runtime, and app connectors. A paired phone can access conversations, task progress, and results.

[Download the 0.3.0 preview](https://github.com/DALYBIGAS/DAPA/releases/tag/v0.3.0-preview.20261117) · [Report an issue](https://github.com/DALYBIGAS/DAPA/issues) · [Contributors](https://github.com/DALYBIGAS/DAPA/graphs/contributors)

> This guide describes the historical 0.3.0 preview. For current packages and source availability, see the [ESPA quick start](../../README.md#quick-start).

## What the preview can do

| Task | How it works |
| --- | --- |
| Follow a task | The activity view shows a summary, status, and individual steps in plain language. |
| Choose a cloud model | Choose a provider, enter your own key, and select a model. Custom endpoints are in advanced settings. |
| Run a local model | Browse the catalog, track downloads, or select existing weights. The workbench imports GGUF models. The on-device assistant loads GGUF or MLX models. |
| Manage context | Embeddings retrieve relevant memories alongside recent messages and summaries. A bounded fallback provides context when the embedding service is unavailable. |
| Use Mac apps | Grant Mail, Calendar, or Reminders access in ESPA. Before an action, review the recipient, content, time, and target app. Check the tool receipt afterward. |
| Connect a robot | Configure the robot's API. The assistant can dispatch the actions that API supports. |
| Continue on iPhone | Paired devices share the server-side assistant, conversations, and tasks. Offline conversations and credentials stay on the device. |

This preview is intended for private, personal deployments. ESPA asks you to resolve account, recipient, time, and permission choices. It marks actions as completed only after a tool reports success. Drafts and failed requests retain their own status.

## Install and run

### Mac

1. Download `DAPA-0.3.0-macOS-arm64.dmg` from the preview release, open the disk image, and drag ESPA to **Applications**.
2. Start a version of [Docker Desktop](https://docs.docker.com/desktop/setup/install/mac-install/) that supports your macOS version and complete its first-run setup.
3. Open ESPA. Under **Sync Workbench**, select **Start Local Workbench**. In **Models**, choose or download a local model, or add a cloud provider account.
4. To use a Mac app, grant its permissions under **Mac App Permissions**, then connect it under **Apps** in the workbench.

The preview requires Apple silicon and macOS 14 or later. It is ad hoc signed and has not been notarized by Apple. Verify the download against the release's `SHA256SUMS` and follow the system security prompts. Models download on demand. Cloud providers use your own API key.

A new workbench has its own local data directory. If ESPA is already running, the client first checks whether the workbench is available. You can update a connector separately in the permissions panel.

### iPhone

On the Mac, open **Connect iPhone**, follow the prompts to enable private HTTPS on Tailscale, and generate a pairing code. Join the same tailnet on the iPhone, open the invitation, and enter the code. While the Mac is running, both devices share the workbench, assistant, conversations, and task history. Revoke paired devices on the Mac.

Use `DAPA-0.3.0-iPhone-Simulator-arm64.zip` with the Xcode simulator. The project tested installation on a physical iPhone with development signing. Public distribution requires Apple distribution signing and TestFlight or the App Store.

### Upgrade an existing installation

Upgrades preserve data volumes, workspace identity, and configuration. The vector-memory migration adds to the existing database and preserves chats and accounts. The native assistant and service workbench have separate data stores. Offline data stays on the device during an upgrade.

## Set up models and memory

Choose a provider in the workbench model settings, then select a model available to your account. Providers include OpenAI, Claude, Gemini, DeepSeek, Qwen, GLM, OpenRouter, and SiliconFlow. Access, regions, quotas, and model capabilities depend on the provider's response for your account. Configure a self-hosted compatible endpoint in advanced settings.

Download a local model from the library or select existing GGUF weights. The native assistant can also load a complete MLX model directory. Serving that directory over HTTP requires a separate runtime. The interface reports download progress and errors and enables a model once its weights are ready.

The local embedding provider checks the actual embedding model. Project tests covered local embedding, encrypted PostgreSQL storage, recall across turns, isolation by user and session, and clearing history. Exact vector search runs within database partitions and targets personal-scale memory.

## Demo tasks

Connect the relevant app and grant its permissions before sending or writing anything.

| Ask the assistant | Connection | Verify the result |
| --- | --- | --- |
| “Remind me to check the report tomorrow at 3 p.m.” | Mac Reminders | Check the tool receipt and the item in Reminders. |
| “Schedule a discussion for Friday from 10 to 11.” | Mac Calendar | Confirm the date, time zone, and calendar, then check the new event. |
| “Send this email to the specified recipient.” | Configured email account or Mac Mail | Review the recipient and body, then check the send status in the tool response. |
| “Ask the robot to turn off the light.” | Your robot's API | Check its response and the actual light. |
| “Continue the previous task.” | iPhone and Mac paired to the same workbench | Check that both show the same server conversation and task progress. |

WeChat, Zoom, and Tencent Meeting can use authorized desktop controls. Compatibility depends on the app version, login state, and interface. The demo records identify which workflows completed end to end. macOS requires you to grant Automation, Accessibility, and Screen Recording permissions yourself.

## Data and permissions

- Local embedding sends text to the local model you selected. Requests reach a cloud service only when you explicitly configure it.
- Configure your own credentials locally. Keep keys, signing files, and personal data out of the repository.
- Mac host actions require an identity paired with the private deployment. App connections are scoped to the workspace.
- The native offline assistant keeps messages, files, memories, and credentials separate from the service workbench.

## Development and verification

This source snapshot omits the preview build scripts and several local Swift packages. See [iPhone source availability](../../README.md#start-iphone) before trying to build the client.

The preview's verification covered model settings, MCP image transport, permissions and workspace isolation with signed sessions, recall using a real embedding model and encrypted database, and Mac and iPhone compilation. Physical-device acceptance and delivery to real contacts require separate evidence. Consult the release records for the build and demo results.

When reporting a problem, include the version, operating system, device, selected model, and reproduction steps. Omit API keys, private chats, and signing credentials.

## Contributors

<a href="https://github.com/DALYBIGAS"><img src="https://avatars.githubusercontent.com/u/102722772?v=4" width="64" alt="DALYBIGAS"></a>

[@DALYBIGAS](https://github.com/DALYBIGAS) integrates and develops ESPA. Other contributions are recorded in [GitHub Contributors](https://github.com/DALYBIGAS/DAPA/graphs/contributors).

## License

This snapshot uses the [PolyForm Noncommercial License 1.0.0](LICENSE) for ESPA's own code unless a file or component specifies other terms. The [third-party notices](THIRD_PARTY.md) cover the MIT-licensed mobileLLM code and other dependencies. Earlier licenses remain in effect for copies received under them.

The original preview was hosted in a private repository. Access to those upstream source and release links requires an authorized GitHub account. If a link returns 404, check the account's access.
