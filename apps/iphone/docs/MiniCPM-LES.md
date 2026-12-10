# MiniCPM-V 4.7 LES integration

This backend runs inside the LUMI app through `LumiRuntime.GenerationEngine`.
It uses the pinned `llama.cpp-omni` LES runtime, Metal, and the original mobile
GGUF/expert package. It does not start a server or convert the package to FTW.

## Model package

- Model ID: `minicpm-v47-35b-les`
- Repository: `tc-mb/MiniCPM-V-Apps-gguf`
- Revision: `2a3a3ddfbfc3d8e98c1070680b2fa98df88c3452`
- Remote directory: `MiniCPM-V-4.7-35B-A3B/`
- Files: 43, totaling 16,623,585,508 bytes

The local model directory contains the `-les.gguf` main model, the original
`mmproj-model-f16.gguf`, and `experts/` with 40 shards and `manifest.json`.
Keep this file set together. The experts use Q3_K; the main model mixes
Q4_K/Q6_K/F32. The projector's actual tensor types are BF16/F32 despite its
filename. Import does not requantize the package or remove stored experts.
The optional lossy setting changes runtime expert routing, as described below.

The model card downloads or imports this package directly. Each file is verified
against the pinned inventory, and the expert manifest is checked for geometry,
routing, offsets, and Q3_K encoding. The installation receipt is published only
after verification. Model loading checks structure and sizes without hashing
16.6 GB on every launch. Removal preserves conversations and attachments.

## Scheduling and memory

The `LESConfiguration` defaults use all eight routed experts, cached expert-file
reads, a logical batch of 2048, and adaptive prefill microbatches up to 1024.
The initial microbatch is at most 128; small prompts and the strict benchmark's
decode phase use that smaller workspace. A live KV/GDN state is never replaced
just to change microbatch size. Context recreation happens only after clearing
both attention KV and recurrent state, and frees the old context before
allocating the new one. Successful requests can retain bounded hot expert pages.
Cancellation and errors clear request state.
After a full unload, native code frees the engine and asks the Darwin allocator
to return unused heap pages. This is best-effort; subsequent admission still
uses the measured process headroom and the complete memory reserve.
The app also waits up to 10 seconds for actual headroom to recover before
constructing the next configuration. Cancellation remains active, zero headroom
returns immediately, and timeout never increases the reported memory budget.

`LESConfiguration` exposes the following policies. Requested values are subject
to the memory plan and native admission checks; inspect the recorded actual
batches rather than assuming the requested cap was reached.

| Setting | Default | Behavior |
| --- | --- | --- |
| `logicalBatch` | 2048 | Maximum tokens per logical forward; accepts up to 4096. |
| `prefillMicroBatch` / `adaptivePrefill` | 1024 / `true` | Grows the prefill workspace for longer prompts; 2048 is experimental. |
| `fileCachePolicy` | `.cached` | `.uncached` bypasses the OS file cache; `.phaseAdaptive` bypasses it for prefill. Changing policy requires a fresh process because the pinned runtime reads it once. |
| `decodeCacheWindow` | 0 | Optional per-layer decode cache, independently usable with zero lookahead. |
| `requestedLookaheadDepth` | `nil` | Explicit prefetch depth; legacy `lookaheadEnabled` remains available. |
| `matmulSplit` | 0 | Optional runtime matrix splitting. |
| `allowLossyAcceleration` | `false` | Required for either phase to use fewer than eight experts. |
| `prefillExperts` / `decodeExperts` | 8 / 8 | Independent phase routing counts; only 8, 6, or 4 are accepted. |
| `enablePrefixReuse` | `false` | Enables the append-only text reuse contract below. |
| `imageEmbeddingCacheBytes` | 0 | Enables a bounded, in-memory image embedding cache; maximum 64 MiB. |
| `mediaBatchEnabled` | `false` | Tries a combined text/image embedding forward with safe fallback. |
| `diagnosticTeacherLogits` | `false` | Records all 200 teacher-step predictions and full-logit hashes for separate validation runs. |

