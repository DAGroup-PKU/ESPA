# LUMI for macOS 0.1.16 Preview

Choose a model and its exact weight format in ESPA’s local model library. The app downloads **one complete accelerator per variant** and verifies it against its signed catalog. LUMI Core 0.1.16 ships inside ESPA for Mac 2.3.0 Preview, Build 30. Obtain model weights separately.

[Browse all eight model folders on Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/tree/macOS). Different weight formats for the same model share a folder. Each archive stands on its own, so installing multiple variants can download some dependencies more than once.

## Compatibility

Use Apple silicon, macOS 26.2 or later and catalog revision 20. The RAM column gives the catalog minimum. Available memory and free storage also affect loading. The GLM GGUF variants require exactly matching weights. Muse Spark is experimental and may produce no output.

Build 29 used shared downloads that have been retired. New accelerator installations require Build 30. Its separate preview profile requires you to select your local weights again. The app and components have ad hoc signatures and are neither Developer ID signed nor notarized.

## Downloads

| Model and variant | Minimum RAM | Download | Archive |
|---|---:|---:|---|
| DeepSeek V4 Flash 0731 · MXFP4 | 128 GiB | 196.68 MB | [`lumi-deepseek-v4-flash-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4-Flash-0731/lumi-deepseek-v4-flash-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4 Flash 0731 · AWQ 2/3/8-bit | 128 GiB | 200.68 MB | [`lumi-deepseek-v4-flash-awq-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4-Flash-0731/lumi-deepseek-v4-flash-awq-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4 Pro · MXFP4 | 128 GiB | 196.69 MB | [`lumi-deepseek-v4-pro-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4-Pro/lumi-deepseek-v4-pro-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4.1 Flash 1017 · MXFP4 | 192 GiB | 196.40 MB | [`lumi-deepseek-v41-flash-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4.1-Flash-1017/lumi-deepseek-v41-flash-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4.1 Flash 1017 · GSQ-RCO IQ2_XXS | 128 GiB | 36.11 MB | [`lumi-deepseek-v41-flash-iq2-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4.1-Flash-1017/lumi-deepseek-v41-flash-iq2-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 · FP8 | 128 GiB | 194.16 MB | [`lumi-glm53-fp8-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3/lumi-glm53-fp8-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 · Routed Q2_K GGUF | 128 GiB | 197.53 MB | [`lumi-glm53-gguf-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3/lumi-glm53-gguf-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 Flash · FP8 | 128 GiB | 193.77 MB | [`lumi-glm53-flash-fp8-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3-Flash/lumi-glm53-flash-fp8-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 Flash · Mixed Q2 GGUF | 192 GiB | 197.71 MB | [`lumi-glm53-flash-gguf-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3-Flash/lumi-glm53-flash-gguf-0.1.16-macos-arm64.tar.gz) |
| Muse Spark Open 816B-A42B · NVFP4 | 128 GiB | 193.34 MB | [`lumi-muse-spark-nvfp4-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Muse-Spark-Open-816B-A42B/lumi-muse-spark-nvfp4-0.1.16-macos-arm64.tar.gz) |
| Qwen3.6 · 35B-A3B · 4-bit | 48 GiB | 193.36 MB | [`lumi-qwen36-affine-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.6-35B-A3B/lumi-qwen36-affine-0.1.16-macos-arm64.tar.gz) |
| Qwen3.6 35B-A3B · BF16 | 128 GiB | 193.31 MB | [`lumi-qwen36-bf16-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.6-35B-A3B/lumi-qwen36-bf16-0.1.16-macos-arm64.tar.gz) |
| Qwen3.8 Flash-Next · BF16 | 128 GiB | 194.07 MB | [`lumi-qwen38-bf16-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.8-Flash-Next/lumi-qwen38-bf16-0.1.16-macos-arm64.tar.gz) |
| Qwen3.8 Flash-Next · GSQ-RCO Q2_0 | 128 GiB | 48.20 MB | [`lumi-qwen38-gsqrco-0.1.16-macos-arm64.tar.gz`](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.8-Flash-Next/lumi-qwen38-gsqrco-0.1.16-macos-arm64.tar.gz) |
