# DeepSeek V4.1 Flash native path

Experimental single-GPU, single-request text inference from NVIDIA NVFP4 or
the official FP8/native-FP4 checkpoint. The reviewed mathematical reference is loaded from
`model-descriptions/ds-v4.1-flash/` in a source checkout or the bundled description in an installed wheel; the generic deployment session and Tensor
subclass dispatcher do not execute on the native inference path.

For the full optimization history, inherited versus newly added capabilities,
rejected experiments and final benchmark, see the
[optimization retrospective (中文)](deepseek-v41-optimization-retrospective.md).

## Prepare native FTW

```bash
uv run --no-sync python scripts/convert_ftw_safe.py \
  --src '/media/external/models/DeepSeek-V4.1-Flash-NVFP4' \
  --out /mnt/models/DeepSeek-V4.1-Flash-NVFP4-Native-FTW \
  --shard-gib 8 --max-rss-gib 16 --min-avail-gib 24
```

Use an empty output directory with enough free space. This streams original
bytes into page-aligned whole-expert rows and verifies the complete output
against write-time SHA-256 digests. It does not requantize weights. The native
runtime requires native expert-row FTW (`deepseek_v41_nvfp4_rows_v1` or
`deepseek_v41_mxfp4_rows_v1`), rather than canonical-source FTW.
The converter preserves assets for MTP and vision. Native image input is opt-in
for the official FP8/native-FP4 checkpoint; the default text path does not load
the vision encoder. MTP remains outside this runtime's generation path.

### Official 1017 checkpoint

The official checkpoint named FP8 stores dense matrices in block FP8 and routed
experts in packed FP4 with per-32-element E8M0 scales. This differs from NVIDIA
NVFP4's calibrated activation/global scales. Conversion detects the source
layout and keeps every weight and scale byte; it does not turn native FP4 into
NVFP4. The FP8 Engram table uses per-row, per-32-column scales.

```bash
uv run --no-sync python scripts/convert_ftw_safe.py \
  --src /media/external/models/DeepSeek-V4.1-Flash-1017-FP8 \
  --out /mnt/models/DeepSeek-V4.1-Flash-1017-FP8-Native-FTW \
  --shard-gib 8 --max-rss-gib 8 --min-avail-gib 24

uv run --no-sync python -m freetoken.models.deepseek_v41 \
  --model-path /mnt/models/DeepSeek-V4.1-Flash-1017-FP8-Native-FTW \
  --ram-gib 120 --weight-gib 22 --context 8192 --shell
```

The official layout uses the same tiered caches, dense fusion, bounded host row
reader and layer graphs. NVFP4-only paired/readiness kernels and calibrated
input reuse are automatically excluded; native FP4 uses the existing grouped
indirect kernels with dynamic block-FP8 activations. The numerical reference is
logical source-precision arithmetic; equivalence to the official TileLang
kernel's reduction order is a separate qualification.

## GSQ-RCO 2.00 bpw GGUF

The upstream six-shard layout of
`ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF` (IQ2_XXS build) can also
be converted to native expert-row FTW. The first shard holds metadata; the
shared `DeepSeek-V4.1-Flash-Engram-IQ4_NL.gguf` is accepted directly as shard
six, without creating a link. Keep shards one through five and the shared
Engram file together.
The packed GGUF CUDA extension is JIT-compiled on first use; provide a CUDA 13
toolkit through `CUDA_HOME` or `nvcc` on `PATH`.

```bash
uv run --no-sync python scripts/convert_ftw_safe.py \
  --src /media/external/models/DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XXS-GGUF \
  --out /home/ollalo/models/DeepSeek-V4.1-Flash-GSQ-RCO-IQ2_XXS-FTW \
  --tokenizer-path /home/ollalo/models/DeepSeek-V4.1-Flash-NVFP4-Native-FTW \
  --shard-gib 8 --max-rss-gib 8 --min-avail-gib 24

uv run --no-sync python -m freetoken.models.deepseek_v41 \
  --model-path /home/ollalo/models/DeepSeek-V4.1-Flash-GSQ-RCO-IQ2_XXS-FTW \
  --ram-gib 14 --weight-gib 10 --context 2048 --shell
```

