# Native Windows ARM64 experiment setup

## Start PA

From the repository folder, run:

```powershell
.\lumi-pa.cmd
```

The launcher detects native Windows ARM64, checks the NVIDIA driver, prepares
missing toolchain components and dependencies, and opens PA. Later launches
reuse the prepared environment. Use `.\lumi-pa.cmd --check` to check Windows and
driver compatibility without installing anything.

In PA, open **Click to load a local model** -> **Model catalog & downloads**.
Choose **Download weights**, check the destination and start the download. The
Qwen3.8 IQ3_S card includes both GGUF shards and the matching tokenizer and
configuration files. After verification, choose **Prepare FTW** and load the
converted model. Existing local checkpoints can be selected directly.

## Manual toolchain setup

These scripts keep Python, CUDA, the compiler, SDK, caches and logs under
`dist/rtx-spark`. They do not change PATH permanently, install a driver, register
Python, or require a system Visual Studio installation. Public vendor archives
are pinned and checked before extraction.

The validated Qwen3.8 profile uses a 2.25 GiB workspace reserve and byte-bounded
SLRU within the same 12 GiB total budget, with no CPU weight bank. Source decode
has a three-process median of 3.951149 tok/s; the explicitly enabled
top9/routed-and-head-A8 policy reaches 4.369137 tok/s.
See the [current measurement report](../../docs/rtx-spark-accel6.md) for exact commands,
precision checks, PA acceptance, resources, and rejected experiments.

Set `$env:MAX_JOBS = '1'` before the first lossy PA load on this machine. This
serializes native extension compilation to reduce its host-memory peak; it
does not change inference concurrency. The accepted PA run uses
2 GiB physical, 2 GiB commit and 16 GiB model-job private guards; startup
admission requires 3 GiB physical and 16 GiB commit headroom. Extra user
applications can still exhaust host headroom even when inference stays within
12 GiB.

The tested stack is CPython 3.13.11 ARM64, uv 0.13.6 ARM64, NVIDIA Torch
2.14.0+cu134, TorchVision 0.29.0+cu134, Triton Windows 3.8.0.post29, CUDA 13.4.92,
MSVC 19.44.35230 ARM64 and Windows SDK 10.0.26100.9457. TVM-FFI
0.1.13.post3 is built from source in Release with the dynamic MSVC runtime.
The local setup omits ModelScope's remote-download backend: its cryptography
dependency currently needs an additional native Rust/OpenSSL build. Local
Hugging Face checkpoints and the pinned downloads below do not use that backend.

Run from the repository root in PowerShell 7:

```powershell
.\scripts\rtx_spark\bootstrap.ps1 -SkipDependencies -PortableBuildTools
. .\scripts\rtx_spark\activate.ps1
& $env:LUMI_SPARK_PYTHON -X utf8 scripts/rtx_spark/download_torch.py
& .\dist\rtx-spark\tools\uv\uv.exe --no-config pip install --python $env:LUMI_SPARK_PYTHON .\dist\rtx-spark\tools\torch-2.14.0+cu134-cp313-cp313-win_arm64.whl
.\scripts\rtx_spark\bootstrap.ps1 -SkipPython -SkipSdk -PortableBuildTools
& $env:LUMI_SPARK_PYTHON -X utf8 setup.py build_ext --inplace
.\scripts\rtx_spark\run.ps1 scripts/rtx_spark/smoke.py
```

The separate Torch download uses eight HTTP ranges, then checks the complete
wheel against the SHA256 published by NVIDIA. It avoids the slow single-stream
download observed on the test machine. The CUDA archives use NVIDIA's
13.4.2 redistribution manifest; compiler payloads use Microsoft's Visual Studio
catalog SHA256 values, and SDK NuGet packages use the official SHA512 values.
The manifests next to this README retain those versions and hashes.

The Python ABI check uses `sysconfig.get_platform() == "win-arm64"`.
Windows can report `platform.machine() == "ARM64"` for an emulated x64 Python,
so that value alone does not qualify a native environment. Package markers cannot
express this ABI distinction; use the bootstrap's explicit ARM64 interpreter.

