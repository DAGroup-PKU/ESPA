# Windows ESPA and Qwen3.8 Flash Next validation

This run used the Windows x86_64 port, an RTX 5090 Laptop GPU (24 GB, driver 596.11), an Intel Core Ultra 9 290HX Plus and 191.4 GiB of system RAM. Testing started from main `45e2e4c`. The branch was fast-forwarded to `07c1a7f` during verification. That upstream change updated the README and icons, and the tested runtime manifest stayed identical. Windows used the Ultimate Performance power plan. The source checkpoints were on the external E: drive. The output directory was `C:\Users\lzxcs\Documents\models`.

## What was tested

The browser workspace opened Companion's **Manage models** page. The hardware runs used that page's local plan, convert and load HTTP endpoints. Every chat smoke test selected the loaded FTW from the ESPA catalog, sent a request to ESPA's streaming chat endpoint and checked for text and a completion event. The workspace monitor displayed CPU, memory, disk and GPU samples on this machine. A separate smoke test started ESPA from the packaged Python resources, fetched its workspace and followed the model-manager link.

ESPA starts the Node.js host directly on Windows. Its state directory uses NTFS access controls and a named pipe prevents two hosts from writing the same workspace. The Qwen runtime selects discrete GPU memory on Windows x86_64, preloads registered FTW banks within the Windows physical and commit budgets and passes CUDA's mapped device addresses to GPU readers. Both IQ prefill and decode extensions were built with MSVC/NVCC and exercised on the laptop GPU.

For throughput, PA forwarded a streaming chat request to the same managed model worker. The harness calibrated the input with the token-count endpoint, requested greedy generation and read the completed request's counters from `/v1/stats`. Conversion, model load and prompt construction are outside the reported token rates. The per-model rows use the lossy acceleration setting and a 12,288-token context capacity. RAM and VRAM figures are the worker's configured budgets. Process memory, CUDA contexts and the Windows desktop can consume additional memory.

The final local runtime manifest contains 942 files with SHA-256 `e8105694f403c3bbd39d1e19a354c701beca26e1b32f64c7d436c0c79c3891ee`. The manifest, model-manager receipts, streaming chat events, exact output counts and completed-request counters are retained on the validation machine under `dist/probe/windows-espa-20261125/`. The Windows Node.js ESPA suite passed 148 tests and skipped one legacy desktop process check. The native HTTP and Qwen configuration suite passed 180 tests. The CUDA I/O suite passed 13 tests and skipped three Linux page-cache tests.

## Model-manager runs

The FTW column is the tensor size reported by PA. Conversion time comes from the verified job receipt. Load time is the wait from submission to observed readiness, sampled every five seconds. End-to-end time is the wall time of the 8K/200 streaming request after the model was ready. Five timing prompts ask for an article and use repeated text to reach the exact input length. The Muse timing prompt asks the model to copy a numbered letter from an archive. Qwen has its own three-workload comparison below.

| Model | FTW GiB | Convert s | Load s | RAM / VRAM budget GiB | Prefill tok/s | Decode tok/s | End-to-end s |
|---|---:|---:|---:|---:|---:|---:|---:|
| DeepSeek V4 Flash | 146.65 | 466.9 | 100.6 | 140 / 21.39 | 343.77 | 12.73 | 39.61 |
| DeepSeek V4.1 Flash 2.00 bpw | 255.11 | 586.2 | 110.6 | 132.9 / 22.48 | 1,065.84 | 16.16 | 20.17 |
| DeepSeek V4.1 Flash NVFP4 | 399.57 | 1,002.1 | 125.5 | 133 / 22.48 | 201.62 | 7.59 | 67.00 |
| DeepSeek V4.1 Flash official FP8 | 475.24 | 1,009.9 | 110.5 | 133.4 / 22.48 | 511.13 | 8.09 | 40.80 |
| GLM-5.3 NVFP4 | 414.66 | 1,210.0 | 120.5 | 112 / 21.39 | 69.49 | 1.88 | 224.14 |
| Muse Spark Open NVFP4 / BF16 | 496.41 | 946.8 | 105.5 | 133.1 / 22.48 | 83.32 | 2.05 | 195.76 |

