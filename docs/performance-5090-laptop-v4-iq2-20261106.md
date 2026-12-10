# RTX 5090 Laptop: V4 Flash and V4.1 Flash 2.00 bpw

Measured on 2026-11-06 at commit `80db063b6da8960496553da4bca01d716815239e`.
Four unscored full-workload warmups preceded 24 scored jobs: two checkpoints,
two policies, separate prefill/decode tests and three fresh processes per group.
Every scored process preloaded the complete routed-expert pool before timing.

## README results

Prefill and decode are independent measurements. Throughputs are three-run
medians; README decode uses **forward-only** timing, matching its other Flash
columns. The 160 GiB L2 ceiling is capped at each complete expert-slot pool.

| Checkpoint | L2 ceiling / GPU size | Lossy | Prefill | Decode, forward-only |
|---|---|---|---:|---:|
| V4 Flash 0731, native FP4 / FP8 | 160 GiB / 24 GB | No | 90.00 tok/s (8K) | 11.555 tok/s |
| V4 Flash 0731, native FP4 / FP8 | 160 GiB / 24 GB | Yes | 488.19 tok/s (8K) | 13.219 tok/s |
| V4.1 Flash GSQ-RCO 2.00 bpw | 160 GiB / 24 GB | No | 41.50 tok/s (8K) | 19.737 tok/s |
| V4.1 Flash GSQ-RCO 2.00 bpw | 160 GiB / 24 GB | Yes | 757.70 tok/s (8K) | 21.008 tok/s |

8K means **8,192 fresh prefill tokens**. Decode instead has a 50-token prompt and
200 teacher-forced forwards, ending at position 250. Its 8,192-token context is
capacity, not an 8K history. These are engine timings, not HTTP or free generation.

## Original runs and timing

Run order is repetition 1 / 2 / 3. Values are rounded to six decimals; medians
were checked against the original unrounded values in all eight completed groups.

| Checkpoint | Policy | Prefill seconds, runs 1 / 2 / 3 | Median seconds | Forward-only decode tok/s, runs 1 / 2 / 3 |
|---|---|---|---:|---|
| V4 Flash | Source | 90.840844 / 91.020549 / 91.770930 | 91.020549 | 11.576280 / 11.555270 / 11.426587 |
| V4 Flash | Lossy | 16.674617 / 16.803306 / 16.780377 | 16.780377 | 13.235099 / 13.219321 / 13.213252 |
| V4.1 IQ2 | Source | 197.377980 / 197.413349 / 197.636695 | 197.413349 | 19.721815 / 19.997786 / 19.737156 |
| V4.1 IQ2 | Lossy | 10.811655 / 10.558956 / 10.953737 | 10.811655 | 21.027137 / 20.694413 / 21.008154 |

| Checkpoint | Policy | Forward-only median tok/s | Whole-loop median tok/s | Forward-only median, steps 41-200 |
|---|---|---:|---:|---:|
| V4 Flash | Source | 11.555270 | 11.554311 | 11.536818 |
| V4 Flash | Lossy | 13.219321 | 13.218143 | 13.267847 |
| V4.1 IQ2 | Source | 19.737156 | 19.733917 | 20.015219 |
| V4.1 IQ2 | Lossy | 21.008154 | 21.004400 | 21.102345 |

Prefill measures synchronized forward wall time including the final vocabulary
projection, excluding session preparation. Forward-only decode sums 200
`forward + CUDA synchronize` spans; whole-loop also includes surrounding loop
work. Loading, tokenization and client delivery are excluded. Any JIT inside a
timed request remains included. Keep these timing definitions separate.

## Precision and complete expert residency

V4 uses strict `precision=source` in **both** policies: the FTW's BF16 head and
dequantized BF16 `wo_a` are retained, without `recommended` FP8 head/wo_a caches.
Other checkpoint weights retain native FP4/FP8 precision. IQ2 mixes IQ1_M,
IQ2_XXS and IQ2_XS experts, Q5_K/Q8_0 dense matrices and IQ4_NL Engram tables;
packed matmuls keep Q8_1 activation rules. Its source policy is relative to this
already quantized checkpoint, not an all-BF16 model.

Explicit `--allow-lossy-acceleration` drops the smallest of six routed weights
and renormalizes the remaining five in both prefill/decode; eligible approximate
prefill kernels are also enabled. FTW weights are unchanged. No lossy quality
retention or independent original-model parity is established by this matrix.

