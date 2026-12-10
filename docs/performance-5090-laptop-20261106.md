# RTX 5090 Laptop: DeepSeek V4.1 Flash results

Measured on 2026-11-06 using commit
`6752f3bf309ada5aefb3462d7ef71a2e8c7f2316`. The experiment completed four
unscored warmups and 24 scored jobs: two checkpoints, two precision policies,
separate prefill and decode tests, and three fresh processes per configuration.
Each throughput below is the median of three runs.

## README results

The README uses **forward-only decode throughput**, matching the timing
definition of the retained RTX 5070 Ti decode results. Prefill and decode are
independent measurements, rather than one end-to-end request.

| Precision | Expert L2 target / GPU weight limit | Lossy | Prefill | Decode, forward-only |
|---|---|---|---:|---:|
| NVFP4 | 160 GiB / 24 GiB | No | 25.47 tok/s (8K) | 9.311 tok/s |
| NVFP4 | 160 GiB / 24 GiB | Yes | 107.90 tok/s (8K) | 10.285 tok/s |
| Official 1017 FP8 | 160 GiB / 24 GiB | No | 20.45 tok/s (8K) | 9.015 tok/s |
| Official 1017 FP8 | 160 GiB / 24 GiB | Yes | 165.18 tok/s (8K) | 10.160 tok/s |

The 8K label means 8,192 actual fresh prefill tokens. Decode uses a separate
50-token prompt followed by 200 teacher-forced forwards; it is short-context
decode, not decode with an 8K history. Source mode preserves the checkpoint's
existing precision. Lossy mode can change outputs and is disabled by default.

## Three-run measurements

Run order below is repetition 1 / 2 / 3. Values are rounded to six decimal
places; medians were calculated from the original unrounded measurements.

| Checkpoint | Policy | Prefill seconds, runs 1 / 2 / 3 | Prefill median seconds | Forward-only decode tok/s, runs 1 / 2 / 3 |
|---|---|---|---:|---|
| NVFP4 | Source | 322.359585 / 321.645843 / 305.185003 | 321.645843 | 9.311437 / 9.379156 / 9.301331 |
| NVFP4 | Lossy | 75.915163 / 78.767517 / 75.922515 | 75.922515 | 10.236959 / 10.284922 / 10.423101 |
| Official 1017 FP8 | Source | 400.743373 / 394.585071 / 400.614516 | 400.614516 | 8.951787 / 9.108076 / 9.014985 |
| Official 1017 FP8 | Lossy | 51.276316 / 46.911483 / 49.593829 | 49.593829 | 10.466284 / 10.114921 / 10.160368 |

The local experiment report originally highlighted whole-loop decode wall time.
That includes synchronization and loop bookkeeping. The README instead uses the
sum of the 200 synchronized forward wall spans, so the last displayed digits
can differ. The following are distinct metrics and should not be mixed when
calculating a speedup.

| Checkpoint | Policy | Forward-only median tok/s, steps 1-200 | Whole-loop median tok/s | Forward-only median tok/s, steps 41-200 |
|---|---|---:|---:|---:|
| NVFP4 | Source | 9.311437 | 9.310661 | 9.324850 |
| NVFP4 | Lossy | 10.284922 | 10.283977 | 10.281044 |
| Official 1017 FP8 | Source | 9.014985 | 9.014261 | 9.058208 |
| Official 1017 FP8 | Lossy | 10.160368 | 10.159451 | 10.167565 |

These are engine timings. Loading, tokenization, HTTP and client delivery are
excluded. Prefill measures synchronized forward wall time, including the final
vocabulary projection, while excluding session preparation. Forward-only decode
includes each `forward` and its CUDA synchronization. Whole-loop decode also
includes surrounding loop work. Timings are wall spans, not isolated GPU kernel
execution times.

## Checkpoints and precision

Both checkpoints were loaded from native expert-row FTW with all 40 backbone
expert layers present. The checkpoints already contain quantized weights;
"source" does not mean BF16 weights throughout the model.

