# Operator-level generic deployment

LUMI builds an execution plan from a model's computation, weight layout, and state dependencies. The plan covers weight placement across SSD, RAM, and VRAM, caching, transfers, and compute graphs. The goal is to give a new mixture-of-experts (MoE) model a runnable baseline, then use small experiments to find faster implementations. Expert counts, quantization settings, and cache sizes come from the new model.

The implementation imports reference semantics, converts weights to FTW in their original encoding, loads weights on demand, and supports three cache tiers, asynchronous transfers, large CUDA graph regions, and numerical checks. In three alternating runs with matched budgets, the DeepSeek-V4.1-Flash generic path reached **4.049 tok/s**, or **4.316 tok/s** in the steady window. These figures use a 2K context. An 8K configuration passed loading and short-chat checks in a separate test.

A new model needs a trusted reference computation, interpretable weight encodings and bindings, explicit state updates, and a minimum working set that fits the hardware. Expressing the operators, running a baseline, passing numerical checks, and matching a hand-tuned runner are separate milestones. Unfamiliar MoE models may require adaptation, and the available candidates may leave performance on the table.

The main report describes the implementation and experiments as of 2026-10-27. Later entries below identify their dates. Earlier records cover [two-stage deployment](operator-two-stage.md), the [generic runtime](generic-tiered-runtime.md), and [conversion and scheduling experiments](generic-ftw-and-schedule.md).

[Original guide](operator-generic-deployment.md)

## Computation and execution

| Level | What it describes | How the runtime uses it |
| --- | --- | --- |
| Tensor operations | Linear layers, matrix products, normalization, indexing, and elementwise operations | Specify the model's mathematics. |
| Composite operations with explicit contracts | Sparse attention, activation quantization, expert computation and merging, and state updates | Preserve quantization, rounding, and side effects. |
| Execution regions | Operations together with resident weights, inputs, outputs, state, and aliases | Prebind parameters, reuse buffers, and capture larger CUDA graphs. |

The reference determines what to compute. The runtime then selects the device, implementation, and dependency order. A logical operation can use ATen, a CUDA or Triton kernel, or a fusion that preserves its contract. Coverage of a primitive does not imply a specialized kernel for every shape or capture of arbitrary Python code.

| Integration path | Mechanism | Use case |
| --- | --- | --- |
| Registered semantic plugin | Binds the native implementation's weights, state, transfers, and fusion regions to the shared lifecycle and scheduler | Analyze, budget, validate, and run an existing dedicated implementation. |
| Generic path from a reference program | Builds on-demand execution and optimization candidates from the program, weights, and explicit state | Bring up a new model with interpretable reference semantics and less model-specific engine code. |

A plugin may reuse native CUDA graphs. Performance close to the native runner in such a test does not establish that the generic planner discovered its fusions independently. The Flash deployment and bottleneck measurements in this report primarily exercise the second path.

## Two-stage planning

Represent the model and hardware as

$$
M=(P,W,\Phi,S,\mathcal X),\qquad H=(C_{SSD},C_R,C_V,\mathcal K,\mathcal L).
$$

`P` is the reference program, `W` the logical weights, and `Phi` the map from logical indices to file ranges, encodings, and scales. `S` describes KV, routing, convolutional, or recurrent state. `X` is the allowed domain of batch, context, and routing inputs. The hardware supplies tier capacities `C`, operator implementations `K`, and transfer channels `L`.

A plan `p` chooses placement, caching, implementations, tiling, execution order, and buffer reuse. First find a feasible baseline, then search its candidates for a faster plan:

$$
p_0\in\mathcal F(M,H,\mathcal X),
$$

$$
\min_{p\in\mathcal C(p_0)}\operatorname E_{x\sim D}[T(p,x)]
\quad\text{s.t.}\quad p\in\mathcal F,\quad\Delta Q(p)\leq\epsilon.
$$

Feasibility includes computation and state semantics, alias ownership, dependency order, and capacity. At every step, RAM and VRAM must satisfy

$$
R_{cache}+R_{state}+R_{live}+R_{stage}+R_{workspace}\leq C_R-R_{reserve},
$$

$$
V_{cache}+V_{state}+V_{live}+V_{stage}+V_{workspace}+V_{graphs}
\leq C_V-V_{reserve}.
$$

Charge shared storage once to its owner. Track completion of disk reads and DMA, consumption by compute, and state versions independently. A completed read alone does not make the previous consumer's slot safe to overwrite.

The planner combines structural rules, heuristics, measured costs, and candidate search. It does not compute a global optimum for an arbitrary model. A few observations of an unregistered external operator cannot establish its workspace bound for every input. Such an operator needs a contract or qualification for the intended execution domain.

## Model recognition and weight conversion

### Sources of reference semantics

The entry point can be:

1. A local `lumi-program.json` specifying tensor dataflow, bounded control flow, and explicit state.
2. A trusted, installed frontend explicitly selected by the user, or a reviewed manifest selected with `reference:`.
3. An implementation registered in the installed Transformers library, using local files with remote code disabled.

Declarative programs call registered ATen operations and exclude arbitrary Python expressions and imports. Python in a frontend or reference manifest runs locally, so choose a trusted source.

Weight shapes alone cannot resolve whether normalization adds one to its weight, whether routing weights multiply expert inputs or outputs, or whether a shared expert reads an input that will be mutated in place. Take these rules from the reference implementation or an explicit contract. Report missing semantics rather than guessing from a similar model.

### Parameter and state binding

Match exact names, shapes, dtypes, quantization metadata, tied weights, and registered symbolic transforms. Represent concatenation, splitting, transposition, and mappings between expert lists and fused banks as logical views where possible. This avoids materializing complete BF16 expert matrices. `lumi-bindings.json` can declare parameter aliases, encodings, and scale layouts.