The qualified app preset uses logical batch 4096,
prefill cap 2048, shared lookahead depth 4, exact text prefix reuse, a 16 MiB
image cache, and combined media batching. The dated qualification and strict
8192/200 comparison below identify the tested builds.
The actual logical batch is capped by the model's context, and native admission
can further reduce the microbatch. Its **Lossy acceleration** switch defaults off.
Turning it on reloads the engine with K6 for both prefill and decode. K4 is an
explicit experimental benchmark policy, not the app switch's setting. Reducing
K can change answers and multimodal quality; both Swift and native code reject
a reduction without the explicit lossy flag. These policies do not change the
stored checkpoint precision or enable approximate math implicitly. K8, K6 and
K4 denote the number of routed experts evaluated per MoE layer in each phase,
not eight-, six- or four-bit weights.

The memory planner reserves space for dense weights, context state, estimated
prefill activations, image-cache storage, the shared expert bank, and per-layer
cache/prefetch pages. Workspace reserves are estimates, not measured peak usage.
An unaffordable requested cache/prefetch plan is rejected rather than reducing
the reserve. Per-layer windows cap prefill microbatches at 1024. Native iPhone
checks can further lower the requested prefill cap, and require at least 2.5 GiB
of reported remaining headroom before admitting a microbatch above 1024.
Image encoding parks expert pages first and checks for at least 2 GiB of fresh
reported headroom before loading visual weights. After parking, it can wait up
to 10 seconds for that same measured threshold, polling at most every 100 ms.
Cancellation and a zero memory reading return immediately. Timeout rejects the
request; it does not lower the threshold, retry a model allocation or increase
the memory budget. With empty KV/GDN state, an
oversized language-model workspace is reduced to its base microbatch before
loading the visual encoder. Eager preparation with a live text prefix preserves
that context and state. Image prefill grows by its actual occupied token count;
a small image does not force the maximum workspace. Text selection continues to
use token count, the configured cap, cache window and fresh headroom. The engine
copies all image embeddings and releases the visual encoder before restoring
language-model workspaces.

The app requests Apple's increased-memory-limit entitlement. Provisioning and
the actual value returned by `os_proc_available_memory()` must be checked on the
test phone; the entitlement does not guarantee a particular memory allowance.
The current model picker requires approximately 12 GB of physical memory.

DSpark is disabled. The optional draft in the reference app is not part of its
default model package and was absent from the pinned model snapshot. Do not
interpret this integration as reproducing the published LES + DSpark speed.

## Text and image reuse

Text reuse keeps one active token prefix together with its complete attention
KV and recurrent/GDN state. A new rendered prompt must be strictly longer and
begin with exactly the retained token IDs; the native sequence cursor must also
match the retained length. Only tokens actually forwarded through the model are
committed. An unforwarded final sample or EOG is not added to that prefix.
Mismatch, images, cancellation, errors, and benchmark resets invalidate it.
There are no arbitrary rewinds, cross-session KV snapshots, or multi-prefix
cache. Different prefill/decode expert counts disable prefix reuse. Session
switches or tokenization changes can therefore cause a full prefill safely.

The image cache uses exact encoded image bytes plus the model/projector and
encoding geometry, with copied finite embeddings. It holds at most four entries
within its byte budget and evicts by recency. Source files above 4 MiB skip this
cache; ordinary image inference can still use its uncached path. Cached
embeddings live only in the engine's memory and disappear on unload.

`LESEngine.prepareImage(data:mimeType:)` and the corresponding native
`lumi_les_prepare_image` allow eager image preparation after attachment selection.
They use the same serialized work queue and cache identity as generation, park
expert pages, encode into the existing cache, and release vision weights. They
perform no language-model forward and preserve the conversation KV/GDN state.
Preparation requires an enabled cache and a source file of at most 4 MiB; an
image whose slices cannot fit is rejected. The app can finish encoding during
send if eager preparation fails. Cache hits still need vision metadata for image
tokenization; they avoid encoder computation, not all projector-loading work.

With `mediaBatchEnabled`, supported causal text/image chunks are assembled into
one embedding batch. It must fit the logical batch limit and a 32 MiB staging
budget. Unsupported layouts, non-causal chunks, or larger requests use the
existing chunked helper path. Image encoding is done once per needed slice
before either language-model path, with the visual encoder shared across slices.
Reports distinguish cache hits/misses, vision time, and whether the combined
batch was actually used.