| Checkpoint label | Routed experts | Engram tables | Other weights and activation rules | Native FTW format |
|---|---|---|---|---|
| NVFP4 | NVIDIA NVFP4, packed E2M1 weights, per-16-element E4M3 scales, calibrated global/input scales | MXFP4 packed values with per-32-element E8M0 scales | Original mixed precision, including FP8 dense matrices; retains the checkpoint's NVFP4 activation quantization | `deepseek_v41_nvfp4_rows_v1` |
| Official 1017 FP8 | Native MXFP4 packed values with per-32-element E8M0 scales | FP8 values with E8M0 scales | Original mixed precision, including block FP8 dense matrices; retains source activation rules | `deepseek_v41_mxfp4_rows_v1` |

The NVFP4 FTW records its exact local `source_model_path` as
`/run/media/lynx/My PSSD/models/DeepSeek-V4.1-Flash-NVFP4`. Its configuration
declares NVFP4 experts and MXFP4 Engram, and its bundled model card records the
2026-10-14 MXFP4 Engram update. No remote checkpoint revision hash was recorded
for this experiment. The official FTW records
`/run/media/lynx/My PSSD/models/DeepSeek-V4.1-Flash-1017-FP8`, whose bundled
model card identifies `DeepSeek-V4.1-Flash-1017`. The prepared FTW directories were
`DeepSeek-V4.1-Flash-NVFP4-Native-FTW` and
`DeepSeek-V4.1-Flash-1017-FP8-Native-FTW`.

The frozen FTW index identities are:

| Checkpoint | `freetoken_weight.json` SHA-256 |
|---|---|
| NVFP4 | `c03f4f665c364e3ac76b5f3f63e9319ece35a2e82e4d9ccb9fab536710e695c0` |
| Official 1017 FP8 | `d55575f963ef63c670117e66c6170ab83eb1194e2724d9b84fcc01846bb51025` |

All scored reports retain the same checkpoint configuration, FTW index and
tokenizer metadata hashes as the preflight record. No checkpoint conversion or
weight rewriting occurred during the benchmark matrix.

Source mode routes all six selected experts. The explicit
`--allow-lossy-acceleration` policy removes the smallest routed weight and
renormalizes the remaining five to preserve the original routing-weight sum in
both prefill and decode. Eligible prefill also uses batched dense/routing/mHC
operations, FP16 TensorCore attention, indexer and expert operations, and conditional
shared-KV dependency pruning. The checkpoints themselves remain unchanged.
The lossy results do not establish output equivalence or model quality.

## Hardware and actual caches

| Component | Recorded configuration |
|---|---|
| GPU | NVIDIA GeForce RTX 5090 Laptop GPU, nominal 24 GB; NVML-visible 24,463 MiB, approximately 23.890 GiB |
| CPU | Intel Core Ultra 9 290HX Plus |
| System RAM | 197,437,448,192 bytes, approximately 183.878 GiB |
| Software | Linux; NVIDIA driver 595.99.02; PyTorch 2.11.0+cu130; CUDA runtime 13.0 |
| Weight storage | `/dev/nvme1n1p5`, ext4, mounted at `/mnt/models`; the experiment's PCIe 5.0 NVMe drive |
| Compute threads | Four Torch threads |

The expert L2 target was 160 GiB. The runtime RAM argument was
`160.18792533874512` GiB, adding three 64 MiB embedding caches and 456,704 bytes
of extra bounded host staging. Expert capacity was then rounded down to whole
rows. This argument is not a process RSS limit.

| Checkpoint | Policy | Expert row bytes | L1 slots | Actual L1 GiB | L2 slots | Actual L2 GiB |
|---|---|---:|---:|---:|---:|---:|
| NVFP4 | Source | 19,910,656 | 716 | 13.2770 | 8,628 | 159.991104 |
| NVFP4 | Lossy | 19,910,656 | 582 | 10.7922 | 8,628 | 159.991104 |
| Official 1017 FP8 | Source | 18,800,640 | 758 | 13.2722 | 9,137 | 159.983940 |
| Official 1017 FP8 | Lossy | 18,800,640 | 616 | 10.7858 | 9,137 | 159.983940 |

