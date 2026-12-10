# RTX 5090 Laptop: GLM-5.3 measurements (2026-11-07)

These are twelve completed, independently audited benchmark processes: three fresh runs for each K8/K7 and prefill/decode combination. They replace the historical GLM table in the README. Four separate main-code controls have one observation each and are excluded from the formal medians, as are qualification runs and failed setup or diagnostic attempts.

## Results

| Phase | Routing | Run 1 tok/s | Run 2 tok/s | Run 3 tok/s | Median tok/s | Median measured seconds |
|---|---|---:|---:|---:|---:|---:|
| 8192-token prefill | K8 (NO) | 62.726594 | 62.781720 | 62.837417 | 62.781720 | 130.483842 |
| 8192-token prefill | K7 (lossy) | 88.968143 | 90.762577 | 90.609534 | 90.609534 | 90.409912 |
| 200-step decode | K8 (NO) | 2.011699 | 2.014194 | 2.021739 | 2.014194 | 99.295288 |
| 200-step decode | K7 (lossy) | 2.311748 | 2.310386 | 2.320727 | 2.311748 | 86.514619 |

Prefill wall times by run are 130.598514 / 130.483842 / 130.368185 seconds for K8 and 92.077903 / 90.257464 / 90.409912 seconds for K7. Decode seconds sum the 200 synchronized forward spans. The separate whole-loop decode medians, including loop bookkeeping, are 2.014160 tok/s for K8 and 2.311700 tok/s for K7.

## Precision convention

The README labels the user-accepted K8 baseline NO: 481 source BF16 dense matrices use the existing block-FP8 resident fallback. Source leading FP8 MLP weights and activation scales are retained, routed experts retain native NVFP4 with FP32 per-row global scales, and selected MLA/indexer tensors remain BF16. This convention does not assert bitwise original-checkpoint precision or broad accuracy parity.

This optimization adds no further weight quantization. K8 keeps all eight routes and the existing inline BF16 TensorCore expert path. Explicit lossy K7 removes the lowest route with the existing mass-preserving rescaling and enables the qualified bounded BF16 GEMM and overlapped transfer paths. Both modes use the native decode graphs described below.

## Hardware and cache budgets

- GPU: NVIDIA GeForce RTX 5090 Laptop, 24 GB class; PyTorch reports 23.421692 GiB device capacity. Driver 595.99.02, PyTorch 2.11.0+cu130, CUDA build 13.0.
- CPU: Intel Core Ultra 9 290HX Plus; host RAM 183.878 GiB; FTW weights reside on the PCIe 5.0 NVMe volume mounted at `/mnt/models`.
- Checkpoint: `nvidia/GLM-5.3-NVFP4`, converted from the local `GLM-5.3-NVFP4` source directory. Native FTW format is `nvfp4_f32`: 79 shards, 445232885760 bytes (414.655437 GiB), with 59262 tensor entries.

| Resource | Prefill | Decode |
|---|---|---|
| Allocated KV capacity | 8192 tokens | 8192 tokens |
| Actual input / work | 8192 fresh tokens | 60-token prompt + 200 teacher forwards |
| Prefill capacity | 2048 tokens per tile | 8-token prompt chunks |
| Workspace | 2.6 GiB | 0.75 GiB |
| Extra graph reserve | None | 0.25 GiB |
| Actual expert L1 | 28 slots | 108 slots |
| GPU margin | 1 GiB | 1 GiB |
| Expert L2 | 8075 rows, 159.994316 GiB | Same |

The 160 GiB net expert budget is rounded down to 8075 complete rows of 21274624 bytes, totaling 171792588800 bytes. The full model has 19200 expert rows, so the cache is partial and SSD misses remain inside timing. There is no full-pool preload. The RAM constructor argument is 161.7724609375 GiB, including the host embedding allowance. L1 maximizes complete slots under each phase's measured free VRAM and explicit reserves.

This benchmark used an explicitly approved isolated 8 GiB available-memory floor. The worker contract is 169 GiB with a 173 GiB / 64 MiB cgroup memory/swap ceiling; its persistent controller has a 175 GiB ceiling. Registered pinned allocation, native disk reading, clean-file page-cache advice and two-phase host admission are recorded in the resource overlay. These are experiment settings, not lower public production safety defaults.