KV, compressor, convolutional, and recurrent state must declare initialization, clearing, continuation between steps, and read-after-write dependencies. Bind state addresses into graphs and restore state around capture so warmup and capture do not advance KV an extra step.

### Bounded-memory FTW conversion

`canonical-source` streams source byte ranges into FTW. It preserves dtype, packed bytes, scales, and auxiliary files without expanding a complete expert bank or requiring a family-specific repack recipe. It supports interpretable, verifiable safetensors and supported FTW layouts. Other formats need a reader.

Before conversion, check overlapping directories, output location, disk space, and the working set for metadata. Read the result back after conversion. Source weights remain intact. `--memory-mib` limits working-set growth such as address-space growth, while `--chunk-mib` bounds the streaming buffer. Total Python process RSS includes other allocations. `auto` searches a bounded range for the metadata allowance, independently of the checkpoint's total size.

Successful conversion establishes that the bytes and metadata can be read and written. Executable semantics need separate validation. Checking the local source against the destination also does not authenticate the publisher or verify its signature.

## Supported operations and encodings

### Primitive operations

| Category | Examples | Uses and conditions |
| --- | --- | --- |
| Weight computation | Embedding, Linear, MM, BMM, MatMul, selected Einsum contractions, grouped MM lowering | Projections, expert MLPs, and output heads. Tiles preserve the full reduction dimension. |
| Normalization and activation | RMSNorm, LayerNorm, SiLU, GELU, ReLU, Sigmoid, Softplus | The reference program defines how normalization, gates, and activations compose. |
| Elementwise and positional operations | Arithmetic, exponential, logarithm, square root, sin/cos, clipping, comparisons, masking | Residuals, scaling, positional encoding, and conditional selection. |
| Attention | QK and AV products, Softmax, SDPA, registered sparse attention | Specify attention structure, sinks, masks, and precision rules. |
| Routing and merging | Top-K, Gather, Scatter, Index Select, Index Add, Sum | Expert selection, input dispatch, and output merging preserve weight placement and order. |
| Shapes and state | View, Reshape, Transpose, Slice, Split, Concat, state reads and writes | Fused parameter views, KV, routing, and cross-step state preserve aliases and side effects. |
| Other expressible operations | Conv1d, cumulative sum, logical operations | Can express convolutional or recurrent reference decompositions. Efficient fusion requires its own implementation. |

The declarative allowlist is in [`program.py`](../python/freetoken/automation/generic/program.py). Weight operations also use [`runtime.py`](../python/freetoken/automation/generic/runtime.py) for on-demand reads, logical views, batched or grouped execution, and bounded tiling.

### Composite operations and fast implementations

[`reference_ops.py`](../python/freetoken/automation/generic/reference_ops.py) defines decompositions for logical Linear, FP8/FP4 activation quantization, static NVFP4 activation handling, Sinkhorn, and sparse attention. When shape, layout, device, and numerical contracts match, the runtime can select fused activation, Sinkhorn, sparse attention, or low-bit expert GEMV kernels. Otherwise it uses a valid fallback or reports the gap.

Dynamic BLAS, Top-K, and logical reductions can join a parent graph through fixed buffers and subgraphs that use the original length. The 8K fix uses ATen sum at the actual length beyond the original reduction kernel's range. This preserves the reduction semantics of the unpadded input. Buffers and graph pools count against the budget.

### Weight encodings and compute precision

| Encoding | Interpretation |
| --- | --- |
| Native types, including BF16, FP16, and FP32 | Read in the original format with its declared logical type. |
| FP8 tensor / row / block | Interpret the corresponding scales and block shapes. |
| NVFP4 | Packed E2M1 values, an E4M3 scale per 16 elements, and the declared global-scale layout. |
| MXFP4 | Packed E2M1 values and an E8M0 scale per 32 elements. No NVFP4 global scale applies. |
| Lossless widening | Widen the floating-point representation under registered conditions without implicit narrowing. |

Record the source encoding, logical dtype, and activation quantization separately. Decoding the stored value, quantizing an activation, converting an intermediate to BF16, and applying a route weight each have a defined place in the computation. The generic path preserves source precision. The dedicated Muse FP6/FP4 experiments do not establish automatic lossy quantization search in the generic path. Dense fusions must pass numerical checks before becoming defaults.

## Supported models and validation scope

The main target is single-machine, text-oriented decoder MoE inference. Sparse routed FFNs, shared experts, standard or sparse attention, and mixed attention/recurrent architectures need expressible semantics, layouts, and state throughout. New attention, routing, or state rules may need a frontend, bindings, or an operator plugin. A model name in metadata alone does not establish execution support.

| Model | Evidence | Scope |
| --- | --- | --- |
| DeepSeek-V4-Pro | Full plugin decode, state binding, and matched-budget numerical and native comparisons | Reuses native execution regions. |
| GLM5.3 | Registered attention/router, transfer, and expert regions from embedding through logits | Retains existing native implementations and configurations. |
| Muse Spark Open | Registered regions, full decode, matched-budget comparison, and follow-up diagnostics | Its arithmetic, quantization, and cache budget differ from Flash. The speeds are not a same-model A/B. |
| Qwen3.6 MoE | Plugin binds GQA/GatedDeltaNet state and reuses an eligible native full graph | A fully cached local run does not measure SSD streaming with partial RAM residency. |
| DeepSeek-V4.1-Flash | Canonical FTW, reference import, generic three-tier runtime, numerical checks, and alternating speed tests | Main end-to-end validation of the generic path on a real new model in this report. |
| Qwen3 MoE, Mixtral, OLMoE, and Qwen3.5 text samples | Reference execution, state, and candidate checks, including untrained random fixtures | Validates structure and arithmetic rather than language quality or throughput of the production checkpoints. |

