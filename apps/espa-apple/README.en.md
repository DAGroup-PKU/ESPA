<p align="center"><img src="assets/dapa-brand/dapa-wordmark.svg" alt="DAPA" width="260"></p>

# ESPA personal assistant and automation workbench

Tell ESPA what you want to do. The personal assistant (PA) selects the tools, carries out the task, and reports the result. The Mac hosts the models and app connections. Pair an iPhone to follow a task or continue it on the same workbench.

The **0.3.0 preview** includes a complete workbench installer for Apple silicon Macs and a separate iPhone simulator build. The Mac package includes the workbench image, model runtime, and app connectors. A paired phone can access conversations, task progress, and results.

[Download the 0.3.0 preview](https://github.com/DALYBIGAS/DAPA/releases/tag/v0.3.0-preview.20261117) · [Report an issue](https://github.com/DALYBIGAS/DAPA/issues) · [Contributors](https://github.com/DALYBIGAS/DAPA/graphs/contributors)

[Original guide](README.md)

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

## Interface preview

<p align="center"><img src="docs/screenshots/iphone-cloud-models.png" width="290" alt="Cloud model selection in ESPA on the iPhone simulator"></p>

*The iPhone simulator shows model selection by provider. Keys are stored on the user's device. The screenshot uses test data.*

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

Use `DAPA-0.3.0-iPhone-Simulator-arm64.zip` with the Xcode simulator. The project tested installation on a physical iPhone with development signing. Public distribution requires Apple distribution signing and TestFlight or the App Store. [Release verification record](RELEASE-AUDIT.json)

### Upgrade an existing installation

Upgrades preserve data volumes, workspace identity, and configuration. The vector-memory migration adds to the existing database and preserves chats and accounts. The native assistant and service workbench have separate data stores. Offline data stays on the device during an upgrade.

## Set up models and memory

Choose a provider in the workbench model settings, then select a model available to your account. Providers include OpenAI, Claude, Gemini, DeepSeek, Qwen, GLM, OpenRouter, and SiliconFlow. Access, regions, quotas, and model capabilities depend on the provider's response for your account. Configure a self-hosted compatible endpoint in advanced settings.

Download a local model from the library or select existing GGUF weights. The native assistant can also load a complete MLX model directory. Serving that directory over HTTP requires a separate runtime. The interface reports download progress and errors and enables a model once its weights are ready.

The local embedding provider checks the actual embedding model. Project tests covered local embedding, encrypted PostgreSQL storage, recall across turns, isolation by user and session, and clearing history. Exact vector search runs within database partitions and targets personal-scale memory. [Vector memory details](docs/VECTOR_MEMORY.md)

## Demo tasks

Connect the relevant app and grant its permissions before sending or writing anything. The [weekend shopping walkthrough](docs/ONE_STOP_DEMO.md) shows how to record a request on iPhone and verify the result on Mac.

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
- Model and app credentials use secure storage. Releases and source exclude keys, private configuration, chat data, and model weights.
- Mac host actions require an identity paired with the private deployment. App connections are scoped to the workspace.
- The native offline assistant keeps messages, files, memories, and credentials separate from the service workbench.

## Development and verification

Run these commands from the ESPAxLUMI repository root. The current Mac source builds `dist/ESPA.app` and the pairing tools. The 0.3.0 links above lead to the original ESPA preview. The client and server retain their respective licenses. Native builds require full Xcode and its tools. Server-image builds require Docker and Python 3. The server builder verifies the pinned official base image, freezes the source used for the build, and records its hash and the image ID. Deploying the resulting image is a separate step.

```bash
cd apps/espa-apple
bash scripts/build-mac.sh
# To build the server image locally:
bash scripts/build-dapa-server.sh
```

The first build needs network access to fetch missing dependencies. If the base image is already present, use `--offline` for the server build. Use `--check` to check prerequisites.

The preview's verification covered model settings, MCP image transport, permissions and workspace isolation with signed sessions, recall using a real embedding model and encrypted database, and Mac and iPhone compilation. Physical-device acceptance and delivery to real contacts require separate evidence. Consult the release records for the build and demo results.

When reporting a problem, include the version, operating system, device, selected model, and reproduction steps. Omit API keys, private chats, and signing credentials.

## Contributors

<a href="https://github.com/DALYBIGAS"><img src="https://avatars.githubusercontent.com/u/102722772?v=4" width="64" alt="DALYBIGAS"></a>

[@DALYBIGAS](https://github.com/DALYBIGAS) integrates and develops ESPA. Other contributions are recorded in [GitHub Contributors](https://github.com/DALYBIGAS/DAPA/graphs/contributors).

## License

ESPA's own changes in this component use the [MIT License](LICENSE). The client derives from mobileLLM and the server from Rakazo. Their copyright, MIT and Apache-2.0 licenses, and dependency notices remain in place. Models and external services have their own terms. [Third-party notices](THIRD_PARTY.md)

The original preview was hosted in a private repository. Access to those upstream source and release links requires an authorized GitHub account. If a link returns 404, check the account's access.
