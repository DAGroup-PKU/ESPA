# Tiered SSD / RAM / VRAM expert hierarchy

This document describes the `tiered` MoE backend: the SSD (L0) -> pinned RAM
(L2) -> VRAM (L1) expert hierarchy, the prefill and decode scheduling
algorithms, the v2 changes, and the GPUDirect Storage (GDS) decode path. The
GDS reader is implemented behind `--expert-tier-gds`; the remaining items in
section 4.3 are still proposals, and no machine with a working `nvidia-fs`
module has validated it yet (see 4.4).

Muse Spark Open reuses these tier components through a dedicated experimental
text runtime. Its two precision groups, independently selected L2 policy and
current 2k/16k configurations are described below and in
[muse-spark-perf.md](muse-spark-perf.md). The historical DSV4/GLM measurements
and generic server recipes in this document keep their original settings.

All measurements below were taken on the reference development machine unless
noted otherwise: RTX 5090 Laptop (24 GiB VRAM, PCIe Gen5 x16), Intel Core
Ultra 9 290HX (24 cores, AVX2 only), 188 GiB RAM, two SK hynix 2 TB NVMe
drives, running WSL2 (kernel 6.18.33) on Ubuntu 26.04. The model is the
DeepSeek-V4-Pro FTW checkpoint (`dsv4pro-ftw`, ds_fp4 routed experts) with

```
--moe-strategy tiered --dsv4-low-vram \
--quant-backend linear.fp8_block=dsv4_fp4 \
--expert-tier-ram-gb 80 --expert-tier-activation-gb 3 --expert-tier-margin-gb 1 \
--num-tokens 16384
```

## 1. Why a hierarchy

The routed expert pool is far larger than VRAM or RAM: 61 layers x 384
experts = 23,424 experts, 33.47 MiB each, **765.6 GiB total**, while the GPU
has 24 GiB. A decode token routes to 6 experts per layer (~366 routes per
token), so any individual step touches only a tiny, long-tailed slice of the
pool. The hierarchy keeps the hottest experts close to the GPU and streams
the rest from disk on demand:

```
                 route top-6 per layer (gate, GPU resident)
                                     |
        +----------------------------+----------------------------+
        | hit L1 (VRAM)              | miss                       |
        | zero copy                  |                            |
        |                  +---------+----------+                 |
        |                  | hit L2 (pinned RAM)| miss L2         |
        |                  | H2D only           | SSD -> L2 -> L1 |
        +------------------+--------------------+-----------------+
```

* **L0 - SSD**: FTW shards (`freetoken-NNNNN.ftw`), read with `O_DIRECT`
  through the native io_uring batch reader (`freetoken/moe/tier/native_disk.py`,
  extension `freetoken/kernel/csrc/ple_store/`).
* **L2 - pinned RAM**: `ExpertRamCache`, page-aligned cudaHostAlloc storage,
  one fixed slot per expert. 2,394 slots = 78.25 GiB (10.2% of the pool).
* **L1 - VRAM**: `VramExpertCache`, fixed device addresses, one slot per
  expert. 102 slots = 3.33 GiB. The grouped GEMM reads this storage directly;
  nothing else is ever read during decode.

### Expert slot geometry

One slot holds every bank row of one expert (ds_fp4, 33.47 MiB total):

| Bank | Shape | Size |
|---|---|---|
| `gate_up_packed` | (6144, 3584) uint8 | 21.00 MiB |
| `down_packed` | (7168, 1536) uint8 | 10.50 MiB |
| `gate_up_scale` | (6144, 224) fp8 e8m0 | 1.31 MiB |
| `down_scale` | (7168, 96) fp8 e8m0 | 0.66 MiB |

A whole layer (384 experts) is 12.55 GiB.

### Slot state machine

Both tiers use the same fixed-slot state machine (`ram_expert_cache.py`,
`vram_expert_cache.py`):

```
FREE --reserve--> FILLING --commit--> VALID --evict--> FREE
                     |
                     +--cancel--> FREE
```

Only VALID slots are readable and visible to the GEMM mapping. FILLING is
the staging area for an in-flight disk read or H2D copy; it can never be
evicted. Storage addresses are fixed for process life, so device pointer
tables stay CUDA-graph valid.

### Inclusion invariant

**Every L1 (VRAM) occupant always has a backing L2 (pinned RAM) slot.** L1
is a strict cache of L2; weights are read-only, so L1 eviction is
metadata-only and there is no device-to-host writeback path anywhere in the
codebase. The invariant is enforced at seven points:

1. **Capacity**: regime planning clips `l1 = min(l1, l2)` and runtime
   `validate_rebuild` rejects L1 growth beyond the fixed L2 pool.
2. **Reservation order**: each layer fills L1 first, then L2, passing
   `l1.occupied_refs()` (VALID **and** promised FILLING slots) as the L2
   reclaim guard.
3. **L2 victim filter**: reclaim candidates must be VALID, refcount 0, and
   absent from the L1 occupied set. The eviction policy only ranks this
   filtered set.
4. **L1 eviction cost**: dropping an L1 row frees its L2 inclusion guard;
   the bytes stay in L2, so a later hit is an L2 fill, never a disk read.
5. **DMA lifetime**: `copy_missing` retains (refcounts) L2 source slots until
   the per-batch CUDA completion event fires, so in-flight DMA can never read
   a recycled slot without a device-wide synchronize.
6. **Warming/anchors**: every slot planted in L1 is copied from an L2 VALID
   row (`eligible` is drawn from `l2.resident_refs()`).
7. **Prefill arena is exempt**: the 12.55 GiB whole-layer arena is not part of
   L1; unheated rows are canceled from L2 at `finish()` and the arena is
   overwritten by the next layer.

The invariant prevents both DMA-into-recycled-slot corruption and a
full-pool replacement deadlock (more distinct L1 residents than distinct L2
backing slots).

### Eviction policies and the heat table

The policy is pluggable (`freetoken/moe/tier/eviction.py`,
`--expert-tier-policy lru|lfu`); both tiers use the same one. Policies only
rank slots - FILLING slots, refcounted slots and guard sets are invisible to
them.

* **LRU** (default): lowest last-touch step is evicted first.
* **LFU**: lowest use count; slots admitted via warming seed from observed
  route counts instead of starting at 1.
* Ties always break toward the lower slot index for deterministic eviction.