See the [plugin lifecycle](operator-lifecycle.md) for the first four integrations and matched-budget results. The earlier [generalization audit](operator-generalization-audit.md) records gaps as they stood at that time. Read it alongside the later lifecycle and generic-path records. These results cover neither generic multimodal inference nor arbitrary-scale multi-GPU deployment.

## Execution plans and the three memory tiers

### Weight placement and tiling

The reference program receives logical weight views without physical storage. The runtime reads the relevant source ranges when a projection or expert is needed. Tiling along output dimensions keeps the full K dimension of a dot product and avoids changing accumulation and rounding with unvalidated split-K. Embeddings support token-row reads, and expert banks support selected-row reads.

Calibration observes actual parameter access and decode coverage. Dense weights with high reuse get priority for VRAM residency. The remaining GPU weight budget goes to expert slots and a small general cache. Coverage comes from samples, so unobserved branches still need a valid fallback.

### L1 and L2 caches

L1 expert slots have stable addresses. Eligible regions get per-layer anchors, and the remaining slots are shared globally. Frequency-based admission, LRU, and bounded overflow buffers determine retention and eviction. L2 has both pinned and pageable caches. Pinned expert groups can use SLRU with a fixed probationary share for new arrivals.

Classification, indexing, slot reservation, commit, completion, reclamation, and accounting operate on whole groups. Optimizing the index and ordering reduces candidate scans and event queries. Whole-group management still dominates cache overhead, so improving LRU ordering alone has limited reach.

CPU source buffers stay leased until DMA completes. GPU slots are protected until their previous consumer finishes. Active groups and prefetched groups awaiting consumption also remain protected. Clearing the application cache preserves graph-bound addresses and refills their contents before reuse.

### SSD and host-to-device scheduling

When alignment and the filesystem permit, `O_DIRECT/preadv` reads an FTW span directly into its final pinned group. Small or unaligned ranges and unsupported filesystems use buffered reads. The runtime counts the bytes separately. Generic I/O currently reuses only part of the dedicated path's native batched io_uring reader.

Once routing is known, the runtime submits missing expert groups. L2 hits can start independent host-to-device (H2D) transfers. Bounded queues, pinned pools, and staging buffers limit resource use. Work proceeds when dependencies are ready while the final expert merge retains its original order. Actual cache hits, readiness, and stream dependencies determine how much I/O overlaps computation.

## Implemented optimizations and rejected candidates

| Optimization | How it helps | Conditions |
| --- | --- | --- |
| Three-tier caching and dense residency | Derive placement from observed access and byte budgets to reduce repeated disk reads and H2D transfers. | Derive layer counts, slot counts, and precision from the current model. |
| Bounded pinned pool | Allocate page-aligned segments of at most 1 GiB and reuse fixed group buffers. | Account for pinned, pageable, and staging memory separately. Huge-page hints are optional. |
| Group transfers and readiness scheduling | Batch expert-group reads and use independent H2D streams, events, and leases. | Preserve dependencies and merge order. |
| Cache management | Reuse group indices and typed views, batch classification and reservation, and reduce polling and accounting. | Retain frequency, hit, and eviction updates. |
| Reusable plans and frames | Prebind operands, weight roles, slot views, aliases, and output descriptions. | A changed signature takes the checked path. |
| Larger CUDA graph regions | Combine dense/norm, attention/KV/router, and whole-group expert computation into regions. | Declare state effects and I/O boundaries and restore state changed by capture. |
| Graph boundaries | Use fixed buffers, borrowed addresses, output ownership, and leases. | Protect live outputs and outputs that escape a region. |
| Low-bit implementations | Select fused expert kernels by encoding, layout, activation, and reduction semantics. | Numerical qualification is required. Some dense operations still dequantize entire matrices. |
| Exact decode tuning | Tune the launch block size of an existing decode kernel. | Preserve source values, accumulation, and rounding. |
| Preparation during loading | Run bounded representative decode to build reusable graphs, then restore state. | Count the cost in time to Ready. Use no future request or expert IDs. |
| End-to-end observation | Record load time, prefill, individual decode steps, resources, I/O, and overlap. | Interpret exclusive wall-clock categories separately from overlap diagnostics. |

Eligible layers can form two main parent graphs, one for attention/KV/routing and one for the expert group. Each graph still contains multiple kernels and dynamic subgraphs. Route handoff, caching, and transfers also occur outside the graphs. Unknown state, side effects, or dynamic topology can require fallback or recapture.

The fastest Flash configuration in this experiment used `replay_shell + prepare_decode + decode_block=1024` with prepared frames, batched embeddings, and earlier three-tier optimizations. The reported result excludes:

- BF16/FMA/FP64 dense fusions that failed numerical checks.
- Captured output copies combined with additional accounting-object reuse. The combination showed no end-to-end gain, and a captured copy still moves data.
- An extra cache for decoded matrices. It consumed expert-cache capacity for negligible speed gain.
- Earlier I/O submission. It reduced the Other category but increased SSD/cache waiting and slowed the run overall.

The [optimization log](generic-ftw-and-schedule.md) records the numerical and end-to-end results for these candidates.

## Automatic adaptation and qualification

```text
Check semantics and storage -> find a baseline within resource limits -> validate against reference
                            -> calibrate and generate candidates -> alternate runs on held-out inputs -> save local plan
```

For numerical validation, use the original reference program and ordinary parameters on the same device where possible. If they cannot fit, use an independent streaming reference. The two implementations may share parameter mappings and codecs, which also need independent known-value tests. At sampled positions, compare the full vocabulary logits, finiteness, maximum error, KL divergence, top-1, and short generations. These tests measure agreement with the reference. Official-implementation comparisons and broad task accuracy are separate evaluations.

Automatic qualification uses validation inputs held out from calibration and at least three alternating pairs. It checks numerical agreement, actual resource use, and minimum speed gain. The saved record is bound to the checkpoint, tokenizer, parameter mapping, reference code, engine, and hardware. Changes in source, weights, or semantics generally invalidate earlier records. Resuming requires the original identity and experimental scope.

