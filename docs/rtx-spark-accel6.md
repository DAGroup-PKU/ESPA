# RTX Spark decode: adaptive expert scheduling and layer producer graphs

Date: 2026-11-15. Native Windows ARM64, RTX Spark N1X/SM121. This round continues
the `04a22025...` configuration qualified in [accel5](rtx-spark-accel5.md), using
the bottlenecks recorded by the subsequent decode sequence investigation.
Formal decode, final full-vector qualification, long-context B1 precision,
PP8192, both PA policies, installation and cleanup have passed. After the user
closed Chrome, a third cold PA run passed with the unchanged final wheel;
the first two commit-guard failures remain recorded as resource preparation
history.

## Formal decode result

Twelve balanced fresh-process jobs compare the accepted 04a wheel with the
immutable final wheel, with three runs per version and precision policy. Both
use the fixed 50+1+200 protocol and the same 12 GiB budget.

| Policy | Baseline median tok/s | Final median tok/s | Change |
|---|---:|---:|---:|
| Source-exact acceleration | 3.6264165 | 3.9511493 | +8.954649% |
| Existing explicit routed/head A8 | 4.1928978 | 4.3691371 | +4.203281% |

Source final repetitions are 4.0868880, 3.8878258 and 3.9511493 tok/s. A8 final
repetitions are 4.4138133, 4.2472327 and 4.3691371 tok/s. Changes above use the
ratio of the two group medians in this same series. The source target of
5 tok/s has not been reached.

Runner: `dist/rtx-spark/accel6/tools/run_formal_guarded.py`. The immutable plan
is `dist/rtx-spark/accel6/formal-v1-plan.json`; raw commands, reports and guard
logs are in `dist/rtx-spark/accel6/formal-v1/`. Independent qualification passed
in `dist/rtx-spark/accel6/results/formal-audit-v1.json`.

## Fixed experiment contract

- ISTA IQ3_S mixed-format Qwen3.8 Flash Next, unchanged checkpoint and tokenizer.
- Native Windows ARM64, SSD -> UMA, 12 GiB total software accounting and zero
  CPU weight cache. The checkpoint remains under `C:\Users\lzxcs\Models`.
- Runtime physical headroom 2 GiB; startup admission 3 GiB. System commit floor
  2 GiB, startup commit admission 16 GiB and owned-job private limit 16 GiB.
- Workspace 2.25 GiB and I/O scratch 32 MiB. Source SLRU protected fraction .875;
  explicit lossy .75. There is no second weight bank or persistent decoded
  expert cache.
- Source remains top10, fixed-M32 BF16 projections, the original FP32 expert
  accumulation order, TF32 off and reduced-precision BF16 accumulation off.
  Exactness means equality to the existing converted-checkpoint execution path.
- Explicit lossy keeps the existing top9 renormalization and native routed/head
  A8 path. The new scheduling options do not introduce another precision policy.
- Decode remains warm64 -> clear weight cache/session -> prefill50 -> one
  excluded decode -> 200 B1 teacher-forced forwards. Prefill is a regression and
  capacity check, rather than this round's optimization target.

## Four independent options

All four new runtime and benchmark options default to false. The installed and
accepted PA application profiles explicitly select the measured combinations
below.

| Option | Work changed | Precision scope |
|---|---|---|
| `adaptive_ready_graphs` | Compute all R ready experts first when R is 5..9, then the remaining 10-R | Source Ready only |
| `ready_finish_graph` | Capture the second expert phase and the original ordered merge in one graph | Source Ready only |
| `batch_cache_transactions` | Reuse immutable subset descriptors and memoize repeated event queries within a retirement batch | Source and existing A8 |
| `all_layer_graphs` | Extend producer coverage to 36 GDN and 12 QSA layers, including PLE math | Source and existing A8 |

The first two options require the existing source-only `ready_routed_graphs`
permission. Source baseline comparisons keep its accepted Ready15 schedule;
they do not revert to the earlier whole-top10 baseline. A8 keeps Ready disabled.