These geometries were identical across the three repetitions of each group and
between its prefill and decode tests. The GPU weight upper bound was 24 GiB,
with no explicit L1 slot cap. It includes ordinary resident weights and expert
L1 rows; KV state is allocated first and the existing planner retains staging,
graph and transient workspace reserves. It does not allocate 24 GiB of experts.
The lossy path reserves 4 GiB for workspace and therefore has fewer L1 slots
than source mode. Source prefill capacity was 2,048 tokens after a 32-token
bootstrap; lossy capacity was 8,192 tokens with no separate bootstrap.

| Checkpoint | Policy | Maximum prefill CUDA allocated / reserved GiB |
|---|---|---:|
| NVFP4 | Source | 21.996 / 22.158 |
| NVFP4 | Lossy | 20.733 / 21.861 |
| Official 1017 FP8 | Source | 21.990 / 22.100 |
| Official 1017 FP8 | Lossy | 20.724 / 21.854 |

CUDA memory figures are the maximum of the three scored prefill runs, rather
than medians or device-wide `nvidia-smi` readings. Allocated and reserved peaks
are taken separately from `memory_prefill` and `memory_request`.

## Workloads and execution protocol

Prefill used the first 8,192 checkpoint-tokenized tokens of a frozen text made
from `README.md`, `CONTRIBUTING.md`, `docs/deepseek-v41-flash.md`,
`docs/prefill-v2-results.md` and `docs/decode-v1-results.md`. Both checkpoints,
both policies and all repetitions used exactly the same input IDs.

```text
Frozen source text SHA-256:
b22b91e974f1788db90bc566145a58d98c76bf8722407aecbfea6a00c6bb7f2c

8192-token input IDs SHA-256:
2afdda0b7cdac5871f7c02e8ffdfa9823098820ceed143af9c16bf8703ac8523
```

Each prefill report contains one reset request, 8,192 newly processed tokens,
zero cached tokens and zero decode forwards. It uses
`benchmarks/bench_native_prefill.py --chunk auto --decode-tokens 0` with
8,192-token context capacity. The fixture is a technical-text throughput test,
not a long-document quality evaluation.

Decode uses the public bilingual question and teacher text built into
`benchmarks/bench_native_decode.py`. Every scored request has a 50-token prompt
and forwards exactly 200 teacher tokens without stopping at EOS, ending at
position 250. Context capacity remains 8,192. Prefill chunk is eight and
`--no-trace` disables benchmark logits downloads and per-step trace processing.
All decode runs use the same prompt and teacher token IDs.

Each checkpoint/policy combination first ran in a separate unscored process:
one complete 8,192-token prefill, then a KV reset followed by the built-in
50-token prompt and 200-step decode. The process then closed. The 24 scored
jobs each created another fresh runtime and isolated process. Setup failures
and all four warmups were excluded from results. Compilation and graph setup
during loading are excluded from request timing; any JIT occurring inside a
timed request remains included.

No application expert cache or KV state was reused between scored processes.
OS page cache was not globally cleared; file caches and the shared on-disk JIT
cache could persist. Expert reads retained the recorded native O_DIRECT path
and source-cache discard policy.

## Experimental resource admission

The 160 GiB pool was admitted only in a frozen, isolated experiment snapshot.
Production source retains its 24 GiB host-memory floor. These results are not
evidence that an unmodified production command will admit this pool on the
same machine.

The snapshot contains exactly three resource-policy changes relative to
`6752f3b`; inference operators and weight files were unchanged:

1. V4.1 pinned-pool admission retains an 8 GiB experimental host floor instead
   of the production 24 GiB floor.
2. The external watchdog uses that exact 8 GiB floor, without increasing it to
   one eighth of total physical RAM.
3. The tier assembly capacity precheck reads Linux `MemAvailable` instead of
   `SC_AVPHYS_PAGES`, which reports only free pages and omits reclaimable memory.

The external worker contract is 169 GiB, with a separate systemd scope
`MemoryMax` of 173 GiB and `MemorySwapMax` of 64 MiB. The watchdog samples every
0.25 seconds and retains pressure, residency, swap and cgroup monitoring.
System swap, overcommit and OOM configuration were not changed.