`HeatTable` is a host `[61, 384]` int64 counter of routes, accumulated from
prefill onward, across requests. It drives prefill admission and post-prefill
L1/L2 warming; it is not consulted on the decode hot path. By default the
counts are **not decayed**, so the ranking is LFU over the whole process
lifetime; `--expert-tier-heat-decay N` right-shifts the table by N bits once per
request instead (`HeatTable.decay`, fired on the first prefill routes after a
decode phase, i.e. before the new request's own counts land). The request
starting now then weighs 1, the previous one `2^-N`, and a topic that has gone
cold drops out of the ranking.

### Per-layer anchor slots (v2)

A single global pool of ~102 slots thrashes under ~366 routes per token. The
first `k * num_layers` L1 slots are therefore statically owned by layer:
`k = slot_count // num_layers = 1`, so slots 0..60 are one anchor per layer
and slots 61..101 form the general LRU/LFU pool. During decode, a layer's
reserve guards every other layer's valid anchor; anchors are stolen only as a
last-resort fallback (counted as `anchor steals`). Each layer's anchor holds
its hottest L2-resident expert, planted when prefill settles (whole-layer
release, or after on-demand prefill waves).

### L2 (pinned RAM) sizing

`--expert-tier-ram-gb` sets the L2 slot count directly (33.47 MiB per expert).
Measured on the fixed three-request protocol with L1 pinned at 88 slots and the
overlapped movement on, on the same laptop native Linux rather than WSL2. The
SSD-miss and disk columns are instrument-independent (a count and a host-blocked
interval), so they compare across the whole series:

| L2 budget | slots | SSD miss (experts/tok) | disk ms/tok | H2D pairs/tok |
|---|---|---|---|---|
| 120 GiB | 3618 (15.4%) | 95.3 | 471 | 338.6 |
| 140 GiB | 4230 (18.1%) | 85.1 | 426 | 338.6 |
| 150 GiB | 4536 (19.4%) | 81.1 | 407 | 338.6 |

+25.4% capacity buys -14.9% SSD misses and -64 ms/token of disk, and the
increments are shrinking: +16.9% slots is worth -10.7% misses, the next +7.2%
only -4.5%. H2D pairs stay at 338.6/token because every SSD miss still pays the
L2 -> L1 copy, so only the disk time falls; the end-to-end change is that -64 ms
(about -7%).

Re-measured 120 GiB against 160 GiB on the same Gen5 box with the per-layer
region graphs on, as an interleaved A/B (two runs per arm, five 40-token windows
each) so session drift cannot masquerade as an L2 effect:

| L2 budget | slots | ms/token | tok/s | disk ms/tok | copy ms/tok | SSD miss | L2 hit |
|---|---|---|---|---|---|---|---|
| 120 GiB | 3618 (15.4%) | 548.9 | 1.82 | 290 | 171 | 26.5%/tok | 65.7% |
| 160 GiB | 4842 (20.7%) | 507.3 | 1.97 | 243 | 178 | 22.1%/tok | 70.2% |

+33.8% slots is worth -16.6% SSD misses, -47 ms/token of disk and -7.6% end to
end (+8% throughput). Only the disk bucket moves: the copy volume is set by the
L1 slot count (every route missing L1 pays the L2 -> L1 copy whether its source
was RAM or SSD), so a larger L2 changes only how much the disk has to serve. It
is a machine-dependent knob, not a general fix: the hierarchy's design point is
streaming the pool from disk, and on a host with less RAM a larger L2 leaves
proportionally less headroom. The 160 GiB arm also needs the page cache dropped
before boot, because the tier runtime gates the pinned pool on MemFree: this
183 GiB host reaches ~163 GiB RSS, leaving about 7 GiB of headroom, and a larger
pool is refused at start-up.

Re-measured on the GLM deployment, which sizes its experts differently: 6062 slots
(120 GiB) is 31.6% of GLM's 380 GiB expert set against DSV4's 15.4% of 765.6 GiB, so
GLM sits further up the same curve, and there the pool is not merely worth the RAM but
worth *more* than the copy-side ceiling suggests: 489.4 -> 445.2 ms/token (-9.0%) going
to 8083 slots. The difference from the DSV4 pair above is a protocol effect the DSV4
runs could not see: with one already-warm request both pools hold that request's working
set, whereas across a session 120 GiB *decays* (SSD misses climb 105 -> 139 experts/token)
while 160 GiB stays nearly flat (85 -> 97). See [glm-tier-perf.md](glm-tier-perf.md) 3.3.

### Muse Spark: separate precision groups

Muse has 62 MoE layers x 256 experts, top-8 (496 routes/token). Its native FTW
splits into 60 NVFP4 layers (27 MiB/expert, 405 GiB) and two BF16 layers
(96 MiB/expert, 48 GiB). The optional verified FP8 sidecar replaces only the
two BF16 groups at runtime: 48.012 MiB/expert and a 24.006 GiB pool, leaving
the original FTW unchanged. The resulting served expert set is 429.006 GiB.

Each group owns its own inclusive L2/L1 cache. The selected recipe budgets
164 GiB total L2, allocating all 512 FP8 experts and 5309 NVFP4 experts
(163.989 GiB actual). L1 remains LRU; NVFP4 uses heat-based layer anchors while
L2 independently uses SLRU with 1/8 probation. This differs from the shared
L1/L2 SLRU alternatives rejected in the historical DSV4/GLM experiments.
Whole-expert NVFP4 storage submits one DMA per expert across its four banks;
SSD reads and RAM-hit H2D overlap between 124 compute graph regions.

| Mixed dense configuration | Context | L1 FP8 / NVFP4 | KV GiB | Decode |
|---|---:|---:|---:|---|
| Q FP4, gate/O FP6, others/head FP8 | 2048 | 16 / 237 | 0.484375 | 2.164 tok/s, two-run paired benchmark |
| Same precision, larger KV | 16384 | 16 / 108 | 3.875 | 1.91 / 2.09 tok/s, two short chat turns |

The runtime reserves full-capacity BF16 K/V even in sliding-attention layers;
16k therefore trades 129 NVFP4 slots for 3.390625 GiB extra KV. It re-prefills
public conversation history each turn. The mixed mode passes six small gold
generations but fails the provisional numerical gate; it is an explicit
experiment. See [precision and timing qualification](muse-spark-perf.md) and
the [16k terminal command](muse-spark-ftw.md#terminal-chat). The historical
single-model memory layout below is DSV4's, not Muse's.

### Memory layout at steady state (reference machine)

GPU (23.89 GiB visible): ~17.34 GiB resident non-expert weights (attention,
norms, routers, embed, FP8 lm_head), 3.33 GiB L1 (102 slots), 0.92 GiB KV
(16,384 tokens, 31 SWA window pages), 1.27 GiB activation/workspace, 1.0 GiB
margin, 1.58 GiB slack. The prefill arena (12.55 GiB, one layer) is allocated
lazily and never resident during decode. Host: 78.25 GiB pinned L2 plus 1.73
GiB pinned tables; ~81.4 GiB RSS once the pool is filled.

## 2. Inference algorithm

### 2.1 Prefill

Two paths exist; low-VRAM boots use the second.

**Whole-layer arena** (`prefill_transfer.py`, when one layer of free VRAM is
budgeted). For each layer, if the chunk is "big" (distinct routes reach the
layer crossover):

1. `begin_prefill_layer`: reserve all 384 expert slots in L2 (reusing VALID
   rows, guarded by the full L1 occupied set), O_DIRECT-read the missing rows
   into FILLING slots.
2. `copy_to_arena`: stream every L2 row to its arena position (row index ==
   expert id) with one async H2D per bank row, then barrier on the event.
3. Grouped GEMM runs directly against the arena.
4. `release_prefill_layer` -> `finish`: **selective admission** - rows with
   nonzero routing heat commit VALID in L2 (policy seeded with their counts);
   cold rows cancel and reclaim immediately.

**On-demand slot waves** (`tier_chunked_prefill`, low-VRAM mode): when no
arena is budgeted, prefill reuses the decode classification path in slot-sized
waves (`OffloadMoELayer._prefill_waves`). Long prefills are sliced so
each wave's working set fits the L1 pool; waves run with anchor protection
off and recycle the whole pool. `mark_prefill_waves_done()` re-arms warming so
the first decode re-seeds the anchors from the rows the waves just populated.

After either path, `_maybe_warm_l1` fills the L1 pool: first each layer's
hottest L2-resident expert into its anchor slot (evicting the arbitrary wave
occupant if needed; the bytes remain in L2), then the globally hottest L2
rows into free general-pool slots. Warming only fills free/anchor slots and
never evicts a live decode occupant.

### 2.2 Decode

Each MoE layer calls exactly three operations
(`freetoken/models/deepseek_v4/moe.py`):

```
cache.ensure_experts(layer, topk_ids)   # classify, reserve, disk fill, stage H2D
cache.copy_missing()                    # L2 -> L1 copies, commit
grouped_gemv(..., views=cache.bank_views())
```

1. **Gate**. A resident bf16 GEMV scores 384 experts (`softplus(s).sqrt()` +
   bias; the first `n_hash_layers` use token-id hash lookup), `topk(6)` picks
   the experts, scores are renormalized.
2. **Classify** (`ensure_experts`). The six ids are sorted and deduplicated,
   folded into the heat table, and split:
   * **L1 hit**: policy `touch`, zero movement.
   * **L2 hit**: reserve an L1 target slot (FREE first, else policy-ranked
     eviction), stage one L2->L1 `SlotCopy`.
   * **SSD miss**: reserve the L1 target, reserve an L2 slot, issue the
     batched `O_DIRECT`/io_uring read of all four banks into the pinned slot,
     commit L2, then stage the same L2->L1 copy.
   The routed id tensor is rewritten in place to L1 slot ids for the GEMM.
   This step's own L1 hits and, during decode, other layers' anchors are
   passed as eviction guards.
3. **Copy** (`copy_missing`). All staged pairs go through the fused multi-bank
   gather (`fast_index_copy`); L2 sources are retained until the completion
   event, then L1 slots commit VALID and the device mapping is published. The
   pairs that do **not** depend on the disk -- the L2-resident misses -- are
   enqueued *before* the blocking read in step 2 (`_stage_early_copies`), so the
   PCIe copy and the NVMe read run on their own fabrics instead of serializing;
   the deferred batch then carries only the disk-derived experts.
   `--expert-tier-early-copy off` restores the serial v1 order.
4. **Compute**. Per-route dequant GEMVs read the fixed L1 slot storage;
   outputs are weighted and reduced.

The control plane stays synchronous and host-side in v1: SSD misses still block
the layer, and there is no cross-layer decode prefetch. What does overlap is the
two *movement* phases within a layer (step 3 below), since they use different
fabrics.

Measured steady state (159-token requests, temperature 0): 1.6-2.4 s/token;
disk 0.55-0.70 s/token (118-148 experts from SSD), H2D 0.46-0.94 s/token
(334-342 pairs, ~11 GiB per token over PCIe), classify ~0.14-0.17 s, the
rest attention/compute/head. L1 hit 4.4-6.8% (~25 anchor hits/token),
L2 hit 65-70%, SSD miss 24-30%. The 40-token timing windows come from the v2
instrumentation (`[tier-timing]` logs).

### 2.3 Where a decode token goes (nsys, 120 GiB / L1 88)

An `nsys` capture of 196 decode tokens (2.34M kernel launches, 213 s wall, GPU
busy 32.6%) splits the **serial** v1 token as follows. The four timing buckets
partition the token exactly (disk + H2D + classify + other = token ms), so
nothing overlapped: the disk read was fully exposed.

| bucket | ms/token | share | what it is |
|---|---|---|---|
| disk | 476 | 49% | host blocked in `io_uring` O_DIRECT, GPU idle |
| H2D (L2 -> L1) | 279 | 29% | host blocked on the copy; nsys measures 288 ms/token in `cudaEventSynchronize` |
| classify | 60 | 6% | host routing/disk planning, includes the per-layer id sync |
| other | 158 | 16% | host CPU + the ~65 ms of GPU compute that is not the copy |

The bucket definition changes once the two movement phases overlap: the reports
are derived from the *union* of the per-layer ensure/copy wall spans, so a
shared window is counted once. `classify` becomes the ensure span minus the
disk, `h2d` the part of the copy outside the ensure spans, and `other` the
remainder; the log adds an explicit `overlapped` figure, which is the shared
window (0 with `--expert-tier-early-copy off`).

**Measured A/B (120 GiB, L1 88, LRU, fixed three-request protocol):**

| | token ms | disk | H2D | classify | other | L1/L2 hit | SSD miss |
|---|---|---|---|---|---|---|---|
| serial (`off`) | 1019.8 | 470.6 | 290.8 | 74.6 | 177.4 | identical | identical |
| overlapped (`on`) | 902.4 | 477.4 | 86.8 | 160.8 | 177.4 | identical | identical |

**-11.5% end to end**, with the disk time, the H2D pair count, the L1/L2 hit
rates and the SSD expert count all bit-identical -- the change is pure pipeline,
no policy. 610-640 ms/token of the copy now runs inside the disk window. The
`classify` rise is a bucket reassignment (the early enqueue happens inside the
ensure span) plus host work contending with the in-flight DMA, not new work:
`classify + h2d` falls from 365 to 248 ms/token.

Launch accounting per token:

* **11,954 kernel launches.** 2.65 us of CUDA API time each (`cudaLaunchKernel`
  17.3 ms/token + `cuLaunchKernelEx` 12.3 + `cudaLaunchKernelExC` 2.0), so only
  ~32 ms/token is actual driver launch time; the rest of `other` is Python and
  framework dispatch (roughly 10 us per launch on top of the 2.65 us API call).
* **The split-k FP8 GEMV dominates the count.** 972 `_act_quant_fp8_kernel` +
  967 `_fp8_act_gemv_splitk_kernel` + 967 `_splitk_reduce_kernel` per token
  (2,906, 24% of all launches) are one blocked-FP8 GEMV per layer executed as
  split-k ~= 16 chunks; another ~1,500-2,000/token are plain `at::native::*`
  elementwise/fill/index kernels from Python-level tensor plumbing.
* **GPU compute is not the bottleneck.** Of 347 ms/token of GPU kernel time,
  `fast_index_copy_multi` (the L2 -> L1 copy) is 81.7%; every other kernel
  together is ~65 ms/token, of which attention is ~12 ms and the routed-expert
  GEMV ~24 ms.

Convergence directions, in order of the time they can actually recover (status
per section 3: items 1 and 3 are implemented, item 2 measured as below the
noise floor on its own):

1. **Overlap the disk read** -- done, -11.5% (see the A/B above). The disk is now
   the largest exposed phase by far.
2. **Cut the launch count on the FP8 GEMV path** (2,906 launches/token for
   ~11 ms of GPU work): fewer split-k partials, a fused reduce, act-quant folded
   into the GEMV prologue, and a single custom op replacing the elementwise
   chains. Measured as below the noise floor on its own; only the graph change
   in item 3 makes it a real number.
3. **CUDA graphs** -- landed as per-layer compute subgraphs (section 5.3 (a)),
   -13% to -21.5% end to end at 120 GiB. The *whole-forward* graph stays blocked by the host
   classification rather than by the disk: the control plane brings routing ids
   to the host once per layer, so a captured graph would replay capture-time
   copies. A device-side table walk with a device-resident slot mapping removes
   that sync and would fold the movement back into one graph (section 5.3 (b)).

Only the disk phase (`~53%` of the token, NVMe-bandwidth-bound at 7.03 GB/s)
is left with real headroom, and the pool therefore has to move fewer bytes:
more L2 (sub-linear, RAM-capped at ~160 GiB on this box) or fewer experts
routed (a model property).

### 2.4 Decode at the I/O ceiling (native Linux, Gen5 x4, per-layer graphs)

Re-measured after moving the weights to the native Linux Gen5 x4 partition
(`nvme0`, `0000:01:00.0`) with the per-layer region graphs enabled (section
5.3 (a)), 120 GiB L2 / L1 88 / LRU, same three-request protocol, five 40-token
windows per run:

| bucket | ms/token | what it is |
|---|---|---|
| disk | 297 | host blocked in the O_DIRECT read (98.5 experts/tok, ~11.6 GB/s) |
| H2D exposed | 167 | the part of the L2 -> L1 copy outside the disk window |
| classify | 23 | host routing and disk planning (`ids` 4 + `state` 19) |
| other | 64 | `id wait` 61 + launch/head 3 |
| **token** | **553** | **1.81 tok/s** (two runs: 552.8 / 552.6 ms) |

The copy splits into two batches, and separating a *span* from the part of it
actually *blocked* on the DMA is what makes the budget legible -- the single
`copy_ms` figure over-reports by counting the whole disk window the early batch
was issued into:

| batch | span | blocked | pairs/tok |
|---|---|---|---|
| early (L2-resident, issued before the read) | 380 | 82 | 238 |
| pending (SSD misses, issued after the read) | 88 | 87 | 98.5 |

On the device side, CUDA events around the region replays split the compute as
region 1 (attention + router + the id hand-off) 35.7 ms/token, region 2
(shared + routed experts + hyper-connection) 27.4, launch 1.4. That 63.1 ms *is*
the 61 ms `id wait`: the host's wait is device compute, not a bubble, and the
per-layer graph change has no launch headroom left to win.

Directions measured and rejected in this configuration:

* **Prefetch.** Scoring candidate predictors against the SSD-bound miss set (the
  only bytes a prefetch could save) gives ~1% coverage from the heat table's
  top-4 and 0% from the previous token's routes: both name experts that are
  already resident, which is exactly the complement of the miss set. The demand
  misses are the cold/evicted long-tail rows no routing-history predictor
  reaches.
* **A larger L1 pool.** Replaying the captured route stream against global
  caches: 88 slots reach 11% (the pool already achieves 8.1%), 352 slots 26%,
  and only ~704 slots (44%, ~24 GB of VRAM) would cut the copy volume
  materially.
* **PCIe throughput.** The fused multi-bank gather runs at 39 GB/s, 97% of a
  contiguous pinned->device copy (40.2 GB/s), flat from 1 to 64 experts per
  call, with no measurable per-call staging cost.
* **L2 slot clustering.** With the SSD read ablated the same gather reaches
  40.3 GB/s, so it carries no address-locality penalty to recover: its ~22 GB/s
  in production is host-DRAM read/write contention against the concurrent NVMe
  read (~46.5 GB/s STREAM read on this box), not where the slots sit.

Both remaining exposures sit behind hardware limits: the 82 ms of early-batch
spill is DRAM-fabric contention the box cannot arbitrate, and the 87 ms second
hop needs GPUDirect Storage (section 4), which this machine does not offer.
1.81 tok/s is the ceiling for this design here.

### 2.5 Long-prompt prefill: whole-layer arena vs on-demand waves

A prefill experiment (`--dsv4-stream-attn`, an opt-in flag that carves the
12.55 GiB arena out of the attention weight blob) forces long prefixes onto the
**whole-layer** path instead of the low-VRAM wave path. Measured A/B on one
462-token prompt - a single request, which the 384-token per-step prefill
budget slices into 384 + 78 - with 120 GiB L2 / L1 88 / LRU and per-layer
region graphs on. All three arms ran sequentially on the same drive:

| arm | long-prompt TTFT | prefill wall | SSD read | L2 -> L1 / arena H2D | expert GEMM |
|---|---|---|---|---|---|
| A: waves (default, no flag) | 103.8 s | 101.9 s | 507.2 GiB | 680.9 GiB (14.0 s exposed) | 0.4 s |
| C: `--dsv4-stream-attn` + waves | 104.2 s | 102.2 s | 507.2 GiB | 680.9 GiB (14.0 s exposed) | 0.4 s |
| B: `--dsv4-stream-attn` (whole-layer) | 225.5 s | 222.4 s | 1469.3 GiB | 1531 GiB (hidden) | 0.3 s |

B's wall equals its worker's SSD read time (222.4 vs 222.1 s): prefill is 100%
disk-bound and the arena copy, the GEMM and the 384-expert selective admission
all hide inside the read. The 2.2x is a byte effect - whole-layer reads **all
384 experts of every layer** (12.55 GiB/layer x 61 layers x 2 chunks = 1469 GiB)
while the wave path reads only the routed experts (507 GiB). Both run at the
same effective read bandwidth, so fewer bytes is the only way to win.

Why the depth-2 pipeline cannot rescue it:

* The overlap worth having is ~0.4 s/layer of compute against a 1.9 s/layer
  read, so the steady state is the read either way.
* A second chunk re-reads the whole pool: L2 holds 3222 slots against 23424
  experts, so nothing survives between chunks, and chunk 2 (78 tokens) still
  pays a full 703.7 GiB.
* The `T x top_k >= num_experts` crossover is far too loose here: 78 tokens x
  6 routes clears 384 nominally, but only ~271 experts are distinct, so a chunk
  whose working set fits L1 is charged a 384-expert read.
* Even at the 11.6 GB/s link peak a single pool pass is 66 s, above the 60 s
  target before any overhead.

Attention streaming itself is free at prefill time (A vs C: +0.4%, within
noise); the whole 2.2x comes from the whole-layer switch it forces. The flag
therefore stays off and the default low-VRAM boot keeps the on-demand wave
path, the fastest prefill on this box.

Measurement note: these arms ran on the Gen4 x4 partition (a second copy of the
checkpoint on the root drive, `nvme1n1`). The Gen5 x4 partition (`nvme0n1`, the
section 2.4 machine) gives 73.8 s for the same A prompt and 550 ms/token decode.
The two copies of the checkpoint are identical, so mixing them across a
comparison overstates or hides 30-40%; always pin the model path to the
partition under test.

## 3. v2 work

Two commits on the `v2` branch, both measured on the reference machine:

1. `feat(moe): log per-token tier timing during decode` - a 40-token window in
   the coordinator reporting disk/H2D/classify/other milliseconds,
   experts/pairs per token, L1/L2/SSD rates, and anchor hits/steals. Chunked
   prefill waves suspend timing and re-arm warming on completion. This is
   observability only.
2. `perf(moe): keep fp8 lm_head resident and anchor l1 experts per layer` -
   (a) the low-VRAM bf16 lm_head is requantized to block FP8 on device and
   stays resident (0.86 GiB vs a 1.73 GiB host staging buffer H2D'd every
   step); the freed activation reserve enlarges the L1 budget. (b) Per-layer
   anchor slots as described above. End-to-end decode improved roughly 4-5%
   (about 2.05 s/token to about 1.95 s/token on the fixed octopus prompt).

Negative results kept for the record:

* **Windowed/decayed heat (`--expert-tier-heat-decay`) was implemented and
  measured: no effect.** The concern was that the non-decaying counts let an
  early topic pin the anchors; the measurement says the per-layer ranking is
  stable across topics, so aging it changes almost nothing. On the fixed
  three-request protocol at 120 GiB: `--expert-tier-heat-decay 2` gives an L1
  hit rate of 6.18% and 28.5 anchor hits/token, byte-identical to the
  non-decayed baseline (5.8/7.6/5.5/6.0/6.0% per window, ~27-35 anchor
  hits/token), with wall time inside the +/-4-8% run-to-run noise. Two
  independent reasons bound the idea: (a) at most one expert per layer is
  anchored, so anchors are ~27 of ~366 routes per token and an anchor hit only
  saves the L2->L1 copy (~0.85 ms), capping the ceiling at ~1-2% end to end;
  (b) the all-time hottest expert per layer already coincides with the recent
  one, which is what makes the decay a no-op. An earlier variant that aged the
  table at the post-prefill warming instead of before the new request's routes
  could not change the ranking at all -- a request's prefill and the previous
  request's decode land between the same two decays and always carry the same
  weight -- so only the "age before the new routes land" form is a real test.
  The knob is kept (default 0 = off) as an experiment switch, not a win.
* **The L2/L1 replacement policy has no headroom.** `--expert-tier-policy slru`
  (probation/protected LRU: a row must be reused before it is protected, so the
  one-shot long tail cannot displace a re-read row) was implemented and measured
  on top of the overlapped movement at 120 GiB:

  | | token ms | L2 hit | SSD miss experts/tok | L1 hit | anchor hits/tok |
  |---|---|---|---|---|---|
  | lru | 902.4 | 66.2% | 95.3 | 7.8% | 28.5 |
  | slru | 897.0 | 68.1% | 93.9 | 6.3% | 22.4 |

  The L2 side does improve slightly (+1.9 pp hit, -1.4% SSD misses) but SLRU
  gives it back in L1: the general pool's probation budget (`slot_count // 4` =
  22) is *smaller than the 61-slot anchor region*, so anchors seeded with a
  single route land in probation and are drained preferentially -- anchor hits
  fall 21% and the L1 hit rate with them. Net -0.6%, inside the +/-4-8% run
  noise. Taken with the decay result above and LFU's 78% regression, the
  conclusion is that the tiered pools are **capacity-bound, not policy-bound**:
  routing is flat, so there is no stable hot set for a smarter ranking to
  protect, and only more L2 bytes move the hit rate. LRU stays the default and
  `slru` stays available as an option.
* **Kernel-launch fusion is below the measurement floor.** Per token the fp8
  linears issue 2,906 of the 11,954 launches (972 `_act_quant_fp8_kernel` +
  967 `_fp8_act_gemv_splitk_kernel` + 967 `_splitk_reduce_kernel`), i.e. three
  launches per M==1 `block_fp8_linear`, of which there are ~16 per layer. The
  only numerically safe fusion is inlining the activation quantizer into the
  split-k GEMV (each split already covers whole 128-K blocks, so a per-block
  re-quantization is bit-exact and removes ~970 launches, 8% of the total);
  present-valued that is ~10 ms of the ~176 ms `other` bucket, well under the
  run-to-run noise. The version that would matter is the one the v1 control
  plane blocks: with the host-side classification replaced by a device-side
  table walk, the compute phase becomes CUDA-graph capturable and the ~120 ms
  of Python dispatch behind those launches goes away. Not attempted: the payoff
  is not separable from noise without the graph change.
* **CPU offload of the L2-resident experts is obsoleted by the overlapped
  movement.** The proposal was to compute the ~243 L2-hit experts per token on
  the CPU straight from pinned RAM, keeping their 9.5 GiB/token off PCIe. It
  needs a C++ change first: `CpuMoeExecutor` addresses weights as
  `layer_base + expert * row_bytes` (one static base per layer), while the L2
  pool is a dynamically assigned slot pool, so the CPU kernel has no way to
  reach a slot by `(layer, expert)` without a pointer-table indirection. More
  decisively, the overlapped movement already hides that traffic: the L2-hit
  copies now run inside the disk read (H2D fell 291 -> 87 ms/token), so moving
  them to the CPU would save little on the critical path while adding a second
  consumer of the same host DRAM bandwidth. Dropped rather than built.
* **Cross-layer decode prefetch was implemented and fully reverted.** With
  384-choose-6 long-tailed routing, the next layer's routes are unknowable
  until its gate runs; speculative prefetches hit at ~2% while the break-even
  needed ~50%, and speculative O_DIRECT contended with H2D for the host
  memory/PCIe fabric (H2D regressed from ~490 ms to 710-940 ms; end to end
  -20%). Decode batch 1 offers no reliable look-ahead signal.
* **CPU/GPU hybrid MoE (`q*`) was measured, not implemented.** `ft bench bw`
  on this machine: CPU STREAM read 25.9 GB/s, PCIe linear H2D 25.7 GB/s; the
  ds_fp4 CPU MoE kernel reaches only 10.7 GB/s alone (14.0 at the dsv4
  geometry) and collapses to 3.7-7.5 GB/s when overlapped with PCIe gathers,
  because both drain the same DRAM controller (zero-sum: their combined
  bandwidth equals the DRAM ceiling). All formats resolve to `offload`
  (threshold is CPU >= 2x PCIe); block-fp8 has no CPU weight path at all.
  Hybrid only wins on machines where CPU DRAM bandwidth is an independent,
  abundant resource (multi-channel server with a narrower PCIe generation).

## 4. GDS decode proposal (native Linux, not implemented)

### 4.1 Motivation and measured facts

The SSD-miss path currently moves every missed expert twice across the GPU
ingress: SSD -> pinned L2 (host DRAM) and L2 -> L1 (PCIe H2D). GPUDirect
Storage can DMA NVMe data straight into VRAM buffers without touching host
DRAM. The SSD is source-limited at ~8 GB/s while the Gen5 PCIe ingress does
~25.7 GB/s, so a GDS transfer would leave roughly 17 GB/s of ingress free for
concurrent L2->L1 copies - and CPU MoE on RAM-resident experts drains DRAM,
which the GDS path never touches.

Measurements supporting the model:

* Layer-shaped random O_DIRECT reads on the real FTW shards (two experts x
  four banks per IO batch, 21/10.5/1.3/0.66 MiB blocks, queue depth 6-8):
  **8.0-8.2 GiB/s**, p50 5.5-7.9 ms; 34 MiB whole-expert reads at QD4:
  7.9 GiB/s. The small per-layer queue depth holds the same bandwidth as the
  token-aggregate QD32 reader (~8.7 GB/s) because each IO is tens of MiB.
* `ft bench bw`: PCIe linear H2D 25.7 / D2H 17.8 GB/s; ds_fp4 CPU MoE
  10.7 GB/s; overlapped CPU 3.7 + PCIe 17.4 GB/s.
* One layer's ~1.6 SSD-miss experts (~54 MiB) would take ~6.5-7 ms of GDS
  time; its ~4 L2-hit experts (~136 MiB) fit the residual ingress in about
  the same window.

**Environment gate: GDS is unavailable on WSL2.** `gdscheck -p` reports
`NO GDS SUPPORT - Reason: GDR=unsupported`, all filesystems in `compat`
mode, the GPU is para-virtualized (dxgkrnl), the root disk is a Hyper-V
virtual SCSI disk, and the nvidia-fs kernel module cannot be built for the
microsoft-standard kernel. In compat mode `gdsio` confirms the bounce:
GPU_DIRECT (6.0 GiB/s) equals explicit Storage->CPU->GPU (6.1 GiB/s) and is
slower than Storage->CPU (7.6 GiB/s). cuFile itself is Linux-only in every
current CUDA release; Windows and WSL2 are not supported. Validation
therefore requires **native Linux on a host with direct NVMe**.

### 4.2 Algorithm model

Per decode layer, once the gate has produced the six routes:

```
phase A (concurrent):
  [GDS channel]   SSD-miss experts:   NVMe -> L1 slots directly   (~8 GB/s, source-bound)
  [H2D channel]   L2-hit experts:     pinned L2 -> L1 slots       (~17 GB/s residual ingress)
  [CPU channel]   a fixed, decided-at-classify subset of L2 experts computed by CpuMoeExecutor
phase B (drain):
  any L2 experts not finished/assigned when the GDS batch completes go by H2D;
  the GPU takes all remaining expert computes (no timeout-based racing)
reduce:
  weighted expert outputs (GPU slots + CPU-returned buffers) merge in the existing MoE reduction
```

Design rules:

* The split between CPU and GPU for RAM-resident experts is **statically
  decided at classification time** (whole experts, first k), never by
  run-to-completion racing, to avoid duplicate compute and flag contention.
  The CPU subset is optional and second-order: the residual ingress already
  hides most L2 experts.
* SSD experts are never placed in L2; they land directly in L1 slots tagged
  `gds-direct`. RAM-backed L1 slots are tagged `replica` as today.

### 4.3 Required changes to the current implementation

Implemented (items 1-3), behind `--expert-tier-gds {auto,off}` (default `auto`,
which probes the capability and silently keeps the two-hop path when GDS is not
usable):

1. **Slot backing tag**: `VramExpertCache` slots carry `SlotBacking.REPLICA` or
   `GDS_DIRECT` (`freetoken/moe/tier/types.py`). The L2 reclaim guard narrows
   from "all L1 occupied" to "L1 replica subset": `occupied_replica_refs()`
   replaces `occupied_refs()` in `TierMoeCoordinator._fill_missing`, and
   `reserve(..., direct=...)` tags the refs admitted by the direct path.
2. **Relaxed inclusion (read-only, no writeback)**: `GDS_DIRECT` slots have no
   pinned backing and no D2H path; eviction drops metadata only. The slot state
   machine (FREE/FILLING/VALID, completion, refcounts) is reused verbatim, with
   `CuFileBackend` (`freetoken/moe/tier/gds_disk.py`) as the FILLING reader
   instead of the io_uring reader. Destination registration is refreshed across
   a runtime L1 resize (`deregister_destination` then `register_destination`).
3. **In-flight admission cap**: `gds_fill_cap` bounds the refs admitted to the
   direct path per step; the remainder fall back to SSD -> L2 -> L1, so the
   number of slots committed to one cuFile batch stays bounded. The capacity
   clip `l1 <= l2` in `tier_budget`/`validate_rebuild` is deliberately kept:
   it is conservative rather than wrong, and item 6 is the change that would
   replace it.

Still proposals:

4. **Promotion/demotion**: a persistently hot `GDS_DIRECT` expert entering L2
   via a background SSD->L2 read (never D2H) when it is evicted or during idle
   slots; initial placement still comes from the heat-driven warm phase.
5. **Placement policy**: windowed/decayed heat is implemented behind
   `--expert-tier-heat-decay N` (default 0 = off) because the non-decaying
   global counts let an early topic pin the anchors after it has gone cold; see
   the heat-table note in section 1. Per-layer quotas under LFU remain a
   proposal. LFU placement is secondary -- routing is flat (the single hottest
   expert per layer draws only ~6-7% of routes) and most of the projected gain
   comes from removing the second PCIe hop.
6. **Regime solve**: report a replica cap and a per-step fill cap instead of
   the single inclusion-derived L1 bound.

### 4.4 Validation status

The runtime gate is a two-level capability probe, not an assumption:
`unavailable_reason()` checks the static preconditions (the `nvidia_fs` kernel
module and a loadable libcufile), and `is_gds_available()` additionally
registers and drops a throwaway device buffer. The second level is not
cosmetic -- cuFile reports success in compat mode and `cuFileRead` keeps
working through a host bounce, so only a real registration distinguishes a
usable path from a silently slower one. `CuFileBackend` self-tests the same way
at construction, and both `make_gds_backend` and the L1 pool registration in
`build_tier_runtime` log the reason and fall back instead of failing the boot.

1. `gdscheck -p` shows the NVMe filesystem as `nvidia-fs` (not `compat`) and
   no GDS warning; the model resides on a native ext4/xfs partition on a
   direct NVMe drive. **Not reachable on the reference native-Linux box -- the
   blocker is the platform, not the software.** `nvidia-fs-dkms` 2.30.2 builds
   against kernel 7.0.0-38-generic, loads at boot, resolves its `nvidia_p2p_*`
   symbols against the open 595 driver and exposes its 16 character devices,
   yet no device becomes usable:
   * `gdsio -x 0` fails every time with `cuFile buffer register failed : nvfs
     internal driver error` (`cuFile error 5048`), while `-x 1`/`-x 2` run at
     ~6 GiB/s. `-b` (skip bufregister) "passes" at the same ~6 GiB/s as
     `-x 2`, which is the bounce, not a direct transfer.
   * `/proc/driver/nvidia-fs/stats` counts `Bar1-map: n=8 ok=0 err=8` after
     every attempt, and `peer_distance` lists the GPU and both NVMe drives
     with `np2p=0`.
   * `gdscheck -p` names the cause directly: `Found ACS enabled for switch
     0000:00:06.0`, the root port the GPU (`0000:02:00.0`) hangs off. ACS
     redirect on the switch fabric keeps peer traffic off the direct path, so
     nvidia-fs cannot map device memory at all.
   * **Tested and ruled out**: `iommu=pt` (the GPU and both drives are in
     different IOMMU groups, so translation was the first suspect) changed
     nothing -- registration failed identically after a reboot, which is what
     a routing-layer block predicts. `pcie_acs_override=downstream` is not
     available either: the Ubuntu kernel carries no `pcie_acs_override`
     parameter (a `strings` check on the image finds none), and the Legion
     firmware exposes no ACS control.
   * Re-verified from the native Linux Gen5 partition (`nvme0`): identical
     failure -- `gdscheck -f` registers the file but fails device-pointer
     registration with `nvfs internal driver error`, and `gdsio -b` (the bounce
     a forced cuFile fallback would take) reads the shards at 9.54 GiB/s at
     QD 4, below the engine's existing direct path at ~11.6 GB/s. Falling back
     to cuFile would therefore be a regression, not a tie.

   Gates 2-4 therefore stay unrun on this machine; the decode A/B (4) remains
   the open item, and on laptop-class hardware with an ACS-redirected fabric
   it may never be run. The feature is implemented and unit-tested, but
   "validated on a GDS-capable host" is still outstanding -- a desktop or
   server board with a switch that leaves peer traffic alone.
2. `gdsio -x 0` (GPU_DIRECT) is clearly faster than `-x 2` (Storage->CPU->GPU)
   and approaches `-x 1` (Storage->CPU) on the FTW shards.
3. A GDS || H2D concurrency microbenchmark demonstrates the ingress actually
   splits ~8 + ~17 GB/s rather than serializing.
4. A single-layer GDS prototype reads the four banks into fixed L1 slots and
   matches the existing SSD->L2->L1 path numerically; only then integrate the
   state machine changes and run A/B decode timing.

What the unit tests do pin down without the hardware
(`tests/moe/tier/test_gds_disk.py`, plus the `FakeGdsBackend` cases in
`test_tier_coordinator.py`): the `CUfileDescr_t`/`CUfileError_t` ABI against
`cufile.h`, the probe's fallback at both levels (and that a failed registration
is refused rather than trusted), shard-handle and destination registration
(including the sub-view short circuit and the resize path), the piece offset
arithmetic, short-read and unregistered-destination errors, that a direct fill
lands byte-identical expert rows in L1 without creating an L2 slot, that a
`GDS_DIRECT` occupant is invisible to the L2 reclaim guard, that the admission
cap spills the remainder to the two-hop path, and that a failed cuFile batch
rolls both tiers back.