| Selected policy | Adaptive | Finish | Batch cache | All-layer producer | Routed graphs |
|---|---|---|---|---|---:|
| Source | On | On | Off | On, including PLE math | 77 |
| Existing A8 | Off | Off | On | On, including PLE math | 7 |

Source screening and confirmation favored adaptive+finish+all-layer over adding
batch cache to that combination, so source keeps batching off. A8 selects
all-layer+batch cache. Both final policies capture 48 producers, including
12 QSA producers and PLE math; their standalone dense projection graph count is
2, compared with 27 in the baseline. Fixed projections have moved into producer
captures rather than disappearing from the computation. The exact six-field
policy declarations are retained in `dist/rtx-spark/accel6/final-options.json`.

## Ready scheduling and the original merge

An expert is ready only when its gate, up and down packed weights are all held
in the canonical UMA cache and are not fresh fills. The adaptive path selects
the ready experts in canonical rank order. It changes the number of experts
scheduled in each phase, not the M32 shape or operations of an individual
projection. The all-hit and low-ready cases retain the whole-top10 graph.

```mermaid
flowchart LR
  R[exact top10 routes] --> I[submit SSD reads for misses]
  R --> A[compute R cached experts]
  I --> W[wait and scatter]
  A --> W
  W --> B[compute 10-R remaining experts]
  B --> M[original canonical FP32 merge]
```

Every expert still writes its original BF16 down-projection output to its
canonical slot in the same 50 KiB activation bank. Accumulation remains ten
FP32 multiply/index_add operations in the original order. Combining partial
phase sums would change rounding and is not used. The finish option packages
the second phase and these same merge operations in one capture; it does not
change their mathematical order.

The pool is shared across layers and retains the original 64 MiB limit. With
all seven admitted quantization combinations captured, its inventories are:

| Adaptive | Finish | Whole graphs | Phase graphs | Finish graphs | Separate merge | Total |
|---|---|---:|---:|---:|---:|---:|
| Off | Off | 7 | 7 | 0 | 1 | 15 |
| On | Off | 7 | 63 | 0 | 1 | 71 |
| Off | On | 7 | 7 | 7 | 0 | 21 |
| On | On | 7 | 35 | 35 | 0 | 77 |

These are distinct captures in one shared pool, not that many graphs per
layer. Leases, owner-thread/stream checks, generation validation, failure drains
and output independence continue to apply to both phases.

## Cache transactions

`batch_cache_transactions` retains acquire/release counts, canonical entries,
SLRU ordering and consumer fences. Its retirement memo lives for one batch:
an old event shared by several entries is queried once and its result reused.
An incomplete event remains protective. A failed query retains protection for
the new consumer and propagates the error after the retirement work is handled.

Ready phases can also obtain descriptor-only subset plans from the active
prefetch transaction. These contain source geometry and keys, not borrowed
weight storage, cached entry objects or persistent arena addresses. Each phase
still obtains its own validated address lease and records the existing consumer
fence. This avoids repeating descriptor preparation without removing the
lifetime boundaries that make scratch reuse and eviction safe. Bounded memo
and plan metadata remain inside the inference accounting.

## Producer coverage of all 48 layers

The option extends the previous 35 GDN producers to all 36 GDN layers and all
12 QSA layers. QSA uses the native backend's static B1 staging buffers for page
tables, lengths and index scratch. Current addressing is staged for each new
forward; each captured QSA graph rebuilds its own index-write plan so later
layers cannot capture an earlier layer's temporary plan addresses.

At the PLE layer, the existing pending n-gram window is consumed once and its
table rows are resolved outside capture. Their 5 KiB BF16 embedding result is
copied into a stable buffer. The original key/value projections, normalization,
gate, convolution and residual addition then run inside the same producer graph
as GDN. The model still commits the n-gram context once after its layer loop.