Across the 24 scored jobs, the 20,174 watchdog samples show:

| Resource observation | Value |
|---|---:|
| Minimum system MemAvailable | 8.046 GiB |
| Maximum worker RSS | 162.632 GiB |
| Maximum worker swap | 0 MiB |
| System swap growth relative to the first scored sample | 0 MiB |
| Maximum per-job system swap growth | 0 MiB |
| Maximum full memory PSI avg10, system and ancestor cgroups | 4.160% |
| Guard failures / new cgroup OOM events | 0 / 0 |

Resource observations cover complete scored worker lifetimes, including model
loading. Performance timings exclude loading as described above. Resource
totals exclude warmups, failed setup attempts and gaps between workers.

## Reproduction arguments and evidence

The following are the inner benchmark commands used by the isolated worker.
Run them through an equivalent experiment runner with the three admission
changes and resource guards above. They are not standalone production recipes.
`bench_source` must identify the frozen snapshot; each output path must be new.

```bash
bench_source=/path/to/frozen-6752f3b-experiment
bench_model=/mnt/models/DeepSeek-V4.1-Flash-NVFP4-Native-FTW

PYTHONPATH="$bench_source/python:$bench_source/benchmarks" \
uv run --no-sync python "$bench_source/benchmarks/bench_native_prefill.py" \
  --model-path "$bench_model" --context 8192 \
  --ram-gib 160.18792533874512 --weight-gib 24 \
  --workload /path/to/frozen-workload-8192.json \
  --report /path/to/new-prefill-result.json \
  --chunk auto --decode-tokens 0 --threads 4

PYTHONPATH="$bench_source/python:$bench_source/benchmarks" \
uv run --no-sync python "$bench_source/benchmarks/bench_native_decode.py" \
  --model "$bench_model" --context 8192 \
  --ram-gib 160.18792533874512 --weight-gib 24 \
  --output /path/to/new-decode-result.json \
  --steps 200 --prefill-chunk 8 --no-trace
```

Use `DeepSeek-V4.1-Flash-1017-FP8-Native-FTW` for the official checkpoint.
The lossy arm adds `--allow-lossy-acceleration` to each command. The source arm
omits it. No experimental compute environment overrides were used. The suite
stops on failed jobs, mismatched policies, resource failures or inconsistent
within-group cache geometry.

The local evidence directory is
`dist/probe/linux-dsv41-160g-20261106/`. It preserves `manifest.json`,
`resource-patches.json`, the frozen `code/` snapshot, workload text and IDs,
`worker.py`, `run_suite.py`, `make_report.py`, `status.json`, `summary.json` and
the local `report.md`. Each job also has its raw benchmark JSON, full log,
worker metadata, watchdog JSONL and guard summary. This public document copies
the necessary results and protocol because that local directory is ignored by
Git.

## Comparison boundaries

The [5070 Ti records and historical detailed tables](performance-5070ti-records-20261106.md)
preserve the previous README data. Their compact 5070 Ti table combines separate
prefill and historical decode experiments. This document likewise labels the
two measured phases separately.

The 5070 Ti source prefill uses a layer-major sweep and a different frozen 8K
fixture, with a 40 GiB expert L2 target. This 5090 experiment uses the native
runtime's recorded default prefill schedule, the documentation-token fixture
above and a 160 GiB expert L2 target. CPU, GPU, L1 residency, storage and resource
admission also differ. The retained historical 5070 Ti lossy decode experiment
reduced routing only during decode; this experiment's policy also affects
prefill, which can change the state entering decode.

The README forward-only decode column aligns the timing definition, but it does
not turn these independent runs into a controlled hardware comparison. Do not
interpret their ratio as an isolated 5090-versus-5070 Ti GPU speedup, or compare
NVFP4, official FP8 and GSQ-RCO checkpoints as numerically equivalent models.
The default source and explicit lossy rows also have different compute policies
and L1 capacities. These are measured performance records, not a task-quality
qualification.