All seven checkpoints returned the requested `Hello from Windows.` in a separate ESPA chat. Muse automatically generated the FP8 expert sidecar during its first conversion. Its timing row counts 200 generated tokens. On both the archive copy and article prompts, the public stream reached its 200-token limit with no visible answer text. The article run used 133 GiB RAM, consumed 8,192 fresh input tokens and recorded 108.50 / 2.04 tok/s. Short-chat success and token throughput are separate checks.

A separate long ESPA chat asked Muse to return an exact phrase after reading an archive. Including ESPA's message formatting, the worker counted 8,818 fresh input tokens and 74 output tokens. ESPA displayed the requested `Hello from Windows.` and completed the turn in 145.42 seconds.

One immediate Muse unload and reload saw Windows report only 62.6 GiB of available commit. PA consequently assigned 6.7 GiB RAM to the model, and the same archive copy measured 63.26 / 0.55 tok/s. After host memory recovered, the automatic plan returned to 133.1 GiB. The monitor also produced live readings during the full-budget article run, including 152.55 GiB system RAM in use and 90% GPU utilization.

The historical Windows PA runs of V4 Flash and V4.1 Flash 2.00 bpw, NVFP4 and FP8 gave respectively 280.20 / 13.24, 839.78 / 16.16, 177.85 / 7.37 and 381.72 / 7.83 tok/s. In the current runs, all four DeepSeek prefill rates are higher and decode is within 4% of those earlier Windows rates. The README's discrete Linux DeepSeek, GLM and Muse decode columns measure 200 forward steps after a short prompt. The Windows rows above generate 200 tokens after an 8,192-token prompt with PA-chosen budgets. Ratios across those protocols do not isolate an OS performance difference. [Historical Windows PA results](windows-native-strategy-validation-20261107.md) · [Linux benchmark protocol](../README.md#performance)

Against the README's 160G/24G Linux 8K prefill measurements, Windows V4.1 Flash 2.00 bpw, NVFP4 and FP8 reached 118%, 128% and 157%. V4 Flash reached 65%, GLM-5.3 reached 77% and Muse reached 131%. The earlier Windows 8K/200 results for GLM and Muse were 45.04 / 1.75 and 59.01 / 2.07 tok/s respectively. [Earlier Windows 8K/200 runs](windows-multimodel-long-context-20261108.md)

## Qwen3.8 Flash Next