Capture uses backup request slot 0. QSA preserves the touched dummy-page KV,
compressed scratch, ring and optional rope-position rows; PLE preserves its
backup convolution state together with the GDN backup state. It does not clone
the complete KV cache or any weight table. Failed drains retain restoration
references, reject new producer work and permit `close()` to retry restoration.
The supported replay layout is the native UMA B1 text path. Explicit multi-axis
batch positions are rejected. A PLE-plus-QSA layer combination is rejected until
its joint backup handling is implemented; this checkpoint places PLE on GDN.

This is **48-layer producer coverage**, not capture of the entire token or every
operation in a decoder layer. Host route grouping, SSD submission/completion,
weight scatter and leasing, PLE table lookup, small shared-output additions and
the layer-tail hyper-connection combine still run outside the producer graph.
The embedding, final mixer/head and benchmark completion checks also remain
outside it. Expert computation uses the separate whole or Ready routed graphs.

## Initial candidate screening

The following are completed single fresh-process source screens using the fixed
200-step fixture and the same resource guards. They are retained as screening
evidence, not the formal result or the final selected source configuration.

| Configuration | Source tok/s | Evidence stem under `accel6/results/` |
|---|---:|---|
| Accepted 04a package, Ready15 retained | 3.5714795 | `screen-v2-base-source` |
| Candidate with all-layer producers only, Ready15 retained | 3.6289966 | `screen-v2-all-source` |
| Candidate with all four new options | 3.8297328 | `screen-v2-full-source` |

Each listed screen matches the original source main200 argmax digest and all
11 retained full-vocabulary FP32 vectors against its own previous reference.
The `full-source` stem denotes the four-option configuration; it is not a
203-position full-vector qualification. A separate screen with all four new
options disabled also passes its sampled source bit check.

The frozen screen package is `candidate-v2`, wheel SHA256
`3c42dad1ec9365737e7f5888ee5a3a67bdc77b7bf08dc604179b3e6ff46cd2a4`.
Its 835 wheel entries were verified. This candidate is superseded by the final
wheel below, which includes the defensive PLE-plus-QSA rejection and the
selected application profiles.

## Immutable final package

Final wheel SHA256:
`32e88451cb060d51bead023569dbf359014a81ae36a859a6e8b69e41553e1ced`.

The verified package is `dist/rtx-spark/accel6/final-v1/verified`, with 835
verified wheel entries and isolated import qualification. Its source archive
SHA256 is
`e4e3b7a03e9a47d4662819b0fa228a3871274afd4ec2c09ea237b8c748f23346`.
Formal decode and the precision checks below use this immutable package.
It is installed into the native ARM64 environment using offline installation.
Installed verification passes byte equality for all 834 payload files and
verification of all 835 distribution RECORD entries; the installer-generated
RECORD itself is excluded only from byte equality. Evidence is
`final-v1/installed-wheel-verification.json`.

## Completed validation and limits

- Final root engine CPU gate v3: 1,173 passed, 240 skipped and 13 subtests passed;
  CUDA initialization and native JIT were forbidden. The PLE CPU path emitted
  the existing unsupported-platform Triton fallback warning.
- Ready native GPU gate: 4 passed, 58 deselected. It checks all seven admitted
  source quantization combinations, R5..9, per-expert BF16 and final FP32 bits,
  the new 71/21/77 inventories within 64 MiB and the original 15-graph path.
- Layer CPU gate v3: 49 passed and 19 CUDA cases skipped, including backup
  restoration, interrupted capture, failed-drain retention/close retry, PLE
  lookup separation and producer ordering. These are CPU/fake checks rather
  than additional GPU measurements.
- Cache CPU checks: 207 passed, 15 skipped; no CUDA initialization or JIT.
- Both final policies match their own prior reference at all 203 retained
  positions and all 248,320 FP32 vocabulary entries. The source and A8
  references remain separate; this does not equate A8 outputs with source
  outputs or establish arbitrary-prompt quality.
