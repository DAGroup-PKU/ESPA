# RTX 5070 Ti performance records

This document preserves the README performance records before the 2026-11-06
5070 Ti table refresh, from revision `6752f3bf309ada5aefb3462d7ef71a2e8c7f2316`.
The 5090 records below preserve the earlier README measurements. Current
V4.1 Flash results are recorded in the
[RTX 5090 Laptop benchmark report](performance-5090-laptop-20261106.md).
Relative asset and documentation links are adjusted for this document.

## Current README data provenance

The compact 5070 Ti tables combine independently measured prefill and decode
results. They do not describe one end-to-end benchmark run. Decode numbers are
retained from the previous README and [40 GiB decode report](decode-v1-40g-results.md).
The replacement prefill numbers are three-run medians from the official
`benchmarks/bench_native_prefill.py`, measured on an RTX 5070 Ti Laptop with
8192 fresh input tokens, 8192-token context capacity, a true 40 GiB expert L2
target, four Torch compute threads and the device's full CUDA-visible capacity
as the GPU weight upper bound. Runtime GPU workspace reserves remain enabled.

| Model | Expert/checkpoint format | Prefill mode | Prefill tok/s (8k) | Retained decode tok/s |
|---|---|---|---:|---:|
| DeepSeek V4.1 Flash | NVFP4 | Source, K6, layer-major sweep | 22.27 | 4.525 |
| DeepSeek V4.1 Flash | NVFP4 | Lossy, K5 | 77.28 | 5.355 |
| DeepSeek V4.1 Flash | GSQ-RCO 2.00 bpw | Source, K6, layer-major sweep | 31.73 | 9.382 |
| DeepSeek V4.1 Flash | GSQ-RCO 2.00 bpw | Lossy, K5 | 544.77 | 10.617 |
| DeepSeek V4 Flash | FP4 / FP8 | Source, K6, layer-major sweep | 60.08 | 5.784 |
| DeepSeek V4 Flash | FP4 / FP8 | Recommended FP8 caches, lossy, K5 | 216.10 | 6.736 |

For V4's NO row, prefill retains source BF16 head/wo_a while the retained decode
measurement uses the existing recommended FP8 head/wo_a caches. The compact
precision label describes the model's FP4/FP8 formats, not an assertion of one
identical dense-precision configuration across the two independent measurements.
The V4 Yes row uses recommended FP8 head/wo_a caches for the new prefill result.
For V4.1, source mode retains the loaded checkpoint's precision; the 2.00 bpw
checkpoint is already quantized. The lossy switch now applies K5 and eligible
approximate acceleration to both prefill and decode. The archived historical
decode tests below applied reduced routing only to decode.

The 40 GiB prefill experiment uses a frozen copy of the same revision with only
resource admission changes: a 4 GiB experimental host floor, measured
MemAvailable admission and unused glibc arena release. Production main retains
its 24 GiB host floor. V4 includes its 512 MiB sweep reservation in the explicit
RAM argument; V4.1 source sweeps have an additional 4 GiB host-workspace allowance.
Actual expert L2 capacities are 39.993 / 39.998 / 39.994 GiB for V4 / NVFP4 /
2.00 bpw after rounding to complete rows. Source sweep matches the original
same-tile scheduling at all 129,280 final-logit values in all nine comparisons.

The 8K workload is newly frozen synthetic English technical text, with identical
token IDs across all three checkpoints. It is not the former temporary 8K
fixture. Raw commands, input IDs, timing reports, source hashes and resource
receipts are retained locally under
`build/prefill-shared-acceleration/40g-8k-pa-20261106/`.

## Archived README Performance section


Decode excludes loading and prefill. Context denotes allocated capacity unless
an actual input length is given. The 5070 Ti Flash results use LUMI's
`bench_native_prefill.py`: 50-token input, 200 synchronized decode forwards per
fresh process, three alternating rounds, and median tok/s. All use 40 GiB L2,
8192-token context capacity, a 10.4 GiB GPU weight budget and prefill chunk 8.
See the [protocol and complete results](decode-v1-40g-results.md).
Columns marked <img src="../assets/lossy-label.svg" width="44" height="20" alt="Lossy">
include the default optimizations and reduce decode routing from six experts to
five; prefill still uses six. This option is off by default and may change output.

The 5090 V4.1 Flash results count the first 200 decode forwards, pooled over two
fresh processes per configuration; steps 41-200 cross a request boundary.
Pro/GLM/Muse use complete 40-token windows and interleaved fresh runs.
Where shown, `disk + copy + classify + other` partitions wall time: `copy` is
exposed host H2D, while asynchronous GPU/DMA waits may appear in `other`.

<a id="deepseek-v41-flash"></a>