A user can explicitly adopt a reviewed configuration. The runtime records manual adoption separately from automatic qualification. The fastest Flash configuration used the same benchmark prompts for calibration and the formal repeats, so it is an engineering A/B adopted by the user. Changing budgets in the UI does not reissue its validation record.

## DeepSeek V4.1 Flash measurements

### Hardware and configuration

The local `DeepSeek-V4.1-Flash-NVFP4-FTW` came from `nvidia/DeepSeek-V4.1-Flash-NVFP4` and resided on a local PCIe 5.0 NVMe partition.

| Item | Test configuration |
| --- | --- |
| CPU / RAM | Intel Core Ultra 9 290HX Plus / 183.88 GiB |
| GPU / driver | RTX 5090 Laptop GPU, 24,463 MiB VRAM / 595.99.02 |
| Precision | Original precision and declared FP8, NVFP4, and MXFP4 encodings and activation contracts |
| Total L2 budget | 120 GiB, approximately 110.708 GiB pinned and 9.292 GiB pageable |
| GPU weight budget | 20 GiB, with separate accounting for KV/state, workspace, and graph pools |
| Context / internal prefill chunk | 2048 / 32 tokens |
| Workspace / graph budget | 256 MiB each |
| Control | Frozen generic implementation `b3f1515` on the branch. Main lacked this execution path. |
| Selected changes | `replay_shell`, `prepare_decode`, `decode_block=1024` |

### Timing protocol

[`bench_generic_tier.py`](../benchmarks/bench_generic_tier.py) reused the three-request protocol from the Muse [`bench_muse_spark_tier.py`](../benchmarks/bench_muse_spark_tier.py) and added a fourth correctness request. Fixed token histories held routing and workload constant. Each arm warmed up, restored state, and cleared the application weight cache before three paired measurements in `A/B, B/A, A/B` order.

The headline covers the first five complete 40-forward windows of the first three requests, totaling 200 decode forwards. The steady window covers steps 41–200 across multiple requests. The fourth request tests correctness only. Timings exclude loading, prefill, sampling, and delivery to the browser. Direct I/O and buffered fallbacks are counted separately. Clearing application caches does not guarantee a cold filesystem cache.

The four main categories partition decode wall time and count overlaps once. H2D measures exposed waiting time. Other includes compute and host/graph-boundary work outside the other categories. GPU profiling and `full` mode provide separate diagnostics. The ordinary coarse windows determine total throughput.

### Three alternating pairs

| Metric | Frozen control | Selected plan |
| --- | ---: | ---: |
| SSD task wait, ms/forward | 77.345 | 78.477 |
| Cache management, ms/forward | 43.540 | 45.009 |
| Exposed H2D, ms/forward | 17.128 | 17.823 |
| Other, ms/forward | 147.207 | 105.645 |
| Total, ms/forward | 285.219 | 246.954 |
| **Full 200-step decode, tok/s** | **3.506** | **4.049** |
| Steps 41–200, tok/s | 4.111 | 4.316 |
| First 40 steps, tok/s | 2.207 | 3.247 |
| Load to Ready, s | 108.627 | 120.296 |
| First request TTFT after Ready, s | 8.693 | 8.553 |
| Worker start to completion of all four requests, s | 203.544 | 208.393 |

The selected plan reached **4.060 / 4.025 / 4.063 tok/s**, a **15.5%** aggregate throughput gain. Other fell by about 41.56 ms. The other three categories grew by about 3.30 ms in total, giving a net saving of about 38.27 ms/step. Compute and preparation overhead accounted for most of the gain.

Both arms read about 0.492 GiB from SSD and transferred 2.052 GiB over H2D per step. New parent-graph captures during measurement fell from 91 per run to 0. A separate GPU sample still recorded 963 full-matrix `_decode` calls. Tuning the launch of the same exact operation cut their total time from about 27.49 ms to 14.98 ms. Dequantization still took place. These GPU times overlap the main categories.

Moving preparation into loading increased time to Ready by about 11.67 s and total time for the four short requests by about 4.85 s. The 4.049 tok/s figure measures the complete decode window. Startup, end-to-end latency, and steady-window throughput are reported separately.

All six runs produced bit-identical saved full-vocabulary logits and generated IDs, and matching routing samples. A separate check restored state at position 1247 and verified 64 updates, each with 129,280 vocabulary values, with bitwise agreement. That long-state check used a separate chunk configuration. Its scope does not extend to a full 8K sequence or all tasks.

Across all six runs, minimum available RAM was about 38.92 GiB, maximum worker RSS about 122.44 GiB, and peak reserved GPU memory about 20.80 GiB. Worker swap was zero and the watchdog reported no alerts. A more detailed independent steady window still found about 33.65 ms of host/graph-boundary work outside graphs, substantially above the historical dedicated Muse path. The generic path had yet to reach the I/O limit.

### Versions and reproduction records

The three-pair result belongs to the frozen snapshot. A subsequent nonfinite-value check on the last warmup step was independently retested at 4.186 tok/s in one run. The three-pair figure remains 4.049 tok/s. Later frontend resource controls and the 8K reduction fallback also postdate that measurement.

The local evidence directory `dist/probe/generic-fixed-shell-20261026/` contains:

| File | Contents |
| --- | --- |
| `comparison.json` | Three-pair summary, quality, routing, resources, and diagnostics |
| `base-*.json` / `candidate-*.json` | Raw requests, windows, and timings |
| `*.request.json` / `*.quality.json` | Actual commands, budget contracts, and numerical checks |
| `codec1024/recipe.json` / `source.json` | Frozen plan and source hashes |
| `harness/lumi_measure_arm.py` | Isolation, watchdog, timing calibration, and quality checks |