The prepared checkpoint on this workstation now lives at
`/home/ollalo/models/DeepSeek-V4.1-Flash-GSQ-RCO-IQ2_XXS-FTW`; use this directory
for subsequent native runs and PA loads. The former `build/` location remains
in archived benchmark records. Load the complete FTW directly; conversion
requires an empty output directory.

`--tokenizer-path` supplies only matching local HF tokenizer assets. Conversion
checks every token ID and the normalized Engram token map against the GGUF;
it reads no weights from that directory. All model configuration and weights
come from the selected GGUF set. Conversion streams the packed bytes and
verifies SHA-256 readback. The current set needs about 255.1 GiB of FTW space,
plus conversion headroom. Uniform cache slots include padding for the largest
layer's expert row.

The 2.00 bpw name describes the backbone average. Experts mix IQ1_M, IQ2_XXS
and IQ2_XS by layer and projection; dense matrices use Q5_K/Q8_0 and Engram
uses IQ4_NL. The new `deepseek_v41_gguf_rows_v1` format records these types
explicitly. Experts execute directly from the existing L1 pointer table,
with the same SSD/RAM/VRAM cache, source-order merge, mHC, attention and layer
graphs. Packed GGUF matmuls use Q8_1 activations. The grouped attention output
projection retains the existing FP8 activation and BF16 weight arithmetic;
KV/index quantization is unchanged. NVFP4-specific paired and readiness
kernels remain selected only for NVFP4 sources. Dense requantization presets
are unsupported for this packed GGUF source.

For a controlled speed comparison, use `benchmarks/bench_deepseek_v41_tier.py`
with identical resource budgets, context, prefill chunk and optimization flags.
Use `--teacher-report` from the NVFP4 run to hold the token history fixed;
separately check free generation from the quantized model. Different checkpoint
precisions are expected to produce different logits and routes, so this does
not establish numerical equivalence or benchmark quality retention.
See the [12 GB GPU validation and three-pair benchmark](deepseek-v41-gguf.md)
for measured throughput, cache sizes, exact commands and comparison limits.

## Image input with the official FP8 checkpoint

```bash
uv run --no-sync python -m freetoken.models.deepseek_v41 \
  --model-path /mnt/models/DeepSeek-V4.1-Flash-FP8-Native-FTW \
  --ram-gib 120 --weight-gib 21 --context 8192 \
  --image /path/to/image.png --prompt 'Describe the image.'
```

`--image` enables vision and may be repeated to attach images in order before
the first user prompt. Add `--shell` for follow-up questions about those images.
`--vision` loads the encoder without attaching a first image. The encoder and
aligner retain their source BF16 weights; the language backbone keeps the
official checkpoint's existing FP8/native-FP4 representation.

Images use the checkpoint's RGB resize/pad and patch layout. Each image expands
to at most 1,024 prompt positions, including its learned start, newline and end
embeddings. The expanded prompt plus output must fit the selected context.
Image requests perform fresh prefill; token-only prefix reuse remains available
for text requests. Image spans propagate their dedicated expert-routing bias
and Engram history mask through chunked prefill and layer graphs.

Vision weights and `--vision-workspace-gib` (default 4 GiB) are included before
L1 cache admission. They can reduce expert-cache capacity at the same GPU budget.
Image workspace is accounted separately from the language model's prefill
budget, so enabling vision does not enlarge text prefill tiles.
The CUDA encoder processes two attention heads at a time with the official MATH
attention backend and full-image queries, keys and values. Inputs and output
retain source BF16 precision, with FP32 attention intermediates. The workspace
estimate is used for admission; actual peak memory must be checked on the
deployment GPU.

Visual accuracy remains experimental. In a 19,326-token three-image test, both
the NO PA and direct-engine paths called a red first image white, while the
lossy paths identified it correctly. This shared finding remains unresolved;
matching transport outputs does not establish general visual correctness.