<details open>
<summary><h3><img src="../assets/model-icons/deepseek.svg" width="28" height="28" alt=""> DeepSeek-V4.1-Flash-1017</h3></summary>

**RTX 5090 Laptop - 24 GB VRAM**

| Metric | NVFP4 / 140 GiB L2 | NVFP4 / 160 GiB L2 | Official FP8 / 120 GiB L2 |
|---|---|---|---|
| **Decode** | 7.938 tok/s | **8.024 tok/s** | 7.032 tok/s |
| Steady decode, steps 41-200 | 8.671 tok/s | **8.770 tok/s** | 7.589 tok/s |
| First-logits TTFT, requests 1 / 2 / 3 | 4.12 / 2.31 / 1.96 s | 4.12 / 2.38 / 1.98 s | 4.02 / 2.22 / 1.94 s |
| Load, two-run mean | 65.54 s | 72.67 s | 62.41 s |
| Precision | NVFP4 checkpoint, preserved | NVFP4 checkpoint, preserved | FP8 checkpoint, native FP4 experts |
| Context capacity | 8192 tokens | 8192 tokens | 8192 tokens |

<details>
<summary>Detailed measurements</summary>

| Metric | NVFP4 / 140 GiB L2 | NVFP4 / 160 GiB L2 | Official FP8 / 120 GiB L2 |
|---|---|---|---|
| Latency | 125.98 ms/token | **124.63 ms/token** | 142.21 ms/token |
| Actual L2 / slots | 139.798 GiB / 7539 | **159.806 GiB / 8618** | 119.800 GiB / 6842 |
| Decode budget, ms/token | disk 46.54 + copy 1.13 + classify 8.84 + other 69.46 | disk 46.53 + copy 1.11 + classify 8.67 + other 68.31 | disk 46.96 + copy 0.89 + classify 12.03 + other 82.33 |
| Fresh-process repeats, first 200 forwards | Two runs, pooled | Two runs, pooled | 7.025 / 7.039 tok/s; pooled 7.032 |
| GPU weight budget / actual expert L1 | 24 GiB / 715 slots (13.258 GiB) | 24 GiB / 715 slots (13.258 GiB) | 22 GiB / 757 slots (13.255 GiB) |
| H2D normal / with warm fills | 1.855 / 1.998 GiB/token | 1.855 / 1.998 GiB/token | 1.703 / 1.843 GiB/token |
| Peak GPU allocation | 21.545 GiB | 21.545 GiB | 21.540 GiB |
| Expert pool, 40 x 384, top-6 | 18.988 MiB/expert; 284.824 GiB | 18.988 MiB/expert; 284.824 GiB | 17.930 MiB/expert; 268.945 GiB |
| Numerical checks | 218 complete-vocabulary positions/run; max absolute difference 0 | Same | 218 positions/run; max absolute difference 0 against logical source arithmetic |
| Experimental host floor / minimum available RAM | 6 GiB / not separately reported here | 6 GiB / 8.35 GiB | Production 24 GiB floor / 41.90 GiB |

</details>

**RTX 5070 Ti Laptop - 12 GB VRAM**

| Metric | NVFP4 | NVFP4 <img src="../assets/lossy-label.svg" width="44" height="20" alt="Lossy"> | GSQ-RCO 2.00 bpw | GSQ-RCO 2.00 bpw <img src="../assets/lossy-label.svg" width="44" height="20" alt="Lossy"> |
|---|---|---|---|---|
| **Decode, three-run median** | **4.525 tok/s** | **5.355 tok/s** | **9.382 tok/s** | **10.617 tok/s** |
| Engine TTFT, 50-token prompt, median | 12.22 s | 12.19 s | 6.67 s | 6.78 s |
| Load, three-run median | 24.31 s | 24.31 s | 22.49 s | 22.63 s |
| Checkpoint / activations | NVFP4, preserved | NVFP4, preserved | Mixed GGUF / Q8_1 | Mixed GGUF / Q8_1 |
| Routed experts, prefill / decode | 6 / 6 | 6 / 5 | 6 / 6 | 6 / 5 |
| Context capacity | 8192 tokens | 8192 tokens | 8192 tokens | 8192 tokens |

<details>
<summary>Detailed measurements</summary>