The external checkpoint was the mixed IQ3_S GGUF. PA used its accompanying Hugging Face config and tokenizer to convert 77.87 GiB of tensor data. Conversion and ordinary inference work offline. The base source did not include the optional Q2_0 MTP draft. For the MTP comparison, the stock draft tensors were supplied separately. The dense data SHA-256 was `c724dc0b0822ada5d2977bf5bde821605feabaa64ea2e0045b67ca656329070a` and the packed experts SHA-256 was `a22206a4d74eafbf31063a84610292535fb3b49af9a339963817fd04aed81e4d`. [Draft packaging notes](https://huggingface.co/SC117/Qwen3.8-Flash-Next-GSQ-RCO-abliterated-GGUF/blob/6d478499055b4a763ee7fa80ab3668df21b534f8/strata/README.md)

The Qwen comparison uses 80 GiB RAM and 22 GiB VRAM. Each request consumes 8,192 fresh tokens and generates 200 tokens from that history. Each corpus has three distinct requests. The Windows requests for each configuration run against one loaded worker after a short chat, so compiled kernels and host DMA metadata can persist between requests. All timed responses reported zero cached prompt tokens. The standard text, technical reading and bilingual retrieval fixtures were generated locally. The published Linux range uses the same lengths and workload categories. The original Linux prompts were unavailable. Its medians span 3,088–3,570 tok/s prefill and 117.8–145.6 tok/s decode. Even the low ends require 2,624.8 and 100.13 tok/s respectively to meet an 85% threshold. [Linux reference](../README.md#qwen38-flash-next-linux)

PA converted the checkpoint in 129.3 seconds. In the final timed series the worker was ready after 65.4 seconds for single-token decode and 100.6 seconds with the MTP draft.

With the lossy checkbox left off and no memory settings changed, PA selected 77.9 GiB RAM, 22.48 GiB VRAM and an 8,192-token context. The source-precision worker became ready in 100.5 seconds and returned the expected reply through ESPA. A separate 256-input/32-output request with zero cached tokens measured 43.07 tok/s prefill, 9.62 tok/s decode and 9.27 seconds end to end. This short default-mode check uses a different workload from the 8K/200 comparison.

The optional MTP mode uses the draft under the FTW's `mtp` directory or the directory specified by `LUMI_QWEN_MTP_DIR`. The tested draft pack supplies `dense.txt`, `dense.bin` and `mtp-q2_0.gguf`. A pack can also supply its own `draft_vocab.bin`. For the Windows compact MTP path, LUMI bundles the upstream multilingual vocabulary (106,299 token IDs) to support CUDA Graph replay when the pack omits this file. The target model still verifies the draft's proposals. [Upstream vocabulary](https://github.com/Niko1221/Strata/blob/58ee3227720629ff2e41d640165ebe89c880dfef/terminal/data/draft_vocab.bin)

| Workload (median of 3) | Single-token prefill | Single-token decode | MTP prefill | MTP decode |
|---|---:|---:|---:|---:|
| Standard text | 2,764.15 | 49.84 | 3,020.36 | 38.89 |
| Technical reading | 2,757.76 | 51.14 | 3,043.89 | 34.40 |
| Bilingual retrieval | 2,767.10 | 47.63 | 2,964.76 | 38.95 |

All rates are tok/s. MTP prefill reached 96.0–98.6% of the **low end** of the published Linux range. MTP decode reached 29.2–33.1% of the Linux low end. The faster Windows single-token decode reached 40.4–43.4%. The Windows port therefore fails the 85% decode criterion even against the slowest reported Linux median.

In one 200-token technical-reading response, MTP proposed 207 draft tokens, accepted 108 and rolled back 64 of its 92 verification rounds. The verifier replayed the draft CUDA Graphs 548 times in that response. This confirms that speculative decoding actually ran. On this laptop, leaving the optional draft out of the FTW gave the faster end-to-end result in all three workloads.

On technical reading, the first nine-run MTP series gave 1,329.52 tok/s prefill and 31.63 tok/s decode. Reusing the immutable source DMA plan, using the native prefill tile size and sampling PA memory telemetry less frequently raised the next series to 3,007.26 tok/s prefill. The final build also submits registered cache misses in groups and uses the packaged draft vocabulary. Its technical-reading verifier replayed the draft CUDA Graphs 548–578 times per request. Changes in draft acceptance and separately generated prompts prevent attributing the entire speed difference to any one change.

For the third single-token technical request in each series, the store's registered host-DMA counter increased by the same 12.06 GiB. Batching reduced submissions for those transfers from 18,293 to 145. The three-run technical decode median rose from 47.46 to 51.14 tok/s. This counter covers the store's registered transfers and excludes transfers independently issued by the IQ expert kernels.

### Windows MTP decode follow-up

The follow-up used the same RTX 5090 Laptop, IQ3_S FTW, Q2_0 draft, 80 GiB host weight budget, 22 GiB VRAM budget and 12,288-token context. ESPA opened the model manager, PA loaded the model, and ESPA returned a streamed chat reply. Each of the nine timed PA requests then processed 8,192 fresh tokens and streamed 200 output tokens. The worker stayed loaded across the three workloads. Each cell is a three-request median. The release and follow-up PA series use distinct prompts drawn from the same workload templates.

| Workload | Release decode (tok/s) | Updated decode (tok/s) | Updated prefill (tok/s) | Time to first token (s) | End to end (s) |
|---|---:|---:|---:|---:|---:|
| Standard text | 38.89 | 48.55 | 3,036 | 2.86 | 6.89 |
| Technical reading | 34.40 | 50.49 | 2,985 | 2.91 | 6.69 |
| Bilingual retrieval | 38.95 | 52.49 | 3,165 | 2.74 | 6.47 |

Windows decode reached 41.2–44.6% of the published Linux floor of 117.8 tok/s. All three prefill medians cleared 85% of the Linux prefill floor of 3,088 tok/s. The Linux prompts and per-request traces were unavailable for a same-token Linux comparison.

The verifier now stages the current QSA positions and KV destinations before replaying the long-context layer graphs. The PLE lookup and its rollback record run before the rest of that layer. Writable expert slots fill on demand and retain their expert identities across requests while the same cache allocation survives. The draft keeps the target residual needed for the next step and reuses K/V storage for uncommitted proposals. The runtime also reuses its verifier stream and keeps the graph allocator pools alive for the loaded model.

A separate fixed-prompt comparison ran the PA worker's generation code directly on the GPU. The first 8K request increased from 12.21 to 44.02 tok/s after a short chat warm-up. For subsequent requests, the release median was 38.36 tok/s over four runs. The updated median was 54.03 tok/s over 24 runs. All 25 updated requests produced the same 200 token IDs as the release, with 107 accepted proposals in 93 verification rounds. The optimizer kept the original ten routed experts. From request two through request 25, PyTorch reported 20,080.35 MiB allocated and 21,770 MiB reserved after every response. An earlier release stress run exhausted the allocator on request eight.

The same worker then processed one distinct prompt from each of the three PA workloads, bringing the continuous run to 28 requests. Replaying those three prompts on a separate checkout of release commit `1d4148b` reproduced every output token ID, the accepted draft counts and the verification round counts. The warm fixed-prompt run still staged a median of 25.38 GiB of expert weights per 200 output tokens.

On a compute trace of a four-row verification replay, packed expert projections and their weight fills took 17.86 ms summed across 48 layers. Dense projection calls took 13.30 ms, including work on the shared-expert stream that can overlap routed work. In a separate same-prompt trial, issuing a standalone staging kernel before each packed expert projection yielded 47.6 tok/s on warm runs, compared with about 50 tok/s when each projection filled its own missing tiles.

The following GPU regression run in the Windows CUDA build environment passed 672 tests and skipped two.

```powershell
.venv\Scripts\python.exe -B -m pytest tests/models/qwen4_exp/test_mtp_target.py tests/models/qwen4_exp/test_uma_runtime.py tests/models/qwen4_exp/test_gguf.py tests/models/qwen4_exp/test_ready_routed_graph.py -q --disable-warnings --basetemp=dist/probe/qwen-opt/pytest-frozen --maxfail=8
```

### Qwen target verification on Windows, November 26

The Linux release commit `74f039d` and the Windows runtime share the batched IQ expert kernels,
the Q2 draft, and the target's accept/rollback logic. In that Linux snapshot the graph capture
condition covers GDN layers without PLE. The Windows path also stages long-context QSA inputs,
performs the PLE lookup before the captured layer group, and can reuse expert slots across
requests. The Linux release gives workload throughput ranges. Its launch command, accepted
draft counts and per-stage timings are unavailable. [Linux release](https://github.com/204265271/LUMI/releases/tag/engine-preview-linux-qwen38-20261125)

With the updated cache policy on the Windows GPU, switching only graph coverage on the fixed
technical prompt isolated the effect of that code difference. The Linux source's capture
condition covered 35 layers and took 3.099 seconds in the verifier (50.19 tok/s overall).
The Windows path covered all 48 layers and took 2.695 seconds (55.72 tok/s overall).
Both cases used 89 verification rounds and matched the reference token IDs. These are medians
of three warm requests per configuration in one Windows worker.

On Windows, GPU route traces of three fixed 8K/200 requests showed 30.96, 29.79 and 26.30 GiB
of expert weights staged for standard text, technical reading and retrieval respectively. The
new eviction rule gives briefly higher priority to experts reused across verification rounds or
selected by several rows in a round. Priority expires with the verification clock and the
extension is capped at 24 rounds. Each row uses ten experts within the 22 GiB device budget.
The setting applies to Windows verification windows of two through four rows.

Both builds loaded the same IQ3_S FTW and Q2_0 MTP pack through PA, with an 80 GiB host budget,
a 22 GiB device budget and a context limit of 12,288. Each deployment ran an ESPA chat and
three distinct prompts per workload, with 8,192 fresh input tokens and 200 output tokens each.
Two rounds reversed build order. The table gives medians over six requests per build per workload.
The control uses the preceding Windows optimization with the original eviction rule.

| Workload | Control decode (tok/s) | Updated decode (tok/s) | Expert GiB staged, control / updated | Updated prefill (tok/s) | Updated end to end (s) |
|---|---:|---:|---:|---:|---:|
| Standard text | 51.87 | 50.87 | 30.27 / 28.81 | 3,040 | 6.70 |
| Technical reading | 49.34 | 50.63 | 29.80 / 27.87 | 3,105 | 6.69 |
| Bilingual retrieval | 52.46 | 53.92 | 25.46 / 23.29 | 3,042 | 6.55 |

Full streamed output hashes, accepted draft counts and verification rounds matched across all
36 PA requests when paired by prompt. A separate worker alternated eviction rules on one fixed
prompt per workload, with four measured runs of each rule. Median target verification time per
200 tokens fell from 2.987 to 2.974 seconds for standard text, 2.878 to 2.818 for technical
reading and 2.946 to 2.878 for retrieval. Each run matched the reference sequence of 200 token IDs.
The minimum 85% target from the published Linux range is 100.13 tok/s.

Separate trials varied the fraction of writable expert slots and the scheduling of the native
GPU projections. Switching slot fractions repeatedly on one loaded model exhausted the arena
on one experimental request. The PA measurements above used the original 95% writable setting
throughout. Early down-weight staging and the two alternative projection kernels did not show
a consistent throughput gain.

Local PA measurement commands were `python dist/probe/qwen-opt/verify_pa.py protected-pa` and
`python dist/probe/qwen-opt/verify_pa.py original-pa` in the Windows CUDA development environment.
The reverse-order deployments used the same commands with a `-2` suffix on the run labels.
The four Qwen regression suites listed above passed 673 tests and skipped two on this build,
including a GPU test that checks admission, temporary protection and later eviction.

### Qwen on the same laptop under WSL2

Ubuntu 26.04 under WSL2 used the Windows laptop's RTX 5090 and driver 596.11, PyTorch
2.11.0+cu130, Triton 3.6.0 and FlashInfer 0.6.18. The Linux reader registered all ten
FTW shards directly from `/mnt/c/Users/lzxcs/Documents/models` (83,607,552,000 bytes,
77.87 GiB). The Q2 MTP files also came from that mount. The Linux virtual disk held
source and compiler caches. The worker budgets were 80 GiB host and 22 GiB device.

The unmodified Linux release `74f039d` hit a CUDA illegal address while loading the
MTP vocabulary. In a separate 1 MiB DMA test on WSL, passing the CPU address reproduced
the fault. Passing the CUDA-mapped address copied every byte correctly. The branch's
existing registered-memory reader already uses the mapped address.

After the address fix the model loaded, but the first Qwen attention layer exposed a
second issue. FlashInfer expected its RMSNorm scale to have the same BF16 dtype as
the activations. Qwen restores these scales in FP32. The shared per-head Gemma norm
now dispatches this mixed-dtype case to the existing Triton kernel, preserving the FP32
scale. The GPU regression failed on the release and passed with the fix for both
out-of-place and in-place normalization.

The first 8K request also exposed an omitted 520 MiB reservation for the optional
106,299-row draft vocabulary. With the release's compact MTP budget, an intermediate
320 MiB allocation failed. Including the vocabulary in the 22 GiB budget allowed
all three workloads to complete. Compact MTP now makes this reservation on Linux
when the draft pack provides its own vocabulary.

On Windows, PyTorch dispatched the draft's 24 query heads and two KV heads to its
math SDPA backend. With 8,193 BF16 keys of width 256, a single call took 1.543 ms.
LUMI's grouped split-K kernel took 0.059 ms, but changed the technical prompt's
generated token sequence. A second implementation retains one FP32 key and value
matrix per KV head and shares them across twelve independent query reductions.
It took 0.213 ms at 8,193 keys and matched the math backend element for element at
257, 2,049, 8,193, 8,293 and 8,389 keys in the isolated test.

All rows below used the PA worker's generation method, the same three fixed prompts,
8,192 fresh input tokens and 200 greedily generated tokens. Each cell is the median of
three warm runs. The WSL release column uses the computation from `74f039d` with the
address, norm and vocabulary-budget fixes above. The WSL aligned column enables the
branch's 48-layer verification graphs, reusable expert slots and Windows cache policy
in an isolated Linux test build. Both WSL builds generated the same tokens for each
prompt. Across operating systems the generated sequences differed.

| Workload | WSL release decode | WSL aligned prefill / decode | Windows prefill / decode, updated | Windows decode, previous | Windows decode gain | Windows / WSL aligned decode |
|---|---:|---:|---:|---:|---:|---:|
| Standard text | 41.28 | 3,011 / 64.98 | 3,031 / 57.21 | 52.87 | 8.2% | 88.0% |
| Technical reading | 41.44 | 3,061 / 61.80 | 2,848 / 60.14 | 55.24 | 8.9% | 97.3% |
| Bilingual retrieval | 44.98 | 3,065 / 67.62 | 3,122 / 56.76 | 51.35 | 10.5% | 84.0% |

Throughput is in tok/s. The Windows implementation preserved every proposal window,
commit length and generated token ID in all 13 full-length requests, including the
warm-up and uninstrumented checks. On the WSL release run the reader reported zero
disk reads during inference.

To measure the effect of differing generations, a second WSL run replayed the exact
Windows trial IDs and commit lengths. It still ran the real draft and target computations.
The following times cover all 200 tokens. The WSL replay throughput is a diagnostic
for fixed work. Natural generation on WSL took 90, 82 and 83 rounds respectively.

| Workload | Windows rounds | Draft seconds, Windows before / after / WSL replay | Target seconds, Windows before / after / WSL replay | WSL replay tok/s | Updated Windows / replay |
|---|---:|---:|---:|---:|---:|
| Standard text | 89 | 0.814 / 0.489 / 0.402 | 2.878 / 2.907 / 2.787 | 61.08 | 93.7% |
| Technical reading | 89 | 0.803 / 0.481 / 0.396 | 2.729 / 2.745 / 2.655 | 63.65 | 94.5% |
| Bilingual retrieval | 101 | 0.930 / 0.555 / 0.451 | 2.865 / 2.864 / 2.754 | 60.63 | 93.6% |

Before the change, draft time accounted for approximately 80–85% of the difference
in total decode time on the fixed windows. The published native-Linux range remains
117.8–145.6 tok/s. Its 85% lower-bound target is 100.13 tok/s, above all the same-laptop
measurements here. The native benchmark's original prompts and traces remain unavailable.

Local benchmark inputs, traces and JSON results are under `dist/probe/qwen-opt/`.
The WSL runner labels were `linux-fixed-budget`, `matched` and `matched-replay`.
The example below runs the aligned native worker after building the extensions and
preparing the scratch source with `wsl-run.sh build` and `wsl-source.py`.

```sh
systemd-run --user --wait --pipe --collect -p MemoryHigh=118G -p MemoryMax=136G -p MemorySwapMax=0 bash /mnt/c/Users/lzxcs/Documents/projects/LUMI/dist/probe/qwen-opt/wsl-run.sh bench matched
```

On Windows, `dist\probe\qwen-opt\windows-stages.cmd fast` ran the updated worker
and the focused GPU regression suite (36 passed, three skipped).

The public Windows PA path also loaded the model and completed an ESPA chat. A
separate run of `python dist/probe/qwen-opt/verify_pa.py shared-kv-pa` sent three
distinct streaming requests per workload. All nine matched the corresponding
pre-change PA content and reasoning hashes, accepted-draft counts and verification
round counts. Each processed 8,192 fresh input tokens and returned 200 output tokens.

| PA workload | Prefill (tok/s) | Decode (tok/s) | End to end (s) |
|---|---:|---:|---:|
| Standard text | 2,984 | 58.83 | 6.22 |
| Technical reading | 3,046 | 55.97 | 6.33 |
| Bilingual retrieval | 3,161 | 58.15 | 6.11 |

Windows PA reported 19.61 GiB of live PyTorch CUDA allocations after each request.
The WSL aligned replay reported 19.61 GiB live and up to 21.41 GiB reserved by the
CUDA allocator. Its systemd service peaked at 83.2 GiB of host memory. PA and the
WSL workers released the model after measurement.

### Qwen decode path audit on the same laptop

The acceptance threshold uses the published native Linux throughput of 117.8–145.6 tok/s.
Its 85% range is 100.13–123.76 tok/s. The Linux release tag points to `45e2e4c`.
Within `models/qwen4_exp`, it differs from `74f039d` in the long-context memory reserve
and prefill sweep limit. Neither revision publishes the original three prompts, accepted draft counts
or per-stage times for the README run. [Native Linux benchmark](../README.md#qwen38-flash-next-linux)

WSL2 read the existing IQ3_S FTW from the Windows volume. The model registered
77.87 GiB of host weights. Its reader made zero disk reads in every timed request.
The PA worker ran the packed Q2_0 draft with lookahead three and the batched IQ/A8
target with journaled rollback, ten routed experts and 48 retained layers. Each
workload below used the same 8,192 fresh input tokens three times and generated
200 tokens per request. Stage times are wall times at the draft and target boundaries.

| WSL2 workload | Decode (tok/s) | Draft accepted / proposed | Verification rounds | Draft (s) | Target (s) | Expert data staged from RAM (GiB) |
|---|---:|---:|---:|---:|---:|---:|
| Standard text | 65.96 | 110 / 219 | 90 | 0.406 | 2.541 | 22.57 |
| Technical reading | 60.08 | 118 / 195 | 82 | 0.389 | 2.851 | 31.90 |
| Bilingual retrieval | 68.55 | 117 / 207 | 83 | 0.374 | 2.460 | 22.35 |

The verifier accounted for 84–86% of decode time. Even its fastest median exceeded
the 1.997 seconds available for all 200 output tokens at the 85% floor. The device
cache supplied both fixed experts and recently used experts. Each request still
needed 35,376–50,472 cold projection fills (range of workload medians). The target
timings include both projection compute and weight traffic. In table order, the
draft replayed its CUDA Graphs 538 / 488 / 490 times and the batched target
replayed its layer graphs 176 / 160 / 160 times. The host process and its children
peaked at 81.2 GiB in the WSL systemd unit, with zero swap.

Two real-generation controls exercised the same WSL worker. Always submitting the
three available draft tokens produced 65.83 / 59.31 / 70.79 tok/s in table order.
Reducing batched target routing to nine experts produced 60.00 / 61.75 / 67.93 tok/s.
The latter moved 19.57 / 24.62 / 18.70 GiB but needed 93 / 91 / 86 verification
rounds. It also changed the output tokens. The WSL control retained ten experts
and the draft's confidence cutoff of 0.5.

#### Windows PA target routing

Windows PA now retains the strongest nine of the checkpoint's ten selected experts
when lossy IQ acceleration and the Q2 MTP draft are both active. Prefill and draft
use ten. The batched verifier packs only the nine selected routes. The singleton
CUDA Graph has ten pointer slots and masks the discarded weight before combining
the outputs. Both paths renormalize the retained weights. The PA policy and the
per-generation MTP report expose the target and draft widths.
For both public PA series, a temporary `mtp` junction inside the IQ3_S FTW pointed
to the existing `C:\Users\lzxcs\Documents\models\Qwen3.8-Flash-Next-MTP` pack.
PA also accepts this path in `LUMI_QWEN_MTP_DIR`. It needs the draft pack to
reproduce these speculative decode measurements.

The following paired measurements alternated the ten- and nine-expert targets in
one Windows PA worker, using the same 8K prompt per workload and three repetitions
for each configuration. Both runs used the same IQ/A8 kernels, MTP draft,
confidence threshold and memory budget. All requests had zero prefix-cache hits.

| Windows fixed prompt | Decode, 10 / 9 experts (tok/s) | Rounds, 10 / 9 | Target time, 10 / 9 (s) | Staged from RAM, 10 / 9 (GiB) |
|---|---:|---:|---:|---:|
| Standard text | 58.27 / 58.19 | 89 / 97 | 2.863 / 2.816 | 29.09 / 23.87 |
| Technical reading | 60.78 / 61.78 | 89 / 90 | 2.726 / 2.651 | 25.92 / 20.56 |
| Bilingual retrieval | 56.64 / 67.86 | 101 / 88 | 2.884 / 2.396 | 24.22 / 17.59 |

The retrieval gain was 19.8%. The target both moved fewer bytes and needed fewer
rounds for the changed continuation. On standard text, eight additional verification
rounds absorbed the transfer savings. Each mode reproduced its own token IDs in
all three repetitions. Output quality beyond the chat smoke test was not scored.
Local per-request records are in `dist/probe/qwen-opt/matched-path-audit.json` and
`dist/probe/qwen-opt/windows-production-compare.json`.

The final public PA runs used three distinct prompts in each category with the
same seeds as the earlier ten-expert PA series. The table shows three-run medians.

| Windows PA workload | Final prefill (tok/s) | Previous / final decode (tok/s) | Decode change | Final end to end (s) | Final staged (GiB) |
|---|---:|---:|---:|---:|---:|
| Standard text | 2,982 | 58.83 / 56.45 | -4.0% | 6.36 | 23.67 |
| Technical reading | 3,048 | 55.97 / 59.10 | +5.6% | 6.14 | 22.08 |
| Bilingual retrieval | 3,111 | 58.15 / 62.89 | +8.2% | 5.91 | 21.16 |

All nine requests streamed 200 output tokens after 8,192 fresh input tokens. A
repeat of the nine-expert series reproduced all nine streamed content and reasoning
hashes, accepted draft counts and verification round counts. The model returned
“Hello from Windows.” through ESPA. A one-token PA request took the singleton
route across all 48 layers. PA statistics agreed with the executed target and draft
widths. Live CUDA allocations were 19.61 GiB with up to 21.30 GiB reserved. PA
unloaded the model after testing. Receipts are in
`dist/probe/qwen-opt/path-frozen-pa-runs.json` and `path-frozen-single.json`.

## Checkpoints outside the timed set

| Checkpoint | PA result |
|---|---|
| DeepSeek V4 Pro | Conversion preflight required 847.60 GiB on C:. This exceeded the available space even with the local FTWs removed. |
| GLM-5.3-Flash NVFP4 | Conversion preflight returned `unsupported_model`. Its `glm5_next` architecture differs from the supported GLM-5.3 checkpoint. |
| Qwen3.6-35B-A3B NVFP4 | Conversion preflight returned `unsupported_model`. |
| Qwen3.8-Flash-Next NVFP4 | Conversion preflight returned `qwen38_iq3s_gguf_required`. The Qwen3.8 FTW converter accepts the mixed IQ3_S GGUF. |
