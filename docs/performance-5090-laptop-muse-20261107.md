# RTX 5090 Laptop: Muse Spark Open measurements (2026-11-07)

These are twelve completed, independently audited benchmark processes: three fresh runs for each K8/K7 and prefill/decode combination. They replace the older two-run Muse result in the README. Earlier failed or interrupted candidates, the main control and the previous single decode check are excluded from the medians.

## Results

| Phase | Routing | Run 1 tok/s | Run 2 tok/s | Run 3 tok/s | Median tok/s | Median prefill seconds |
|---|---|---:|---:|---:|---:|---:|
| 8192-token prefill | K8 (NO) | 37.943872 | 38.023781 | 37.936675 | 37.943872 | 215.897841 |
| 8192-token prefill | K7 (lossy) | 63.799931 | 63.994875 | 63.736313 | 63.799931 | 128.401394 |
| Historical decode | K8 (NO) | 2.257730 | 2.246371 | 2.246869 | 2.246869 | - |
| Historical decode | K7 (lossy) | 2.551700 | 2.569946 | 2.562565 | 2.562565 | - |

K7 improves the median prefill rate by 68.14% and decode by 14.05% relative to the accepted K8 baseline. A separate, same-configuration frozen-main K7 prefill control measured 41.175667 tok/s (198.952452 s). The new K7 median is 63.799931 tok/s (128.401394 s), a descriptive +54.95% comparison against that single control.

## Precision convention

The default, user-accepted recipe uses Q projections in FP4, gate/O in FP6, the remaining dense projections and head in FP8, and a source-bound FP8 sidecar for the two originally BF16 boundary expert layers. The sixty middle expert layers retain native NVFP4. Dense GPU payload is 15,970,737,536 bytes (14.873908 GiB). K8 retains all eight routes. K7 removes the lowest-weight route and rescales the remaining weights to preserve routing mass.