These large artifacts are local and Git-ignored. `candidate-1.request.json` records the exact historical command. The repository contains the protocol and test scripts. If an old directory or reference manifest is unavailable, rebuild a local plan. GiB limits and slot counts alone are insufficient to reproduce the run.

## CLI and frontend configuration

Substitute your local paths below. Check the conversion plan, then convert to FTW while preserving the source layout:

```bash
lumi adapt convert-plan /path/to/source --output /path/to/model-ftw \
  --memory-mib auto --chunk-mib 8
lumi adapt convert /path/to/source --output /path/to/model-ftw \
  --memory-mib auto --chunk-mib 8
```

If your installed reference library recognizes the architecture, plan and run the baseline:

```bash
lumi adapt plan /path/to/model-ftw --device cuda:0 --context 8192 \
  --output dist/model-plan.json
lumi adapt run /path/to/model-ftw --device cuda:0 --context 8192 \
  --decode 16 --prompt 'Explain mixture of experts briefly.'
```

For an unfamiliar architecture, add `--frontend reference:/path/to/reviewed-reference.json` or supply a supported declarative program. A successful `plan` command proposes resource settings. Numerical behavior, throughput, and resource use across branches need execution tests.

Run a small adaptation experiment and save the local plan:

```bash
lumi adapt tune /path/to/model-ftw --device cuda:0 --context 8192 \
  --decode 16 --rounds 3 --max-candidates 8 \
  --profiles /path/to/local-profiles --trials dist/model-trials
lumi webshell --port 7860
```

The CLI's default `--profiles` directory differs from Webshell's own profile directory. Webshell does not automatically list arbitrary CLI records. Use **Operator-level automatic adaptation** in the web interface to generate and load its own plan. A reviewed advanced configuration can also be adopted locally. The automatic search may select a different combination or achieve a different speed from the manually tuned run above.

The frontend previews changes to the current load's total L2, GPU weight budget, and context. The backend checks them again. Additional L2 primarily increases pageable capacity. GPU weight changes adjust fixed expert slots. The original record persists, and the new settings are marked unvalidated. Unload and reload the model to apply them.

Memory safety is enabled by default. If explicitly disabled for a chat load, LUMI can skip its capacity headroom, pinned-memory admission, runtime resource guards, and the extra worker-specific MemoryMax/MemorySwapMax settings. Layout, ownership, compute boundaries, model context contracts, OS limits, parent cgroups, and driver limits still apply. Conversion and automatic experiments retain their own guards. [Webshell behavior](webshell.md)

A real frontend Flash load at **120 GiB / 20 GiB / 8K with memory safety off** took about 146.2 s. A short chat answered `7 + 6` with `13`. Minimum available RAM was about 37.61 GiB and system swap did not grow. Evidence is in `dist/probe/generic-resource-controls-20261027/loading-fix/`. This demonstrates loading and short chat. Full-length 8K quality and decode speed require separate measurements.

## Further work and implementation index

Priorities include reducing host execution overhead, the cost of complete cache transactions and graph boundaries, qualifying alternatives to dense dequantization, and improving readiness scheduling for I/O. Broader architecture support, fused layouts, state contracts, and generic lossy quantization search each require implementation and experiments. A model-name allowlist cannot establish semantic coverage.

| Code | Role |
| --- | --- |
| [`frontend.py`](../python/freetoken/automation/generic/frontend.py), [`reference.py`](../python/freetoken/automation/generic/reference.py), [`program.py`](../python/freetoken/automation/generic/program.py) | Reference programs, explicit state, parameter binding, and sessions |
| [`canonical.py`](../python/freetoken/checkpoint/canonical.py), [`storage.py`](../python/freetoken/automation/generic/storage.py) | Streaming FTW conversion, encodings, and source ranges |
| [`runtime.py`](../python/freetoken/automation/generic/runtime.py), [`placement.py`](../python/freetoken/automation/generic/placement.py) | On-demand weight execution and placement |
| [`groups.py`](../python/freetoken/automation/generic/groups.py), [`host_groups.py`](../python/freetoken/automation/generic/host_groups.py), [`slots.py`](../python/freetoken/automation/generic/slots.py) | Group transfers, L2, and stable L1 slots |
| [`compute.py`](../python/freetoken/automation/generic/compute.py), [`state_program.py`](../python/freetoken/automation/generic/state_program.py), [`routed_program.py`](../python/freetoken/automation/generic/routed_program.py) | Compute regions, state, and routing programs |
| [`replay_shell.py`](../python/freetoken/automation/generic/replay_shell.py), [`dynamic_reduce.py`](../python/freetoken/automation/generic/dynamic_reduce.py) | Reusable execution descriptions and bounded dynamic reductions |
| [`experiment.py`](../python/freetoken/automation/generic/experiment.py), [`trials.py`](../python/freetoken/automation/generic/trials.py), [`profiles.py`](../python/freetoken/automation/generic/profiles.py) | Experiments, numerical and resource qualification, and local records |
| [`timing.py`](../python/freetoken/automation/generic/timing.py), [`watchdog.py`](../python/freetoken/automation/generic/watchdog.py) | Wall-clock categories, overlap diagnostics, and experimental resource monitoring |
| [`webshell/generic.py`](../python/freetoken/webshell/generic.py), [`chatworker.py`](../python/freetoken/automation/generic/chatworker.py) | Frontend resource replanning and the chat worker |

## Registered generation entry points and new storage layouts (2026-10-27)

The frozen GLM-5.3-Flash test exposed two gaps. The old manifest lacked a lifecycle plugin for this architecture. The generic frontend extracted the text configuration and passed it to `AutoModelForCausalLM`, but the installed reference library registered conditional generation only for the outer configuration. FTW conversion had already succeeded byte for byte. Generation still needed its own entry point.