For a dedicated native HTTP configuration, set `enable_vision: true` when loading
the official FP8 checkpoint. `/v1/chat/completions` then accepts user content
containing OpenAI `image_url` parts, and `/v1/models` advertises text and image
input. Data URLs and HTTP(S) references use the shared media policy; local
`file://` references require `allowed_local_media_path`. Each image is limited
to 32 MiB, with at most 16 images and a 48 MiB aggregate JSON request limit.
The request's time to first token includes image preparation; reported LM
prefill time excludes it. Native HTTP token counting expands image spans on
the CPU without running the encoder.

### Multiple images and visual conversations in PA

In PA, open **Local models**, expand **Advanced: context and memory**, and enable
**Enable image input (DeepSeek V4.1 Flash FP8)** before loading the official FP8
Native FTW checkpoint. Changing this option requires unloading and reloading the
model. The default text-only load keeps vision disabled.

Use **Attach images** to select still JPEG, PNG, WebP or single-frame GIF files.
PA uploads them to its local data directory and keeps ordered attachment IDs in
conversation history. Thumbnails remain available after refreshing the page.
An image-only message is supported. PA accepts at most 16 images per turn,
32 MiB per image and 40 million decoded pixels per image; the retained model
request is limited to 16 images and 48 MiB of JSON. Image attachments are local
only and are refused in cloud API mode, including follow-ups to image history.

Follow-up questions retain the earlier images. Requests containing image history
use fresh KV and re-encode the retained images, so their TTFT includes that work
and grows with the retained history. When the model context is full, PA removes
complete older turns and reports the retained context. An expanded image prompt
plus its reserved output must fit the context before the GPU encoder starts.

The monitor's **Image input** panel separates image preparation, LM prefill and
engine TTFT. These are the shared engine's last completed request; while another
request is active the panel labels the previous result. The PA request table
separately reports end-to-end output rate and stream-observed TTFT.

A long visual conversation means several image and text turns. A sequence of
video frames can be supplied as ordered images with timestamps in the text;
this does not provide video-file decoding or native temporal encoding. PA
deliberately rejects animated images and video containers.

## Chat

```bash
uv run --no-sync python -m freetoken.models.deepseek_v41 \
  --model-path /mnt/models/DeepSeek-V4.1-Flash-NVFP4-Native-FTW \
  --ram-gib 120 --weight-gib 21 --context 8192 --shell
```

Add `--thinking` to request and display reasoning, or use `--prompt 'Hello'`
without `--shell` for one request. `/reset` clears the conversation and KV state;
`/exit` ends the process. The terminal footer shows recent decode speed and KV
token capacity.

Native chat retains the last successfully forwarded token prefix and its model
state. An exact append can prefill only new tokens, including a tool result or
the next user message. The final sampled token is reused only after it has
actually been forwarded. Results expose `cached_tokens` and `prefill_tokens`.
This is one resident prefix, not a branching radix cache: edited or shortened
history, an unrelated conversation, reset, cancellation or failure requires a
fresh prefill. Compressed attention and Engram state are never rewound by merely
changing a cursor. The first request still needs its full prefill.

### Prefill execution

The default layer-graph path processes the new suffix one layer at a time.
It replays the existing single-query G1, shared-expert and post graphs for each
token, preserving the attention, dense projection and mHC query geometry and
arithmetic. Routed expert loads are deduplicated across the chunk; token
contributions run in bounded slot waves, retaining source expert-ID accumulation
order. Each layer's dense staging is loaded once for the chunk. The vocabulary head runs only for
the final prompt token that supplies the first generation logits.

The initial source batch remains 8 tokens on GPUs with at most 12 GiB total
memory, or 32 on larger GPUs. Subsequent graph-prefill capacity is estimated
from the reserved workspace and the hidden, routing and per-query index buffers,
with a maximum of 2,048 tokens. Actual chunks use the remaining input and may be
smaller than that capacity. Without layer graphs, or outside their position
coverage, continuation retains the scalar fallback. The context and indexed
attention limits are unchanged.