Each loader calls `cache.warm_complete_pool(batch_size=32)` before returning.
The preload is included in `load_seconds`, outside request timing; V4.1's default
architecture profile may already load the full pool, with this call filling any
remainder. All scored runs verify full L2 validity at timing start and before
close, and **zero expert `disk_fills`/`gds_fills`** during 8K prefill, the short
decode prefill and 200 decode forwards. These checks exclude embedding/other I/O:
**IQ2's large Engram table still reads SSD on demand; the entire model is not in RAM.**

## Actual caches and resources

Hardware: RTX 5090 Laptop GPU, Core Ultra 9 290HX Plus, 183.878 GiB RAM and the
PCIe 5.0 NVMe `/dev/nvme1n1p5` mounted as ext4 at `/mnt/models`. Driver 595.99.02,
PyTorch 2.11.0+cu130, CUDA runtime 13.0 and four Torch threads. The nominal GPU
is 24 GB: NVML preflight reported 24,463 MiB; scored CUDA reports consistently
recorded 25,148,850,176 bytes, approximately 23.422 GiB.

| Checkpoint | Policy | L1 slots / GiB | Complete L2 slots / GiB | RAM argument GiB | Peak prefill CUDA allocated / reserved GiB |
|---|---|---:|---:|---:|---:|
| V4 Flash | Source | 982 / 12.227051 | 11,008 / 137.0625000 | 138.048828125 | 22.143340 / 22.263672 |
| V4 Flash | Lossy | 982 / 12.227051 | 11,008 / 137.0625000 | 138.548828125 | 22.249046 / 22.361328 |
| V4.1 IQ2 | Source | 1,692 / 16.123260 | 15,360 / 146.3671875 | 146.55647087097168 | 22.221519 / 22.416016 |
| V4.1 IQ2 | Lossy | 1,431 / 13.636162 | 15,360 / 146.3671875 | 146.55647087097168 | 21.576327 / 22.435547 |

Expert rows are 13,369,344 bytes for V4 and 10,231,808 for IQ2. Both pools are
smaller than 160 GiB, so no excess empty slots were allocated. IQ2's raw expert
bytes are about 123.003 GiB; uniform slots pad to the largest layer. RAM arguments
add V4's 0.986328125 GiB embedding and, for lossy sweep, 512 MiB host workspace;
IQ2 adds three 64 MiB caches plus 1,914,880 staging bytes. GPU weight upper limit
is 24 GiB, without L1 caps or reduced KV/graph/workspace reserves. Cache geometry
matches within every group and between its two phases. CUDA values are separate
maxima over three scored prefill runs, not medians or device-wide readings.

The frozen snapshot has three resource-only changes under `python/freetoken/`:
V4.1 `models/deepseek_v41/runtime.py` uses an 8 GiB admission floor;
`automation/generic/watchdog.py` uses that exact floor instead of raising it to
physical RAM/8; `moe/tier/assembly.py` uses MemAvailable instead of free pages.
V4's internal 24 GiB construction/sweep guards remain unchanged. Production
source policies were not edited. Each isolated worker has a 169 GiB external
contract, MemoryMax 173 GiB, swap cap 64 MiB and a 0.25-second watchdog.

| Resource observation across 24 scored worker lifetimes | Value |
|---|---:|
| Samples / minimum MemAvailable / maximum worker RSS | 12,417 / 21.492596 GiB / 149.064007 GiB |
| Worker swap / system swap growth / maximum per-job system swap growth | 0 / 0 / 0 MiB |
| Peak full PSI avg10, system and ancestor cgroups | 0% |
| Guard failures / new cgroup OOM events | 0 / 0 |

Resource observations include load/preload and exclude warmups or worker gaps.
No global page-cache clearing or swap/overcommit/OOM settings changed. File and
shared disk JIT caches may persist. Every scored process creates fresh application
caches, then explicitly preloads experts; it is not an empty-L2 measurement.

## Reproduction and provenance

Four separate unscored processes each ran a full 8K prefill and 200-step decode.
Scored rounds 1/3 ordered V4 source, IQ2 source, V4 lossy, IQ2 lossy for each
phase; round 2 reversed that order. Both workloads use identical input IDs from
the previous frozen technical-documentation corpus, despite 18 reserved/multimodal
token-name differences between tokenizers. Exact fixture identities are:

```text
Source text SHA-256: b22b91e974f1788db90bc566145a58d98c76bf8722407aecbfea6a00c6bb7f2c
8192 IDs SHA-256: 2afdda0b7cdac5871f7c02e8ffdfa9823098820ceed143af9c16bf8703ac8523
```