## Timing and startup protocol

Each process loads the model and runs the constructor expert-profile step. Prefill then uses a short public 60-token prompt and two teacher warmup forwards, resets KV, and measures exactly 8192 frozen fresh corpus token IDs. Layer-major sweep processes four 2048-token tiles; this is an 8K prompt, not a 2K prompt. One complete fresh prefill forward is timed per process.

Decode first performs token-0/position-0 graph warmup and capture: two real transformer passes without the final head, followed by KV reset. It then runs the same public 60-token prompt and two teacher warmup forwards, resets KV again, and measures exactly 200 frozen teacher tokens. Expert cache warmth from setup is retained and recorded. Prefill has no graph warm/capture passes.

The headline decode rate is 200 divided by the sum of synchronized forward durations. Model loading, graph capture, prompt prefill, sampling and final serialization are outside those spans. No per-step logits trace is downloaded. Final-logit finite/shape checks run after the timing endpoint without another forward. Allocated 8K capacity does not mean decode starts after an 8K prompt.

## What changed

Larger prefill tiles reduce repeated expert transfers: the selected settings use 2048 tokens and 2.6 GiB workspace instead of the earlier 512-token / 1.5 GiB configuration. Batched dense/routing, layer sweep and inline BF16 TensorCore GEMM already existed.

For explicit K7, the new helper decodes bounded expert weights to BF16, obtains FP32 GEMM output, then applies source FP32 globals and router weights before BF16 storage. It retains the existing activation and source-expert merge order. One declared 64 MiB staging arena is reused; the observed maximum decoded projection is 48 MiB. Groups below 16 queries retain the inline path. Data-dependent `FIRST` offsets are runtime arguments rather than Triton specialization keys.

K7 also enables native DMA with a copy stream, deferred release, double-buffered waves, sorted storage reads and read-ahead. Wave cap 8 follows the actual 28-slot L1 and available double-buffer space. Every K7 prefill records 4300800 logical routes: 4156974 bounded BF16 routes and 143826 inline fallback routes, plus 300 actual pipeline/event-handoff calls, 8637 handoffs and 2616 read-ahead reads covering 17729 experts. K8 records 4915200 inline routes and no added staging or K7 transport work.

Logical H2D totals are 1.412392 TiB (K8) and 1.410670 TiB (K7), with 362.171654 / 363.102890 GiB of logical expert SSD fills. These group counters are identical across their three runs. They count complete expert rows, not directly measured physical PCIe/SSD service bytes.

Decode captures 153 device-only regions once per process, retains 21 IndexShare leaders and performs 200 formal graph replays beyond the two teacher warmup replays. Extra warm/capture peak is 46 MiB, below the 256 MiB reserve. Expert movement remains eager between regions; the original final norm/head remains outside graphs. GLM IndexShare reuses index selections rather than complete latent KV across layers, so DeepSeek shared-KV suffix pruning does not apply. Attention precision is unchanged.

## Main-code controls and the old README result

Four same-checkpoint, same-input main-code controls used the selected phase settings and actual slot caps. Each is one observation compared with the candidate's three-run median:

| Phase / mode | Main n=1 tok/s | Candidate median n=3 tok/s | Observed change |
|---|---:|---:|---:|
| Prefill / K8 | 62.975634 | 62.781720 | -0.31% |
| Prefill / K7 | 65.380581 | 90.609534 | +38.59% |
| Decode / K8 | 1.948757 | 2.014194 | +3.36% |
| Decode / K7 | 2.158379 | 2.311748 | +7.11% |

K8 prefill is effectively tied at matched settings; its earlier roughly 2x improvement already appears within main code when moving to the larger tiles. Earlier same-main 512-token screens measured 31.153675 / 32.026493 tok/s; matched 2048-token main controls measured 62.975634 / 65.380581 tok/s. These settings and code-path comparisons are separate observations, not independent additive causal contributions.

Controls were sequential n=1 screens, not symmetric replicated or interleaved A/B. Main decode used two untimed no-head eager traversals to approximate graph preparation before the common public warmup. Exact cache heat/order and complete allocator state are not established equal. These observations support no confidence interval or statistical-significance claim; controls are not pooled with formal runs.