`runtimeStatistics()` and `lumi_les_get_runtime_stats` expose the current batch,
recent phase microbatches, policy, output-head calls, and context recreations.
Generation metrics also report cached/evaluated token counts, per-phase expert
counts, prefix reuse, and image-cache/media-batch use. Reused prefill throughput
uses evaluated tokens, while the full prompt length is retained separately.

## Building

The normal Mac iOS build includes the native dependency:

```bash
bash apps/iphone/scripts/ios.sh build
```

The native library can also be cross-compiled on Linux using an Apple SDK that
the developer has obtained separately:

```bash
python3 apps/iphone/scripts/build_les.py --platform ios \
  --sdk /absolute/path/to/iPhoneOS.sdk \
  --toolchain-bin /absolute/path/to/swift-toolchain/usr/bin
```

This generates `LumiLES/.build/LumiLESNative.xcframework`. The build embeds the
original Metal source and uses runtime compilation, so it does not require an
offline Apple Metal compiler on Linux. The source commit, checked patches and
license are in `AppleBackend/integrations/les/`.

For simulator builds, first generate an `ios-simulator` slice with its simulator
SDK. Mac builds generate the `macos` slice. Linux native builds can exercise
Swift logic and the FFI, but this stripped-expert model requires the Metal
alloc-only backend and cannot run on the CPU-only Linux artifact.

## Phone qualification and speed comparison

Normal launches do not run scripted requests. Explicit launch arguments enable
these development-only probes:

- `--lumi-les-qualify`: English, arithmetic, Chinese, a generated red/blue test
  image, cancellation, and a subsequent successful request.
- `--lumi-les-benchmark`: fixed 128 input token IDs, 16 warmup output tokens,
  and 128 measured output tokens, with EOS ignored only for the benchmark.
  Runs baseline/lookahead-split0/lookahead-split4/lookahead-split4/
  lookahead-split0/baseline using the same pinned weights. It waits up to five
  seconds for process headroom to recover between runs and records each actual
  allocation plan.
- `--lumi-les-ui-qa`: an isolated synthetic workspace that exercises normal
  loading, sending, multi-turn history, cancellation, image preparation,
  persistence, and instrumented HTTP counters. It never loads the ordinary
  workspace or usage ledger and leaves the synthetic conversation visible.
- `--lumi-minicpm-benchmark`: the strict fixed-input comparison described below.
- `--lumi-minicpm-accel-qa --accel-qa-optimized --allow-lossy-acceleration`:
  the isolated 28-probe acceleration suite, including both the default K8
  policy and explicitly permitted K6 tests.

The strict benchmark uses the same bundled fixture for both engines: 8192 fresh
prefill token IDs, a separate 60-token decode prompt evaluated in chunks of 8,
and 200 single-token teacher-forced forwards. State is cleared between warmup,
fresh prefill, and the decode prompt. Every teacher input is forwarded regardless
of EOS; this is not sampled generation. Output logits are requested only for
the final token of each prefill, and on every teacher forward. Successful reports
must show output-head counts **1 / 1 / 200**, zero reused prefill tokens, and the
expected final positions. The original LES comparison uses the same corrected
timing helper while retaining the reference app's own allocation policies.
Both arms use the pinned LES compute runtime. This measures LUMI's integration
and allocation policies against the original LES bridge/configuration; it is
not a comparison of independent kernels, the two complete app interfaces, or
the Linux FTW engine against LES.

Select `--bench-arm lumi --bench-variant lossless` for the default native policy,
or `--bench-arm les --bench-variant reference` for the original reference arm.
Each invocation also requires a safe `--bench-run` identifier for its report.
The reference arm requires a build with the reference bridge enabled. Other
LUMI variants isolate file I/O, adaptive batching, larger batches, decode cache,
prefetch, and splitting. `cache-split` uses the same 2048/1024 batch policy,
eight-slot decode window and zero prefetch as `cache`, with split four instead
of zero. Rank-deferred splitting requires the decode-window phase; a split value
with a zero window does not establish that this path ran. `large-prefetch`
combines the larger batch and shared prefetch. `lossy6`, `lossy4`,
`large-lossy6`, and `large-lossy4` require
`--allow-lossy-acceleration`. Start a fresh app process for every variant so
file-cache policy is applied correctly.