Native HTTP, terminal chat and the Muse dedicated runner use the shared
prefill driver; model-specific state and graph execution stay in their
dedicated runtimes. `prefill_stats` reports `capacity`, `capacity_estimate`,
actual `chunks` with token counts and timings, and `execution` counts for
`layer_graph_tokens`, `scalar_tokens` and `bootstrap_tokens`. The initial
readiness `prefill_chunk` alone does not describe the chunks used by a request.
Cancellation is checked between chunks and layers; an in-flight layer can take
several seconds to reach a cancellation boundary.

### Low-VRAM deployment

On GPUs with at most 12 GiB of total device memory, the native runtime and
browser planner automatically reduce the initial source batch from 32 to 8
tokens. The minimum expert cache then uses `max(layers + 8, 8 * top_k)` slots.
This initial-batch limit does not cap subsequent layer-wise graph prefill;
the runtime estimates that capacity separately as described above. Larger GPUs
keep the 32-token initial policy even when other applications occupy VRAM.
Host row staging stays bounded and splits larger reads across its existing
buffers. Weight/scale precision, KV representation and memory reserves are
unchanged. This reduces the minimum deployment footprint; it does not guarantee
that every context or budget fits. The browser plan and worker readiness metrics
report `prefill_chunk`. GPU totals come from NVML in the browser and CUDA in the
runtime, which makes the runtime decision authoritative for its usable memory.

### Browser chat

```bash
uv run --no-sync lumi webshell --port 7860
```

Select **DeepSeek-V4.1-Flash-NVFP4-Native-FTW** from the regular model list.
This uses the dedicated runtime with the same qualified options as the terminal,
not the generic Beta deployment entry. Automatic resources default to 8K context,
up to 140 GiB RAM when safe, and the available GPU weight budget. RAM, GPU weight
budget and context can be adjusted before loading; the current indexed graph
coverage is limited by the checkpoint's candidate block coverage (16K for this
checkpoint). Actual expert slots are measured during loading.

The native worker keeps the 24 GiB host floor, isolated memory ceiling and
external resource watchdog. Loading emits weight/cache/graph progress and an
approximate ETA; subsequent loads can use their measured duration. The browser
shows streamed text, recent decode speed and KV token usage. **Thinking mode**
controls the next request's reasoning mode; stopping is cooperative at inference
progress boundaries. Capture, generation and cleanup use one owning engine
thread. Unloading releases the worker's resources.

The frontend bridge was checked with 141 Python tests and nine static UI tests,
then with real-model arithmetic, multi-turn history, reasoning, cancellation and
new-chat generation through the browser. Local records are in
`dist/probe/webshell-dsv41-20261030/`.

`--weight-gib` includes ordinary resident weights and L1 expert rows, rather
than specifying expert-cache size alone. KV is allocated first; staging, graph
scratch and headroom are budgeted separately. The runtime reports actual dense
bytes and expert slots. `--ram-gib` includes the bounded embedding row caches
and L2 rows. The default CLI uses indexed layer graphs, grouped paired expert
kernels where supported, early route transfer, source-precision dense fusion,
lossless head storage and pinned host input/slot boundaries. It also enables
incremental cache metadata/cached LRU keys, source-order mHC/norm tails, prepared
child-graph updates and source-retained asynchronous early row DMA.
The [input/expert pipeline bundle](deepseek-v41-pipeline-optimizations.md) adds
batched rows, source-FP8 Engram storage, canonical warm reuse and bounded G2
readiness branches; `--no-pipeline-optimizations` rolls back only this bundle.
`--io-child-prep`, `--prefetch-rows` and `--fused-router` remain opt-in experiments.
`--no-source-optimizations` restores the earlier source staging and boundaries;
`--no-graphs` keeps the direct eager fallback.
`--no-runtime-optimizations` restores only the cache/mHC/scheduling/DMA bundle
from the [incremental cache and schedule round](deepseek-v41-cache-schedule.md).