[`generation.py`](../python/freetoken/automation/generic/generation.py) now queries the installed reference library for a text CausalLM, an outer CausalLM, then an outer ImageTextToText registration. It constructs only registered configuration types with remote code disabled. The model must support decoder-only generation, `input_ids`, and `past_key_values`. It retains the original generation wrapper and head and uses the text subconfiguration for vocabulary, context, and geometry checks. Registration still requires validation of parameters, state, numerical behavior, and resources. The validated path is text generation. The baseline explicitly uses the original eager expert implementation to preserve the independent reference's BF16 merge order. Matching generated tokens alone cannot establish equivalence for the reference library's automatically selected grouped-mm. The same entry point reads single or multiple EOS values from local `generation_config.json`, giving the CLI, chat, and generic benchmark consistent stopping rules.

[`recognition.py`](../python/freetoken/automation/recognition.py) provides a metadata-only fallback for source-layout MoE checkpoints without a registered lifecycle plugin. It reads the declared expert count and top-k, then checks actual layer numbers, expert axes, per-expert roles, shapes, dtypes, and layer schedules. It excludes `shared_experts` from routed experts and excludes extra weights beyond the declared layer count from primary model experts. The manifest lists actual stored bytes, retains the `plugin_required` native lifecycle status, and directs users to reference semantics through `lumi adapt`. Unknown KV, recurrent, or indexer state remains unknown, so a VRAM feasibility result requires more evidence. The four earlier models retain their native manifests, precisions, and defaults.

[`quantization.py`](../python/freetoken/automation/generic/quantization.py) interprets declared compressed-tensors targets, ignore rules, and storage roles independently of model names:

- Bind `weight_packed` to the logical weight. Symbolic transforms reuse reference-library renaming, concatenation, and expert-axis merging. FP8 block scale bindings come from the owning configuration group.
- Distinguish a global quantization scale from a dequantization multiplier. Reciprocal semantics are part of the Source identity, readback decoding, packed compute, selected-row decoding, and graph signatures. The FTW stays intact.
- Preserve declared local NVFP4 activation quantization. After gate/up concatenation, keep each source projection's partition and input global scale, and retain the full reduction dimension of each dot product. Calibration values stay independent.
- Report unsupported activation formats explicitly. Report recognition of stored but unused weights separately from the ability to execute them.
- Reject reusable or indirect fused plans that fail these checks and fall back to validated arithmetic. Large-graph or fusion coverage must be demonstrated for each new format.

Modules and persistent buffers that the reference library declares FP32 may be widened losslessly from BF16/FP16 checkpoint values. The runtime must load the actual values and reject lossy dtype fallbacks. The independent streaming oracle can run original eager ATen arithmetic on the target device. Its bounded reads and host cache are independent of the optimized executor, and it calls neither `Runtime.linear` nor optimized low-bit kernels. The two paths share source codecs and bindings. Independent known-value tests cover reciprocal scales, FP8 blocks, partitioned activations, and CPU/GPU agreement. The oracle uses at most half its host allowance as cache and first reserves codec/layout scratch equal to 128 times the largest operand. Its cache policy preserves reference arithmetic.

Automatic planning reserves host headroom of `max(2 GiB, MemTotal/8)`, matching the external watchdog. The first diagnostic run expanded weights and was stopped before increasing the cache further. It supplied no passing or throughput result. The real packed path subsequently generated tokens for a short prefix. That exercised the workflow. Independent numerical comparisons, a complete answer, automatic qualification, and filling an 8K context each require separate tests.

The frozen failure, repairs, regressions, and hardware experiments are recorded in `dist/probe/glm53-flash-robustness-20261027/`. Consult the corresponding run record for independent reference checks, automatic candidates, and alternating held-out validation. Short diagnostic generations do not establish a final adaptation speed.

### GLM-5.3-Flash validation results

The changes were on `codex/generic-generation-entry`, based on main `6d52994`. The formal experiment pinned engine `47e48e22…` and confirmed at the end that 75 implementation files were unchanged. It reused the fully readback-verified FTW on PCIe 4.0, retaining the existing quantization. Fresh planning from the current manifest and live hardware gave a host-cache limit of about 132.18 GiB, a GPU weight budget of 11.10 GiB, and a context capacity of 8192.

The four short prefixes were split into two calibration and two held-out samples, each with 4 tokens and 2 decode steps. All sampled full-vocabulary logits agreed value for value across the independent streaming GPU eager ATen reference, the baseline, 8 candidates, and 3 held-out pairs: max_abs=0, KL=0, top1=1. The selected candidate was `fused-operators` with the original numerical thresholds. Language accuracy and long-context quality require broader tests.

| Protocol | Valid unoptimized baseline | Automatically selected plan | Qualification |
| --- | ---: | ---: | --- |
| Three held-out short rounds, pooled decode | 0.2179 tok/s | 0.3538 tok/s | Passed numerical, resource, and alternating speed checks. Median ratio 1.6170. |
| Standard three requests, first complete 40-token window | Unmeasured | 0.4197 tok/s | Wall-clock observation. One major fault prevented timing qualification. |
| Full repeat of the same protocol | Unmeasured | 0.3567 tok/s | Wall-clock observation. One major fault again prevented timing qualification. |

The valid baseline is the repaired, unoptimized configuration. Main could not construct a generation entry point for the model and has no valid throughput here. A ratio between the long run and the short baseline would mix corpora. Neither long observation qualifies as a new README benchmark. Both standard tests completed 215 decode steps with exit code 0, but each recorded one major fault at position 131. Strict timing qualification remained false. Prompts, generated tokens, and all logits at 218 prediction positions matched across the two runs. This checks repeatability of one path. The independent reference provides a separate check.