Use `--bench-diagnostics` only in separate validation runs. It checks finite
logits and records each teacher step's top-1 prediction and full-vocabulary
FNV-1a hash after that step's timed forward. Use these to compare lossless
outputs and measure top-1 agreement for lossy policies. The diagnostic scan
affects loop time and cache conditions, so diagnostic runs must not supply
headline speed numbers. Normal scoring keeps those scans disabled; final
prefill/decode endpoint hashes are still recorded outside the timed forwards.

Engine reports are written to the app's own `LUMI/qa-les-*.json` files; isolated
UI reports are under `LUMI/QA/MiniCPM`. Memory is sampled
every 250 ms, so its observed peak can be below the instantaneous peak. Reports
include the process memory allowance, thermal state, expert reads, cache slots,
and configured lookahead depth.

The prefill timer covers language-model evaluation; visual encoding is recorded
separately. Decode throughput is `(outputTokens - 1) / decodeSeconds`, measured
between the first and last sampled tokens. TTFT includes preceding work and is
not used as pure prefill time. The UI shows these measurements separately from
whole-request throughput. File-cache state and thermal conditions remain part
of any reported comparison.

Strict teacher-forced throughput uses `8192 / prefillSeconds` and
`200 / decodeForwardSeconds`; it separately records the full decode loop time.
Do not compare that decode rate directly with sampled UI throughput. Reports
include actual logical/microbatches, phase expert counts, lossy status, output
head counts, and optional per-step diagnostics. New policies require phone
qualification and A/B measurements before claiming a speedup.

An iPhone result must include the device, OS, actual memory allowance, checkpoint
revision, context, prompt/output lengths, optimization settings, cold/warm
conditions, and the raw report. Compilation and host tests alone do not establish
model correctness, phone stability, or a speedup.

### Recorded qualification: 2026-11-14

Tests used the same `iPhone19,7` on iOS 27.2, identified in the earlier device
qualification, with 12,054,757,376 bytes of physical memory. The scoped current
reports do not re-query device identity. Both arms used Metal, four CPU threads,
context 8192 and the pinned package/revision above. A fresh process reported
about 3.52 GB (3.28 GiB) of remaining process headroom before loading. Each
scored run required a nominal thermal start; observed states were nominal or
fair. OS file-cache contents were neither cleared nor measured, so these are
not cold-storage numbers. Warmup and full-logit diagnostic runs are unscored.

The primary text matrix used Native A6 (`initial-experts-fix`), with a
reference/LUMI/LUMI/reference order and two scored runs per lossless arm. The
K6 and K4 rows are separate exploratory single runs. Rates are tokens/second
for fresh 8192-token prefill and 200 teacher-forced single-token forwards.

| A6 policy | Scored runs | Prefill | Decode | Teacher top-1 vs LES |
| --- | ---: | ---: | ---: | ---: |
| Original LES bridge, K8 | 2 | 138.99 | 9.28 | Reference |
| LUMI `large-prefetch`, K8 | 2 | 189.30 | 11.66 | 200/200 |
| LUMI `large-lossy6`, K6 | 1 | 202.06 | 14.15 | 196/200 |
| LUMI `large-lossy4`, K4 | 1 | 220.83 | 22.17 | 186/200 |

The K8 ratio of arm means is +36.2% prefill and +25.6% decode. Its full
vocabulary FNV fingerprints match LES at all 200 diagnostic steps and at the
prefill endpoint. K6 and K4 change all 200 full-logit fingerprints; their 98%
and 93% top-1 agreement describes only this fixed teacher trajectory, not answer
accuracy or multimodal quality. K4 remains experimental. No statistical
significance is inferred from the single-run lossy scores. The actual LUMI
prefill/decode microbatches were 2048/128, logical batches 4096/4096, shared
lookahead depth 4 and window/split 0/0; LES used 1024/128, logical batch 2048,
window 8, lookahead depth 8 and split 0.

Native C (`image-headroom-fix`) is the final functionally qualified build. It
adds actual-token image workspace sizing and bounded vision-headroom recovery.
Its teacher and decode function bodies, chat template and text-only prefill
path were verified unchanged against A6 through the preserved B source. A
separate C regression contains one diagnostic run and one scored run per arm:

| C regression policy | Scored runs | Prefill | Decode |
| --- | ---: | ---: | ---: |
| Original LES bridge, K8 | 1 | 139.02 | 9.72 |
| LUMI `large-prefetch`, K8 | 1 | 189.24 | 12.01 |