- Continuous-history long-context tests execute actual B1 decode at positions
  2047, 4095 and 8191 in each policy. All three full-vocabulary FP32 vectors per
  policy match the accepted 04a package. These six long-context precision
  probes do not replace the separate PA capacity check.
- PP8192 passes both policies, including full-vocabulary final-position bits
  against each policy's own prior reference. Single-run rates are 187.6902
  tok/s source and 194.1138 tok/s A8. These are capacity/regression results,
  not a prefill speed-gain comparison. The independent PP audit validates all
  798 whole-job guard samples and binds both vector proofs to the final wheel.
- All 3,580 formal whole-job guard samples meet the original bounds. The
  largest inference software accounting is 10.7248 GiB; minimum sampled
  physical and commit headroom are 2.8656 and 2.9477 GiB. There is no guard
  waiver or extra CPU weight bank.
- Integer traffic agrees within each three-repetition configuration. The new
  producer schedule slightly changes traffic relative to the baseline, so
  identical I/O across the two packages is not claimed. Formal traffic uses
  the 201-forward scope described below.
- An earlier QSA-only full-model attempt failed startup commit admission; its
  retry later hit the 2 GiB system commit floor. Neither attempt is accepted as
  a speed or precision result. Their failure records are retained, guards were
  not relaxed, and subsequent inference and Torch checks are serialized.

Exact commands, source/package hashes and the corresponding reports are under
`dist/rtx-spark/accel6/`. Important evidence includes
`results/engine-cpu-v3/receipt.json`,
`results/ready-variants-gpu-v1/receipt.json`,
`layers-cpu-v3/receipt.json`, `cache-cpu-preparation-v1.json` and
the completed screen bit receipts. Final precision evidence is
`results/final-source-full-bits.json`, `results/final-lossy-full-bits.json`,
`results/context-source-bits.json` and `results/context-lossy-bits.json`.
PP evidence is `results/pp-full-bits-v1.json` and
`results/pp-independent-audit-v1.json`.

## PA acceptance

The third cold run, `pa-final-v3`, passes both policies using the unchanged final
32e wheel. The actual run and independent audit cover calculator/nonce work,
SSE, exact-prefix reuse and edited-prefix misses, token counting, confirmed
terminal cancellation, and 11 consistent runtime snapshots per policy.
Both workers retain their warmed graphs through an 8191-input-plus-one-sampled-
output request, subsequent nonce/calculator work and multi-token recovery, then
unload. This PA case is separate from the engine's actual long-context B1 probes.

| Policy | Functional output tokens / decode tok/s | Recovery output tokens / decode tok/s | Near-context client seconds |
|---|---:|---:|---:|
| Source | 34 / 3.5258 | 56 / 3.6999 | 43.6890 |
| Existing A8 | 34 / 3.8594 | 62 / 3.9912 | 41.1272 |

These are actual request metrics with different prompts and output lengths;
they are not matched before/after performance measurements or replacements for
the fixed-token formal medians. Source retains 77 routed graphs and records
6,169 completed Ready splits with no split failures; A8 retains its native
7-graph routed path. Both policies report all 48 producers, 12 QSA layers and
captured PLE math.

All 528 independently audited monitor rows meet the original bounds: 269 source
and 259 A8 rows. Source/A8 sampled software peaks are 11.8952/11.6692 GiB,
minimum physical headroom 3.0562/3.0136 GiB and minimum GlobalMemoryStatusEx
commit headroom 2.0893/2.0959 GiB. Peak owned model-worker private memory is
15.4719/15.1745 GiB. No resource threshold is waived.

The receipt is `results/pa-final-v3/pa.json`, its profile check is
`results/pa-final-v3/pa-profile.json`, and independent qualification is
`results/pa-independent-audit-v3.json`. The independent audit binds the actual
fresh cold extension directory, mapped native DLLs and hashes, package origins,
selected options, lifecycle and all monitor rows.

### Earlier resource preparation failures