Main risks: real per-layer GDS bandwidth and tail latency at QD ~6 on the
target drive, ingress sharing behavior under concurrency, and cuFile
registration/batch behavior with the multi-bank FTW layout.

## 5. CUDA-graph plan for tiered decode

A whole-forward graph is impossible under tiered: the expert movement classifies
routing on the host, blocks on the disk read and synchronizes a copy event, so
the engine used to force `cuda_graph_max_bs = 0`. Staged path (a) -- per-layer
compute subgraphs with the movement left eager -- is now implemented on DSV4
low-VRAM boots for **-13% to -21.5% end to end** at 120 GiB (787 ms mean, ~776 ms
steady state; the spread is host load, section 5.3). A second family opts in the
same way when its `ModelSpec` sets `tier_layer_graphs` (`glm_moe_dsa` does, worth
**-5.1%** there; that family also has to stage `batch.positions`/`batch.out_loc`,
which it reads in-graph and the scheduler re-allocates every step -- see
[glm-tier-perf.md](glm-tier-perf.md)). This section records why the
whole-forward graph stays blocked and what the later stages would buy.

### 5.1 Why it is blocked

Capture in this repo wraps the *entire* `model.forward()`
(`engine/graph.py:_capture_graphs`), so a captured graph replays only if nothing
inside the forward talks to the host. The legacy offload cache satisfies that:
its classification (`lru_ensure`, a flashlib device kernel over
`slot_for_id`/`id_of_slot`/`usage`/`step`/`evict_slots`/`src_indices`) and its
copy (`fast_index_copy_multi`) are both device kernels whose counts live in
device scalars, because its "misses" are PCIe gathers with nothing host-side to
decide. Tiered breaks it in three places per layer:

1. `ensure_experts` does `expert_ids.reshape(-1).tolist()` -- a device -> host
   sync -- then classifies in Python, then copies the remapped ids back.
2. The SSD misses block on the `io_uring` reader, which is a host syscall and
   cannot be recorded into a graph at all.
3. `copy_missing` synchronizes the per-batch completion event to bound the L2
   source retention.

The copy kernel itself is already graph-safe, and the device tables a
device-side walk would need already exist and are documented as such:
`VramExpertCache.mapping_device` (published on every commit),
`ExpertRamCache.build_device_tables`/`slot_pointer_table` ("must run before CUDA
graph capture"). What is missing is the classification kernel and a way to get
the disk I/O into a capturable stream.

### 5.2 Measured headroom

Two figures bound the prize and the ceiling:

* Of 11,954 launches/token, the non-blocking CUDA API cost is only 31.7 ms;
  `cudaMemcpyAsync` adds 5.1 and the blocking syncs are the disk/H2D waits that
  section 2.3 accounts for separately. The remaining ~120 ms sits in Python and
  framework dispatch (~10 us per launch) and is exactly what a graph removes.
* **41.4% of those launches are plain torch elementwise kernels** (4,951/token
  for 6.2 ms of GPU time, ~81 per layer), which looked like a cheaper slice of
  the same prize. It was surveyed and it is **not**: this repository has already
  been through that cleanup, by exactly the pattern it should be done with. The
  rope is the worked example -- `ops.py` records that "the prior torch path
  (~3-5 small at::native kernels per call), called for q/kv/o in every layer" is
  now one Triton kernel -- and the hyper-connections, act-quant and swiglu are
  the same. The layer-invariant index work is already hoisted and threaded per
  forward (`window_ctx` -> `wctx`, with an explicit note that it must NOT be
  cached because a graph capture re-runs the forward on the same metadata), and
  `_window_ar`/`_freqs_cis` are built once. What is left is ~20 idiom families
  at 1-2 launches each per layer (`where(c, full_like(x, -1), x)` pairs,
  `clamp_min`, `div(rounding_mode=floor)`, `index_select`, `scatter`,
  `index_copy_`), i.e. diffuse rather than a chain. The safe micro-fixes worth
  ~250-500 launches/token are ~2-5 ms (0.3-0.5%), an order of magnitude under
  the run noise; removing the whole ~50 ms needs either one fused Triton kernel
  replacing the per-layer global-slot-index construction (numerics- and
  addressing-critical) or the graph below, which subsumes it. Conclusion: go
  straight to (a).
* Ceiling: even with zero host cost the disk is 407 ms/token at 150 GiB
  (section 1), so the hierarchy tops out near 2.1-2.4 tok/s on this box
  regardless of the graph.

### 5.3 Staged path

* **(a) Compute-only subgraphs -- implemented (DSV4 low-VRAM).** Each layer's
  compute runs as two device-only region graphs and the movement stays eager
  between their replays:

  * region 1: `hc_pre -> attn_norm -> attn.decode_step -> hc_post`, then
    `hc_pre(ffn) -> ffn_norm -> router`. It ends on the RAW expert ids.
  * eager: `decode_move` = `ensure_experts` + `copy_missing`, unchanged.
  * region 2: shared + routed expert compute, then the FFN `hc_post`.

  `models/deepseek_v4/tier_graph.py` owns 122 graphs per captured batch size
  (`Block.decode_attn_region` / `Block.decode_ffn_region` are the capturable
  halves, `MoE.route` / `MoE.compute` the split seam, `MoELayer.decode_move` /
  `decode_experts` the movement seam). Every region input and output lives in a
  fixed buffer allocated once, so the addresses a capture baked stay valid; the
  movement publishes the routed slot ids into a static `[bs, top_k]` int32
  buffer that region 2 reads. `--expert-tier-layer-graphs off` restores the
  eager path. A warm pass runs both regions plus the movement once before
  recording anything (a JIT compile inside a capture stream is a hard error),
  and the coordinator's per-token timing window is suspended for the capture so
  it emits no bogus `[tier-timing]` line.

  Captured for **bs = 1 only**: a padded dummy row routes experts the tiered
  pool would otherwise never hold, and that L2 churn costs more than the graphs
  save, so wider decode batches stay eager (they keep the old unpadded path).
  Boot cost: 122 captures, 7.4 s.

  A/B on the reference machine, back to back, same box and process settings on
  both sides (120 GiB L2 = 3618 slots / L1 88 / LRU, section 2.3's protocol: 5
  windows of 40 decode tokens). D1 is on in BOTH arms -- it is the default and
  the run passed no `--expert-tier-early-copy`, and the log's `overlapped` field
  (0 only with early-copy off) is nonzero in both.

  | | eager (`--expert-tier-layer-graphs off`) | per-layer graphs (`on`) |
  |---|---|---|
  | token | 1002.8 ms | **786.8 ms** |
  | disk | 480 ms | 485 ms |
  | H2D | 109 ms | 91 ms |
  | classify | 214 ms | 147 ms |
  | other (compute/attn/head) | 199.6 ms | **64.4 ms** (-68%) |

  The eager column is CPU-bound and moved with the host that day: the SAME
  config (D1 on, no graphs) recorded **902.4 ms** (section 2.3's table) on a
  quieter run, with disk 477 against today's 480 -- identical -- but H2D/classify/
  other each tens of ms higher (`other` 177 -> 200, `classify` 161 -> 214). The
  graph column removes CPU-bound work, so it lands at **787 ms either way**. Read
  the win as **-13% against the quiet 902.4 and -21.5% back to back on the loaded
  box**; the absolute to carry forward is the graph arm's own steady floor, ~776 ms
  (its last two windows).

  Two effects are mixed in. The expected one is the compute region: `other` falls
  135 ms, between the spike's ~98 ms (region 1 alone, `hc_pre -> attn_norm ->
  attn.decode_step -> hc_post`, measured at eager 2.1-2.8 ms/layer against
  0.67-1.04 ms/replay, 61/61 bit-identical) and a per-token reading of section
  5.2's ~120 ms launch census. The other is `classify` (-67 ms): the host-side
  classification inside `ensure_experts` is faster when the CPU is not also
  launching ~11,954 eager kernels per token, so the graph arm reclaims part of
  the host time that census counted. The movement itself is untouched -- L1 hit
  7.5 vs 7.5%, L2 hit 66.1 vs 65.7%, SSD miss 25.6 vs 26.5 experts/token, with
  disk equal within noise and identical routed work per token.

  Both arms still drift down as the heat table and L2 warm (eager 1130 -> 901 ms),
  so the paired gap narrows from 298 to 128 ms across the run. A third pair at
  88 GiB, taken while the box carried 70 GiB of pytest scratch in tmpfs, showed
  the same direction a third time (-9.6% there) -- the same host-load effect, so
  the margin should not be read as a fixed percentage.

  `tests/models/test_deepseek_v4_tier_graphs.py` pins that a replay reproduces
  the eager regions bit-for-bit off freshly staged inputs (a fake layer, so it
  needs no checkpoint).

  Not done here: the head (`hc_head`/`norm`/`lm_head`) still runs eager outside
  the layer loop, and the movement is still host-classified.
* **(b) Device-side classification.** Write the tiered analogue of `lru_ensure`:
  look up `mapping_dev`, rewrite the routed ids in place to slot ids, and compact
  the misses into a fixed device buffer with a device count. The host still has
  to see the miss list to plan disk reads, so one small sync per layer remains.
  This would be the biggest engineering piece, because the tiered state machine
  is far richer than the flat legacy LRU (per-layer anchors, the inclusion guard,
  the `REPLICA`/`GDS_DIRECT` backing tags, the L2 admission cap).

  **Measured and rejected, before building it.** The timing window was split into
  `sync` (the layer's id D2H wait, outside `ensure_experts`) and
  `classify = ids + state` first, and the split says there is nothing here
  to win. At bs = 1 a layer routes `n_activated_experts = 6` experts -- 61 calls
  per token, not ~340 per call, which is where an earlier estimate of this
  item's value went wrong. `state` is the host state machine the
  kernel was to leave alone -- the L1 reserve and early-copy issue, plus (the
  finer split at the end of this section later showed) mostly the L2 `_reclaim`
  walk. `sync` (61 ms) is the D2H wait for region 1's replay, and the host
  cannot skip it because it needs the miss ids to plan the reads. `ids` (63-72 ms)
  is not Python at all: measured in isolation, `heat.add_host` is 3.6 us, the
  refs/hit-miss split 0.6 us and an idle-stream id round trip 11 us, while the
  pageable `mapped.to(device)` blocks on the stream and therefore drains D1's
  still-in-flight early copies (~1 ms/layer). Staging that write-back through a
  pinned buffer instead (10 lines, kept) drops `ids` to 5-9 ms -- and the wall
  does **not** move: `h2d` rises by the same 65 ms, because the drain was
  absorbing an early-copy wait the pipeline pays anyway. Two runs at 787 and 808
  ms mean, each with a +-40 ms window spread, are indistinguishable. A device-side
  classifier can remove `ids` and none of `sync`/`state`, so it would buy ~0 ms.
* **(c) Host work inside the graph stream.** `cudaLaunchHostFunc` can inject a
  host callback into a captured stream -- there is precedent in this codebase
  (`kernel/csrc/cpu_moe/cpu_moe_ext.cpp`, the flag handshake) -- so a captured
  graph could fire the disk read as a host node. This is what would make the
  *movement* capturable and let (a) collapse back into one whole-forward graph.
  It also serializes the callback against the stream, so it must not be used to
  hide latency, only to sequence it.

Order: (a) is done, (b) is measured and rejected, and what is left is (c). The
graph work is finished being the lever, and the post-(a) token decomposed at
~810 ms as: disk 484, exposed H2D 153, `state` 102, `sync` 61 (the D2H wait for
region 1, the only remaining exposed host sync), plus ~10 of id transfer and
enqueue. The disk is the ceiling (section 5.2) and the exposed H2D is bounded
by the same bytes it moves, so both shrink only with a better L2/L1 hit rate,
which is RAM-capped on this box.

A finer split of `state` put ~13 ms on the L1 side (anchor guard 5, copy
descriptors 4, disk-read planning 4) and the rest inside `l2.reserve`:
`_reclaim` walks all 3618 slots to build the candidate list and then ranked the
whole list to pick ~1.6 victims. That is pure host bookkeeping, so it was the
one place left where software (not RAM, not the SSD) set the token time. It was
cut in two steps, each measured as an interleaved A/B (`A B A B`, same box and
settings, five 40-token windows per run, two runs per arm):

| `l2` victim selection | token | `l2` |
|---|---|---|
| `sorted()` over the full key | 755.5 ms | 49.0 ms |
| `heapq.nsmallest(count, ...)` | 733.4 ms | 26.6 ms |
| flat mask + `numpy.lexsort` | 738.6 ms | 9.6 ms |

The first two rows are one A/B, the third is a second one taken ~3 h later, so
only each pair compares: the box drifted ~40 ms slower in between (the same
`heapq` code measured 733.4 and then 773.5). Against its own contemporaneous
baseline the `nsmallest` change is -2.9% and the vectorised one -4.5% (paired
deltas -31.6 and -38.2 ms).

Both keep the eviction decision bit-identical, which the logs confirm: disk
time, expert counts, L1/L2 hit and the re-route rate are equal window by
window, and the wall delta tracks the ranking delta (step 1: -22.1 ms of wall
against -22.4 ms of `l2`). Equivalence holds because the key carries the slot
index and is therefore a total order, so `nsmallest` and a lexsort return the
same slots; `tests/moe/tier/test_eviction.py` pins that against a plain sort on
random states and candidate orders.

The vectorised step removes the walk itself: the cache keeps `_evictable`, a
`bool` mask projected from its slot objects at every state transition (`_Slot`
stays the source of truth), and the policies keep their per-slot timestamps in
int64 buffers that the ranking reads as zero-copy views. `victims()` keeps its
signature, so the L1 cache and the unit tests still pass plain lists.

A third step was taken later, on the GLM deployment, where the same walk runs
against a 6062-slot pool: the `(step, slot)` pair is packed into one int64 key and
the ranking partitions at `count - 1` instead of sorting, which is the same victim
set in O(N) rather than O(N log N) (186 us -> 18 us per layer in isolation, -9.4 ms
of `l2` per token, -1.0% of the wall). See
[glm-tier-perf.md](glm-tier-perf.md) 1.2 and 3.2.

`state` is now ~25 ms (l2 9.6, guard/copy/plan 13) of a ~740 ms token, so the
host bookkeeping bill is nearly paid. What is left above it is `sync` 61 ms
(region 1's replay -- real GPU work the host must wait on before it can plan
the reads) and the disk, neither of which is host-side.