The selected local record also completed a Chinese CLI chat for `7 + 6`, answering `13`. Its 46 generated tokens included reasoning and a declared EOS, which stopped generation normally. Session loading took about 15.99 s and prefill about 41.51 s. The standard three-request repeat used another protocol: load plus warmup took 74.71 s, with TTFTs of 34.47/20.81/17.78 s. Across successful chat and repeat runs, peak process-tree RSS was about 135.11 GiB, minimum available system RAM about 24.25 GiB, worker swap zero, and the external resource watchdog did not trigger.

One preflight rejected a load after a small decrease in available memory. With a cold file cache, `host_pressure` stopped one full chat at about 69.7 GiB RSS and 91.7 GiB available system RAM. A warm-cache retry succeeded. Page-cache/cgroup headroom remains an open issue, and the full 8K capacity was not exercised. The new per-source W4A4 partitions had yet to reach the earlier whole-expert-group and large-graph lowering paths. Eager dispatch, dequantization, and per-projection transfers remained.

The hardware GPU regression recorded **771 passed**, 10 warnings, in 69.37 s. Manifest recognition recorded **40 passed** in 2.25 s. The local `dist/probe/glm53-flash-robustness-20261027/adaptation-report.md` has failures, candidates, paired speeds, resource logs, and commands. The original frozen failure report, `report.md`, is retained separately.

### GLM-5.3-Flash bottlenecks and fast-path coverage

On 2026-10-27, a follow-up used the same frozen engine and rechecked all 75 implementation files. It kept source precision, 132.18 GiB pageable L2, an 11.10 GiB GPU weight budget, and 8192 context capacity. The full diagnostic used the original three requests and fixed teacher history. It applied POSIX_FADV_DONTNEED only to pages already read from its own FTW source files to avoid duplicate residency of source pages and weight copies. This isolated an I/O cache policy. It established neither qualified throughput for the default policy nor a cold-start fix.

The table shows ms/token for the first 200 decode steps, except where a different unit is indicated. GLM partitions serial read/decode time, synchronous copy counts, and the residual of the outer cache transaction. DS uses the Timeline's exposed categories. Fine-grained cache attribution differs. DS values are historical means from three qualified pairs on 2026-10-26. A new control stopped during loading because global swap grew, yielding no new DS speed. DS used 120 GiB L2, 20 GiB for GPU weights, a 2048 context, and PCIe 5.0 FTW storage. These are different resource and disk configurations.

| Metric | GLM Flash controlled diagnostic | Historical DS-V4.1 Flash generic fast path |
| --- | ---: | ---: |
| Exposed disk read/decode | 218.44 | 78.48 |
| Cache access/classification and transaction residual | 57.36 | 45.01 |
| Exposed H2D/wait | 1222.65 | 17.82 |
| Other | 922.93 | 105.64 |
| Total decode | 2421.38 | 246.95 |
| Steady-window total decode (41–200) | 2356.54 | 231.69 |
| Overlap, diagnostic only, excluded from total | 0 | 51.01 |
| H2D, GiB/token | 9.143 | 2.052 |

The full GLM diagnostic exited 0. All vocabulary logits at 218 prediction positions matched the original standard test, max_abs=0, confirming same-path repeatability. Peak RSS was 135.28 GiB, minimum MemAvailable 29.63 GiB, worker swap zero, and global swap did not grow. The watchdog did not fire. One major fault still invalidated timing. The 8K value describes configured capacity only. An initial heavyweight DWARF perf diagnostic caused real paging and was rejected. Its data are excluded from the table. Later sampling used an independent watchdog and narrow windows.

Source storage for the experts activated per step was similar: 4.430 GiB for GLM and 4.449 GiB for DS. GLM's non-routed text weights plus embedding/head totaled about 16.623 GiB logically, mainly BF16, with row-wise embedding reads. Only 0.369 GiB of raw GLM expert weights were resident, with a general dynamic cache of about 32 MiB. DS had about 11.251 GiB of fixed expert slots. GLM transferred another 4.728 GiB of BF16 identity weights and 4.415 GiB of NVFP4 per step. Reclaiming about 11 GiB of unallocated VRAM requires bounds for KV/KDA/indexer state and workspace. The older model's 20 GiB weight budget cannot simply transfer.

Short GPU samples free of swap and faults gave GLM about 96.15 ms of kernel busy time and 950.92 ms of H2D GPU busy time. Historical DS samples gave about 74.43/72.58 ms respectively. GLM host counts were `cudaLaunchKernel`=26955, `cudaGraphLaunch`=0, and stream sync=4130. DS had 126/87/49. Actual GPU kernel counts were 29476/18584. A graph launch can contain many kernels. GLM had 2374 pageable H2D transfers and 1756 D2H transfers totaling only about 10 KB. The profilers perturb execution and sampled different positions. These values diagnose mechanisms and should not be added to wall-clock categories.

The missing fast-path rules were localized to four areas:

- **Expert representation and routing.** The new entry uses a 3D Parameter bank and symbolic concatenation/selection, producing Expression/Gather. The concrete two-dimensional Source rules and specific bincount/ModuleList loop patterns in `groups.py` did not normalize it. The whole-group candidate reported `eligible_groups=0`.
- **Quantization contracts.** `requires_input_quant`, per-source activation partitions, and `global_reciprocal` had yet to reach the reusable linear plan. The checked fallback preserved numerical behavior. Removing its guards would invalidate that property.
- **State and execution.** The automatic HF wrapper did not yet implement the reviewed reference frontend's factory/state rules. KV/KDA/indexer, fixed slot addresses, and graph lifetimes lacked complete declarations. The selected recipe used neither an execution program nor a large graph.
- **Search coverage.** Only the first 8 candidates were tested. Combinations of pinned L2, fixed slots, and reusable execution remained unexplored. The standalone grouped-pipeline and compute-regions candidates achieved 0.1981/0.1866 tok/s respectively. The latter comprised many small graphs with zero state-bound/fixed-weight replay. Two large graphs per layer had yet to be exercised.