| Metric | NVFP4 | NVFP4 <img src="../assets/lossy-label.svg" width="44" height="20" alt="Lossy"> | GSQ-RCO 2.00 bpw | GSQ-RCO 2.00 bpw <img src="../assets/lossy-label.svg" width="44" height="20" alt="Lossy"> |
|---|---|---|---|---|
| Decode, three fresh runs | 4.525 / 4.526 / 4.524 tok/s | 5.348 / 5.355 / 5.359 tok/s | 9.381 / 9.386 / 9.382 tok/s | 10.617 / 10.624 / 10.614 tok/s |
| Actual expert L2 / slots | 39.998 GiB / 2157 | 39.998 GiB / 2157 | 39.994 GiB / 4197 | 39.994 GiB / 4197 |
| Actual expert L1 / slots | 1.187 GiB / 64 | 1.187 GiB / 64 | 4.193 GiB / 440 | 4.193 GiB / 440 |
| Peak worker RSS / minimum available host RAM | 42.363 / 4.981 GiB | 42.389 / 4.954 GiB | 42.312 / 5.170 GiB | 42.339 / 5.117 GiB |
| Experimental host floor | 4 GiB | 4 GiB | 4 GiB | 4 GiB |

</details>

The default NVFP4 and official FP8 paths retain source precision, including
activation rules; official FP8 retains native FP4/E8M0 experts and FP8 Engram.
GSQ-RCO retains the checkpoint's packed weights and Q8_1 activation rules.
The default 5070 Ti paths match main at all 17 tested complete-vocabulary
positions per model; lossy decode is excluded from that parity claim.
The 40 GiB measurements use identical resource adjustments in frozen snapshots;
production host floors remain unchanged. Admitted runs had no worker swap,
system swap growth or OOM; loading attempts stopped by resource guards are
excluded. These short-input tests do not measure 8K-input prefill or HTTP throughput.

</details>

<a id="deepseek-v4-flash-0731"></a>

<details>
<summary><h3><img src="../assets/model-icons/deepseek.svg" width="28" height="28" alt=""> DeepSeek-V4-Flash-0731</h3></summary>

**RTX 5070 Ti Laptop - 12 GB VRAM**

| Metric | Default | Default + <img src="../assets/lossy-label.svg" width="44" height="20" alt="Lossy"> |
|---|---|---|
| **Decode, three-run median** | **5.784 tok/s** | **6.736 tok/s** |
| Engine TTFT, 50-token prompt, median | 7.51 s | 7.66 s |
| Load, three-run median | 20.73 s | 20.63 s |
| Precision | Native FP4 experts / FP8 dense/head/wo_a caches | Same weight caches; approximate decode |
| Routed experts, prefill / decode | 6 / 6 | 6 / 5 |
| Context capacity | 8192 tokens | 8192 tokens |

<details>
<summary>Detailed measurements</summary>

| Metric | Default | Default + <img src="../assets/lossy-label.svg" width="44" height="20" alt="Lossy"> |
|---|---|---|
| Decode, three fresh runs | 5.786 / 5.781 / 5.784 tok/s | 6.736 / 6.743 / 6.712 tok/s |
| Actual expert L2 / slots | 39.993 GiB / 3212 | 39.993 GiB / 3212 |
| Actual expert L1 / slots | 0.797 GiB / 64 | 0.797 GiB / 64 |
| Peak worker RSS / minimum available host RAM | 43.256 / 4.354 GiB | 43.270 / 4.281 GiB |
| Experimental host floor | 4 GiB; production defaults unchanged | Same |
| Architecture | 43 layers, 256 routed experts | Same |

</details>

Both columns use the same 40 GiB L2 protocol and existing recommended precision,
including FP8 head/wo_a caches. Default decode adds no approximation relative to
that runtime precision and matches main at all 17 tested complete-vocabulary
positions; this is not an independent original-weight parity claim.
Lossy decode keeps five of the six routed experts and may change output.
See the [complete measurements and resource checks](decode-v1-40g-results.md).

</details>

<a id="deepseek-v4-pro-16t-total--49b-active"></a>

<details>
<summary><h3><img src="../assets/model-icons/deepseek.svg" width="28" height="28" alt=""> DeepSeek-V4-Pro (1.6T total / 49B active)</h3></summary>

**RTX 5090 Laptop - 24 GB VRAM**

| Metric | 120 GiB L2 | 160 GiB L2 |
|---|---|---|
| **Decode** | 1.82 tok/s | **1.97 tok/s** |
| Reference TTFT, 462-token prompt (one reported result) | 74 s | Same reference result |
| Precision | FP4/FP8 dense cache / FP4 experts | FP4/FP8 dense cache / FP4 experts |
| L1 / context capacity | 88 slots / 16K tokens | 88 slots / 16K tokens |

<details>
<summary>Detailed measurements</summary>

| Metric | 120 GiB L2 | 160 GiB L2 |
|---|---|---|
| Latency | 549 ms/token | **507 ms/token** |
| L2 slots / coverage | 3618 / 15.4% | 4842 / 20.7% |
| Decode budget, ms/token | disk 290 + copy 171 + classify 23 + other 64 | disk 243 + copy 178 + classify 23 + other 64 |
| Expert pool | 61 x 384 experts; 33.5 MiB/expert; 766 GiB | Same |

