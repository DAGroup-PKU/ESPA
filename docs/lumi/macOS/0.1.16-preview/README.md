# LUMI for macOS 0.1.16 Preview · 14 model accelerators

**Apple silicon · macOS 26.2+ · LUMI Core 0.1.16 · Catalog 20**

[ESPA for Mac 2.3.0 RC2](https://github.com/DAGroup-PKU/ESPA/releases/tag/macos-2.3.0-rc.2) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/tree/macOS) · [SHA256SUMS](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/SHA256SUMS)

## 中文

本次为 Qwen、GLM、DeepSeek 和 Muse 的 8 款模型提供 14 个加速包。按模型名称和权重精度选一个包即可。比如 Qwen3.8 Flash-Next 的 GSQ-RCO Q2_0 使用 `lumi-qwen38-gsqrco`，BF16 使用 `lumi-qwen38-bf16`。

1. 安装 ESPA for Mac 2.3.0 RC2（Build 31）。应用已内置 LUMI Core。
2. 在「模型中心 → 本地模型库」找到与权重匹配的版本。点击「安装加速包」，选择 GitHub 或 Hugging Face。也可以先选择本地权重，再按提示补装。
3. 两个来源提供相同的完整归档。ESPA 根据签名目录校验 SHA-256、清单、包内文件和代码签名。安装后选择本地权重文件夹，校验通过即可用于聊天。

加速包不包含模型权重。表中的内存是目录最低要求，实际加载还受可用内存、磁盘空间及权重文件影响。两款 GLM GGUF 需要精确匹配的量化文件。Muse Spark 为实验性支持，可能无回复。

Build 30 仍可从 Hugging Face 安装。Build 29 的共享文件已下线，请升级。新版不再需要下载独立的共享压缩层，不同加速包可能包含相同依赖。组件沿用 ad hoc 签名，未使用 Developer ID，未经 Apple 公证。

## English

This release provides 14 accelerators for eight Qwen, GLM, DeepSeek and Muse models. Choose one archive for your exact model and weight format. For example, Qwen3.8 Flash-Next uses `lumi-qwen38-gsqrco` for GSQ-RCO Q2_0 and `lumi-qwen38-bf16` for BF16.

1. Install ESPA for Mac 2.3.0 RC2 (Build 31). It includes LUMI Core.
2. In Model Center → Local Model Library, match the variant to your weights. Choose Install Accelerator and select GitHub or Hugging Face. You can also select your weights first and install the missing accelerator when prompted.
3. Both sources serve identical archives. ESPA checks the archive SHA-256 against the signed catalog, then verifies the manifest, files and code signatures. Select your local weights folder and wait for verification before starting a chat.

Obtain weights separately. The RAM column shows the catalog minimum. Loading also depends on available memory, free storage and the exact weight files. Both GLM GGUF variants require matching quantizations. Muse Spark is experimental and may produce no output.

Build 30 still supports Hugging Face. Upgrade from Build 29 because its shared downloads have been retired. Each archive is complete, so multiple accelerators can include duplicate dependencies. These components use ad hoc signatures and have no Developer ID signature or Apple notarization.

## 加速包下载 · Downloads

| 模型与精度 / Model and variant | 最低内存 / RAM | 包大小 / Size | 下载 / Download |
|---|---:|---:|---|
| DeepSeek V4 Flash 0731 · MXFP4 | 128 GiB | 196.68 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-deepseek-v4-flash-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4-Flash-0731/lumi-deepseek-v4-flash-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4 Flash 0731 · AWQ 2/3/8-bit | 128 GiB | 200.68 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-deepseek-v4-flash-awq-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4-Flash-0731/lumi-deepseek-v4-flash-awq-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4 Pro · MXFP4 | 128 GiB | 196.69 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-deepseek-v4-pro-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4-Pro/lumi-deepseek-v4-pro-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4.1 Flash 1017 · MXFP4 | 192 GiB | 196.40 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-deepseek-v41-flash-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4.1-Flash-1017/lumi-deepseek-v41-flash-0.1.16-macos-arm64.tar.gz) |
| DeepSeek V4.1 Flash 1017 · GSQ-RCO IQ2_XXS | 128 GiB | 36.11 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-deepseek-v41-flash-iq2-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/DeepSeek-V4.1-Flash-1017/lumi-deepseek-v41-flash-iq2-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 · FP8 | 128 GiB | 194.16 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-glm53-fp8-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3/lumi-glm53-fp8-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 · Routed Q2_K GGUF | 128 GiB | 197.53 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-glm53-gguf-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3/lumi-glm53-gguf-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 Flash · FP8 | 128 GiB | 193.77 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-glm53-flash-fp8-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3-Flash/lumi-glm53-flash-fp8-0.1.16-macos-arm64.tar.gz) |
| GLM-5.3 Flash · Mixed Q2 GGUF | 192 GiB | 197.71 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-glm53-flash-gguf-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/GLM-5.3-Flash/lumi-glm53-flash-gguf-0.1.16-macos-arm64.tar.gz) |
| Muse Spark Open 816B-A42B · NVFP4 | 128 GiB | 193.34 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-muse-spark-nvfp4-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Muse-Spark-Open-816B-A42B/lumi-muse-spark-nvfp4-0.1.16-macos-arm64.tar.gz) |
| Qwen3.6 · 35B-A3B · 4-bit | 48 GiB | 193.36 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-qwen36-affine-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.6-35B-A3B/lumi-qwen36-affine-0.1.16-macos-arm64.tar.gz) |
| Qwen3.6 35B-A3B · BF16 | 128 GiB | 193.31 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-qwen36-bf16-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.6-35B-A3B/lumi-qwen36-bf16-0.1.16-macos-arm64.tar.gz) |
| Qwen3.8 Flash-Next · BF16 | 128 GiB | 194.07 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-qwen38-bf16-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.8-Flash-Next/lumi-qwen38-bf16-0.1.16-macos-arm64.tar.gz) |
| Qwen3.8 Flash-Next · GSQ-RCO Q2_0 | 128 GiB | 48.20 MB | [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/lumi-macos-0.1.16/lumi-qwen38-gsqrco-0.1.16-macos-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/Qwen3.8-Flash-Next/lumi-qwen38-gsqrco-0.1.16-macos-arm64.tar.gz) |