NVCC needs the real `VC/Auxiliary/Build` scripts as well as the ARM64 compiler.
The tiny auxiliary packages are extracted from Microsoft's signed catalog,
including the shared `vcvarsall.bat` and platform launch scripts. Only auxiliary
text files are taken from the x64-named package. Native compilation uses
`Hostarm64/arm64/cl.exe`; no dummy scripts or unsupported-compiler override is used.

For a new shell, dot-source `activate.ps1` again, or use `run.ps1` to run Python
with the local environment. `smoke.py` checks a small CUDA matrix product and
an exact Triton vector addition. It does not load a model or qualify performance,
memory capacity, or model quality. Its JSON and logs belong under `dist/rtx-spark`.

## Qwen3.8 Flash Next IQ3_S assets

```powershell
.\scripts\rtx_spark\download_weights.ps1 -Workers 32
.\scripts\rtx_spark\download_weights.ps1 -Provider modelscope -Workers 8
```

The default destination is
`$HOME/Models/Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S`. On this machine it is
`C:\Users\lzxcs\Models\Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S`; the converted FTW
directory is its sibling with the `-FTW` suffix. The repository's `models`
junction retains compatibility with older experiment commands without copying
weights. Use `-Destination` to override the download location. The download pins:

- `ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF` at
  `ed59f92082b1e93c0e96d60a8b11aab089b52f09`.
- The original `Qwen/Qwen3.8-Flash-Next` tokenizer and configuration at
  `812d96e10a0dd82b69d749e68693698cf6c36daa`.

After the download completes, convert the two source shards to FTW from the
configured repository in PowerShell:

```powershell
. .\scripts\rtx_spark\activate.ps1
$SparkModelRoot = Join-Path $HOME 'Models'
$SparkGguf = Join-Path $SparkModelRoot 'Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S'
$SparkFtw = Join-Path $SparkModelRoot 'Qwen3.8-Flash-Next-GSQ-RCO-IQ3_S-FTW'
& $env:LUMI_SPARK_PYTHON -m freetoken.checkpoint.qwen38_gguf `
  --src $SparkGguf --out $SparkFtw --tokenizer-path $SparkGguf
