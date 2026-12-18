# ESPA 0.4.1 on Linux and Windows

Run the ESPA native host on Linux or Windows and use its local browser workspace. The browser connects to the host for bot profiles, model selection, streaming chat, memory, notes, files, workspace tasks, routines and resource samples. Chat history is kept in the current browser profile. Bot settings and workspace files are saved on the host.

## Start

These instructions describe the full LUMI 0.4.1 source distribution. For this checkout, see the [ESPA quick start](../../README.md#quick-start). The legacy launchers below are available only in the full distribution. UI labels are translated here and may vary by release.

### Windows x86_64

From the LUMI source folder, run the following command in PowerShell. ESPA
starts Companion automatically or reuses the one already running. The launcher checks `LUMI_ESPA_NODE`
and then `PATH` for Node.js 24 or later. If needed, it downloads the official
Node.js 24 Windows runtime, verifies its SHA-256 checksum and saves the
executable under `dist/tools/node-x64` for subsequent launches.

```powershell
.\lumi-pa.cmd --espa
```

On the first managed startup, ESPA searches mounted local and removable disks in the
background, including nested directories. Open the chat model picker to see results
as they are found. Completed volumes are indexed locally for subsequent starts.

In the chat model picker, select **Convert** next to a supported Safetensors or GGUF
checkpoint, choose an empty output folder on a fast SSD and start the guarded
conversion. For GGUF, ESPA finds compatible tokenizer and supported vision assets locally. If the files are elsewhere, supply their enclosing folder. In the chat model picker, a vision-capable FTW defaults to image input. Changing its vision switch while loaded reloads the model. Text and vision conversions of the same source and precision share a row when they form a unique pair. Once verified, the FTW appears in the loadable list. The original
checkpoint remains under **Convertible source weights** with a **Convert again** button.
Open **Model management → Manage models and GPU memory** for additional loading settings in Companion.
Leave the context field blank for automatic sizing. On Windows with a discrete GPU,
DeepSeek V4.1 Flash, Qwen3.6 and Qwen3.8 Flash Next can use up to 262,144 tokens
automatically, subject to the checkpoint limit and available memory. Enter a token
count to override the automatic setting.
ESPA enables lossy acceleration by default on supported models. Qwen3.8 also
uses MTP when compatible draft weights and sufficient resources are available.
To use lossless inference, turn off lossy acceleration before loading. Return to
ESPA and click **Rescan inference ports**, then **Use for chat**. The transfer monitor
shows streaming progress and samples CPU, GPU, memory and disk use. The
previous workspace remains available at `/classic` for notes, routines and pairing.
Windows stores ESPA data under `%LOCALAPPDATA%\lumi\espa` by default. Set
`LUMI_ESPA_NODE` if Node is installed outside PATH. Nearby pairing also needs
OpenSSL, available with Git for Windows.

The Windows ESPA launcher installs Playwright for isolated page previews and webmail login.

The launcher uses an installed Edge or Chrome. Existing installations can set
`DAPA_NATIVE_PLAYWRIGHT_ENTRY` and `DAPA_NATIVE_CHROMIUM_EXECUTABLE` to their
absolute paths. The isolated browser accepts public HTTPS destinations with
publicly routable DNS answers. On proxy networks returning synthetic addresses
such as `198.18.x.x`, use a search result link or **Open original page in browser**.

#### Tencent Meeting

Install the official Windows x64 CLI with `npm install -g @tencentcloud/tmeet`.
For a custom installation, set `LUMI_TMEET_EXE` to the absolute path of the native executable before starting ESPA.
Select **Tencent Meeting** in a local chat with a tool-capable model, then **Authorize Tencent Meeting** to sign in with Tencent.
Ask the model to book a meeting with a subject, start and end time. Review the details and select **Confirm booking**.
ESPA queries Tencent with the returned meeting ID and displays the verified join link.
You can also ask for that link again by providing the meeting ID.
Ask for upcoming meetings or meeting history to discover IDs. History defaults to the last 30 days. Supply a date range for older meetings. The Windows host supports rescheduling or canceling one meeting and adding an invitee by Tencent open ID. Lookup by email depends on the Tencent account type. To send a join link by email, enable both **Tencent Meeting** and **Mail** and review the recipient and message.

#### Offline calendar

Ask a tool-capable model in local chat to add a timed event, look up its ID or show a day's agenda. **Local calendar** follows the workspace tools setting by default and can be switched on or off per conversation. Confirm the title and time with **Confirm event**. Events are kept in the ESPA workspace on this computer and survive a restart. The calendar works without a Tencent or Microsoft account.

An existing event can be rescheduled or deleted by its exact title or ID. Supply an ID if the title matches more than one event. Newly created events show a Windows desktop popup at their start time, or a specified number of minutes earlier. Keep ESPA running in your Windows session for reminders and scheduled mail.

#### Cloud calendars and email

Turn on **Cloud calendar** and specify Outlook or Google in the request. ESPA reads and writes the default Outlook calendar or the primary Google calendar directly. Changes are visible to other clients signed into that calendar, including new Outlook for Windows. Local ESPA events stay in the local calendar. Cloud edits and deletions currently support individual personal events.

For Outlook, install PowerShell 7 on PATH and the Microsoft Graph authentication module in that PowerShell installation:

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser -Repository PSGallery
```

Choose **Sign in to Outlook** for the Outlook cloud calendar and **Check authorization** to check its Microsoft Graph session.

To send email, configure the sender account under **Mail → Email accounts** and provide the recipient, subject and body in the chat. ESPA captures inline credentials locally, masks the password in chat and the transfer monitor, and keeps it out of model requests. The account stays in this conversation's host memory for two hours. Review the envelope before sending. PKU student mail uses the university webmail login for ordinary passwords or its [published TLS configuration](https://its.pku.edu.cn/faq_mail_ssl.jsp) when a client authorization code is supplied. NetEase and QQ/Foxmail use webmail, Outlook uses interactive sign-in, and Gmail also accepts an app password over TLS.

For Google Calendar, install the Windows `gws.exe` from the Google Workspace CLI and put it on PATH. Configure a desktop OAuth client with Calendar API access, run `gws auth login` and grant calendar event access using the same Windows account as ESPA. [Google Workspace CLI setup](https://github.com/googleworkspace/cli#authentication)

#### Windows desktop

Turn on **Windows desktop** to list visible WeChat, Zoom and Notepad windows. Each click, text entry or navigation key names its target window and asks for confirmation. Coordinates are relative to the client area. ESPA can launch these applications or open Windows Terminal. Built-in terminal diagnostics cover the date, machine name, Windows version, current working directory and disk usage.

For WeChat, sign in to the Windows client and enable **Windows desktop** in the composer. Name the recipient by exact display name or unique remark. For a message to yourself, select WeChat’s File Transfer Assistant. A single ESPA confirmation can include text, an attached picture, and up to six selected files (4 MiB total). Review the recipient, text, picture and filenames in the foreground ESPA tab. After approval, ESPA activates the signed-in Windows client, checks the chat title, and sends each item in order. It stops the remaining items if a receipt cannot be verified. If the receipt is uncertain, check the conversation before requesting another send.

Some Windows clients expose only the window frame to accessibility tools. For these clients ESPA uses on-device Windows Simplified Chinese OCR to check the search result, chat title, draft and outgoing bubble. Keep WeChat visible and the target conversation's composer empty during the operation. Ambiguous contacts or unreadable text stop the send.

### Linux

From the source checkout, run the following command. It prepares the Python environment, starts or reuses Companion, and opens ESPA. The disk scan and model selection run locally. A model download is optional.

```bash
bash apps/companion/start.sh --espa
```

With LUMI installed, use `lumi pa --espa`. Chrome or Chromium enables isolated page previews and webmail. The launcher can install the Playwright driver through uv. To use an existing standalone engine instead of starting Companion, set `LUMI_API_PORT`.

The command opens [the local workspace](http://127.0.0.1:8770). Use `--no-browser` to print the URL or `--port` to select another port. From a source checkout, `bash apps/companion/start.sh --espa` starts the same host. Linux serves the frontend from [`portable/`](portable/). Under **Model management**, choose **Manage models and GPU memory** to load a checkpoint in Companion and select lossy acceleration. Return to ESPA and select **Rescan inference ports**. The model card shows whether lossy acceleration is active. Native FTW chat uses greedy generation. Set the output limit in **Settings**. The [classic workspace](http://127.0.0.1:8770/classic) provides access to earlier browser conversations, workspace tasks and nearby pairing. A native FTW service publishes its instance ID in the catalog. ESPA binds a chat request to that instance so it can detect a model reload. The Monitor tab samples CPU, memory and disk usage, and GPU utilization when a single NVIDIA GPU is visible to `nvidia-smi`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `LUMI_ESPA_NODE` | `node` on PATH | Node executable for the host |
| `LUMI_API_PORT` | Automatic | Set to choose a standalone native engine explicitly. By default ESPA uses a running Companion model, then tries port 1919. |
| `LUMI_ESPA_COMPANION_PORT` | `8011` | Loopback port of the Companion model manager |
| `LUMI_ESPA_PORT` | `8770` | Browser workspace on loopback |
| `LUMI_ESPA_DATA` | Linux XDG data home or Windows `%LOCALAPPDATA%`, under `lumi/espa` | Dedicated, owner-only state directory |

Choose **Manage models** in ESPA to open its model dialog for FTW conversion, loading and downloads. Linux workspace tasks use the selected model and scoped workspace tools. Enable local task access in **Workspace** for the selected workspace. The native macOS app provides additional system integrations, including Apple application control, Mail and Bluetooth discovery.

Turn on **Plan first** to request a short, tool-free plan before the model answers or uses tools. The plan appears in the activity panel. Model-provided reasoning, when available, streams separately.

Linux chat also supports the offline calendar and reminders (via `notify-send`), Tencent Meeting (`tmeet`), cloud calendars (`gws` or PowerShell 7 with Microsoft Graph), and the same webmail and SMTP providers as Windows. Sign in to each service you use. The Linux desktop and WeChat tools need a graphical session and AT-SPI (`python3-gi` and the Atspi typelib for the system Python). On X11 or XWayland the WeChat adapter also uses the GTK 3 and libwnck 3 GI typelibs. Verifying picture and file receipts requires Pillow for the system Python (Debian/Ubuntu: `python3-pil`). Use the paperclip to forward pictures and documents with a text-only model. A mixed delivery lists the text and attachments in one approval, then verifies each item in order. If WeChat was already running without accessibility, quit it from its tray menu, open it from ESPA, and confirm the login on your phone if prompted. A send requires an explicit review and a verifiable client receipt.

## Web search on Linux and Windows

Ask for Hugging Face Daily Papers by date or weekday. ESPA resolves “this Thursday” and “last Thursday” using Monday-based weeks in Asia/Shanghai. A date correction selects another edition, and “check again” fetches the requested edition again. Results link to the official index or the papers it lists.

Open **Web lookup** (the globe in the chat header) to search by keyword and open the returned sources. To let a model search during a conversation, turn on **Web search** next to the model selector. ESPA shows the proposed query and destination. Choose **Allow this search** to approve one lookup or **Always allow web search** to remember the choice for this local workspace. New chats then start with search enabled. You can turn search off for one conversation or restore per-search prompts in **Settings → Ask every time**. Reading a public page can be approved separately with **Always allow reading web pages**. Both permissions can be revoked in Settings. Search sources appear below each answer in an expandable preview. When the model streams reasoning, it appears above the answer and folds on completion or interruption. For current index quotes, ESPA sends only the selected index codes to Tencent Quotes and displays the provider's latest quote time in the market's time zone. An unspecified Chinese stock-market overview defaults to mainland A-shares. Hong Kong and US indices can be requested explicitly. For a general request for today’s headlines, ESPA reads the China News Service top stories and CCTV international feeds for each turn. It filters by article publication time in Shanghai and returns links to the individual reports. Only the fixed feed addresses are requested. The OpenCode web tools from Mac ESPA search Bing China, 360 and optionally Baidu in parallel. Set `DAPA_BAIDU_SEARCH_API_KEY` to include the Baidu API. Sparse results trigger Sogou and Mwmbl fallbacks. The host counts the actual network traffic, merges sources and can read public pages for more detail.

Public HTTPS page previews use the native Chromium adapter when Chrome or Chromium and `playwright-core` are installed. For nonstandard installations, set `DAPA_NATIVE_CHROMIUM_EXECUTABLE` to the browser executable and `DAPA_NATIVE_PLAYWRIGHT_ENTRY` to the absolute Playwright module entry before starting ESPA. Keyword search and text page reading work independently of the preview runtime. With Chromium available, the search dialog can also open Baidu results. In chat, explicitly ask to use Baidu to select that tool. A verification page supplies no search results.

## Optional nearby pairing

To enable nearby pairing, set `LUMI_ESPA_NEARBY_ADDRESS` to the address of one local interface before starting ESPA. The gateway listens on TCP port 8772 on that interface and uses OpenSSL to create a local certificate. **Monitor** displays an invitation containing the host address and certificate fingerprint. Use the same data directory and Node executable to manage the pairing:

```bash
node apps/espa/pairing.mjs pair
node apps/espa/pairing.mjs devices
node apps/espa/pairing.mjs revoke --id DEVICE_ID
```

Give the device the invitation and the separate six-digit code. The code expires after two minutes. New devices require an explicit grant for bot editing with `allow-bot-editor --id DEVICE_ID`. Use `deny-bot-editor --id DEVICE_ID` to withdraw that grant.

## Source

The native host and nearby gateway were adapted from the `server/native-host` and `server/mobile-gateway` directories of the [ESPA v0.4.1 release](https://github.com/204265271/LUMI/releases/tag/espa-v0.4.1). The upstream source archive has SHA-256 `a698e5576aae6f03c993a324a1ff1b0920342e9b2deb858af9f9f449e3b6286a`. Build 41 updates the iPhone FTW runtime, model import and migration. The shared native host and mobile gateway have identical upstream contents in builds 40 and 41. The Linux launcher and browser workspace adapt the native protocol to the LUMI FTW server. See the [PolyForm Noncommercial License 1.0.0](LICENSE), [component notices](../../NOTICE), [Croner license](native-host/vendor/croner-LICENSE) and [sensitive-text license](web/LICENSE-sensitive-text).
