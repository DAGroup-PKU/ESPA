# LUMI on Mac

LUMI on Mac optimizes local inference for open-weight models on Apple Silicon using Metal, unified memory and SSD-backed expert streaming.

[Support matrix](#mac-model-support-matrix) · [Models](#models) · [Quick start](#quick-start) · [Measured results](#measured-results) · [Documentation](#documentation)

## Mac model support matrix

LUMI on Mac currently supports 8 models across 16 weight configurations. Configurations available only through LUMI Companion or listed only in the model catalog are currently unsupported by this project.

| Model | Weights | macOS path or evidence |
| --- | --- | --- |
| [DeepSeek-V4.1-Flash-1017](#deepseek-v41-flash) | Native MXFP4 experts / FP8 backbone | MLX/oMLX native runner |
| DeepSeek-V4.1-Flash-1017 | GSQ-RCO IQ2_XXS GGUF (2.00 bpw) | Strata Metal branch benchmark |
| [DeepSeek-V4-Flash-0731](#deepseek-v4-flash) | Native MXFP4 experts / MXFP8 backbone | MLX/oMLX branch benchmark |
| DeepSeek-V4-Flash-0731 | Mixed 2/3/8-bit AWQ | MLX/oMLX reproduction |
| [DeepSeek-V4-Pro](#deepseek-v4-pro) | Native MXFP4 experts / MXFP8 backbone | MLX/oMLX branch benchmark |
| [GLM-5.3](#glm-53) | Native FP8 E4M3 / BF16 | MLX/Metal branch benchmark |
| GLM-5.3 | GGUF with Q2_K routed experts and Q8_0 dense/shared weights | Packed Metal branch benchmark |
| [GLM-5.3-Flash](#glm-53-flash) | Native FP8 E4M3 / BF16 | MLX/Metal branch benchmark |
| GLM-5.3-Flash | Mixed Q2 GGUF with IQ2_XXS expert gate/up and Q2_K down | Resident Metal branch benchmark |
| [Muse Spark Open 816B-A42B](#muse-spark-open-816b-a42b) | Native NVFP4 / BF16 | MLX branch benchmark |
| [Qwen3.6-35B-A3B](#qwen36-35b-a3b) | Native BF16 | MLX branch benchmark |
| Qwen3.6-35B-A3B | NVIDIA NVFP4 | MLX branch benchmark |
| Qwen3.6-35B-A3B | MLX affine 4-bit | MLX branch benchmark |
| [Qwen3.8-Flash-Next](#qwen38-flash-next) | Native BF16 | Streamed MLX branch benchmark |
| Qwen3.8-Flash-Next | GSQ-RCO Q2_0 GGUF, original experts, BF16 hyperconnections | Original Q2_0 Metal branch |
| Qwen3.8-Flash-Next | DownLS Q2_0 GGUF, refitted expert down projections, Q8_0 hyperconnections | Strata Metal local replay |

## Models

Unless otherwise stated, branch benchmarks ran on an Apple M5 Max with 128 GiB of unified memory. `pp` and `tg` denote input and generated tokens. TTFT is time to first token. Use each report's workload and memory counters when comparing results.

### DeepSeek V4.1 Flash

- **Native MXFP4/FP8.** The adopted MLX/oMLX configuration uses all six routed experts plus the shared expert, 128 cache slots per layer, a 107 GiB MLX budget, zero-copy reads and MTP off. Its best individual observations across separate historical runs were 91.22 tok/s for 8K prefill, 8.79 tok/s for the following 128 fixed-input decode steps and 9.26 tok/s for free generation from the 8K prompt (the current fixed 8K benchmark uses 200 teacher-forced decode steps). [Run the native model](docs/RUNNING.md#deepseek-v41-flash-1017)
- **GSQ-RCO IQ2_XXS (2.00 bpw).** The Strata Metal adaptation reported medians of 643.44 tok/s prefill, 19.57 tok/s decode and 12.73 s TTFT for 8K plus 128 fixed-input steps. Fixed expert placement produced matching full-vocabulary logits at all 129 checked positions against the parent build. Dynamic-cache generation matched the Strata control on one of three paired runs. [Build and setup](docs/GSQ.md)

### DeepSeek V4 Flash

- **Native MXFP4/MXFP8.** The optimized branch streams experts and uses shared prefill and cache warming. At 144 slots per layer with MTP off, a paired eight-task replay raised decode from 7.24 to 10.57 tok/s. Tokens, routes and the 6/8 score matched, with peak process footprint at or below 89.77 GiB. [Native runner](docs/RUNNING.md#deepseek-v4-flash-0731)
- **AWQ.** The published mixed-precision checkpoint reached median MTP-on decode of 49.5 and 50.0 tok/s at pp1024 and pp4096 with tg128. All six MTP on/off greedy pairs matched. The Flash AWQ track also covers a lower-memory SSD tier. [AWQ runner](docs/RUNNING.md#deepseek-v4-flash-0731) · [Reproduction](#flash-awq-reproduction)

### DeepSeek V4 Pro

- **Native MXFP4/MXFP8.** The native track streams experts using an APFS loading view. Its 24-base-plus-8-extra-slot branch reached 1.656 tok/s at pp32/tg32. The earlier 10-slot process-budget run reached 1.333 tok/s with a 63.16 GiB peak on the 128 GiB host. [Native runner](docs/RUNNING.md#deepseek-v4-pro) · [Process-budget report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-64g-report.md)

### GLM-5.3

- **Native FP8 E4M3/BF16.** The MLX/Metal runner streams experts directly from the original safetensors (`os.preadv` with cached F32 scales) and supports up to a 16,384-token text context including output, using the checkpoint's DSA indexers and quantized MLA latent cache above 2,048 tokens. Long-context runs can expand the resident expert cache after prefill and overlap missing-expert reads via ready-batch scheduling. On the 128 GiB M5 Max (MTP on, TF32 off), a single 8,192-input / 200-output run (`1,350 → 2,042` auto decode slots) measured 25.97 tok/s prefill (315.39 s) and 0.847 tok/s decode (235.06 s across 199 intervals, 101.78 GiB peak sampled footprint). Earlier short-context pp23/tg16 runs measured 1.323 tok/s median decode on counting and 1.057 tok/s on the ice question. [Native runner](docs/RUNNING.md#glm-53) · [8K benchmark](experiments/glm53-full/benchmark_long.py)
- **Q2_K/Q8_0 GGUF.** The packed Metal runner reads GGUF blocks directly, supports long context via the checkpoint's DSA indexers above 2,048 tokens with compact FP16 KV caching, accelerates long prefill with Metal 4 matrix products (dense Q8_0, batched 3D Q8_0 attention projections, fused grouped Q2_K experts and indexed attention) plus double-buffered ping-pong overflow streaming, and uses fused SDPA with aged-frequency expert caching during decode (offering ds4 as an optional backend). On the 128 GiB M5 Max (8,192 input + 200 fixed teacher decode steps), two fresh 4,800-slot runs reached a median of 79.51 tok/s prefill (82.30 / 76.71 tok/s, 99.54 / 106.79 s TTFT) and 3.970 tok/s decode (3.966 / 3.974 tok/s, 74.59 GiB peak RSS, 0 swap; 200/200 identical predictions across rounds and 195/200 matching standalone ds4), while a 6,300-slot run matching the host auto budget reached 90.97 tok/s prefill (90.05 s) and 4.358 tok/s decode (88.13 GiB peak RSS, 0 swap). [GGUF runner](docs/RUNNING.md#glm-53) · [8K GGUF benchmark](experiments/glm53-full/benchmark_prefill.py)

### GLM-5.3 Flash

- **Native FP8 E4M3/BF16.** The text runner reads original E4M3 safetensors directly into Metal-visible expert slots (`os.preadv` with cached immutable F32 scales and aged-frequency eviction), accelerates long prefill with Metal 4 exact block-scaled FP8 `matmul2d` kernels (dense projections and fused grouped `gate+up+SwiGLU` / `down` experts), single-pass wide prefill with per-layer KDA/DSA slicing and a reusable `2×16`-slot ping-pong overflow buffer, and accelerates single-token decode with fused `gate+up+SwiGLU` and 4-row BF16 matvecs, BF16 HyperConnection/router kernels, a fused BF16 KDA step kernel, and ready-batch hot/cold overlap. On the 128 GiB M5 Max (88 slots/layer, 96 GiB wired limit, 24 reader threads, `chunk=8192`, MTP off, 0 swap), two fresh 8,192-input / 200-output LUMI bilingual runs reached **216.47 / 176.08 tok/s** prefill (37.85 / 46.53 s TTFT, 256.07 GiB expert reads) and **5.004 / 4.992 tok/s** greedy decode (77.61 / 86.39 s total, 106.64 GiB MLX peak, 95.25 GiB RSS, 200/200 identical output tokens across rounds); a dual-path run reached **216.14 tok/s** prefill and **4.186 tok/s** fixed 200-step decode (85.68 s combined). On an 8,192-token non-repeating Python reference document (`compound`), the same configuration reached **218.73 tok/s** prefill (37.45 s TTFT, 281.53 GiB reads) and **4.329 tok/s** greedy decode (0 swap). Short-context `list` / `ice` regression runs pass 100% exact SHA-256 verification (4.580 / 4.113 tok/s at 32 slots and 48.70 / 47.61 GiB MLX peak; 5.189 tok/s for `list` at 88 slots). [Native FP8 setup](docs/RUNNING.md#glm-53-flash)
- **Mixed Q2 GGUF.** The resident Metal path keeps the 89.88 GiB GGUF (IQ2_XXS routed gate/up, Q2_K routed down, Q4_K KDA Q/K, Q8_0 shared/dense/head) resident in unified memory, accelerates 8K prefill with sorted FP16 expert gather, fused register-only IQ2_XXS `gate+up+LimitedSwiGLU`, 8 KiB Metal 4 `matmul2d(32,64,32)` 2-panel Q2_K down with inverse-order combine, 64×64 Metal 4 sparse indexed DSA latent attention, zero-cast FP16 sliding-window KDA conv + threadgroup-cached exact FP32 recurrence, BF16 router/indexer projections, native FP16 Q8_0 scales/biases and exact FP32 HyperConnection expansion, and accelerates decode with 64-head Metal 4 split-K sparse DSA attention, 4-row `vec4` Q8_0 and fused KDA/MoE kernels (preserving `--fp32-prefill` for bit-exact FP32 reproduction). On the 128 GiB M5 Max (8,192 input + 200 output, MTP off, prompt lookup off, TF32 off), three fresh-process rounds reached medians of **775.46 tok/s** prefill (**10.565 s** TTFT; individual rounds 775.46 / 783.17 / 453.89 tok/s), **36.03 tok/s** fixed-input decode and **35.94 tok/s** greedy decode (**16.098 s** TTFT + 199 greedy intervals, **102.87 GiB** MLX peak, **104.20 GiB** peak process footprint, bit-identical outputs across all three rounds), up from 369.51 tok/s on the earlier resident path and 441.96 tok/s on the prior two-panel IQ2 baseline (445.92 tok/s prefill / 31.00 tok/s greedy decode on local ds4). [Adapter and setup](docs/RUNNING.md#glm-53-flash)

### Muse Spark Open 816B-A42B

The MLX adapter streams native NVFP4/BF16 experts for batch-one text generation. The optional read/compute pipeline reached 1.532 tok/s median decode at pp32/tg32, compared with 1.417 tok/s for the same-weight compact-prefill control. The candidate remains opt-in after exceeding the preregistered timing-spread limit. [Adapter and setup](docs/RUNNING.md#muse-spark-open-816b-a42b)

### Qwen3.6-35B-A3B

- **Native BF16.** The resident MLX branch keeps the original weights. Its reversible output head measured 75.11 tok/s median asynchronous decode with pp8192/tg256, compared with 72.55 tok/s for the default head under the same protocol. The paired checks matched full logits, tokens and KV/GDN state. [BF16 runner](docs/RUNNING.md#qwen36-35b-a3b)
- **NVIDIA NVFP4.** The MLX adapter offers resident and SSD-cached expert modes. The streamed `direct-deferred` profile measured about 25.5–27 tok/s decode with warm file cache and about 8.1 GiB peak process footprint.
- **MLX affine 4-bit.** The resident MLX branch compares fused routing with stock MLX-LM and oMLX on the same checkpoint. Eight new-process pairs recorded 6,480.72 tok/s for 8K prefill and 146.14 tok/s for synchronized decode. The reports track output differences across chunk sizes. [Affine runner](docs/RUNNING.md#qwen36-35b-a3b)

### Qwen3.8-Flash-Next

- **Native BF16.** The supervised BF16 runner (`experiments/qwen38-bf16/`) streams aligned BF16 experts through a 16-thread C++ `ReadPool` with `F_NOCACHE` direct I/O, pre-initialized 216-slot/layer zero-copy BF16 banks, single-pass 8K wide prefill (`dense_chunk=512`, zero-pack sorted `mx.gather_mm`, `2×32`-slot ping-pong overflow buffers, deduplicated batched C++ PLE reads, and last-token-only `lm_head`), and vectorized `bfloat4` Metal decode kernels (fused `gate+up+SwiGLU`, fused `down+weighted-sum+HC-inject`, fused GDN/QSA sparse decode SDPA, pre-allocated QSA KV cache, aged-frequency eviction, and split-chunk read/GPU overlap, while preserving `--legacy` for bit-exact replay of the original 200-slot `ready` baseline). On the 128 GiB M5 Max (8,192 input + 200 output, MTP off, single-token greedy, 0 swap), three fresh-process bilingual rounds reached medians of **413.57 tok/s** prefill (**19.808 s** TTFT; individual rounds 405.73 / 418.02 / 413.57 tok/s, **6.38×** faster than the 64.80 tok/s `ready` baseline with 3.71× fewer logical reads at 246.20 GiB) and **12.833 tok/s** decode (12.811 / 12.833 / 12.893 tok/s, **+28.1%** over 10.014 tok/s; **35.243 s** total vs 146.29 s, **106.66 GiB** MLX peak, **104.33 GiB** RSS peak, bit-identical outputs and final logits across all three rounds). On an 8,192-token non-repeating Python 3.12 stdlib prompt, the same configuration reached **355.08 tok/s** prefill (**23.071 s** TTFT) and **14.623 tok/s** decode (**36.680 s** total, 0 swap). On the frozen eight-task suite, fast mode reached **11.602 tok/s** aggregate decode (`7/7` graded tasks exact token match, `8/8` grades match) and `--legacy` passed 100% bit-exact verification (`8` prompts, `107` tokens, `8` logit digests). [BF16 runner](docs/RUNNING.md#qwen38-flash-next) · [Checkpoint identity](manifests/qwen-native-adapter-20261103.json)
- **GSQ-RCO Q2_0 GGUF.** The in-process Metal runner uses the original GGUF and PLE shards. Its `rank-single` kernels measured 1,943.85 tok/s for 8K prefill and 90.71 tok/s for the following 128 fixed-input decode steps. A separate branch evaluates MTP. [Q2_0 setup](docs/RUNNING.md#qwen38-flash-next)
- **DownLS Q2_0 GGUF.** This variant refits the expert down projections and uses Q8_0 hyperconnections. The local in-process Metal replay matched Strata CLI's greedy predictions at 541 positions with the same DownLS shards. [Metal runner source](experiments/qwen38-q2/strata-metal-063/bridge.cpp)

## Quick start

Clone the repository and verify the published archive before preparing any model environment:

```bash
git clone https://github.com/DAGroup-PKU/ESPAxLUMI.git
cd ESPAxLUMI/engines/mac
python3 scripts/verify_repository_archive.py
```

The verifier uses only Python's standard library. It checks the published inventory, hashes, source syntax and documentation links; it does not download weights or run inference.

To run a model:

1. Choose a configuration from the [support matrix](#mac-model-support-matrix) and open its section in the [Mac running guide](docs/RUNNING.md).
2. Prepare the checkpoint, runtime and dependencies listed for that configuration.
3. To check the checkout or reproduce a reference output, follow [Verify a Mac engine release](docs/REPRODUCING.md).

For Flash AWQ, the running guide includes the pinned 117-file download, checkpoint verification and a first prompt. [DeepSeek V4 Flash 0731](docs/RUNNING.md#deepseek-v4-flash-0731)

## Tested platform

| Component | Recorded setup |
| --- | --- |
| Hardware | Apple M5 Max, 40-core GPU |
| Unified memory | 128 GiB |
| Operating system | macOS 26.6 |
| Storage | Local SSD; APFS loading views for native Pro |
| Initial AWQ environment | Python 3.12.14, MLX 0.32.4, oMLX 0.7.3rc1 |

These are the recorded conditions for the published measurements, not minimum requirements or a claim of support for other Macs. Runtime and model revisions vary by experiment; use the [pinned revisions](manifests/revisions.json) when comparing or rerunning results.

## Measured results

The results below come from the archived experiments on a 128 GiB Mac. `pp` is the input-token count; `tg` is the generated-token count. Decode is reported in tokens/s; TTFT is time to first token. Workloads, cache settings and repetition counts differ, so these are experiment summaries, not a matched model ranking.

### Flash AWQ reproduction

Three measurements per input length, each generating exactly 128 tokens; values are medians.

| Input tokens | MTP off | MTP on | Author MTP reference |
| --- | ---: | ---: | ---: |
| 1,024 | 33.9 | 49.5 | 50.8 |
| 4,096 | 31.5 | 50.0 | 49.7 |

All six paired greedy outputs matched token for token; both modes passed four small quality checks. Draft acceptance was 79.46% / 84.51%. This reproduces throughput under the recorded settings, not the author's exact environment or native-precision equivalence. [Full report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/reproduction-report.txt) · [Results](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/reproduction-results.json)

<details>
<summary><strong>Flash AWQ: SSD tiering and optional speed tuning</strong></summary>

| Experiment | Recorded result | Scope |
| --- | --- | --- |
| 25% expert residency, MTP off | Loaded MLX memory 94.4 → 29.9 GiB; decode 34.6 → 13.1 tokens/s | Two pp1024/tg32 prompts; 36.1 GiB peak process footprint |
| Fixed DSpark depth 3 | pp1024/4096, tg128 decode 48.0/51.2 → 50.8/53.6 tokens/s | Exact paired output tokens; gains smaller or mixed at tg512 |
| Packed gate/up fusion | pp4096/tg512 decode 46.9 → 49.2 tokens/s; repeat baseline 47.7 | Optional candidate; sustained >50 tokens/s not achieved |

Tiering matched all 245 recorded output tokens per final residency configuration, with partial OS file-cache assistance. It is not evidence of cold-SSD performance. Fixed-depth and operator candidates remain opt-in; larger prefill chunks that changed greedy outputs were rejected.

[SSD tiering report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/tiering-report.md) · [Tiering results](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/tiering-results.json) · [Speed tuning](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/awq-optimization-report-20261103.txt) · [Operator report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/awq-operator-report-20261103.txt) · [Operator results](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/awq-operator-results-20261103.json)

</details>

### Native checkpoints and expert caching

| Experiment | Workload / setting | Decode | Peak process memory | Evidence |
| --- | --- | ---: | ---: | --- |
| Native Flash | pp32/tg32; 144 expert slots/layer; two runs | 4.524 | 90.30 GiB | [Report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/flash-native-report.md) |
| Native Pro, I/O tuning | pp32/tg32; 24 expert slots/layer | 1.513 | ~91.2 GiB | [Report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-io-report.md) |
| Native Pro, 64 GiB process budget | 10 expert slots/layer; two accepted short runs | 1.333 | 63.16 GiB | [Report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-64g-report.md) |
| Qwen BF16, 128 slots | pp32/tg32; six samples in two fresh processes | 3.642 | 64.16 GiB | [Report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/qwen-cache-comparison-20261104-01.txt) |

Decode values are medians; MTP is off. Short-input results do not establish long-context performance or broad model quality. OS file caches were not capped or purged; the 64 GiB process budget was tested on a **128 GiB host**, not a physical 64 GiB Mac.

<details>
<summary><strong>Native models: quality checks, tradeoffs and research results</strong></summary>

- **Native Flash / Pro generation replay.** Eight frozen LUMI cases scored **6/8 / 7/8**, with aggregate post-first-token decode **5.158 / 1.041 tokens/s** and median TTFT **10.61 / 42.73 s**. Pro had system swap activity. This reuses inputs and scorers, not LUMI's runtime or numerical qualification. [Report](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/lumi-native-generation-report-20261103.md) · [Outputs and scores](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/lumi-native-generation-results-20261103.json)
- **Native Pro feasibility and I/O.** Initial pp32/tg32 inference reached about 1.4 tokens/s. Parallel prefill reads plus 24 cached experts/layer later raised the matched median from 1.393 to 1.513 tokens/s, with exact tokens/routes. The 8.6% gain is against our adapted baseline, not unmodified oMLX. [Feasibility](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-feasibility.md) · [I/O verification](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-io-verification.json) · [Upstream comparison](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/omlx-contribution-comparison-2026-11-01.md)
- **Pro MTP and quantization.** The short MTP prototype preserved output but did not accelerate inference. Selected row-mixed MXFP4/3-bit candidates reduced sampled expert payload by 2.35% / 3.69% and passed a local nine-expert screen. No full-model low-bit conversion, model-level qualification or production speedup is established. [MTP / initial quantization](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-experiment-report.md) · [Conservative screen](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-awq-conservative-report.md) · [Alternative quantization](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/pro-alternative-quant-report.md)
- **Qwen cache capacity.** Increasing from 128 to 160 slots improved the short-test median by 11.4%, but increased total request time on the eight-task suite by 79.7%. Both settings scored 7/8 with identical paired tokens; the report recommends retaining 128 slots. [Cache comparison](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/qwen-cache-comparison-20261104-01.txt)

</details>

**Measurement correction:** earlier physical-read totals and derived SSD bandwidth estimates double-counted driver/APFS counters and are invalid. Timings, tokens, memory and logical expert-read counts remain valid. See the [storage-counter correction](https://github.com/DAGroup-PKU/ESPAxLUMI/blob/feba9ba2805d88eda0f080e53504587fba6dd8dc/engines/mac/outputs/storage-counter-correction.md) before using historical I/O results.

## What we optimize

- **Fit routed experts in unified memory.** DeepSeek V4 Pro streams weights from SSD into 24 base slots plus eight extra slots per layer and keeps the 24 most recently used experts between requests. Native V4 Flash uses expert weights already read during prefill to warm the decode cache. [Pro cache policy](experiments/deepseek-v4-pro/pro_split_slots.py) · [Flash cache warming](experiments/deepseek-v4-flash/flash_prefill_warm.py)
- **Overlap SSD reads with GPU work.** GLM-5.3 FP8 reads missing expert codes directly into Metal-visible rows (`os.preadv`) with cached F32 scales, expands its resident expert bank after long prefill, computes cached experts while missing weights arrive, and schedules ready-batch gate/up projections while down-projection weights load. Muse Spark keeps the second overlap opt-in because timing varied more than its benchmark allowed. [GLM streaming implementation](lumi_runtime/glm53_fp8.py) · [Muse Spark adapter](experiments/muse-spark-nvfp4/muse_spark_adapter.py)
- **Shorten time to first token.** GLM-5.3 Flash groups prompt tokens by expert for both its mixed-Q2 Metal 4 engine (sorted FP16 gather, fused register-only IQ2_XXS `gate+up+LimitedSwiGLU`, 8 KiB Metal 4 `matmul2d(32,64,32)` 2-panel Q2_K down, 64×64 Metal 4 sparse DSA latent attention and zero-cast FP16 sliding-window KDA prefill — median 8K first-token latency **10.565 s** at **775.46 tok/s**, down from 22.17 s and 39.44 s) and its native FP8 Metal 4 `matmul2d` wide-prefill engine, which slices KDA/DSA per layer and streams missing experts once through a reusable `2×16` ping-pong buffer (8K TTFT 37.45–46.53 s at 176–219 tok/s across both bilingual and non-repeating inputs). DeepSeek V4.1 Flash also skips repeated prefill work when a request matches a cached token prefix exactly. [V4.1 prefix cache settings](benchmarks/macos/manifests/v41-current-baseline.json)
- **Match decode kernels to the weight format.** Qwen3.6 affine 4-bit folds expert selection into the gate and up projections in one Metal dispatch. Qwen3.8 BF16 fuses `gate+up+SwiGLU`, `down+reduce+HC-inject`, GDN and sparse QSA decode into vectorized `bfloat4` Metal kernels overlapped with `F_NOCACHE` split-chunk C++ `pread` (`413.57 tok/s` 8K prefill, `12.833 tok/s` decode). Qwen3.8 Q2_0 has dedicated single-token kernels that read the selected experts’ packed weights directly. [Qwen3.6 fused router](experiments/qwen36/folded.py) · [Qwen3.8 BF16 engine](experiments/qwen38-bf16/fast_engine.py)
- **Generate multiple tokens per target-model pass.** With multi-token prediction (MTP) enabled, GLM-5.3 FP8 proposes up to two draft tokens per round and Qwen3.8 Q2_0 proposes one. The target model checks each proposal before accepting it. The native DeepSeek V4.1 Flash baseline runs with MTP off. [Qwen MTP bridge](experiments/qwen38-q2/native/mtp/bridge.cpp)

**Experimental Metal command replay.** Qwen3.6 BF16 uses FreeToken-metal’s CommandGraph to capture and replay the single-token work of each of its 40 MoE layers. After an 8K prompt, replay improved synchronized decode with fixed input tokens by 7.6–8.1% across two paired benchmarks. Asynchronous generation saw no speedup, so replay stays off by default. Qwen3.8 Q2_0 also tested replaying parts of the decode graph with a Metal indirect command buffer. Its published baseline uses the `rank-single` kernels.

**Experimental routing.** DeepSeek V4.1 Flash tests dropping the lowest-weight expert during prefill alone. Qwen3.6 BF16 tests seven of eight experts during both prefill and decode. Keeping the remaining routing weights unchanged cut Qwen’s end-to-end time by 3.5–3.9% for 8,192 input and 256 output tokens. Mean negative log-likelihood rose by 0.01484 on 835 reference tokens.

## Documentation

| Need | Read |
| --- | --- |
| Prepare models and run inference | [Mac running guide](docs/RUNNING.md) |
| Verify the release and model outputs | [Release verification](docs/REPRODUCING.md) |
| Work on a model track | [Branch and worktree workflow](docs/MODEL_WORKFLOW.zh-CN.md) |
| Find model entry points, script owners and shared dependencies | [Maintenance index](manifests/model-tracks.json) |

### Engine locations by model

| Model | Weights | Primary engine and entry point | Running guide |
| --- | --- | --- | --- |
| DeepSeek-V4.1-Flash-1017 | Native MXFP4/FP8 | `benchmarks/macos/` ([`v41_baseline_run.py`](benchmarks/macos/v41_baseline_run.py)) | [RUNNING.md](docs/RUNNING.md#deepseek-v41-flash-1017) |
| DeepSeek-V4.1-Flash-1017 | GSQ-RCO IQ2_XXS | `experiments/deepseek-v4.1-flash/iq2-xxs/` ([`run.py`](experiments/deepseek-v4.1-flash/iq2-xxs/run.py)) | [GSQ.md](docs/GSQ.md) |
| DeepSeek-V4-Flash-0731 | Native / AWQ | `experiments/deepseek-v4-flash/` ([`run.py`](experiments/deepseek-v4-flash/run.py)) | [RUNNING.md](docs/RUNNING.md#deepseek-v4-flash-0731) |
| DeepSeek-V4-Pro | Native MXFP4/MXFP8 | `experiments/deepseek-v4-pro/` ([`generate.py`](experiments/deepseek-v4-pro/generate.py)) | [RUNNING.md](docs/RUNNING.md#deepseek-v4-pro) |
| GLM-5.3 | Native FP8 / GGUF | `lumi_runtime/` ([`glm53.py`](lumi_runtime/glm53.py)) | [RUNNING.md](docs/RUNNING.md#glm-53) |
| GLM-5.3-Flash | Native FP8 / Mixed Q2 | `scripts/` ([`run_glm53_flash_fp8.py`](scripts/run_glm53_flash_fp8.py), [`run_glm53_flash.py`](scripts/run_glm53_flash.py)) | [RUNNING.md](docs/RUNNING.md#glm-53-flash) |
| Muse Spark Open 816B-A42B | Native NVFP4 | `experiments/muse-spark-nvfp4/` ([`run.py`](experiments/muse-spark-nvfp4/run.py)) | [RUNNING.md](docs/RUNNING.md#muse-spark-open-816b-a42b) |
| Qwen3.6-35B-A3B | BF16 / Affine 4-bit | `experiments/qwen36/` ([`run.py`](experiments/qwen36/run.py)) | [RUNNING.md](docs/RUNNING.md#qwen36-35b-a3b) |
| Qwen3.8-Flash-Next | Native BF16 | `experiments/qwen38-bf16/` ([`generate.py`](experiments/qwen38-bf16/generate.py)) | [RUNNING.md](docs/RUNNING.md#qwen38-flash-next) |
| Qwen3.8-Flash-Next | GSQ-RCO Q2_0 | `experiments/qwen38-q2/` ([`run.py`](experiments/qwen38-q2/run.py)) | [RUNNING.md](docs/RUNNING.md#qwen38-flash-next) |

| Directory | Contents |
| --- | --- |
| `lumi_runtime/` | Shared Metal/C runtime, GLM-5.3 runners and resource guards |
| `experiments/` | Per-model entry points, build scripts, adapters and configurations |
| `benchmarks/macos/` | DeepSeek V4.1 native MLX/oMLX runner, guards and benchmark workloads |
| `scripts/` | GLM-5.3-Flash modules, I/O & tiering helpers, supervision and verification |
| `manifests/` | Pinned revisions, source locks and archive inventory |
| `tests/fixtures/` | Fixed inputs and expected results for model regression checks |
| `docs/` | Model setup, release verification and development guides |
| `work/` | Local-only weights, environments, caches and raw runs; excluded from Git |

## Related projects

- [ESPAxLUMI](https://github.com/DAGroup-PKU/ESPAxLUMI): the parent repository whose frozen inputs and scoring rules are reused in selected experiments.
- [oMLX](https://github.com/jundot/omlx): the inference engine used for the original AWQ reproduction and DeepSeek adaptations.
- [True2456's Flash AWQ checkpoint](https://huggingface.co/True2456/DeepSeek-V4-Flash-0731-AWQ): the model and reference throughput behind the initial reproduction.

Model weights and external dependencies retain their own licenses and access requirements.