The old README rounded 2.246 tok/s to 2.25. That historical result used the inverse mean of rounded 40-token tier windows, two repetitions per arm, generated requests with 8/80/130-token budgets, a separate correctness request, 4096-token capacity, L1=124 and L2=8083. Current decode measures every synchronized forward in a fixed 200-step teacher sequence with 8192-token allocation. The old internal timer began after the first expert-ID host synchronization and ended at the last MoE movement boundary, rather than covering the complete forward including the head. Its exact published window membership was not recovered. That metric is not interchangeable with the current full-forward metric. See the retained [historical GLM performance record](glm-tier-perf.md).

The historical and current source-config SHA-256 are identical (`b0b6b9ab922a82e3688bc39a4117bc443e106fcf88969ef48b3627778f4bdf7b`), but the archived FTW index, 80-shard inventory and packed layout differ from today's 79-shard FP32-global layout. Equal configuration metadata does not prove bitwise checkpoint identity. The complete old index was not recovered, so its exact global-scale precision is not asserted. Comparing 2.246 with the new result does not establish a matched hardware or code regression.

## Validation and retained evidence

All twelve formal jobs passed finite full-vocabulary checks and complete timed-phase guard coverage: 10801 samples, minimum available RAM 9.043053 GiB, maximum worker RSS 164.877956 GiB, no worker swap, per-job system swap growth, full PSI or OOM. These zero figures apply to the formal twelve, not conversion or excluded diagnostics. An earlier main K7 screen was guard-stopped below the unchanged 8 GiB floor and excluded; after stale-test cleanup a fresh screen passed. Conversion separately recorded a 64 MiB cgroup swap peak.

The final CPU regression passed 108 tests with 5 CUDA skips. Separate qualifications passed five tiny helper tests (including two real CUDA cases), eighteen graph tests, six full-shape two-expert microtests, and full-model eager/graph comparisons over a 60-token prompt plus eight teacher steps. Those full-model graph checks recorded max difference 0 and KL 0 for nine vocabulary vectors per mode. They do not establish broad quality parity or step-by-step equality over all 200 formal steps or an 8K prefill. Qualification samples overlap and are not extra performance repetitions.

Base commit: `4d82211c1e684fcee1c5c8bd9854417b69ae4dec`, plus the recorded GLM prefill/decode changes. Local evidence is retained under `dist/probe/glm53-optimization-20261107/`: the final `report.md`, `report-summary.json`, `matched-code-comparison.json`, implementation reviews and qualification receipts. `formal-attempt01/` retains the frozen manifest, workload IDs, twelve raw reports and metadata, summary, source/resource-overlay hashes and `optimization-audit-final.json`. `matched-main-reference-02/` retains the four independently audited controls. The manifest binds checkpoint metadata, shard stats, code, benchmark, workload and worker hashes. Key values and protocols are copied into this public document so it remains useful without ignored local artifacts.

The frozen worker command template is:

```bash
FREETOKEN_NATIVE_PREFILL_SWEEP=1 \
FREETOKEN_GLM_PREFILL_ACCEL=1 \
FREETOKEN_GLM_PREFILL_EXPERT_COMPUTE=bf16_gemm \
uv run --no-sync python -u <evidence>/worker.py \
  --model /mnt/models/GLM-5.3-NVFP4-FTW \
  --workload <evidence>/workload-glm53-8192.json \
  --phase <prefill|decode> --mode <lossless|lossy> \
  --context 8192 --workspace-gib <2.6|0.75> --prefill-limit 2048 \
  --ram-gib 161.7724609375 --weight-gib 24 \
  --report <fresh-output>.json
```

Use 2.6 GiB workspace for prefill and 0.75 GiB for decode; decode additionally supplies `--decode-graphs --decode-graph-reserve-gib 0.25`. The worker resolves its sibling frozen `code/` directory. The frozen controller records the full environment, isolated guarded launch and all three repetitions; run it with the external guard rather than treating this worker template as the complete guarded suite. These artifact-specific overrides are not the production automatic resource defaults. Original mobile-disk source weights are preserved independently of the converted FTW cache.
