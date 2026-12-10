# RTX 5090 Laptop: DeepSeek V4 Pro decode measurements (2026-11-07)

This record preserves ten fresh, completed benchmark processes. Three main K6 controls were interleaved with three candidate K6 runs; candidate K5 has three fresh runs and main K5 has one explicitly labelled control. Earlier single-run screens and both resource-postcheck failures are excluded from these medians. The decode investigation did not rerun 8K prefill; the subsequent README summary is documented separately below.

## README summary sources

The subsequent README update combines the following records. These entries are not a single controlled A/B series, and the historical K6 decode value is not the November 7 median below.

| README entry | Published tok/s | Measurement source |
|---|---:|---|
| K6 prefill, 8192 fresh tokens | 13.59 | November 6, three-run median |
| K5 prefill, 8192 fresh tokens | 24.84 | November 6, three-run median |
| K6 decode | 1.97 | Historical generic tiered runner; generated requests and internal timing windows |
| K5 decode | 2.182 | November 7 candidate, three-run median |

The November 6 prefill samples were 13.613709 / 13.585461 / 13.581850 tok/s for K6 and 24.432989 / 24.839141 / 25.153506 tok/s for K5. Both used the same accepted dense-quantization baseline, an 8K context, 85 L1 slots, and 4895 L2 slots. Their local raw evidence is preserved under `dist/probe/linux-dsv4-pro-nvfp4-160g-20261106-attempt03/`. The historical 1.97 tok/s source is documented in [tiered-moe.md](tiered-moe.md#l2-pinned-ram-sizing); the November 7 raw decode samples and protocol are recorded below.

## Results

| Configuration | Routing | Run 1 (tok/s) | Run 2 (tok/s) | Run 3 (tok/s) | Headline tok/s | Measured seconds |
|---|---|---:|---:|---:|---|---:|
| Main reference | K6 | 1.806011 | 1.802054 | 1.825596 | 1.806011 (median) | 110.741290 |
| Candidate (101 slots) | K6 | 1.803673 | 1.817832 | 1.820825 | 1.817832 (median) | 110.021156 |
| Main reference | K5 | 2.183941 | - | - | 2.183941 (single) | 91.577584 |
| Candidate (101 slots) | K5 | 2.173364 | 2.182194 | 2.184564 | 2.182194 (median) | 91.650885 |

Headline rates divide 200 by the sum of synchronized full-forward durations. Measured seconds are medians for n = 3 and the single value for n = 1. Whole-loop medians are 1.805986 for main K6, 1.817808 for candidate K6, and 2.182158 for candidate K5; the main K5 single loop rate is 2.183905.

Candidate K6 versus main is +0.655% by ratio of medians. The three paired changes are -0.129%, +0.876%, -0.261%. With only three pairs and the observed run range, this is not a statistical-significance claim or proof of a stable speedup. The K5 comparison is a candidate median (n = 3) versus a single main control (n = 1). The candidate has a numerically higher K6 median in this series, but the paired directions do not establish a stable improvement. This record does not promote a runtime or PA default.

## Precision and common protocol

Both modes retain the user-accepted partial dense quantization: 457 eligible FP8-block dense linears use NVFP4 W4A16; head and grouped `wo_a` remain FP8; routed experts retain native `ds_fp4`. Verified dense payload is 17,783,545,980 bytes (16.562218 GiB). K6 retains six routes; explicit lossy K5 keeps five with the existing routing rescaling. No additional quantization was introduced by the candidate. NO describes this accepted quantized baseline, not bitwise original-weight precision or broad accuracy parity.

Each fresh process loads the model, prepares 122 per-layer compute graph regions, runs the common 50-token prompt plus two teacher warmup forwards, and resets KV. Expert warmth from setup is retained and recorded. It then prefills the same 50-token prompt in chunks of 8 and appends exactly 200 frozen teacher inputs without early EOS. Both the constructor setting and the actual prompt chunk size are 8. Heat refresh is disabled (interval 0) in every final job; the archived worker/controller filenames do not mean the rejected dynamic 40 scheme was enabled. The 8192-token context is allocation capacity, not an 8K prompt before decode. Load, graph preparation, prompt prefill, tokenization and final serialization are outside the headline spans. No per-step logits trace/argmax is downloaded.

Prompt-ID SHA-256: `986c85b022417ec82a03cc4e9b1acb7e633633f895bea2939602b245c47a225e`.
Teacher-input SHA-256: `43ad334622cb172bb2b0d2be753c190acd81ababfc46b6c6a64f2dace1b09f41`.

## Hardware and allocated caches

Intel Core Ultra 9 290HX Plus, 24 logical CPUs, 183.878 GiB RAM; NVIDIA GeForce RTX 5090 Laptop, 24 GB class. NVML reports 24463 MiB while CUDA reports 23.421692 GiB usable. Driver 595.99.02, PyTorch 2.11.0+cu130, CUDA 13.0, benchmark Python 3.12.15, native Linux 7.0.0-38-generic. FTW is on the Gen5 x4 ext4 NVMe volume `/mnt/models` (`/dev/nvme1n1p5`); GPU link samples reach Gen5 x16. No governor or hardware clock was changed.

| Resource/policy | Main reference | Candidate |
|---|---|---|
| Expert L1 | 85 slots, 2.778 GiB | 101 slots, 3.301 GiB |
| Device workspace reserve | 1 GiB | 0.5 GiB |
| Expert L2 | 4895 rows, 159.989776611 GiB | Same |
| Context/actual prompt chunk | 8192 / 8 | Same |
| L1/L2 replacement | LRU / SLRU, decode window enabled | Same |
| Transport | Native DMA, async copy, deferred release, early copy | Same |
| Host allocator | Registered pinned tensor | Same |
| Anchor policy | Uniform, one slot per layer | Same; selected owned anchors retained correctly |
| Graph regions | 122 | 122 |

One expert row is 35,094,528 bytes; 4895 whole rows total 171,787,714,560 bytes. The RAM argument 162.72607421875 GiB includes the 160 GiB target, 1.72607421875 GiB host embedding and 1 GiB reserved sweep workspace. The full 61 x 384 expert pool is 765.598 GiB, so SSD misses remain inside timing. The GPU weight limit is 24 GiB; L1 caps follow the observed complete-slot capacity under each tested reserve. 101 slots still allow only 61 uniform layer anchors; extra general slots do not establish substantial reuse. The configuration with a 0.5 GiB workspace and a fixed chunk size of 8 is a decode experiment, not a validated automatic 8K prefill default.

The candidate corrects anchor warming that excluded an already-resident selected owned row, unnecessarily replacing it with a colder row. It retains selected rows in their existing slots and changes no bank addresses or weight math. This final A/B combines that functional correction and the workspace/L1 setting, so it does not isolate each contribution.

## Numerical and resource qualification

All six main/candidate comparisons with matching K values have bit-exact final 129,280-element FP32 vocabulary vectors: maximum difference 0, cosine similarity 1 and KL divergence 0. Capture occurs only after timing all 200 steps, at valid session cursor 250 / input position 249. This checks the final vector only; it is not a trace of all 200 positions, an 8K-prefill qualification or original-weight accuracy evaluation.

All ten formal jobs passed complete guard coverage: 9446 samples; minimum MemAvailable 9.210705 GiB; maximum worker RSS 164.375946 GiB; worker swap peak of 0 bytes; maximum per-job global swap growth of 0 bytes; full PSI avg10 peak of 0.0; guard failures 0; no sampled worker OOM. These figures apply to these ten formal jobs, not conversion or excluded experiments.

The user authorized an experimental 8 GiB available-memory floor. Worker MemoryMax / MemorySwapMax were 173 GiB / 64 MiB under a 169 GiB host contract; the persistent controller had an 180 GiB ceiling. The watchdog samples every 0.25 s. Scored acceptance additionally requires zero worker swap. Setup-only CUDA allocator release and clean-FTW-page fadvise were shared by both arms. One authorized sync/drop-caches preparation preceded the formal series; no per-job global cache clear was added. These are isolated experiment settings, not reduced public production memory guards.

## Historical reference and bounded screens

The retained [tiered performance record](tiered-moe.md) reports 1.97 tok/s / 507.3 ms per token for 160 GiB: two runs per arm, five internal 40-token windows per run, generic tiered `ft serve`, generated requests with 8/80/130 budgets, 16K capacity, L1 = 88 / L2 = 4842, gather/LRU and the Linux pinned allocator. The new fixture uses a dedicated runtime, fixed bilingual teacher history and full synchronized 200-step timing. Exact original 1.97 logs and their complete environment were not recovered.

Current internal 40-token window means also remain below that historical throughput, so timer scope alone does not explain the gap. The rounded diagnostic means are:

| Internal timing scope | token ms | disk ms | exposed H2D ms | classify ms | other ms |
|---|---:|---:|---:|---:|---:|
| Historical 160 GiB | 507.3 | 243 | 178 | 23 | 64 |
| Fresh main K6 | 547.73 | 277.60 | 109.13 | 22.80 | 138.27 |
| Fresh candidate K6 | 546.87 | 277.53 | 108.60 | 22.73 | 138.00 |

Asynchronous transport moves waiting between copy and other; other is not pure GPU compute. Graphs were already active in the slower results and both Gen5 links negotiate correctly. Bounded single-run screens (n = 1) did not establish a repeatable gain from reverting gather/LRU/cudaHostAlloc or adding heat refresh. The isolated 1.928 DMA/LRU screen was not reproduced by fresh controls; no outlier was selected for a headline. The old pinned allocator shortened pin startup by about 25 s but matched registered decode throughput. Dynamic 40 saved a few routed pairs but increased total H2D after warming; its extra warming was charged inside forward time.

Actual historical FTW metadata was recovered: all 2412 tensor entries and 126 shard layouts match after excluding newly added checksum fields, with the same 61 x 384/four-bank geometry and no stored MTP. Old/new index SHA differences are metadata-only evidence, not changed packing. Old payloads were not reread and the old index lacks tensor checksums, so byte identity is not asserted. Differences in prompts/cache heat, host/IO contention and complete old environment remain uncontrolled; these records do not identify a unique cause for the historical gap.

Two current attempts are excluded: `screen-01` had an incorrectly strict zero-global-swap postcheck, then was rerun under the predeclared corrected 256 MiB global threshold; `dynamic-01` had 256 KiB worker swap and was rerun unchanged after authorized cache cleanup. The formal ten were all collected fresh afterward. Earlier CPU checks overlapped only old screening load; the conservative window ended 87.65 s before that screening's timed operation, and no old control enters this formal series.

## Source checks, raw samples and reproduction

Reference base: `4d82211c1e684fcee1c5c8bd9854417b69ae4dec`, plus the accepted experiment-only dense quantization/resource patches needed for this 24 GB test. The main reference is not source-precision execution. Verified CPU checks include 69 targeted option tests and six ownership regressions red before/green after the fix. The broader CPU rerun recorded 460 passes with 19 skips and one deselected existing CUDA-mock test; the preceding masked-GPU mock failure is retained. These CPU checks do not substitute for the real model runs or validate every later harness wrapper.

| Bound source | SHA-256 |
|---|---|
| Frozen main native runtime |`202d60e28019eedbf755268b79d5b2d7aeae208954560bfd2b22c99df625c31e`|
| Frozen candidate native runtime |`0bc98a2563eee9992f57805e2c2934f74e5115c0b0d5267081b275726e666915`|
| Candidate coordinator |`57288276eabf596236f03e3c88f9aea7d3bc8a802464ed068928ae0b9999c09f`|
| Unmodified native decode benchmark |`c30bdc601b6b659502c4003a639e49f3b6da10954d2152fe01785641ff88c6bc`|
| FTW index |`c09ba24c90f58fc0c784cf5c5a722497df992b5988f1bce6790f1e0966781548`|

| Raw formal job | Full-forward seconds | Full-forward tok/s | Whole-loop tok/s |
|---|---:|---:|---:|
| main-k6-r1 | 110.741290 | 1.806011 | 1.805986 |
| candidate-k6-r1 | 110.884827 | 1.803673 | 1.803648 |
| main-k6-r2 | 110.984484 | 1.802054 | 1.802027 |
| candidate-k6-r2 | 110.021156 | 1.817832 | 1.817808 |
| main-k6-r3 | 109.553249 | 1.825596 | 1.825568 |
| candidate-k6-r3 | 109.840313 | 1.820825 | 1.820800 |
| main-k5-control-r1 | 91.577584 | 2.183941 | 2.183905 |
| candidate-k5-r1 | 92.023225 | 2.173364 | 2.173329 |
| candidate-k5-r2 | 91.650885 | 2.182194 | 2.182158 |
| candidate-k5-r3 | 91.551442 | 2.184564 | 2.184527 |

Local evidence is under `dist/probe/dsv4-pro-decode-20261107/`: `report.md`, `report-summary.json`, the source-validation notes and historical metadata archive, all single-run screens/exclusions, and `formal-01/` with the frozen manifest, ten raw reports, complete watchdog timelines and post-200 vectors. Source/benchmark hashes, exact commands, same-input hashes and raw numbers are preserved here so this tracked record remains useful without ignored local logs. Independent validation JSON and final GPU/service release receipts are separate.

The actual frozen controller entrypoint was:

```bash
/home/lynx/projects/LUMI/.venv/bin/python   /home/lynx/projects/LUMI/dist/probe/dsv4-pro-decode-20261107/controller_dynamic.py   --manifest /home/lynx/projects/LUMI/dist/probe/dsv4-pro-decode-20261107/formal-01/manifest.json
```

It ran in a persistent user systemd service with owned process/resource guards. The controller refuses to overwrite evidence; reproduce into a new manifest directory while keeping the frozen snapshots and declared environment. This artifact-specific accepted-quantized loader is separate from the public automatic resource defaults. This experiment did not edit README, create a commit or push.