Use the frozen fixture, not newly tokenized current documentation. Inner argv:

```text
Prefill: --model-path MODEL --workload WORKLOAD --report NEW_JSON --precision source
         --context 8192 --ram-gib RAM --weight-gib 24 --chunk auto --decode-tokens 0 --threads 4
Decode:  --model MODEL --output NEW_JSON --context 8192 --ram-gib RAM --weight-gib 24
         --steps 200 --prefill-chunk 8 --no-trace
Lossy:   add --allow-lossy-acceleration to either command
```

These use `benchmarks/bench_native_prefill.py` and `bench_native_decode.py` from
the frozen commit, wrapped with full-pool preload and guards. V4 decode requires
a loader override because the official CLI defaults to recommended precision:

```python
model = DeepSeekV4Runtime(args.model, context=args.context, ram_gib=args.ram_gib,
    weight_gib=args.weight_gib, precision="source", l1_slot_limit=args.l1_slots,
    allow_lossy_decode=args.allow_lossy_decode)
for cache in model.caches.values():
    receipt = cache.warm_complete_pool(batch_size=32)
    assert receipt["eligible"] and receipt["valid_after"] == cache.layout.num_layers * cache.layout.num_experts
```

The driver also corrects the hardcoded decode result label to source, records its
runtime plan/override and checks full start/final residency plus zero phase expert
misses; **the benchmark timing loops are unchanged**. Bare V4 decode CLI is not an
equivalent reproduction. Other loaders receive the same preload wrapper. Environment:
CUDA_VISIBLE_DEVICES=0, CUDA_HOME=/usr/local/cuda, four OMP/MKL/OpenBLAS threads,
MAX_JOBS=4, TOKENIZERS_PARALLELISM=false. PYTHONPATH selects the snapshot's python
and benchmarks; shared TORCH_EXTENSIONS_DIR/TRITON_CACHE_DIR select new evidence
paths. Inherited FREETOKEN_DECODE_*, FREETOKEN_NATIVE_PREFILL_* and FREETOKEN_NATIVE_ROW_IO
settings are cleared. Use the table's RAM arguments, new outputs and all guards.

Measured FTW paths were `/mnt/models/DeepSeek-V4-Flash-0731-FTW` and
`/mnt/models/DeepSeek-V4.1-Flash-GSQ-RCO-IQ2_XXS-FTW`. Safe conversion required
streamed banks and complete SHA-256 readback. V4: 146.646908 GiB/23 shards,
`ds_fp4`; IQ2: 255.105076 GiB/34 shards, `deepseek_v41_gguf_rows_v1`; both FTW v1.

```text
V4 index SHA-256: 020117980b923bc2d48dc7104c07ea4e5be01bc464261b6135e1d7f6d5613146
IQ2 index SHA-256: c80eeecdac6d55876b8004cee8cb99a129584a5db46222e5882f58a95196164a
manifest.json SHA-256: 63163dbc354111709d8cbaed2183057cbad3578ed9062428e4598eb0c797eb84
summary.json SHA-256: 749fb34ee40211e656e33f6edf37f94d38ee759dc9bbf7947a4da8a66cf1fa20
worker.py SHA-256: e6a5001dc13717ddc13d992498246d7c5fa9a809f7cdf217fe6f0f59d17402f1
```

Local `dist/probe/linux-v4-iq2-160g-20261106/` preserves exact argv/environment,
source snapshot, workload text/IDs, conversion receipts, raw runs and resource
logs. It is Git-ignored; the necessary results/protocol are copied here. Source
weights remain at `/run/media/lynx/LegionPSSD/models/DeepSeek-V4-Flash` and
`/run/media/lynx/My PSSD/models/DeepSeek-V4.1-Flash-1017-GSQ-RCO-IQ2_XXS-GGUF`.
The completed FTW outputs were subsequently removed for Pro conversion, with
metadata/deletion receipts retained. The benchmark itself did not rewrite weights.

[Earlier NVFP4/official FP8 results](performance-5090-laptop-20261106.md) and
[5070 Ti records](performance-5070ti-records-20261106.md) differ in checkpoints,
precision details, workloads or residency. The earlier NVFP4/FP8 pools did not
hold all experts. Aligned timing columns do not make a controlled hardware or
implementation speedup comparison, or establish task-quality equivalence.