The README labels the accepted K8 recipe NO: the small logit cosine/KL differences in the recorded fixed-history tests are treated as lossless for this comparison. The earlier 282-position heldout comparison to the fixed FP8 reference recorded minimum cosine 0.9980880 and mean KL 0.0092411 (reference to candidate). These finite fixed-history measurements define the acceptance convention; they are not a broad accuracy evaluation. See [the original precision records](muse-spark-perf.md#q-fp4-with-gateo-fp6-2026-10-20).

## Hardware and cache budgets

- GPU: NVIDIA GeForce RTX 5090 Laptop, 24 GB class; CUDA reports 23.421692 GiB usable device capacity. Driver 595.99.02, PyTorch 2.11.0+cu130, CUDA 13.0.
- CPU: Intel Core Ultra 9 290HX Plus; host RAM 183.878 GiB; model FTW and sidecar reside on the PCIe 5.0 NVMe volume.
- Requested net expert L2 is 160 GiB. Whole-row allocation is 159.9814453125 GiB: 512 FP8 rows (24.005859375 GiB) plus 5157 NVFP4 rows (135.9755859375 GiB). The NVFP4 pool remains partial and SSD misses are included.
- Prefill L1: 16 FP8 + 146 NVFP4 slots; 8192 context positions; 1.5 GiB workspace and 0.125 GiB graph reserve.
- Decode L1: 16 FP8 + 230 NVFP4 slots; 2048 context positions; 0.75 GiB workspace and 0.125 GiB graph reserve. L1 maximizes complete expert slots under the corresponding reserves.

The 160 GiB benchmark used an explicitly approved experimental 8 GiB available-memory floor, a 169 GiB host contract and a 173 GiB / 64 MiB worker memory/swap ceiling. This low-headroom experiment is separate from the conservative automatic PA resource planner. Qualified resource overlays and the exact frozen source hashes are retained with the experiment.

## Timing protocol

Prefill uses exactly 8192 frozen fresh corpus token IDs, reset KV, 1024-token chunks and layer-major sweep. Model load, graph capture, complete 512-expert FP8-sidecar preload, a short public prompt/two teacher forwards and final-logit checks are outside timing. One complete native prefill forward is timed per process.

Decode replays four historical teacher histories with prompt lengths 153/154/155/153 and generation budgets 8/80/130/64. There are 278 timed forwards. The headline rate uses the first 240 forwards, or six complete 40-step windows, including 25 steps from the fourth request. It is the inverse of the mean synchronized forward duration. Request prefill, original CPU logits copies, sampling and serialization stay outside each forward timer. All 282 original logit positions are retained and checked. The historical template date is fixed to 2026-10-19. Explicit vector mode preserves this decode protocol.

## Implemented prefill acceleration

Muse already had batched dense/routing, BF16 TensorCore attention and layer-major sweep. This change adds bounded expert BF16 decode/GEMM, conditional asynchronous DMA and deferred release, double-buffered expert waves, sorted read-ahead and an L1-dependent wave cap. Temporary decoded weights are limited to 64 MiB and included in workspace planning; cuBLAS partial reductions use FP32. Data-dependent route offsets are runtime arguments and do not generate new Triton specializations. Per-expert normalization and source-expert merge order are retained.

Each complete K7 prefill records 3,268,670 TensorCore routes, 286,658 small-group fallback routes, 480 actual pipelined/copy/deferred-release/event-handoff calls and 727 read-ahead reads. The NVFP4 wave cap is 64. The FP8 boundary group retains its gather transfer path. DeepSeek shared-KV suffix pruning, mHC and Engram-specific optimizations do not apply to Muse independent per-layer KV.

## Validation and retained evidence

All 317 combined model, expert-kernel and DMA-pipeline GPU regression tests passed with zero skips. Full-model prefill and decode logits passed finite/shape checks. Every timed interval had complete external monitoring coverage (14,357 samples), with no OOM, guard failure or worker swap. Minimum available RAM was 11.673248 GiB and maximum RSS 162.542526 GiB; maximum per-job system swap growth was 744 KiB.

Base commit: `4d82211c1e684fcee1c5c8bd9854417b69ae4dec`, plus the recorded Muse changes. Local evidence is retained under `dist/probe/linux-muse-mixed-prefill-decode-20261107/formal-attempt04/`: `manifest.json`, twelve raw reports/traces, `summary.json`, `independent-validation.json`, `combined-test-result.json`, `report.md` and `report-summary.json`. The manifest binds source/sidecar index metadata, shard sizes/mtimes, code, workload and worker hashes. Earlier candidates are retained separately.

The frozen worker command template is:

```bash
uv run --no-sync python -u <evidence>/worker.py \
  --code <evidence>/code \
  --model /mnt/models/Muse-Spark-Open-816B-A42B-NVFP4-FTW \
  --sidecar /mnt/models/Muse-Spark-Open-BF16-Experts-FP8-Experiment \
  --phase <prefill|decode> --mode <lossless|lossy> \
  --ram-gib 160 --weight-gib 24 --report <fresh-output>.json
```

Prefill additionally supplies `--workload <evidence>/workload-muse-8192.json`; K7 supplies `--require-fastpaths`. The frozen controller records the complete phase environment, guarded launch command and all three repetitions. These artifact-specific benchmark overrides are not the PA automatic resource defaults.

## PA default-recipe validation

The normal `uv run --no-sync lumi pa` launcher was tested through the actual PA model dialog and public PA chat APIs, using isolated local PA data. All three cases allocate 8192 context positions, keep production memory guards enabled, answer READY and then 4 in a second turn, and unload with the owned worker exit confirmed. These short conversations validate functionality and prefix reuse; the 160 GiB benchmark medians above remain a separate measurement.

| PA path | Expert RAM budget | Actual boundary / NVFP4 L1 slots | Load / preparation seconds | Two-turn result |
|---|---:|---:|---:|---|
| Use original after declining sidecar generation | 140.0 GiB | 16 / 118 | 77.32 | READY, 4; normal EOS |
| Generate and load, automatic RAM/VRAM | 140.8 GiB | 16 / 142 | 134.92 | READY, 4; normal EOS |
| Default sidecar recipe with K7 enabled | 140.0 GiB | 16 / 146 | 75.23 | READY, 4; normal EOS |

The missing-sidecar dialog displayed 24.006 GiB of additional payload and 25.01 GiB including conversion headroom, with explicit Generate and load / Use original choices. The original sidecar was temporarily held by a reversible same-volume rename to exercise this path, then restored. PA generated the canonical sidecar from the existing native FTW, performed full payload readback and loaded it automatically. Its eight tensor payload checksums, tensor geometry, source binding and final index SHA-256 exactly match the previously verified sidecar. The 134.92-second preparation includes both generation and loading.

The K7 PA run records 578,007 actual TensorCore routes, 99,467 small-group fallback routes, and 180 actual pipeline/copy/deferred-release/event-handoff calls. NVFP4 copy-stream and deferred-release gates are true. These are cumulative runtime counters across the PA conversation, not a new decode-only timing measurement. The second turn reuses 1486 cached prompt tokens and prefills 75 new tokens in each case.

The combined regression run passed 740 Python tests with 25 explicit platform/optional-test skips, plus 103 frontend/localization checks. A subsequent application-snapshot-only change passed two focused CPU regressions and was exercised by the Generate and K7 full-model PA loads; application health snapshots keep actual counts without returning per-batch diagnostic arrays. Both K8 and K7 model computations retain the previously qualified kernels. Local PA receipts and raw structured events are retained under `dist/probe/pa-muse-default-20261107/`.
