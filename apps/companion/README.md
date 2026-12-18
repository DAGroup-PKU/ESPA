# LUMI Companion: load local models and chat

LUMI Companion is the personal assistant (PA) interface for local conversations,
notes, memory, tasks and reminders. It loads local model weights, connects the
model to the assistant, and provides an inference monitor in the same browser app.

> This guide describes the full LUMI Companion distribution. For the packages and launchers available in this repository, follow the [ESPA quick start](../../README.md#quick-start). Older download links may require access to the original repository.

## Project homepage

- [Open the public ESPA × LUMI project page](https://dagroup-pku.github.io/ESPAxLUMI.github.io/) to view the project, benchmarks and installation guides in your browser.

## Download and install for evaluation

The [installer preview release](https://github.com/204265271/LUMI/releases/tag/pa-preview-setup2) is available to signed-in repository collaborators. Check the [package checksums](https://github.com/204265271/LUMI/releases/download/pa-preview-setup2/SHA256SUMS.txt) after downloading.

| Platform | Download and first launch |
| --- | --- |
| Windows x64 | Use the native PA ZIP from the [Windows compatibility preview](https://github.com/204265271/LUMI/releases/tag/pa-preview-windows-10-20261107) with Windows 10 22H2 or Windows 11 and a CUDA 13.0-capable NVIDIA driver. Extract it and double-click `lumi-pa.cmd`. See the [Windows setup notes](../../README.md#start-windows). |
| Linux x64 | [LUMI Companion (.run)](https://github.com/204265271/LUMI/releases/download/pa-preview-setup2/LUMI-Companion-Linux-x64.run). Run `bash LUMI-Companion-Linux-x64.run` on Linux with NVIDIA CUDA 13, GCC/G++ and uv. |
| macOS | Standalone macOS installer pending. |
| iPhone | Signed tester installation pending. Developers can build from the iPhone source below. |
| Android | Native Android installer pending. |

The Windows and Linux previews install the PA and its Python dependencies on first launch. Download a supported model separately before loading it.

## Install from source for developers

For iPhone development on a Mac with Xcode, see the [iPhone source limitations](../../README.md#start-iphone) or [download the developer source ZIP](https://github.com/204265271/LUMI/releases/download/pa-preview-setup2/LUMI-Companion-Apple-Developer.zip).

Prepare Linux x86_64, an NVIDIA GPU with driver r580+, Git, [uv](https://docs.astral.sh/uv/),
a complete CUDA 13 toolkit (`nvcc`, headers and development libraries), and GCC/G++.
From your cloned LUMI repository, run:

```bash
uv run --python 3.12 --extra accel lumi pa
```

The first start installs dependencies and prepares the engine, a separate PA
Python environment, and the local network guard. It opens **http://127.0.0.1:8011/**
in your browser. Keep the terminal open while using the assistant. Stop it with
`Ctrl+C` when finished.

Click **Click to load a local model** in PA. Add an existing weight directory, or
open **Model catalog & downloads** to obtain a supported CUDA checkpoint. Convert
source weights to FTW if needed, then select **Load & use**. Model downloads and
FTW preparation require separate disk space; see the
[model sources and space guidance](../../README.md#models).

For subsequent launches from the same repository, use `uv run lumi pa`. The bare
command is available after activating the environment:

```bash
source .venv/bin/activate
lumi pa
```

To change the web port or leave browser opening to you:

```bash
uv run lumi pa --port 8012 --no-browser
```

The monitor is at `/monitor` on the same port, normally
**http://127.0.0.1:8011/monitor**. After updating PA, restart its terminal process
and hard-refresh the browser with `Ctrl+Shift+R`.

### CUDA setup

The launcher finds a complete CUDA 13 toolkit and passes its environment to
model workers, including toolkits installed under `~/.local/share/lumi/`.
Usually you do not need to set `CUDA_HOME`. An explicit `CUDA_HOME` or `CUDA_PATH`
is checked; correct or unset it if it points to an incomplete or incompatible
installation. An NVIDIA driver or a CUDA-enabled PyTorch wheel does not include
`nvcc`, development headers and libraries.

A fresh source installation needs the toolkit to build LUMI's extensions.
With an already installed engine, the PA page can open without it; attempting
to load a model then reports the missing toolkit and the required fix.

## Choose and load a model

Click **Click to load a local model**. PA lists recognized weight directories,
formats and readiness. It scans `~/models` and `/mnt/models` by default;
use **Add directory** for other locations. Paths refer to the machine running PA.

**Model catalog & downloads** lists the same CUDA sources as the Apple catalog.
Seven DeepSeek, GLM, Muse and Qwen IQ3_S checkpoint entries support built-in downloading. Other Qwen
entries link to their sources and use an existing compatible service; Apple MLX
weights are not offered as CUDA checkpoints. Choose a new absolute destination
whose parent folder exists, select **Check download**, review disk space, then
select **Start download**. The check pins the repository revision. PA verifies
file sizes, hashes and the shard index before publishing the source directory.
Use **Pause download** / **Resume download** to continue partial transfers,
including after restarting PA. Only one download runs at a time. Starting a
different download retains the old partial files on disk; check the original
entry and destination again to rediscover them if the repository revision has
not changed. Gated repositories require
manual access through their source page; PA does not store a Hugging Face token.
After completion, **Prepare FTW** registers the directory and opens the existing
conversion controls. Downloads never start conversion or inference automatically.

**Remove from list** hides a local model persistently without deleting its weight
files or conversations. Unload the current model before removing its registration.
Use **Add directory** to register it again.

- **Ready FTW weights:** select **Load & use**. PA plans resources, displays
  loading stages and logs, and connects automatically after checking the model
  identity, interfaces and context capacity. You do not need a separate HTTP
  server command or a manually entered port.
- **Source safetensors weights:** select **Convert to FTW**, choose an empty
  destination, check disk space, then start conversion. Source files remain
  intact. Once conversion passes verification, select the resulting FTW to load it.
- **Incomplete downloads, invalid FTW or unsupported architectures:** PA explains
  the problem. A directory name alone never counts as a loaded model.

Defaults are automatic RAM/VRAM budgets and a 4096-token context. Advanced
resource settings allow adjustments. Close other models or reduce budgets when
resources are insufficient; memory guards, process isolation and the watchdog
remain enabled. The first load may compile kernels, and the first reply also
requires prefill. Waiting time depends on hardware and input length.

You may close the model dialog while loading and reopen it to inspect progress.
Refreshing the page reads the server's actual state. **Unload model** releases
models started by PA. Finish or stop the current request and wait for confirmation
before unloading or switching. Stopping PA cleans up its own model controller and
workers; conversations and registered model directories remain saved.

### Muse Spark Open

The default recipe uses Q FP4, gate/O FP6 and other dense/head FP8 caches,
native NVFP4 middle experts and an FP8 sidecar for the two BF16 boundary expert
layers. PA enables K7 routing and the additional prefill expert GEMM/transfer
pipeline by default. Disable lossy acceleration before loading to use K8 routing.

Muse conversion automatically prepares and verifies the FP8 sidecar, which needs
about **24.01 GiB** of additional disk space plus 1 GiB of conversion headroom.
PA reuses a verified sidecar bound to the same FTW. When one is missing, PA offers
to generate it before loading and shows its disk requirements. Choose **Use
original** to continue with the original BF16 boundary experts instead.
See [the measured recipe and precision convention](../../docs/performance-5090-laptop-muse-20261107.md).

### Qwen3.8 Flash Next IQ3_S

The managed IQ3_S entry downloads the two pinned GGUF shards from
`ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF`, revision
`ed59f92082b1e93c0e96d60a8b11aab089b52f09`. It retains all experts at a mixed
3.50 bpw over transformer weights, with an IQ4_NL PLE table. This is already a
lossy quantized checkpoint. Preparing FTW, loading, unloading and switching use
the same owned model lifecycle as the other managed models.
Conversion also requires the original HF `tokenizer.json`, `tokenizer_config.json`
and `config.json`. Place them in the source directory or select their directory
in the HF tokenizer field. Preparation verifies vocabulary IDs, merges and model
geometry, keeps the GGUF chat template and reads back every FTW payload checksum
before publishing the index.

On Linux x86_64 with a discrete GPU, PA defaults to 8,192 tokens and accepts longer contexts up to the checkpoint limit, subject to the available GPU memory. The runtime reserves space for the larger KV cache before allocating the weight cache and processes long prompts in sweeps of up to 8,192 tokens.

On Windows ARM64, the runtime uses SSD and one unified-memory cache, with a total inference
budget of at most 12 GiB and no separate host weight cache. The PA default is
12 GiB and an 8192-token context; the runtime accounts for its weight arena,
KV and execution buffers against that one budget. Its resource controls do not add
RAM and VRAM budgets together. PA enables **Lossy acceleration** by default
on supported models. Runtime reports show
the enabled approximation policy and the currently accounted memory.

The native Windows ARM64 UMA resource profile keeps 4 GiB of available CPU physical
memory and 2 GiB of system commit headroom. The commit floor is separate because
Windows charges the CUDA arena to process and system commit. Before loading, PA
requires at least 5 GiB of available CPU memory and observed commit headroom of the
inference budget plus 4 GiB (16 GiB for the default budget). Missing commit data
blocks loading. This profile preserves the 12 GiB inference cap and 16 GiB worker
private-commit allowance; it replaces this profile's earlier 4 GiB commit floor.
Other model profiles retain their existing safeguards.

Protocol and browser tests do not qualify native Windows ARM64 GPU execution;
hardware validation must separately exercise conversion, real model replies,
tools, cancellation and release of the owned model.

### DeepSeek V4.1 Flash

Convert the NVIDIA NVFP4 or official source weights to Native FTW first; V4.1 uses
a dedicated native runner. An existing
`DeepSeek-V4.1-Flash-NVFP4-Native-FTW` directory can be added and loaded directly.
PA uses the shared weight discovery, conversion and resource planner with the
native HTTP adapter; it does not depend on machine-specific scripts in `build/`.
See the [DeepSeek V4.1 guide](../../docs/deepseek-v41-flash.md) for formats and preparation.

The GSQ-RCO mixed-IQ checkpoint uses the same native runner after
[GGUF-to-FTW preparation](../../docs/deepseek-v41-flash.md#gsq-rco-200-bpw-gguf). Add its complete FTW
directory in **Local models** and choose **Load and use**. PA marks this format as
mixed IQ experts with IQ4_NL Engram. Registered directories persist across PA
restarts; the original GGUF files are not needed to load the completed FTW.
The full LUMI checkout records the conversation settings, latency and KV reuse counts in `docs/deepseek-v41-gguf-pa.md`.

## Use the assistant

The language button at the upper right switches English and Chinese. The browser
remembers the choice and synchronizes pages on the same origin. Existing messages,
model output and input drafts keep their original text.

**Show thinking** in the composer is off by default and remembers your choice.
Enable it to inspect actual model reasoning, completed tool calls and results in
a separate panel. Backends that declare thinking support enable it for the next
request; reasoning and the answer share the output-token budget. Other backends
can still show tool activity. Switching the control during a request changes
visibility without resubmitting it or inventing missing reasoning. Closing the
panel leaves the final answer and tool receipts visible. Saved process previews
are bounded to 64 entries and 32 KiB of JSON per attempt, with explicit truncation
markers. Retrying preserves the previous attempt's saved process under its own label.

The message area scrolls independently while the header and composer remain
visible. At the bottom it follows new output; scrolling up keeps your reading
position, and returning to the bottom resumes following. The thin ruler beside
the conversation has one tick per user turn. Hover or focus to preview the
question and answer, then click to jump; arrow keys, Home and End navigate ticks.
Long titles in the recent-conversations list use an ellipsis and show the full
title on hover.

**Manage conversations** searches titles and saved message content, including
recently deleted conversations. Active conversations can be renamed. Refreshing
reopens the selected conversation, or the latest saved conversation if that
selection was deleted. An explicitly opened new conversation stays blank across
refreshes. Pending requests retain priority and are reconciled without resubmission.

The moon/sun control switches light and dark themes. The initial theme follows
the system; an explicit choice is saved in the browser and synchronized across
pages on the same origin. Theme and language changes never resubmit model requests.

## Check chat and tools

After the model becomes ready, send a short greeting, then try:

> Use the calculate tool to compute 137*42, then tell me the result.

Confirm the tool result is `5754` and inspect the actual model and request in the
monitor. Passing health checks establishes interface and capacity compatibility;
correct tool behavior still needs a test with the selected model. From the repository
root, you can also run:

```bash
apps/companion/.venv/bin/python apps/companion/check_pa.py \
  http://127.0.0.1:8011 apps/companion/pa-check.json
```

This script tests the currently selected model. Mock protocol tests do not establish
real inference behavior for other checkpoints or hardware.

## Advanced connections and launch options

In the model dialog, expand the existing-service settings. Enter the local LUMI
API port, query the service, and choose the model it actually serves. The usual
API port is `1919`, separate from PA's web port. PA does not unload or terminate
this external service. Compatible services must expose model identity, context,
tokenizer and tool-schema interfaces. Streaming and request cancellation follow
the service's declared capabilities. Requery and apply after an external model reload.

The original script remains available for compatibility:

```bash
bash apps/companion/start.sh
```

For the ESPA 0.4.1 browser workspace on Linux, run `lumi pa --espa`. See the [ESPA setup guide](../espa/README.md) for engine selection and optional device pairing.

For that direct script entry, `LUMI_ENGINE_PYTHON=/absolute/path/to/python` selects
an existing LUMI engine environment. The `lumi pa` entry uses its current Python
interpreter and prepares the separate UI environment automatically.

For a source checkout, personal data and PA configuration default to
`apps/companion/data/`, and runtime records to `apps/companion/runtime/`.
An installed package uses the user's XDG data/cache locations instead of writing
inside the installed package. `LUMI_COMPANION_DATA` and `LUMI_ASSISTANT_BASE`
override the data and runtime locations. The model-request timeout defaults to
600 seconds; change it with `LUMI_PA_TIMEOUT` when needed.

## Data, requests and monitoring

Conversation deletion is recoverable. Switching models retains conversations,
tasks, memory and notes; switching is blocked while a request is still active.
Long conversations retain their full saved record while the model receives only
the bounded history that fits its tokenizer and context budget.

Public answer text appears as it arrives and remains incomplete until the backend
confirms completion. Tool arguments are separate from answer text; partial tool
calls never execute. Status shows actual waiting, generation and tool phases plus
elapsed time, without invented prefill/decode percentages. Partial answers remain
visible after a disconnection or cancellation. Local Markdown rendering supports
tables, code and copying through safe DOM nodes; model HTML does not execute and
remote images are not loaded automatically.

Standard HTTP services declare streaming support in `/health.chat_streaming`.
An explicitly nonstreaming runner is selected before submitting a request.
Admitted requests are never resent merely to try a different transport.

Each submission has its own run ID. Tool mutations and receipts share a SQLite
transaction. **Retry this request** keeps the same logical ID, resumes saved
progress and reuses identical successful operations after a failure, disconnection
or restart. A newly sent message is a new intent and may create another task or
note with the same name. Reopening a conversation restores receipts, partial
answers, process previews and run status.

**Stop** blocks later tool steps and requests backend cancellation. Sending remains
disabled until the backend confirms termination. Computation ends at safe boundaries;
an individual CUDA kernel is not promised to stop immediately. Standard LUMI HTTP
services declare `request_cancellation` in `/health`: inference carries a unique
`X-Lumi-Request-Id`, `POST /v1/requests/{id}/cancel` requests cancellation, and
`GET /v1/requests/{id}` reports `terminal: true` once the scheduler confirms completion.
Other runners without that protocol remain visibly pending; closing a connection
does not count as confirmed cancellation.

The usual output budget is 1024 tokens, with a smaller recommendation for small
contexts. Input, tool history and reserved output must fit together. A backend
`finish_reason: length` produces **Incomplete**, never a completed answer, and
truncated tool calls do not execute. Increase the budget and retry explicitly;
PA does not silently continue or automatically repeat tool operations.

Each round reports input tokens, reserved output and retained history turns.
When the six-turn limit or token budget removes older turns from model input,
PA reports the omission and keeps the complete local record and context notice.
Tasks, memory, notes and conversation management use cursor pagination with totals
from all records. Model query tools return totals and `next_cursor`; large results
shrink the page while preserving valid JSON and cursors, and note previews mark
truncation. Continue paging to access later records.

Due unfinished tasks remain unread in the **Reminder inbox** until explicitly
acknowledged. Missed reminders reappear after reopening the page. **Got it** saves
the acknowledgement so refreshing does not notify again. Rescheduling or reopening
a completed task creates a new reminder version; a stale acknowledgement cannot
hide it. These are in-app reminders, without a promise of system push, SMS or calls
while the page is closed or the service is stopped.

PA sends complete model-visible messages for the retained history, including tool
calls and results; the inference engine owns KV reuse. Stable system/tool definitions
and per-turn time/memory snapshots avoid rewriting older messages. PA saves the
bounded model-visible sequence so reopening or restarting does not reconstruct
finished tool workflows from visible answer text alone. Incomplete failed/cancelled
turns are not reusable completed history, but committed tool operations remain saved.

The standard HTTP engine has prefix caching; native adapter reuse depends on the
architecture. Sending full messages does not imply mandatory full prefill. Monitor
reuse counts require actual backend metrics. Standard `lumi serve` uses
`--enable-cache-report` to report reuse counts, not to enable caching. New conversations,
trimming, template changes, prefix mismatches and first requests may still require
full prefill.
The Qwen3.8 UMA adapter reports `exact_processed_prefix`: it reuses state only when
the new input includes every already processed token in order. Repeating a shorter
prompt after a generated answer requires full prefill; it does not rewind state.

Requests pass through PA's audit gateway to local `127.0.0.1`; there is no cloud-model
fallback. Monitor records cover this gateway's HTTP traffic and attributed process
samples, while GPU utilization describes the entire card. Without verified ownership
of an independently started model process, model-specific VRAM is unknown; this does
not establish observation of every model-process connection. LD_PRELOAD/Python guards
are not kernel network isolation. Content logging can be paused; previews retain up
to 24 hours and 200 records, with at most 64 KiB per direction per request.

The PCIe card leads with the verified visible-path capability, with GPU capability
and current negotiated link shown separately. Current speed changes and may be lower
for power saving; a current Gen1 reading is not the hardware maximum. Upstream width
can be narrower than the GPU's advertised width. Missing path data uses an explicitly
labelled GPU-only capability, never a claimed motherboard/slot limit.

The monitor's **Weight download traffic** panel separately counts response body
bytes received through the download relay, including repository metadata and
retries. The counter persists across restarts; it excludes HTTP headers, unrelated
applications and chat requests. Stopping PA pauses its active download.

Installing dependencies and obtaining weights may use the network. PA source does
not include model weights, personal databases or SSH credentials. Native offline
inference on iPhone would require a separate mobile implementation.

## Development and regression checks

From the repository root, run the protocol, storage and network-guard checks below.
They require no GPU or model weights. Use `check_pa.py` separately for real-model tests.

```bash
cd apps/companion
uv venv --python 3.12 .venv
uv pip install --python .venv/bin/python -r requirements.txt 'pytest>=8,<10'
gcc -shared -fPIC -O2 -Wall -Werror egress_guard.c -o liblumi_guard.so -ldl
LUMI_COMPANION_DATA="$PWD/runtime/test-data" \
  LUMI_ASSISTANT_BASE="$PWD/runtime/test-runtime" PYTHONPATH="$PWD" \
  .venv/bin/python -m pytest tests -q
```

Node.js 24 runs the browser logic tests without model weights:

```bash
node --test --test-isolation=none tests/*.cjs
```

The historical 2026-11-01 package check recorded 48 passing regressions, no skips,
and real Qwen chat, calculator, tokenizer and monitor checks. Those results do not
establish behavior on other models or an RTX 5090 Laptop. CI reruns protocol and
frontend regressions without starting or downloading models.