```

Select the complete `$SparkFtw` folder in PA after conversion succeeds. The
converter keeps the original source files and verifies the converted payloads.
Use the same paths in both commands if you override the download destination.

The optional ModelScope transport uses the same publisher and repository at
`6ac9406afe74db316b11a3865a3382c7bedbcf34`. Before any weight transfer it checks
the mirror's sizes and SHA256 values against the original pinned Hugging Face
values. It resumes the same range files, sends no credentials, and still requires
the original full-file SHA256 before publication. This path was faster on the
test machine after Hugging Face CDN transfers slowed down. Tokenizer and source
configuration remain the pinned Hugging Face assets above.

The two model shards total 83,617,662,656 bytes. The optional BF16 vision
projector adds 907,543,008 bytes. Tokenizer, configuration, source README and
tensor allocation metadata are also retained. Model LFS sizes and SHA256 values
are checked against the pinned API metadata, and each assembled file receives
a complete SHA256 check before publication. Small Git blobs are checked against
their Git blob IDs when supplied by the API.

Rerunning resumes completed and partially received ranges. Each response must
match its requested `Content-Range`. Workers stream to disk; a partial-range
continuation uses a 256 KiB copy buffer. HTTP 429/503 or a transfer timeout lower
subsequent concurrency to eight. A range below 64 KiB/s for 30 seconds is retried
from its retained bytes; each attempt has a ten-minute limit and twelve attempts
are allowed. Progress includes received partial bytes every fifteen seconds.
Full-file assembly and hashing use bounded buffers.
Native ARM64 hashing uses the same streaming SHA256 helper as FTW conversion,
backed by Windows CNG. Digest and copy semantics are checked against hashlib;
expected checkpoint hashes are unchanged. Each complete shard is published
independently, so model preparation can start before the optional projector.
`download-receipt.json` records verified files; only `status: verified` means all
required assets completed. A partial download is not a usable checkpoint.

The source files are never removed. After full hash verification, temporary
range files belonging to that download are removed. Assembly temporarily needs
another copy of the checkpoint on disk. The README's main-model command remains
responsible for FTW preparation and the experiment's 12 GiB resource contract;
none of these setup scripts loads weights into an inference cache.

## Optional Triton binary cache view

`prepare_triton_cache.py` uses only the standard library. It inventories an
existing CUDA AST cache and can copy it into an explicitly named new directory,
leaving the original cache unchanged. It preserves cubin, metadata, source and
launcher files with SHA256 checks, rewrites group paths, and omits the generated
TTIR, TTGIR, LLVM IR and PTX stages. Invalid paths, incomplete groups, non-AST
groups and existing output directories are rejected.

```powershell
python scripts/rtx_spark/prepare_triton_cache.py --cache-root dist/rtx-spark/triton-cache --destination dist/rtx-spark/cache/NEW-VIEW --output dist/rtx-spark/NEW-VIEW-inventory.json --build --receipt dist/rtx-spark/NEW-VIEW-manifest.json
```

The view is opt-in: after activation, explicitly set `TRITON_CACHE_DIR` to the
new view and `TRITON_STORE_BINARY_ONLY=1` before starting a fresh worker. The
activation defaults are unchanged. Disk byte savings do not establish live
working-set savings; qualify the actual workload and preserve its resource
guards. IR inspection/debug features need a full cache.

## Native wheel

Build after conversion and formal measurements finish:

```powershell
. .\scripts\rtx_spark\activate.ps1
$env:MAX_JOBS = '1'
& $env:LUMI_SPARK_PYTHON -X utf8 setup.py bdist_wheel --dist-dir dist/rtx-spark/wheels-final
```

This writes a separate wheel without replacing the source tree's loaded `.pyd`
files. The CPython 3.13 output must have a `cp313-cp313-win_arm64` tag; its native
extensions must have PE machine `0xAA64`. The final package should include the
current checksum, GGUF source, UMA runtime and kernel source files. Model assets
and experiment logs stay outside the wheel.

## Optional Triton binary cache view

Triton 3.8 loads every stage listed in a cached kernel group into its Python
assembly dictionary. `TRITON_STORE_BINARY_ONLY=1` limits future stored stages;
it does not remove IR entries from existing groups. The measured R2 PA uses a
separate verified view, with identical cubin/metadata/source bytes and rewritten
group paths. The original cache is retained for inspection.

To construct a new view, stop model/kernel compilation first and choose new
output paths:

```powershell
& $env:LUMI_SPARK_PYTHON scripts/rtx_spark/prepare_triton_cache.py `
  --cache-root dist/rtx-spark/triton-cache `
  --destination dist/rtx-spark/cache/triton-uma-binary-rebuilt `
  --output dist/rtx-spark/triton-cache-rebuilt-inventory.json `
  --build --receipt dist/rtx-spark/triton-cache-rebuilt-receipt.json
```

The tool rejects existing destinations, missing files, escaped paths, mismatched
hash directories and unsupported non-AST groups. It verifies copied payloads,
preserves auxiliary launcher binaries and never deletes or edits the source
cache. It imports no Torch or Triton. This local compiled-code cache is separate
from model weights and does not create a CPU weight bank.

For the existing qualified cache on this machine, set these after activation:

```powershell
$env:TRITON_CACHE_DIR = (Resolve-Path dist/rtx-spark/cache/triton-uma-binary-diagnostic).Path
$env:TRITON_STORE_BINARY_ONLY = '1'
```

The activation script's ordinary cache remains the control. The binary view's
disk savings are not a measurement of live RSS savings. The actual PA memory
qualification and background-application conditions are recorded in
`docs/rtx-spark-experiments.md` in the full LUMI checkout. This snapshot includes the [decode measurements and validation limits](../../docs/rtx-spark-accel6.md#completed-validation-and-limits).