The first two cold attempts use the same final wheel and guards. Their source
functional checks pass, but the same-worker 8191-input-plus-one-output request
hits the system commit floor. Those long requests do not complete, so the
failed attempts are not accepted capacity or PA speed measurements.

| Failed attempt | Available system commit, B | Available physical memory, B | Owned model-job private, B |
|---|---:|---:|---:|
| `pa-final-v1` | 2,136,825,856 | 3,088,805,888 | 16,234,680,320 |
| `pa-final-v2` | 2,080,841,728 | 2,985,869,312 | 16,234,098,688 |

The commit floor is 2,147,483,648 B. Physical headroom remains above its 2 GiB
floor and owned model-job private memory remains below its 16 GiB limit.
Failure evidence and both stop receipts are retained. Those scripts stop at
source failure and do not reach A8; the later v3 run supplies the missing PA
evidence. Before v3, the user closed Chrome and the read-only admission check
reported 19,778,363,392 B of available system commit. Guard thresholds, model
math, selected flags and accounting were unchanged. The agent did not close or
trim user applications. These failures show why the 12 GiB model budget and
available system commit must be checked separately.

The separate warm owned launcher also starts in an unloaded idle state and
stops cleanly. Controller startup is qualified separately from v3's actual
model-generation acceptance.

As a possible follow-up, PA-v1 held 310,927,872 B (296.52 MiB) of
CUDA reserved-minus-allocated memory before the long request. This is an upper
bound on idle allocator slack, not guaranteed reclaimable system commit: live
graph pools must retain their storage, and long prefill can grow cached memory
again. An owner-thread idle trim would need separate memory and TTFT tests.
No allocator workaround was added to the tested final wheel or required for
the accepted v3 run.

## Resource release

Final release passes in `results/final-resource-release-v2.json`: all 48 recorded
PA-related process generations are gone, no model process remains and ports
8011/8012 are free. Seven explicitly owned pytest/build-cache paths were removed,
scratch is empty and no report temporary files remain. Model weights, required
kernel caches and retained experiment evidence are preserved.

After release, available physical memory is 6,291,009,536 B (5.86 GiB), with
19,277,381,632 B (17.95 GiB) system commit headroom. The controller is stopped.
The earlier partial `round-status-v1.json` and first release receipt remain
historical snapshots; the completed v3 PA and fresh release supersede their
deferred PA state. The full delivery record is
`dist/rtx-spark/accel6/delivery-v1/manifest.json`, which binds the completed gates
and this report without changing the frozen wheel.

## Final qualification and delivery

Qualification status at this report snapshot:

| Gate | Status |
|---|---|
| Source and A8 feature/combination screens and source confirmation | Passed |
| Final flag selection, immutable wheel and isolated imports | Passed |
| Twelve balanced formal decode runs, three repetitions per package/policy | Passed; independent audit passed |
| Final 203-position full-vocabulary FP32 comparison in each policy | Passed |
| Actual B1 decode at 2047/4095/8191, both policies and full FP32 vectors | Passed |
| PP8192 regression/capacity and own-reference final-position bits | Passed; 798 guard samples independently audited |
| Source and A8 PA tool use, SSE, prefix behavior, counting and terminal cancellation | Passed in cold v3; independent audit passed |
| Same-worker PA 8191-input-plus-one-output, both policies | Passed in cold v3 after resource preparation |
| Subsequent nonce/calculator work and multi-token recovery | Passed in the same worker, both policies |
| Wheel installation and installed payload audit | Passed |
| Warm owned launcher idle startup and stop | Passed |
| Final model/job, memory and temporary-file cleanup receipt | Passed |
| Full PA acceptance | Passed; earlier failed attempts retained |

Source and A8 results remain separate. Formal counters cover
one excluded warm forward plus 200 timed forwards, so traffic subtraction uses
201 while throughput uses 200. Guard samples, graph inventories and package
identities are audited independently. Instrumented host buckets, GPU activity
unions and SSD completion windows must not be added together or used to infer
an unmeasured speed gain.