The CLI starts a guarded worker in a separate systemd user scope. It retains a
24 GiB host floor, a process/cgroup memory ceiling and swap/pressure monitoring.
It does not change system memory settings. Lower the cache budget if preflight
rejects it. Concurrent model processes are not part of this configuration.

## Implementation

- Native expert rows use the shared SSD/RAM/VRAM caches, native O_DIRECT reads,
  registered ordinary-page pinned memory, whole-row DMA and completion leases.
- L1 uses heat-allocated layer anchors and LRU; L2 uses SLRU. Routes are copied
  through pinned metadata after G1's route-ready event, while shared experts
  continue. A staging fallback can also prepare next-layer dense weights.
  L2 hits transfer while SSD misses read.
- Each decode layer replays a G1 and G2, with stable KV, mHC, route and slot
  buffers. Three bounded G1 variants cover the verified 8K/16K indexer phases. A separate
  global head graph finishes the token. Graph count is not kernel count.
- Exact-length vendor attention products retain bounded, replaceable child
  graphs. Runtime child preparation still costs time. A fixed-capacity product
  experiment failed full-model accuracy and remains disabled.
- The paired NVFP4 kernel decodes two FP4 values per packed byte. It preserves
  scale application, BF16 rounding, 256-column accumulation lanes, route weights
  before the down projection and expert-ID ordered FP32 merging.
- Fallback inline dense preparation shares one arena after current-layer consumers end.
  Engram projections have longer lifetimes during prefill and retain independent,
  losslessly decoded BF16 values. Original GPU FP8 copies are then released.

Source-precision CLI defaults retain the original weight and activation quantization
rules. The admitted fused kernels preserve source BF16 weight rounding and vendor
reduction order. The vocabulary head stores the original BF16 values while retaining
FP32 accumulation/output. Unsupported head storage retains ordinary loading.
Earlier candidates that changed reduction/rounding remain excluded. See the
[source fusion record](deepseek-v41-source-fusion.md) for numerical admission,
failed variants, memory lifetimes and the rollback option. Constructor/benchmark
optimizations remain explicit; other model entrypoints are unchanged.

Explicit `--dense-experiment` modes intentionally change GPU weight-cache
precision while preserving the FTW. See [dense cache experiments](deepseek-v41-dense-experiments.md)
for numerical checks, failed internal-layer candidates and head-only evaluation.
Source precision remains the default after those experiments.

## Measurements and limits

See [execution record](deepseek-v41-flash-native-progress.md) for individual
rounds, failures, hardware validation and timing definitions. The original Muse
three-request benchmark uses the first 200 decode steps for its main window;
steady state is steps 41-200. Loading and TTFT are separate.

Three alternating same-budget controls and three optimized runs at 140 GiB RAM /
21.5 GiB weight budget / 8K capacity measured **6.194 -> 6.728 tok/s**, steady
**6.670 -> 7.317 tok/s**. All 218 full-vocabulary positions per run matched exactly.
L1 increased from 642 to 706 slots without additional quantization. The main window
remains short-context decode; 8K is allocated capacity, not a real 8K-history speed
claim. See the [source fusion record](deepseek-v41-source-fusion.md) for all wall
buckets, GPU traces, state boundaries and the remaining gap to 8 tok/s.
The [original bottleneck comparison](deepseek-v41-native-bottleneck.md) retains
the earlier Muse reference and its comparison limits.

A subsequent same-precision, fixed-slot round measures **6.664 -> 7.154 tok/s**,
steady **7.210 -> 7.798 tok/s**, across three alternating pairs. Both arms use
140 GiB RAM, exactly 700 L1 / 7,539 L2 slots and 8K capacity. The improvement
comes from incremental metadata, mHC/norm tails and scheduling; cache traffic
and routes are unchanged. All 218 logits positions per run match exactly.
See the [cache and scheduling record](deepseek-v41-cache-schedule.md) for
per-phase timing, DMA wait reclassification, memory monitoring and rollback.