At position 131, narrow-window perf captured `sortCommon<MediumRadixSort>` in `libtorch_cuda.so`. The faulting address matched the instruction address in an `r-xp` file mapping, identifying an executable code-page fault. There was no anonymous weight/KV swap-in at that address. Source inspection and an independent sorted-topk microbenchmark point to a switch from bitonic to radix when the full indexer pool grows from 32 to 33. The higher-level caller is inferred from those observations because the short native FP stack did not capture the complete Python chain. This isolated event does not explain the sustained seconds of overhead. Retesting should warm the algorithm buckets by operator, dtype, and shape while preserving the timing criteria.

The suggested order was to establish state/workspace capacity rules and lower banks to a virtual-expert IR, then integrate batch routing, fixed slots, pinned pools, and I/O. Next bring per-source quantization into prebound plans, execution, and large state graphs, search the combinations actually supported, and qualify further fusions. GLM still had 1008 `_fp4` decodes totaling about 23.36 ms. Fusing them alone would leave most of the roughly two-second gap. This investigation kept the inference algorithm, weights, and defaults unchanged. Commands, failure boundaries, resources, and raw samples are in `dist/probe/glm53-flash-bottleneck-20261027/bottleneck-report.md` and `bottleneck-comparison.json`.

## From representation recognition to composite plans (2026-10-28)

The next round made the conditions for each optimization explicit so that recognition of a representation could be checked against actual execution. The [plan-generation work log](generic-normalization-progress.md) records failures, fixes, and qualification progress. The short traces below establish the scope of each capability.

| Contract | Input rules | Output and validation |
| --- | --- | --- |
| Expert IR | Checked parameter banks, expert ModuleLists, routing loops, pure expert computation | Virtual 2D experts, original expert/row/merge ordering, physical leaf spans |
| Quantization | Declared codec, per-layer overrides, global-scale direction, per-source activation calibration, compute partitions | Operand contracts at source precision, separate validation of GEMM partitions and alternative reductions |
| State effects | Registered dynamic/static/sliding-window/indexed KV and recurrent-cache update protocols | Context capacity, isolated frames, explicit state export, address and alias guards |
| Residency dependencies | Actual tail/head fields, complete observed spans, explicit equality bindings | Close graph dependencies before assigning fixed per-layer slots and global overflow slots |
| I/O | Real packing for a shared quantization layout and Direct I/O alignment units | Bounded pinned pool, independent pageable copies, asynchronous reads and transfers |
| Execution program | Valid inputs/outputs, state reads/writes, persistent/temporary ownership | Prebound frames, front/whole-group graphs, reuse of repeated buffers, safe fallback |
| Composite experiments | Numerically validated parent plans, actual optimization coverage, capacity contracts | Enable follow-on optimizations in groups and issue a qualification record only after alternating held-out tests |

Expert sizes, alignment, maximum simultaneous width per step, cache state, dependencies, and resource allocation come from the current model and hardware. Existing native loaders and defaults retain their paths. New capabilities enter first as checked `lumi adapt` candidates.

Two numerical cases require distinct handling. Concatenated gate/up projections with independent activation calibration must retain per-source Q/DQ. Concatenated weight-only projections without activation quantization must preserve the original single GEMM. Combining the former or splitting the latter can change GPU reductions and accumulate significant logit differences. Reject fusions and plans that fail value-by-value checks even if their first generated tokens match.

A cache protocol marked `complete` covers the declared tensor capacity and a single-layer transition. It does not bound every external operator's workspace. Registered operators keep their bounded allocations. Unknown side effects, caches, unprovable aliases, or external workspaces require fallback or an explicit capability gap. The independent watchdog, device allocation limits, and per-step resource monitoring remain active. One run without an OOM cannot establish a general capacity guarantee.

The automatic search combines normalization, whole groups and fixed slots, pinned memory and I/O, state graphs, optional static caches, the execution shell, and independent fusions, in that order. Changing a cache implementation can change attention reductions, so repeat full-vocabulary quality checks. A candidate cannot qualify as accelerated if it never replays its target graph, pages, crosses a safety margin, or fails numerical checks. The final record requires three alternating rounds with no regression and a median gain of at least 3%. Failed individual capabilities can be excluded. A valid but slower parent can still enable a faster combination. For Qwen, whole-group transfers alone slowed the baseline and became beneficial only after adding state graphs. The published combination must pass independent held-out accuracy, actual coverage, and alternating speed checks.

In final requalification, the full Qwen search rejected two static candidates that failed held-out accuracy, then selected `compiled-dynamic-replay`. Pooled throughput across three alternating rounds rose from 1.5353 to 3.1446 tok/s. A separate standard long run used one same-cache A/B. The qualified control achieved 1.5658 tok/s and the automatic plan 4.2383 tok/s. Each completed 215 decode steps with 218 prediction positions, matching every vocabulary logit. Automatic reallocation and the same-cache executor experiment have different budget semantics, so their gains must be interpreted separately.

An earlier frozen GLM Flash long run on the same compiled path reached 0.4811 tok/s. All samples matched value for value, with no major faults or worker paging, but performance still fell short. Dynamic-stage fallback, state/binding management, and actual transfer costs remained. The result establishes automatic deployment and experimentation within tested capabilities. Matching hand-tuned performance for other MoE models requires further evidence. The 8K context was configured but not filled. [Final qualification results](generic-normalization-progress.md#本轮验收结论)

After fixing the asterisk binding, a separate short GLM trace reached 0.4582 tok/s. All eight sets of full-vocabulary predictions matched. It still used 42 expert graphs, 31 state graphs, and 11 dynamic-stage fallbacks. This was an integration check on the final code. It cannot replace a full long run or support a speedup calculated against 0.4811. The public run entry point also loaded the new Qwen record and generated output successfully.
