# Usage guide

The [README](README.md) covers what LUMI is and how to install it. This
guide is the day-to-day operational path: **convert a checkpoint to FTW, serve
it, talk to it, and measure how fast it decodes.**

Every flag below is quoted from `ft <command> --help`, which stays the
authoritative source; [docs/cli.md](docs/cli.md) is the canonical reference for
the general `ft serve` surface, and this guide adds the tiered/low-VRAM flags and
the measurement workflow it does not cover.

- [1. Convert weights to FTW](#1-convert-weights-to-ftw)
- [2. Serve the checkpoint](#2-serve-the-checkpoint)
- [3. Talk to the server](#3-talk-to-the-server)
- [4. Measure efficiency](#4-measure-efficiency)
- [5. Other commands and environment variables](#5-other-commands-and-environment-variables)

---

## 1. Convert weights to FTW

FTW is a self-contained fast-load format. Convert once, then
point `ft serve --model` at the output directory — the server auto-detects FTW
and loads through the fast path.

```bash
ft checkpoint \
  --model <hf checkpoint dir> \
  --out   <ftw dir> \
  --dtype bfloat16 \
  --moe-backend offload \
  --shard-gib 8
```

### `ft checkpoint` options

| Flag | Default | Meaning |
|---|---|---|
| `--model` | required | Source HF safetensors checkpoint directory. |
| `--out` | required | Output FTW directory. The result is self-contained: point `--model` at it to load through the FTW fast path. |
| `--dtype` | `bfloat16` | Dtype for the non-quantized weights: `bfloat16` / `float16` / `float32`. |
| `--moe-backend` | `offload` | `offload` packs experts into the per-bank layout the offload/tiered path reads (one expert row per bank, O_DIRECT-friendly). Use e.g. `triton` to keep experts dense for resident serving. **The tiered strategy needs `offload`.** |
| `--quant-backend` | none | Kernel per quantized layer type, as for `ft serve` (`layer[.kind]=name`). Set it when you want the expert banks packed for a specific MoE kernel: the server reads that choice back out of the FTW, so the two stay in sync. Leave it unset to keep the checkpoint generic and let the server pick. |
| `--shard-gib` | `8` | Maximum size of one output shard, in GiB. Smaller shards give the reader more parallelism; larger ones mean fewer files. |
| `--gpu` | first visible | GPU used for the repack: an `nvidia-smi -L` UUID or an `nvidia-smi` index. |

### Notes on the output directory

- **Put FTW on a plain local filesystem.** The tiers read expert rows with
  `O_DIRECT`, which needs 4096-byte aligned files and offsets: a native ext4/xfs
  partition with 4K blocks, **no** full-disk encryption, **no** COW/compression
  (btrfs/zfs/LVM-thin are the usual offenders). A network mount defeats the
  whole point.
- **Budget the space**: the FTW of a large MoE is roughly the size of the source
  checkpoint, split into `--shard-gib` GiB files.
- Shards from older builds can sometimes be repaired in place with
  [scripts/ftw_hotfix.py](docs/ftw-hotfix.md) instead of reconverting.

### Converting a checkpoint larger than host RAM

Muse Spark Open's mixed BF16/NVFP4 checkpoint has a CPU-only, lossless native FTW
conversion path through the same wrapper. See [Muse Spark FTW](docs/muse-spark-ftw.md)
for its expert groups, checksum verification, and execution-support status.
Its experimental text runner and persistent terminal chat are available through
`uv run python -m freetoken.models.muse_spark --help`; the same document describes
the tested commands, cache settings, and numerical qualification.
The optional FP8-expert and mixed FP4/FP6 dense recipes and their accuracy limits are in
[Muse Spark performance](docs/muse-spark-perf.md); these options are not enabled by default.
The independent `--dense-fp4` experiment selects W4A16 weights by module:
`q`, `o`, `gate`, `mlp`, `gate-mlp`, `qgo`, or `projections`.
Use `--dense-fp4-layers 8-53` (or comma-separated IDs/ranges) to restrict the
selection to layers; omitted means all 62 layers. Other dense linear weights
and the head retain FP8, and the original FTW is preserved. Q-only has passed
six small generation checks and the provisional numerical gate on one heldout
trace, but fails that gate on the calibration trace. Full projections also
fail the gate. See the performance document for the measured limits; these
options remain experimental. The `q` scope can also combine with
`--attention-fp6`: selected Q weights become FP4, gate/O stay FP6, and other
dense linears stay FP8. With a layer filter, unselected Q stays FP6. Other FP4
scopes cannot combine with `--attention-fp6`. The mixed mode's paired speed
results and failed numerical gates are recorded in the performance document;
it is not enabled by default.

The [README Muse table](README.md#muse-spark-open-816b-total--42b-active)
reports 2.164 tok/s with a 2k context and 16 FP8 + 237 NVFP4 L1 slots. For
interactive use, follow the [16k terminal recipe](docs/muse-spark-ftw.md#terminal-chat):
16 FP8 + 108 NVFP4 slots, 3.875 GiB KV, live decode/KV footer and
`--show-thinking`. Its two-turn 1.91/2.09 tok/s check uses a different workload
and is kept separate from the paired benchmark.

`ft checkpoint` already streams each completed MoE layer straight into the FTW and
releases its pages, so peak resident memory stays near one layer's banks. For a
checkpoint whose expert pool dwarfs the host -- DeepSeek-V4-Pro keeps ~765 GiB of
routed experts on a 192 GiB box -- drive that path through the guarded wrapper:

```bash
python scripts/convert_ftw_safe.py \
  --src <hf checkpoint dir> \
  --out <ftw dir>
```

It takes the same `--dtype` / `--moe-backend` / `--quant-backend` / `--shard-gib` /
`--gpu` flags as `ft checkpoint`, and adds:

- a real page release. The expert banks are *shared* anonymous mmaps (tmpfs), where
  `MADV_DONTNEED` is a documented no-op, so a plain release re-faults the pages and
  the pool grows ~13 GiB per layer until the kernel OOM killer fires. The wrapper
  punches the pages out instead.
- `FREETOKEN_SKIP_BANK_PIN=1`: conversion never feeds a GPU, so `cudaHostRegister` is
  pure overhead (and spends the pin quota WSL caps).
- `--max-rss-gib` (abort above this process's non-reclaimable RSS; default 50% of
  MemTotal) and `--min-avail-gib` (abort when machine-wide `MemAvailable` drops
  below this; default 64 GiB), so it stops with a message *before* the kernel OOM
  killer silently kills something. A periodic `rss / avail / shmem` line makes a
  flat run evidence rather than a hope.
- a post-check that the per-layer streaming path actually fired, not the
  materialize-every-layer fallback (`torch.cat`s the whole bank set -> instant OOM).

---

## 2. Serve the checkpoint

```bash
ft serve --model <ftw dir> --port 1919
```

`--model` is the only required flag; dtype, attention and MoE backends, cache
sizes and the parsers resolve from the checkpoint and the GPU. The server is
ready when the log prints `API server is ready to serve on 127.0.0.1:1919`.

### The tiered recipe (SSD -> pinned RAM -> VRAM)

When the experts do not fit in VRAM or host RAM, `--moe-strategy tiered` serves
them through a three-level hierarchy: the FTW shards on SSD (L3), a pinned host
RAM slot pool (L2) and a VRAM slot pool (L1). Decode pulls each layer's routed
experts L3 -> L2 -> L1 on demand. This is the configuration used on the
reference box:

```bash
ft serve \
  --model-path <ftw dir> --port 1919 \
  --moe-strategy tiered --dsv4-low-vram \
  --quant-backend linear.fp8_block=dsv4_fp4 \
  --expert-tier-ram-gb 120 --expert-tier-activation-gb 3 --expert-tier-margin-gb 1 \
  --expert-tier-layer-graphs on \
  --num-tokens 16384
```

Two operational notes that cost real time to rediscover:

- **`--expert-tier-ram-gb` gate.** Sizing the L2 pinned pool needs free host
  RAM, and the check reads *MemFree* (not page cache). On a box whose page
  cache is full after a big file copy the boot refuses to start with the pool
  "too small"; `sync; echo 3 > /proc/sys/vm/drop_caches` (or a reboot) clears it.
  Pass the flag explicitly — the `0` default means "automatic" and will size
  from whatever is free at that moment.
- **L2 size trades directly against decode speed.** 120 GiB is the reproducible
  default; 160 GiB measured **507 ms/token (1.97 tok/s)** against 549 ms/token
  (1.82 tok/s) at 120 GiB in an interleaved A/B on the same box, because the extra
  slots keep more of the routing long tail resident (-16.6% SSD misses, -47 ms of
  disk). 160 GiB needs the cache dropped first: this 183 GiB host reaches ~163 GiB
  RSS and leaves about 7 GiB of headroom.
- **`--dsv4-low-vram` is DSV4-Pro specific** and single-GPU only: it keeps the
  embedding/lm_head tables in pinned host RAM, keeps `wo_a` in block FP8 and
  streams layer weights in, which is what brings the model onto a 24 GiB card.

### `ft serve` options

Grouped by what you are tuning; the defaults shown are the CLI defaults.

**Model and runtime**

| Flag | Default | Meaning |
|---|---|---|
| `--model-path`, `--model` | required | Local dir, HF repo id, or an FTW dir (auto-detected). |
| `--dtype` | `auto` | Weight/activation dtype; `auto` picks FP16 for FP32/FP16 models and BF16 for BF16 ones. |
| `--tensor-parallel-size`, `--tp-size` | 1 | Tensor parallelism degree. |
| `--gpu` | GPU 0 | GPU(s) to run on, comma-separated; entry *i* is TP rank *i*. Each entry is an `nvidia-smi -L` UUID or an `nvidia-smi` index. |
| `--host` | `127.0.0.1` | Bind address. |
| `--port` | `1919` | Bind port. |
| `--max-running-requests` | `4` | Maximum number of concurrently running requests. |
| `--max-seq-len-override` | checkpoint | Maximum sequence length. |
| `--max-output-tokens` | `32768` | Default output budget for requests that omit one. |
| `--served-model-name` | `--model` basename | Model id returned by `/v1/models`. |
| `--model-source` | `huggingface` | Where to download from: `huggingface` or `modelscope`. |
| `--dummy-weight` | off | Use dummy weights (testing only). |
| `--disable-pynccl` | off | Disable PyNCCL for tensor parallelism. |

**Memory, KV cache and batching**

| Flag | Default | Meaning |
|---|---|---|
| `--memory-ratio` | `0.9` | Fraction of free VRAM the engine may use for weights + MoE cache + KV combined; the rest is runtime headroom. |
| `--num-tokens` | auto | Total KV capacity in tokens; must be a multiple of the page size (DSV4: 128). Mutually exclusive with `--num-pages`. |
| `--num-pages` | auto | KV capacity in pages instead of tokens. |
| `--page-size` | 1 | KV page size. DSV4 forces 128, the TRTLLM backend wants 16/32/64, SWA models require 1. |
| `--cache-type` | `radix` | KV strategy: `radix` (prefix reuse; SWA/GDN-aware variants are selected automatically) or `naive`. |
| `--attention-backend`, `--attn` | auto | `trtllm`/`fi`/`fa`/`triton`/`dsv4_sparse`/`dsa`. A `prefill,decode` pair is allowed. |
| `--max-prefill-length`, `--max-extend-length` | `8192` | Chunked-prefill chunk size, in tokens. |
| `--cuda-graph-max-bs`, `--graph` | auto | Maximum batch size captured as CUDA graphs; `None` auto-tunes from GPU memory. |
| `--decode-log-interval` | `40` | Print one decode scheduler status line every N decode forwards. |
| `--num-tokenizer`, `--tokenizer-count` | `0` | Tokenizer processes to launch; `0` shares the tokenizer with the detokenizer. |

**MoE strategy and expert placement**

| Flag | Default | Meaning |
|---|---|---|
| `--moe-strategy` | `auto` | How routed experts are served: `auto` / `fused` / `offload` / `cpu` / `hybrid` / `tiered`. `auto` resolves a MoE model to the offload family (`offload`, or `hybrid` when an `ft bench bw` profile recommends it); resident `fused` must be asked for explicitly. `tiered` serves an FTW checkpoint's experts through the SSD -> RAM -> VRAM hierarchy. |
| `--moe-backend` | – | Deprecated spelling of `--moe-strategy`. |
| `--quant-backend` | auto | Kernel per quantized layer type, e.g. `linear=marlin,moe=b12x` or `moe.nvfp4=triton`. |
| `--nvfp4-backend` | – | Deprecated: stands in for `--quant-backend moe.nvfp4=...`. |
| `--expert-load` | `auto` | How expert banks are read into host RAM: `auto` reads scattered experts in parallel and falls back to a serial low-memory read when free RAM cannot cover the banks plus the reader's shard buffer; `serial` / `parallel` force it. |
| `--moe-cache-size` | auto | Number of unified MoE expert slots on the GPU. |
| `--moe-cache-rate` | – | Fraction of all experts to keep in the GPU cache. |
| `--moe-cache-auto` | on by default for offload | Pick `--moe-cache-size` from free VRAM and expert size, with `--kv-reserve-tokens` as the KV floor. |
| `--kv-reserve-tokens` | `8192` | KV token floor reserved before `--moe-cache-auto` fills experts. |
| `--moe-cache-policy` | `lru` | Unified MoE cache eviction policy. |
| `--disable-moe-prefill-overlap` | overlap on | Turn off the two-buffer prefill expert-copy overlap (needs `--moe-cache-size >= 2 * num_experts`). |
| `--moe-prefill-hit-d2d` | off | During prefill, copy cache-resident experts device-side and stream only the misses over PCIe (CUDA >= 13). |

**Tiered hierarchy (`--moe-strategy tiered`)**

| Flag | Default | Meaning |
|---|---|---|
| `--expert-tier-ram-gb` | `0` = auto | Pinned host RAM (GiB) the L2 slot pool may spend. `0` sizes from free host RAM minus a safety floor, capped by the CUDA pin budget on WSL. **Pass it explicitly** to make boots reproducible. |
| `--expert-tier-margin-gb` | `1` | VRAM safety GiB kept outside the L1 expert pool. |
| `--expert-tier-activation-gb` | `1` | Per-step activation/MoE workspace GiB reserved before sizing L1. |
| `--expert-tier-policy` | `lru` | L1/L2 eviction ranking: `lru`, `lfu`, or `slru` (probation/protected: a row must be reused before it is protected, so the one-shot long tail stops displacing re-read rows). |
| `--expert-tier-read-workers` | `8` | Reader threads for the SSD -> L2 fills. |
| `--expert-tier-gds` | `auto` | GPUDirect Storage: `auto` DMAs an SSD miss straight into its VRAM slot with cuFile *once the probe passes* (needs the `nvidia_fs` module, libcufile, and a GPU<->NVMe peer path the platform allows); otherwise it keeps the SSD -> L2 -> L1 path, which is usually faster anyway. `off` never probes. See [docs/tiered-moe.md](docs/tiered-moe.md) section 4 for how to check a host. |
| `--expert-tier-heat-decay` | `0` | Halvings applied to the routing-frequency table at each request boundary. `0` keeps all-time counts (process-lifetime LFU for anchors/warming); `1` makes the previous request weigh half, and so on, so anchors follow the recent topic. |
| `--expert-tier-early-copy` | `on` | Start the L2 -> L1 copies of the L2-resident misses *before* the blocking SSD read, so PCIe and NVMe work on their own fabrics instead of serializing. `off` restores the serial order for A/B timing. |
| `--expert-tier-layer-graphs` | `on` | Capture the tiered decode as per-layer CUDA-graph subgraphs (attention + router, then expert compute), leaving the host-driven movement eager between the two replays. Applies to DSV4 low-VRAM boots. `off` runs decode fully eager for A/B timing. |
| `--dsv4-low-vram` | off | DSV4-Pro low-VRAM boot for 24 GiB-class cards: embedding/lm_head in pinned host RAM, `wo_a` kept block-FP8, weights streamed in layer by layer, tiered prefill arena allocated lazily. Single GPU rank only. |

**CPU / hybrid expert execution**

| Flag | Default | Meaning |
|---|---|---|
| `--moe-cpu-threads` | `0` = physical cores | CPU worker threads for `--moe-strategy cpu`. |
| `--moe-cpu-layers` | unset = all on GPU | With `offload`/`hybrid`: which MoE layers compute on the CPU executor instead of the GPU path — an id list (`3,7,11`), a count, a fraction, or `auto`. `auto` exists for Windows/WSL pin caps; do **not** pass it on Linux. Needs an expert format the CPU executor serves (bf16, nvfp4, mxfp4). |
| `--moe-hybrid-max-fetch` | `-1` = auto | With `hybrid`: max experts fetched over PCIe per (layer, step); the rest of that step's misses run on the CPU, overlapped. `-1` uses the benched PCIe/CPU split (needs an `ft bench bw` profile), `0` never fetches. |

**API behaviour**

| Flag | Default | Meaning |
|---|---|---|
| `--sampling-defaults` | `model` | Where unspecified sampling params come from: `model` reads the checkpoint's `generation_config.json` (recommended for reasoning models, which can loop under greedy defaults), `none` uses framework defaults. |
| `--tool-call-parser` | auto | Tool-call format for OpenAI-compatible responses; auto-inferred from the model family. |
| `--reasoning-parser` | auto | Splits chain-of-thought into `reasoning_content`; auto per family, `off` disables. |
| `--enable-cache-report` | off | Report prefix-cache hits in each response's `usage` block. |
| `--cors-origins` | dev origins | CORS allow-list for browser/webview clients; `''` disables, `'*'` allows any. |
| `--shell-mode` | off | Run the server in shell mode. |

Multimodal flags (`--text-model-only`, `--mm-disable`, `--mm-encoder-weights`,
`--image-*-tokens`, `--mm-processor-kwargs`, `--mm-embed-cache-device`,
`--allowed-media-domains`, `--allowed-local-media-path`) are experimental and
documented in [docs/cli.md](docs/cli.md#image-input) and
[docs/models.md](docs/models.md#image-input).

---

## 3. Talk to the server

### Terminal chat: `ft shell`

```bash
ft shell                                    # attach to http://127.0.0.1:1919
ft shell --server http://other-box:1919     # attach elsewhere (no GPU needed)
ft shell --model <ftw dir>               # serve + chat in one process
```

`ft shell` accepts `--server` / `--base-url` (default `$FREETOKEN_HOST`, else
`http://127.0.0.1:1919`). Passing `--model` plus any `ft serve` flag starts an
engine in the same process instead of attaching.

Muse Spark's experimental runtime has a separate
`python -m freetoken.models.muse_spark --shell` entry; it is not yet connected
to the generic API server above. See [Muse terminal chat](docs/muse-spark-ftw.md#terminal-chat)
for the 16k mixed FP4/FP6 launch command. It loads once, streams answers,
retains conversation history, and supports `/reset`, `/help` and `/exit`.
Its terminal footer shows current decode speed and KV occupancy;
`--show-thinking` also streams the model's reasoning channel.

In-session commands:

| Command | Meaning |
|---|---|
| `/help` (or `/?`) | List the commands. |
| `/think [gear\|toggle\|status]` | Switch the reasoning/thinking gear. |
| `/cache [status \| <pool> N]` | Show the pool geometry, or resize a pool live (e.g. `/cache kv 32k`; `k`/`m` suffixes are accepted). Only the pools this model actually has are offered. |
| `/reset` | Clear the conversation history. |
| `/exit` (or Ctrl-D) | Quit. |

### Raw HTTP

Either API works — point any OpenAI or Anthropic client at the base URL.

```bash
curl -s http://127.0.0.1:1919/v1/models        # what is being served

curl -s http://127.0.0.1:1919/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "model": "<model id from /v1/models>",
    "messages": [{"role": "user", "content": "What is a Mixture-of-Experts model?"}],
    "max_tokens": 128,
    "temperature": 0
  }'
```

Anthropic clients use `/v1/messages`; the Responses API uses `/v1/responses`.

### Status and agents

```bash
ft ctl stats          # throughput, latency, VRAM, pool occupancy (GET /v1/stats)
ft ctl health         # server status, model, load progress (GET /health)
ft ctl cache          # cache pool table (GET /v1/cache/status)
ft ctl generate "hi" --max-tokens 32   # raw completion smoke test (POST /generate)
ft launch claude      # write + launch a coding agent against this server
```

---

## 4. Measure efficiency

Decode throughput is the number to watch, and the server reports it itself. The
tiered coordinator closes a timing window every 40 decode tokens:

```
[tier-timing] 40 decode tokens: 553 ms/token | disk 297 ms (98.5 experts/tok;
GDS-direct 0.0/tok, 0 ms), h2d 171 ms (336.4 pairs/tok; overlapped 299 ms),
classify 23 ms (ids 4, state 19 = ...), other(id wait 61 + launch/head 2) 64 ms
| L1 hit 8.1%, L2 hit 65.0%, SSD miss 26.9%/tok (98.5 experts, 13% re-routed)
```

`1000 / ms-per-token` is the steady-state decode rate, so 553 ms/token is
**1.81 tok/s**. Before trusting a number, run the same fixed protocol every time:

1. **Boot cold and wait for the ready line.** The first decode tokens after
   prefill are still warming the L1 anchors and the heat table.
2. **Send three temperature-0 requests** so the windows are comparable:

   | # | prompt | `max_tokens` |
   |---|---|---|
   | 1 | `Reply with a single short sentence introducing yourself.` | 8 |
   | 2 | `Write a short paragraph describing the ocean at dawn.` | 80 |
   | 3 | `Explain step by step how a transformer neural network works.` | 130 |

   That is ~210 decode tokens, i.e. five full 40-token windows.
3. **Read the last few windows, not the first.** They are the steady state; the
   scheduler's own `gen throughput (token/s)` line is a session average that
   still carries the prefill, so it reads lower.

A minimal driver — save as `probe.py` and run `python3 probe.py`:

```python
import json, os, time, urllib.request

BASE = os.environ.get("FT_URL", "http://127.0.0.1:1919")
MODEL = os.environ.get("FT_MODEL", "<model id>")
REQUESTS = [("Reply with a single short sentence introducing yourself.", 8),
            ("Write a short paragraph describing the ocean at dawn.", 80),
            ("Explain step by step how a transformer neural network works.", 130)]

for prompt, max_tokens in REQUESTS:
    body = json.dumps({"model": MODEL, "max_tokens": max_tokens,
                       "temperature": 0.0,
                       "messages": [{"role": "user", "content": prompt}]}).encode()
    req = urllib.request.Request(BASE + "/v1/chat/completions", data=body,
                                 headers={"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=1800) as resp:
        usage = json.loads(resp.read())["usage"]
    print(f"{time.time() - t0:.1f}s prompt={usage['prompt_tokens']} "
          f"completion={usage['completion_tokens']}", flush=True)
```

### Extra diagnostics

The switches below print more detail. All are off by default and change nothing
when unset, so a normal run is unaffected.

| Env var | Effect |
|---|---|
| `FREETOKEN_TIER_GRAPH_TIME=1` | Adds a `[tier-graph-time]` window: the *device* time of region 1 (attention + router) and region 2 (expert compute), measured with CUDA events. Use it to tell real GPU work from host-side stalls. |
| `FREETOKEN_TIER_BLOCKING_IDS=1` | Restores the blocking pinned-id write-back, to A/B that optimisation on one tree. |
| `FREETOKEN_SKIP_FAST_INDEX_COPY=1` | Ablation: keeps all the miss bookkeeping but makes the L2 -> L1 copy free. The slots then hold stale bytes, so the *output and the routes are garbage* — it only measures what a zero-copy runtime would cost. |
| `FREETOKEN_HYBRID_FETCH=lowest_id` | Switches the hybrid fetch heuristic from recency back to lowest-id. |
| `FREETOKEN_BENCH_PROGRESS=1` | Makes `ft bench bw` print machine-readable `FTBENCH <done> <total> <label>` progress lines. |

`[tier-copy]` is always on with tiered decode and splits the copy wall into the
early and pending batches, reporting each batch's span next to the part actually
blocked on its DMA event — the span of the early batch contains the disk read,
so the two are not the same number.

---

## 5. Other commands and environment variables

```bash
ft bench bw                        # CPU-vs-PCIe bandwidth profile (once per GPU)
ft bench bw --dtype nvfp4,bf16     # only the expert formats you serve
ft ctl <health|stats|generate|cache|requests>
ft launch {claude,codex,dsh,hermes,openclaw,opencode}
ft daemon                          # persistent engine supervisor
ft --version                       # torch-free; nightly wheels carry a +g<sha>
```

`ft bench bw` writes one profile per GPU to
`~/.cache/freetoken/benchbw/<gpu-uuid>.json`, which `--moe-strategy auto` and
`--moe-hybrid-max-fetch -1` then read. `--threshold` (default `2.0`) is the
call: hybrid is recommended when CPU bandwidth beats PCIe by that factor. See
[docs/cli.md](docs/cli.md#ft-bench-bw).

For the design behind the tiered hierarchy — pool sizing, eviction, anchors,
the decode token budget and the measured ceiling on the reference box — see
[docs/tiered-moe.md](docs/tiered-moe.md).