The subsequent [input/expert pipeline round](deepseek-v41-pipeline-optimizations.md)
uses 140 GiB RAM / 24 GiB weight upper budget / 8K capacity. Three alternating
pairs measure **7.068 -> 7.558 tok/s**, steady **7.705 -> 8.195 tok/s**, with
original precision and zero differences at all 218 vocabulary positions per run.
Actual L1 grows from 705 to 720 rows; L2 stays at 7,539 rows. The complete headline
window remains below 8 tok/s; the steady window crosses a request boundary.

The [three-readiness-group round](deepseek-v41-three-ready.md) retains source
precision and two parent graphs per layer. Three alternating matched-cache pairs
at 140 GiB RAM / 715 L1 rows / 8K capacity measure **7.601 -> 7.809 tok/s**, steady
**8.236 -> 8.532 tok/s**. The CLI enables the qualified group/QDQ/layout bundle;
`--no-readiness-optimizations` restores only that round. Resource defaults and
source FTW do not change.

The [post-readiness bottleneck investigation](deepseek-v41-readiness-bottleneck.md)
reproduces 7.848 main / 8.575 steady without inference changes, separates host
waits from GPU activity, and identifies exposed attention projections and warm
admission as further targets. Early G2 submission alone is not assumed to remove
the observed idle time; later DMA deadlines still constrain completion.

The [expert and mHC boundary fusion round](deepseek-v41-critical-kernels.md)
keeps source precision and the same 715/7,539 expert slots. Three alternating
pairs measure **7.826 -> 7.929 tok/s**, steady **8.529 -> 8.647 tok/s**. The
dedicated CLI enables the qualified bundle; `--no-critical-optimizations`
restores only this round. Dense candidates that regressed were discarded.
Main throughput remains below 8 tok/s, and no prefill speedup is claimed.

The earlier native 120 GiB RAM / 21 GiB weight-budget run measured
**6.003 tok/s**, steady state **6.423 tok/s**, without GPU-event instrumentation.
Its 218 sampled full-vocabulary positions match the saved source-precision
reference exactly. This is a single run, not a multi-run performance guarantee.
Muse at 120 GiB RAM with its previously validated mixed precision measured
1.917 tok/s in the same request protocol. These are different models and
precisions, so the ratio is not a controlled implementation speedup.

The subsequent [context and bottleneck check](deepseek-v41-context-bottleneck.md)
verified unmodified 16K graph loading and a final-position numerical boundary.
The default remains 8K. A 256K prepared state fits in about 0.914 GiB, and an
experimental reference/expert-graph fallback reaches its last position, but the
production constructor quota, two-level candidate graph semantics and chat length
limit still prevent direct 256K use. Complete 256K text prefill/quality is unverified.
That investigation used token-at-a-time continuation, whose short-prefill
extrapolation was roughly 10 hours; this historical estimate does not measure
the current layer-wise graph prefill. Do not treat synthetic long-state decode
rates as long-prompt TTFT.

Eight thousand tokens is an allocated context capacity. Synthetic populated KV
boundary checks do not establish real 8K-history task accuracy. The historical
runs above used the reference's initial chunk followed by one-token state
updates. Current graph prefill uses the layer-wise execution described above;
it does not extend indexed graph coverage or establish long-history task
accuracy. MTP/speculative decoding, vision, concurrent serving and branching
prefix sharing are outside this version. The earlier NVFP4 optimization series
did not achieve an 8 tok/s main window or fully IO-bound execution.

For the current profile selected on this machine, pass `--ram-gib 140
--weight-gib 24 --context 8192`; the GPU planner retains its reserve and reports
actual slots. The [140 GiB bottleneck refresh](deepseek-v41-bottleneck-refresh.md)
records the latest unchanged-path baseline, host/GPU decomposition and proposed
next work. The larger 161 GiB diagnostic pool did not reduce the short benchmark's
headline SSD misses; production memory guards and CLI defaults remain unchanged.