All 200 diagnostic full-logit fingerprints and top-1 predictions, plus the
prefill endpoints, match between C arms and their respective A6 arms. The C
single pair is +36.1% prefill and +23.5% decode. It is a regression check, kept
separate from the A6 two-run means; the two builds' scores are not pooled.

The final C functional run passed all 28 ordered probes:

| Probe group | Count | Result |
| --- | ---: | --- |
| Expert routing and explicit lossy permission | 5 | Passed, including K8/K6/K4 routing and explicit permission |
| Text prefix reuse, changed-prefix reset, cancellation and stop-string recovery | 8 | Passed |
| Eager image preparation, preserved text state, repeated image cache, combined/separate media and K6 image | 6 | Passed |
| K6 multi-token output, cancellation and reuse | 3 | Passed |
| App switch defaults, enabled/restored state and busy-send guard | 5 | Passed |
| Instrumented HTTP counters | 1 | All four counters zero |

The four image-generation probes used the synthetic 128x64 red/blue PNG and
recorded 95 prefill tokens with actual prefill/decode microbatches 128/128.
Live-prefix eager preparation retained its existing text state. The sampled
functional-run peak was 1693.02 MiB, with minimum sampled headroom 1683.00 MiB
and a completed memory sidecar. Sampling every 250 ms does not establish an
instantaneous peak. Earlier failed functional attempts remain in the evidence
and are not counted as passes.

Inputs were synthetic and the phone stayed online. The harness collected only
the launched test App PID's output and fixed reports in its own QA directory.
The normal workspace and usage ledger were not loaded. The five AppModel
probes checked the relevant model/lossy preference invariants; this is not an
audit of all phone preferences. Zero App-instrumented HTTP counters do not
constitute an OS-wide network capture or a claim about other apps.

Evidence is retained under `build/ios-minicpm-accel-20261113/`: the primary
matrix is `analysis/score-audit-resume-work/main-with-k4-final/compact.json`;
the C text regression is `analysis/score-audit-resume-work/headroom-text-final/compact.json`
and `headroom-text-final-gate.json`; the functional run is
`results/functional-r9-image-headroom/` with the installed-build qualification
in `deployments/image-headroom-fix/physical-qualification.json`. The frozen A6
and C source, native libraries, IPA and deployment receipts identify their
respective results. These are a same-device pinned-LES comparison, not an
unmodified `main` A/B or a reproduction of LES + DSpark.

The active `cache-split` A2 experiment completed two diagnostic runs and two
single-run screens on C. Both policies used K8, cached reads, logical batch
2048, actual prefill/decode microbatches 1024/128, window 8 and zero lookahead;
only split changed from 0 to 4.

| C A2 screening policy | Screen runs | Prefill | Decode |
| --- | ---: | ---: | ---: |
| `cache`, split 0 | 1 | 139.005 | 9.74690 |
| `cache-split`, split 4 | 1 | 139.214 | 5.92574 |

All 200 diagnostic full-logit fingerprints and top-1 predictions, plus the
prefill endpoints, match. The actual window/split configuration and existing
rank-miss accounting across 8000 layer-steps, with misses at ranks 4-7, support
nonempty rank-deferred tail work. This uses existing statistics, not a new
direct execution counter. Earlier `split-shared` screening had window 0 and
did not activate that path. A larger window-8/depth-2 plan was rejected by the
memory budget, so no speed is assigned to that rejected configuration.

The matched A2 screen changed prefill by +0.15% and decode by -39.20%. The
split-4 preset was not adopted; the app retains shared lookahead depth 4,
window 0 and split 0. Against the C default row above it was -26.43% prefill
and -50.65% decode, but that comparison also changes batch/cache geometry and
is descriptive. No additional ABBA or statistical-significance claim is made
for this single-run screening. Evidence is in
`analysis/score-audit-resume-work/headroom-split-final/` under the same build
directory, including `summary.json`, `compact.json`, `gate.json` and
`screening-decision.json`.

The composer accepts one image at a time, prepares a JPEG of at most 1024 pixels
on its longest edge, and saves it in the app sandbox. History preserves these
attachments, admitting at most four input images by removing the oldest complete
turns. Only image input is wired to this interface; video and audio input have
not been implemented.