</details>

Routed experts retain native FP4; selected dense projections use a runtime FP4
cache. Layer graphs and anchored caches overlap compute, reads and transfers.
Increasing L2 from 120 to 160 GiB raises the hit rate from 65.7% to 70.2% and cuts
SSD time by 16%; unchanged L1 leaves H2D time similar.

</details>

<a id="glm-53-753b-total--40b-active"></a>

<details>
<summary><h3><img src="../assets/model-icons/glm.svg" width="28" height="28" alt=""> GLM-5.3 (753B total / 40B active)</h3></summary>

**RTX 5090 Laptop - 24 GB VRAM**

| Metric | 120 GiB L2 | 160 GiB L2 |
|---|---|---|
| **Decode** | 2.04 tok/s | **2.25 tok/s** |
| Prefill TTFT, 443-token prompt | 58.7 s | **58.4 s** |
| Precision | FP8 dense cache / NVFP4 experts | FP8 dense cache / NVFP4 experts |
| L1 / context capacity | 124 slots / 4K tokens | 124 slots / 4K tokens |

<details>
<summary>Detailed measurements</summary>

| Metric | 120 GiB L2 | 160 GiB L2 |
|---|---|---|
| Latency | 489 ms/token | **445 ms/token** |
| L2 slots / coverage | 6062 / 31.6% | 8083 / 42.1% |
| Decode budget, ms/token | disk 234 + copy 172 + classify 33 + other 50 | disk 175 + copy 191 + classify 29 + other 50 |
| Resident non-expert weights | 17.9 GiB, block FP8 cache | Same |
| Expert pool | 75 x 256 experts; top-8; 20.3 MiB/expert; 380 GiB | Same |

</details>

The low-VRAM recipe converts dense weights to block FP8, keeps embeddings in
pinned RAM and retains NVFP4 experts. Layer graphs stage attention metadata into
stable buffers; L2 victim ranking uses partitioning instead of a full sort.
These legacy 160 GiB pinned pools require enough free pages at startup.

</details>

<a id="muse-spark-open-816b-total--42b-active"></a>

<details>
<summary><h3><img src="../assets/model-icons/meta.svg" width="28" height="28" alt=""> Muse Spark Open (816B total / 42B active)</h3></summary>

**RTX 5090 Laptop - 24 GB VRAM**

| Metric | Measured |
|---|---|
| **Decode** | **2.164 tok/s** |
| Prefill TTFT, cold 153-token prompt | 33.9 s, mean of two fresh runs |
| Precision | FP4/FP6/FP8 dense / NVFP4+FP8 experts, experimental |
| Context capacity / KV | 2K tokens / 0.484375 GiB |

<details>
<summary>Detailed measurements</summary>

| Metric | Measured |
|---|---|
| Latency | 462.14 ms/token |
| L2 budget / allocation | 164 GiB / 163.989 GiB |
| L2 slots / coverage | 512 FP8 + 5309 NVFP4; all FP8 experts + 34.6% of NVFP4 experts; 38.2% of expert bytes |
| Decode budget, ms/token | disk 135.58 + copy 229.59 + classify 25.42 + other 71.56 |
| Expert pool | 405 GiB NVFP4 (27 MiB/expert) + 24.006 GiB FP8 (48.012 MiB/expert); native BF16/NVFP4 pool 453 GiB |
| Resident dense / L1 slots | 14.87 GiB / 16 FP8 + 237 NVFP4 |
| H2D traffic / peak GPU allocation | 10.350 GiB/token / 22.517 GiB |
| Architecture / graphs | 62 layers, 256 experts, top-8; 124 layer compute graphs |
| Paired FP6 control | 2.074 tok/s, 482.25 ms/token; 16 + 210 L1 slots; mixed gains 4.35% |
| Numerical checks | 6 small generation checks pass; 270/282 greedy agreement; min logits cosine 0.998088; mean KL 0.009241; provisional 0.999 gate fails |
| 16K chat, two short turns | 1.91 / 2.09 tok/s; 16 FP8 + 108 NVFP4 L1 slots; 3.875 GiB KV |

</details>

This optional experiment uses Q FP4, attention gate/O FP6, other dense/head FP8,
and FP8 expert caches for layers 0/61; the other 60 retain NVFP4. Original FTW is
preserved. Its numerical gate fails despite the small generation checks passing;
full-layer FP4 reaches 2.367 tok/s with larger error. The 16K figures are short
chat checks. HTTP serving, prefix-KV reuse and multimodal inference are not connected
to this runner.

</details>
