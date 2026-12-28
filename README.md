<p align="center">
  <img src="assets/espa-lumi.png" alt="ESPA × LUMI — Edge Safe Personal Assistant · Local Ultra-Large Model Inference — DAGroup, Peking University" width="560">
</p>

<p align="center">
  <a href="https://dagroup-pku.github.io/ESPAxLUMI.github.io/"><img src="assets/readme-nav/project-page.svg" width="124" height="40" alt="Project Page"></a> &nbsp;
  <a href="https://github.com/DAGroup-PKU/ESPA"><img src="assets/readme-nav/github.svg" width="116" height="40" alt="GitHub"></a> &nbsp;
  <a href="https://arxiv.org/abs/2612.29160"><img src="assets/readme-nav/arxiv.svg" width="100" height="40" alt="arXiv:2612.29160"></a> &nbsp;
  <a href="https://huggingface.co/collections/DAGroup-PKU/espa"><img src="assets/readme-nav/hugging-face.svg" width="154" height="40" alt="Hugging Face"></a> &nbsp;
  <a href="#downloads"><img src="assets/readme-nav/download.svg" width="138" height="40" alt="Download ESPA"></a>
</p>

<p align="center">
  <a href="https://github.com/DAGroup-PKU/ESPA/blob/installer-stats/downloads.json"><img src="https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fraw.githubusercontent.com%2FDAGroup-PKU%2FESPA%2Finstaller-stats%2Fdownloads.json&amp;query=%24.total&amp;label=GitHub%20installer%20downloads&amp;labelColor=28364A&amp;color=167C80&amp;style=for-the-badge&amp;cacheSeconds=3600" alt="GitHub installer downloads" height="28"></a>
</p>

# ESPA

## 🔥 News

**[ESPA for Mac 2.3.1 (Build 35)](https://github.com/DAGroup-PKU/ESPA/releases/tag/macos-2.3.1-35)** lets you check for signed accelerator updates and install [Qwen3.8 Flash-Next Q2 1.1.1](https://github.com/DAGroup-PKU/ESPA/releases/tag/lumi-github-qwen38-gsqrco-macos-1.1.1) from GitHub or Hugging Face. It keeps the LUMI Core 1.1.0 included in Build 34. [Download ESPA](#downloads).

The [ESPAxLUMI technical report](https://arxiv.org/abs/2612.29160) and [project page](https://dagroup-pku.github.io/ESPAxLUMI.github.io/) have been released.

<a id="downloads"></a>

## Download ESPA

Choose one mirror per file. The DMG and App ZIP both contain **ESPA.app**. On Mac, download either one.

| Platform | Build | GitHub | Hugging Face |
| --- | --- | --- | --- |
| **macOS 26.2+ · Apple silicon** | 2.3.1 · 35 | [DMG · 251 MB](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-2.3.1-35/ESPA-2.3.1-35-macOS-arm64.dmg) | [DMG · 251 MB](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/ESPA-2.3.1-35-macOS-arm64.dmg) |
| **macOS 26.2+ · Apple silicon** | 2.3.1 · 35 | [App ZIP · 233 MB](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-2.3.1-35/ESPA-2.3.1-35-macOS-arm64.zip) | [App ZIP · 233 MB](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/ESPA-2.3.1-35-macOS-arm64.zip) |
| **Windows · x64** | 0.4.10-r2 | [EXE · 168 MB](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/OpenESPA-0.4.10-r2-windows-x64.exe) | [EXE · 168 MB](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/OpenESPA-0.4.10-r2-windows-x64.exe) |
| **Linux · x86-64** | 0.4.10-r2 | [RUN · 583 MB](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/OpenESPA-0.4.10-r2-linux-x64.run) | [RUN · 583 MB](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/OpenESPA-0.4.10-r2-linux-x64.run) |
| **RTX Spark · Windows 11 ARM64** | 0.4.10-r2 | [TAR.GZ · 70 MB](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/LUMI-0.4.10-r2-rtx-spark-windows-arm64.tar.gz) | [TAR.GZ · 70 MB](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/LUMI-0.4.10-r2-rtx-spark-windows-arm64.tar.gz) |

[Hugging Face installer checksums](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/SHA256SUMS) · [Mac checksums including the source ZIP](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-2.3.1-35/SHA256SUMS) · [Mac 2.3.1 Build 34 archive](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/tree/archive/macOS/2.3.1-34) · [Mac 0.4.10.3 archive](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/tree/archive/macOS/0.4.10.3)

[Installation instructions](#quick-start) · [GitHub download history](#installer-downloads)

## 📢 Overview

ESPA (Edge-Safe Personal Assistant) helps you draft emails, schedule meetings, and send WeChat messages while keeping sensitive details on your device. It’s powered by LUMI (Local Ultra-Large Model Inference), which streams model weights from SSD so a laptop can run models as large as the 1.6T DeepSeek V4 Pro.

<a id="community"></a>

## 💬 Community

Join the ESPA community on WeChat to ask questions, share your setup, and discuss local inference. Scan the QR code in WeChat **before December 25, 2026**. If the invitation has expired, [request a new code in GitHub Issues](https://github.com/DAGroup-PKU/ESPA/issues/new).

<p align="center">
  <a href="assets/espa-wechat.png"><img src="assets/espa-wechat.png" alt="WeChat invitation QR code for the ESPA community group" width="240"></a>
</p>

<a id="demo-video"></a>

## 🎬 Demo

Click the preview to watch the 80-second demo. [More use cases on the project page](https://dagroup-pku.github.io/ESPAxLUMI.github.io/#demos)

<p align="center">
  <a href="https://dagroup-pku.github.io/ESPAxLUMI.github.io/assets/videos/espa_lumi_demo_en.mp4?v=10"><img src="assets/demo/espa_lumi_poster.jpg" alt="Watch the ESPA × LUMI demo video" width="640"></a>
</p>

<a id="quick-start"></a>

## 🚀 Quick Start

<table>
<thead>
<tr>
  <th><a href="#start-mac">Mac</a></th>
  <th><a href="#start-linux">Linux</a></th>
  <th><a href="#start-windows">Windows</a></th>
  <th><a href="#start-rtx-spark">RTX Spark</a></th>
  <th><a href="#start-iphone">iPhone</a></th>
</tr>
</thead>
<tbody>
<tr><td colspan="5">

**Windows x64 and Linux x86-64** packages target NVIDIA SM120 GPUs with a CUDA 13-compatible driver. First launch downloads the matching dependencies. When ESPA opens, choose a local model in the chat model picker.

**RTX Spark (Windows ARM64)** users can download the [standalone ESPA package](#downloads). The archive includes the workspace, launcher, and native LUMI engine.

**Already have ESPA on your iPhone?** [Import weights and start a local chat](docs/iphone-quick-start.md) · [iPhone 中文快速上手](docs/iphone-quick-start.zh-CN.md)

The [iPhone source snapshot](#start-iphone) is incomplete. For desktop installation, use the package for your platform below.

<details name="quick-start-platform" open>
<summary><strong>Mac</strong></summary>

<a id="start-mac"></a>

**ESPA for Mac 2.3.1 · Build 35** requires an Apple silicon Mac running macOS 26.2 or later.

**DMG** · [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-2.3.1-35/ESPA-2.3.1-35-macOS-arm64.dmg) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/ESPA-2.3.1-35-macOS-arm64.dmg) &nbsp; **App ZIP** · [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-2.3.1-35/ESPA-2.3.1-35-macOS-arm64.zip) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/ESPA-2.3.1-35-macOS-arm64.zip)

[SHA-256 checksums](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-2.3.1-35/SHA256SUMS) · [Same checksums on Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/ESPA-2.3.1-35-SHA256SUMS) · Mac source ZIP · [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-2.3.1-35/ESPA-2.3.1-35-Mac-source.zip) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/ESPA-2.3.1-35-Mac-source.zip)

1. Choose **either the DMG or the App ZIP**. Open the disk image or extract the ZIP, then drag **ESPA.app** into Applications. If you have an older app with the same name, keep a copy before replacing it.
2. Open **Models → Local Model Library** and match your model and weight format. Choose **安装加速包** (Install Accelerator), then select GitHub or Hugging Face. [Qwen3.8 Flash-Next Q2 1.1.1](https://github.com/DAGroup-PKU/ESPA/releases/tag/lumi-github-qwen38-gsqrco-macos-1.1.1) is also [mirrored on Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/tree/macOS/Qwen3.8-Flash-Next). The [other 13 accelerators](https://github.com/DAGroup-PKU/ESPA/releases/tag/lumi-macos-0.1.16) are unchanged.
3. Select your local weights folder and wait for verification. Select **用于聊天** (For chat). Download model weights separately. If you only use an API model, skip steps 2 and 3 and configure the service under **Models**.

**Local models.** ESPA includes LUMI Core 1.1.0. The Qwen3.8 Flash-Next Q2 expert cache can grow to 28 GiB depending on memory and context length. Use **检查加速包更新** (Check for Accelerator Updates) and choose [GitHub](https://github.com/DAGroup-PKU/ESPA/releases/tag/lumi-macos-updates-1.1.0) or [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/tree/macOS/lumi-macos-updates-1.1.0). ESPA verifies the signed catalog before offering changes. Confirm an update to install it. You can restore the previous configuration if one exists. Build 35 keeps the data location used by Builds 30–34. Keep a backup of the old app when upgrading.

**First launch.** This build uses ad hoc signing and has no Developer ID signature or Apple notarization. macOS may block the first launch. [About macOS security alerts](https://support.apple.com/en-us/102445)

To verify a download, save `SHA256SUMS` in the same folder, open Terminal there and run the command for the file you downloaded. Check that it reports `OK`.

```bash
# DMG
grep -F '  ESPA-2.3.1-35-macOS-arm64.dmg' SHA256SUMS | shasum -a 256 -c -
# App ZIP
grep -F '  ESPA-2.3.1-35-macOS-arm64.zip' SHA256SUMS | shasum -a 256 -c -
```

[Build the Mac client from source](macos/README.md) · [Model installation protocol](macos/docs/espa-lumi-contract-v1.md) · [Third-party notices](macos/apps/espa-apple/THIRD_PARTY.md)

</details>

<details name="quick-start-platform">
<summary><strong>Linux</strong></summary>

<a id="start-linux"></a>

Download the Linux x86-64 installer ([GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/OpenESPA-0.4.10-r2-linux-x64.run) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/OpenESPA-0.4.10-r2-linux-x64.run)), then run this command in your download directory. Use the same command to reopen ESPA.

```bash
bash OpenESPA-0.4.10-r2-linux-x64.run
```

</details>

<details name="quick-start-platform">
<summary><strong>Windows</strong></summary>

<a id="start-windows"></a>

Download and double-click the Windows x64 installer ([GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/OpenESPA-0.4.10-r2-windows-x64.exe) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/OpenESPA-0.4.10-r2-windows-x64.exe)). Leave **Open ESPA** selected at the end of setup. For later launches, choose **OpenESPA** from the Start menu.

</details>

<details name="quick-start-platform">
<summary><strong>RTX Spark</strong></summary>

<a id="start-rtx-spark"></a>

Download the RTX Spark package ([GitHub](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/LUMI-0.4.10-r2-rtx-spark-windows-arm64.tar.gz) · [Hugging Face](https://huggingface.co/buckets/DAGroup-PKU/ESPA-installers/resolve/LUMI-0.4.10-r2-rtx-spark-windows-arm64.tar.gz)) on a Windows 11 ARM64 system with a CUDA 13.4-compatible NVIDIA driver.

1. Extract the entire archive to a writable folder on a local drive.
2. Open the extracted **OpenESPA** folder and double-click **espa.cmd**.
3. Keep the console open. ESPA verifies the included engine, installs its dependencies, and opens the workspace in your browser.

Allow about 2.4 GiB of dependency downloads on first use. Start ESPA again with the same launcher. All workspace and engine files are in the archive. Git, a separate source checkout, and a preinstalled Python environment are unnecessary.

Use the model picker to select a local FTW checkpoint. Tested text models include Qwen3.6-35B-A3B NVFP4, Qwen3.8 Flash Next IQ3_S, and DeepSeek V4.1 Flash 1017 IQ2_XXS. Model weights are downloaded separately. The Spark engine uses a 12 GiB unified-memory budget with a 2 GiB system reserve by default.

</details>

<details name="quick-start-platform">
<summary><strong>iPhone</strong></summary>

<a id="start-iphone"></a>

**Installed iPhone app** · [English quick start](docs/iphone-quick-start.md) · [中文快速上手](docs/iphone-quick-start.zh-CN.md)

For the build 93 local interface, [download the matching GGUF](docs/iphone-quick-start.md#download) or [reuse a file](docs/iphone-quick-start.md#reuse), then [import it](docs/iphone-quick-start.md#import) and [select it in chat](docs/iphone-quick-start.md#chat).

This checkout contains [Apple client code](apps/espa-apple/client) and [iPhone model notes](apps/iphone/docs/MiniCPM-LES.md). It cannot build the iPhone app on its own. The [XcodeGen project](apps/espa-apple/client/project.yml) references four missing local packages (`LLMCore`, `LLMEngineMLX`, `LLMEngineLlama`, and `LLMEngineApple`) and a missing build script, `embed-qwen36-ftw.sh`.

</details>

</td></tr>
</tbody>
</table>

<a id="contents"></a>

## 🧭 Contents

- [News](#-news)
- [Downloads](#downloads)
- [Overview](#-overview)
- [Community](#community)
- [Demo](#-demo)
- [Quick Start](#quick-start)
- [Model and Device Support Matrix](#model-and-device-support-matrix)
- [Recommended recipe](#recommended-recipe)
- [Performance](#performance)
  - [Mac inference measurements](#mac-inference-measurements)
- [Acceleration techniques](#acceleration-techniques)
- [Weight preparation](#weight-preparation)
- [GitHub installer downloads](#installer-downloads)
- [Interfaces and documentation](#interfaces-and-documentation)
- [Operator-level generic deployment (Beta)](#operator-level-generic-deployment-beta)
- [License and attribution](#license-and-attribution)

<a id="models"></a>
<a id="platforms"></a>
<a id="lumi-optimized-model-support-matrix"></a>

<a id="model-and-device-support-matrix"></a>

## 🧩 Model and Device Support Matrix

A ✓ marks a device that can run the model locally at that precision. Devices are ordered by the number of models they support, and models by the number of devices they run on. Each model counts once per device across all precisions. Select a precision to open its weight files. An asterisk marks source weights for a locally prepared variant.

<table>
<thead>
<tr>
  <th scope="col" align="left">Model</th>
  <th scope="col" align="left">Precision</th>
  <th scope="col" align="center"><img src="assets/platform-icons/apple.svg" width="22" height="22" alt=""><br>macOS<br><sub>Apple silicon</sub></th>
  <th scope="col" align="center"><img src="assets/platform-icons/linux.svg" width="22" height="22" alt=""><br>Linux<br><sub>x86-64 · CUDA</sub></th>
  <th scope="col" align="center"><img src="assets/platform-icons/windows11.svg" width="22" height="22" alt=""><br>Windows<br><sub>x64 · CUDA</sub></th>
  <th scope="col" align="center"><img src="assets/platform-icons/iphone.svg" width="22" height="22" alt=""><br>iPhone<br><sub>iOS</sub></th>
  <th scope="col" align="center"><img src="assets/platform-icons/nvidia.svg" width="22" height="22" alt=""><br>RTX Spark<br><sub>Windows ARM64</sub></th>
</tr>
</thead>
<tbody>
<tr>
  <td rowspan="4" nowrap><a id="qwen38-flash-next-model"></a><img src="assets/model-icons/qwen.svg" width="20" height="20" alt="">&nbsp;<strong title="Qwen3.8-Flash-Next">Qwen3.8&#8209;Flash&#8209;Next</strong></td>
  <td nowrap><a href="https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/main/IQ3_S" title="GSQ-RCO IQ3_S · 3.50 bpw">3.50&nbsp;bpw</a></td>
  <td></td><td align="center">✓</td><td align="center">✓</td><td></td><td align="center">✓</td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/main/Q2_0" title="GSQ-RCO Q2_0 GGUF">Q2_0</a></td>
  <td align="center">✓</td><td></td><td></td><td align="center">✓</td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/Qwen/Qwen3.8-Flash-Next/tree/main" title="Native BF16">Official&nbsp;BF16</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/main/Q2_0" title="DownLS Q2_0 GGUF (download the source weights)">DownLS&nbsp;Q2_0</a><sup>*</sup></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td rowspan="4" nowrap><img src="assets/model-icons/qwen.svg" width="20" height="20" alt="">&nbsp;<strong title="Qwen3.6-35B-A3B">Qwen3.6&#8209;35B&#8209;A3B</strong></td>
  <td nowrap><a href="https://huggingface.co/nvidia/Qwen3.6-35B-A3B-NVFP4/tree/main" title="NVFP4">NVFP4</a></td>
  <td align="center">✓</td><td align="center">✓</td><td align="center">✓</td><td></td><td align="center">✓</td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/Qwen/Qwen3.6-35B-A3B/tree/main" title="Native BF16">Official&nbsp;BF16</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/mlx-community/Qwen3.6-35B-A3B-4bit/tree/main" title="MLX affine 4-bit">MLX&nbsp;4&#8209;bit</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/unsloth/Qwen3.6-35B-A3B-GGUF/blob/main/Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf" title="Unsloth UD-Q2_K_XL GGUF">UD&#8209;Q2_K_XL</a></td>
  <td></td><td></td><td></td><td align="center">✓</td><td></td>
</tr>
<tr>
  <td rowspan="3" nowrap><img src="assets/model-icons/deepseek.svg" width="20" height="20" alt="">&nbsp;<strong title="DeepSeek-V4.1-Flash-1017">DeepSeek&#8209;V4.1&#8209;Flash&#8209;1017</strong></td>
  <td nowrap><a href="https://huggingface.co/ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF/tree/main" title="GSQ-RCO IQ2_XXS · 2.00 bpw">2.00&nbsp;bpw</a></td>
  <td align="center">✓</td><td align="center">✓</td><td align="center">✓</td><td align="center">✓</td><td align="center">✓</td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1017/tree/main" title="Official MXFP4 experts / FP8 backbone">Official&nbsp;FP8</a></td>
  <td align="center">✓</td><td align="center">✓</td><td align="center">✓</td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/nvidia/DeepSeek-V4.1-Flash-1017-NVFP4/tree/main" title="NVFP4">NVFP4</a></td>
  <td></td><td align="center">✓</td><td align="center">✓</td><td></td><td></td>
</tr>
<tr>
  <td rowspan="2" nowrap><img src="assets/model-icons/deepseek.svg" width="20" height="20" alt="">&nbsp;<strong title="DeepSeek-V4-Flash-0731">DeepSeek&#8209;V4&#8209;Flash&#8209;0731</strong></td>
  <td nowrap><a href="https://huggingface.co/deepseek-ai/DeepSeek-V4-Flash-0731/tree/main" title="Official FP4 experts / FP8 backbone">Official&nbsp;FP4/&#8288;FP8</a></td>
  <td align="center">✓</td><td align="center">✓</td><td align="center">✓</td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/True2456/DeepSeek-V4-Flash-0731-AWQ/tree/main" title="Mixed 2/3/8-bit AWQ">AWQ&nbsp;2/&#8288;3/&#8288;8</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td rowspan="2" nowrap><img src="assets/model-icons/deepseek.svg" width="20" height="20" alt="">&nbsp;<strong title="DeepSeek-V4-Pro">DeepSeek&#8209;V4&#8209;Pro</strong></td>
  <td nowrap><a href="https://huggingface.co/deepseek-ai/DeepSeek-V4-Pro-0813/tree/main" title="Official MXFP4 experts / MXFP8 backbone">Official&nbsp;MXFP8</a></td>
  <td align="center">✓</td><td align="center">✓</td><td align="center">✓</td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/unsloth/DeepSeek-V4-Pro-0813-GGUF/tree/main/UD-Q4_K_XL" title="0813 UD-Q4_K_XL GGUF with MXFP4 routed experts">MXFP4&nbsp;GGUF</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td rowspan="3" nowrap><img src="assets/model-icons/glm.svg" width="20" height="20" alt="">&nbsp;<strong title="GLM-5.3">GLM&#8209;5.3</strong></td>
  <td nowrap><a href="https://huggingface.co/nvidia/GLM-5.3-NVFP4/tree/main" title="NVFP4">NVFP4</a></td>
  <td></td><td align="center">✓</td><td align="center">✓</td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/zai-org/GLM-5.3/tree/main" title="Native FP8 E4M3 / BF16">Official&nbsp;FP8</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/zai-org/GLM-5.3/tree/main" title="GGUF · Q2_K routed / Q8_0 dense + shared (download the source weights)">Q2_K/&#8288;Q8_0</a><sup>*</sup></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><img src="assets/model-icons/meta.svg" width="20" height="20" alt="">&nbsp;<strong title="Muse Spark Open 816B-A42B">Muse&nbsp;Spark&nbsp;Open&nbsp;816B&#8209;A42B</strong></td>
  <td nowrap><a href="https://huggingface.co/meta-models/Muse-Spark-Open-816B-A42B-NVFP4/tree/main" title="Native NVFP4 / BF16">Official&nbsp;NVFP4</a></td>
  <td align="center">✓</td><td align="center">✓</td><td align="center">✓</td><td></td><td></td>
</tr>
<tr>
  <td rowspan="3" nowrap><img src="assets/model-icons/glm.svg" width="20" height="20" alt="">&nbsp;<strong title="GLM-5.3-Flash">GLM&#8209;5.3&#8209;Flash</strong></td>
  <td nowrap><a href="https://huggingface.co/zai-org/GLM-5.3-Flash/tree/main" title="Native FP8 E4M3 / BF16">Official&nbsp;FP8</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/antirez/glm-5.3-flash-gguf/blob/main/GLM-5.3-Flash-Q2.gguf" title="GGUF · IQ2_XXS gate/up / Q2_K down">IQ2_XXS/&#8288;Q2_K</a></td>
  <td align="center">✓</td><td></td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><a href="https://huggingface.co/RedHatAI/GLM-5.3-Flash-NVFP4/tree/main" title="NVFP4">NVFP4</a></td>
  <td></td><td align="center">✓</td><td></td><td></td><td></td>
</tr>
<tr>
  <td nowrap><img src="assets/model-icons/liquid.svg" width="20" height="20" alt="">&nbsp;<strong title="LFM2.5-8B-A1B">LFM2.5&#8209;8B&#8209;A1B</strong></td>
  <td nowrap><a href="https://huggingface.co/mlx-community/LFM2.5-8B-A1B-MLX-4bit/tree/main" title="MLX affine 4-bit">MLX&nbsp;4&#8209;bit</a></td>
  <td align="center">✓</td><td></td><td></td><td align="center">✓</td><td></td>
</tr>
<tr>
  <td nowrap><img src="assets/model-icons/minicpm.svg" width="20" height="20" alt="">&nbsp;<strong title="MiniCPM-V 4.7 35B-A3B">MiniCPM&#8209;V&nbsp;4.7&nbsp;35B&#8209;A3B</strong></td>
  <td nowrap><a href="https://huggingface.co/tc-mb/MiniCPM-V-Apps-gguf/tree/main/MiniCPM-V-4.7-35B-A3B" title="GGUF / LES · Q3_K experts">Q3_K&nbsp;LES</a></td>
  <td align="center">✓</td><td></td><td></td><td align="center">✓</td><td></td>
</tr>
<tr>
  <td nowrap><img src="assets/model-icons/qwen.svg" width="20" height="20" alt="">&nbsp;<strong title="Qwen3.5-2B">Qwen3.5&#8209;2B</strong></td>
  <td nowrap><a href="https://huggingface.co/mlx-community/Qwen3.5-2B-4bit/tree/main" title="MLX affine 4-bit">MLX&nbsp;4&#8209;bit</a></td>
  <td></td><td></td><td></td><td align="center">✓</td><td></td>
</tr>
</tbody>
</table>

<sup>*</sup> The Mac benchmarks for [GLM-5.3 Q2_K/Q8_0](#mac-inference-measurements) and [Qwen3.8 DownLS](#mac-inference-measurements) used locally converted or refitted weights. The links in those two cells provide the starting checkpoint.

<a id="hardware-and-storage"></a>

<details>
<summary><strong>Hardware, storage, and checkpoint notes</strong></summary>

**Hardware.** The Linux and Windows columns cover GeForce RTX 30, 40, and 50 series GPUs on x86-64 Linux or x64 Windows 10 22H2 / 11. ESPA for Mac requires macOS 26.2+ on Apple silicon. iPhones require iOS 17+. RTX Spark N1X uses native Windows 11 ARM64 and 32 GiB unified memory. The [Windows guide](docs/windows.md), [Mac runner matrix](engines/mac/README.md#mac-model-support-matrix), and [iPhone compatibility guide](apps/iphone/docs/Compatibility.md) describe the tested configurations.

**Storage.** For NVIDIA checkpoints, these estimates include both the download and FTW conversion on the same disk. An existing FTW checkpoint loads directly.

| Checkpoint | GPU or unified memory | Free disk |
| --- | --- | --- |
| DeepSeek V4.1 Flash-1017, 2.00 bpw / NVFP4 / official FP8 | 8 / 12 / 16+ GB VRAM | 550 GiB / 900 GiB / 1.1 TiB |
| DeepSeek V4 Flash-0731, official | 8 GB VRAM | 350 GiB |
| DeepSeek V4 Pro, official | 24 GB VRAM | 1.7 TiB |
| GLM-5.3, NVFP4 | 24 GB VRAM | 950 GiB |
| Muse Spark Open, official NVFP4 | 24 GB VRAM | 1.1 TiB |
| Qwen3.8 Flash Next, 3.50 bpw | 22 GiB VRAM + 80 GiB host cache, or 12 GiB unified on RTX Spark | 200 GiB |
| MiniCPM-V 4.7 LES on iPhone | 12 GB unified | 18 GiB |

- **DeepSeek.** For Flash-1017 at 2.00 bpw, download the five IQ2_XXS shards and the shared Engram file. For V4 Pro, the links point to the 0813 release. The published LUMI performance figures use the original V4 Pro checkpoint. [Flash conversion](docs/deepseek-v41-flash.md#gsq-rco-200-bpw-gguf) · [Pro measurement setup](docs/performance-5090-laptop-pro-20261107.md)
- **Qwen3.8.** PA downloads both IQ3_S shards and the matching tokenizer and configuration. For a manual download, get the [tokenizer and configuration](https://huggingface.co/Qwen/Qwen3.8-Flash-Next/tree/main) as well. [RTX Spark setup](#start-rtx-spark)
- **MiniCPM.** Download the complete LES folder with the main GGUF, projector, expert manifest, and 40 expert shards. The iPhone app verifies and loads this package directly. [MiniCPM setup](apps/iphone/docs/MiniCPM-LES.md)
- **Runner details.** On Linux, GLM-5.3-Flash NVFP4 and Qwen3.6 NVFP4 use the beta deployment optimizer. For GLM-5.3-Flash mixed Q2 on Mac, the public download uses the same expert types as the locally quantized benchmark with different calibration. [Linux validation](docs/generic-normalization-progress.md) · [Mac GLM Flash benchmark](#mac-inference-measurements) · [LFM on iPhone](apps/iphone/docs/LargeModels.md) · [Other engine-supported models](docs/models.md)

</details>

<a id="recommended-recipe"></a>

## 🎯 Recommended recipe

<table>
<thead>
<tr><th>Platform</th><th>Recommended model</th><th>Vision mode</th></tr>
</thead>
<tbody>
<tr>
<td rowspan="2">8 GB discrete GPU</td>
<td><a href="https://huggingface.co/ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF/tree/main">DeepSeek V4.1 Flash-1017 (IQ2_XXS, 2.00 bpw)</a></td>
<td>Disabled</td>
</tr>
<tr>
<td><a href="https://huggingface.co/deepseek-ai/DeepSeek-V4-Flash-0731/tree/main">DeepSeek V4 Flash-0731 (Official FP4/FP8)</a></td>
<td>Text only</td>
</tr>
<tr>
<td rowspan="2">12 GB discrete GPU</td>
<td><a href="https://huggingface.co/ISTA-DASLab/DeepSeek-V4.1-Flash-1017-GSQ-RCO-GGUF/tree/main">DeepSeek V4.1 Flash-1017 (IQ2_XXS, 2.00 bpw)</a></td>
<td>Optional</td>
</tr>
<tr>
<td><a href="https://huggingface.co/nvidia/DeepSeek-V4.1-Flash-1017-NVFP4/tree/main">DeepSeek V4.1 Flash-1017 (NVFP4)</a></td>
<td>Text only</td>
</tr>
<tr>
<td>24 GB discrete GPU</td>
<td><a href="https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1017/tree/main">DeepSeek V4.1 Flash-1017 (Official FP8)</a></td>
<td>Enabled</td>
</tr>
<tr>
<td>RTX Spark / 32 GiB unified memory</td>
<td><a href="https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/main/IQ3_S">Qwen3.8 Flash Next (GSQ-RCO IQ3_S)</a></td>
<td>Text only</td>
</tr>
</tbody>
</table>

*These are suggested starting points. Host RAM, available VRAM, and context length also affect the usable configuration.*

<a id="performance"></a>

## 📊 Performance

Prefill and decode throughput are measured in tokens per second. Unless noted, prefill uses 8,192 fresh tokens and rates are three-run medians. Full mode uses the baseline settings. Performance mode enables approximate optimizations that can change outputs.

<a id="deepseek-v41-flash"></a>

<details open>
<summary><h3><img src="assets/model-icons/deepseek.svg" width="28" height="28" alt=""> DeepSeek-V4.1-Flash-1017</h3></summary>

**RTX 5090 Laptop · 24 GB VRAM · 160 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">NVFP4</td>
  <td>Full mode</td>
  <td>27.72</td>
  <td>9.351</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>157.18</td>
  <td>10.601</td>
</tr>
<tr>
  <td rowspan="2">Official FP8</td>
  <td>Full mode</td>
  <td>22.35 (n=1)</td>
  <td>9.871</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>326.11</td>
  <td>11.162</td>
</tr>
<tr>
  <td rowspan="2">GSQ-RCO 2.00 bpw</td>
  <td>Full mode</td>
  <td>42.21 (n=1)</td>
  <td>20.516</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>905.15 (n=1)</td>
  <td>22.591</td>
</tr>
</tbody>
</table>

> The 2.00 bpw run preloaded 146.37 GiB of experts and read Engram from SSD. [FP8 and NVFP4 setup](docs/performance-5090-laptop-20261106.md) · [2.00 bpw setup](docs/performance-5090-laptop-v4-iq2-20261106.md)

**RTX 5070 Ti Laptop · 12 GB VRAM · 40 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">NVFP4</td>
  <td>Full mode</td>
  <td>22.27</td>
  <td>4.525</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>77.28</td>
  <td>5.355</td>
</tr>
<tr>
  <td rowspan="2">GSQ-RCO 2.00 bpw</td>
  <td>Full mode</td>
  <td>31.73</td>
  <td>9.382</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>544.77</td>
  <td>10.617</td>
</tr>
</tbody>
</table>

> Decode uses 200 forward steps after a 50-token prompt. [5070 Ti measurements](docs/performance-5070ti-records-20261106.md)

</details>

<a id="deepseek-v4-flash-0731"></a>

<details>
<summary><h3><img src="assets/model-icons/deepseek.svg" width="28" height="28" alt=""> DeepSeek-V4-Flash-0731</h3></summary>

**RTX 5090 Laptop · 24 GB VRAM · 160 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">FP4 / FP8</td>
  <td>Full mode</td>
  <td>165.57</td>
  <td>13.168</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>525.28</td>
  <td>14.939</td>
</tr>
</tbody>
</table>

> The 5090 preloaded the full 137.06 GiB expert pool. [5090 setup](docs/performance-5090-laptop-v4-iq2-20261106.md)

**RTX 5070 Ti Laptop · 12 GB VRAM · 40 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">FP4 / FP8</td>
  <td>Full mode</td>
  <td>60.08</td>
  <td>5.784</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>216.10</td>
  <td>6.736</td>
</tr>
</tbody>
</table>

> Decode uses 200 forward steps after a 50-token prompt. [5070 Ti measurements](docs/performance-5070ti-records-20261106.md)

</details>

<a id="deepseek-v4-pro-16t-total--49b-active"></a>

<details>
<summary><h3><img src="assets/model-icons/deepseek.svg" width="28" height="28" alt=""> DeepSeek-V4-Pro (1.6T total / 49B active)</h3></summary>

**RTX 5090 Laptop · 24 GB VRAM · 160 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">FP4 / FP8</td>
  <td>Full mode</td>
  <td>14.55</td>
  <td>2.07</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>28.57</td>
  <td>2.406</td>
</tr>
</tbody>
</table>

> Full mode uses K6 routing and generated requests at 16K context. Performance mode uses K5 and 200 teacher-forced decode steps at 8K. [Measurement protocols](docs/performance-5090-laptop-pro-20261107.md)

</details>

<a id="glm-53-753b-total--40b-active"></a>

<details>
<summary><h3><img src="assets/model-icons/glm.svg" width="28" height="28" alt=""> GLM-5.3 (753B total / 40B active)</h3></summary>

**RTX 5090 Laptop · 24 GB VRAM · 160 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">NVFP4 / FP8</td>
  <td>Full mode</td>
  <td>62.78</td>
  <td>2.379</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>90.61</td>
  <td>2.712</td>
</tr>
</tbody>
</table>

> Both modes use FP8 dense caches and native NVFP4 experts. Performance mode routes to seven experts per token. [Benchmark protocol](docs/performance-5090-laptop-glm-20261107.md)

</details>

<a id="muse-spark-open-816b-total--42b-active"></a>

<details>
<summary><h3><img src="assets/model-icons/meta.svg" width="28" height="28" alt=""> Muse Spark Open (816B total / 42B active)</h3></summary>

**RTX 5090 Laptop · 24 GB VRAM · 160 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">NVFP4 / FP8</td>
  <td>Full mode</td>
  <td>37.94</td>
  <td>2.599</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>63.80</td>
  <td>2.593</td>
</tr>
</tbody>
</table>

> Both modes use the same mixed-precision weights. Full mode routes to eight experts per token and Performance mode to seven. [Benchmark protocol](docs/performance-5090-laptop-muse-20261107.md)

</details>

<a id="qwen38-flash-next"></a>

<details>
<summary><h3><img src="assets/model-icons/qwen.svg" width="28" height="28" alt=""> Qwen3.8-Flash-Next</h3></summary>

<a id="qwen38-flash-next-linux"></a>

**RTX 5090 Laptop (Linux) · 24 GB VRAM (22 GiB budget) · 80 GiB RAM cache budget**

<table>
<thead>
<tr><th>Precision</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td>GSQ-RCO IQ3_S, 3.50 bpw</td>
  <td><strong>3,088–3,570</strong></td>
  <td><strong>117.8–145.6</strong></td>
</tr>
</tbody>
</table>

> Performance mode used multi-token prediction (MTP). Ranges span three workloads, each generating 200 tokens after an 8K prompt. [Linux reference ranges](docs/windows-espa-validation-20261125.md)

**RTX Spark N1X (native Windows 11 ARM64) · 32 GiB unified memory · 12 GiB inference allocation**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="2">GSQ-RCO IQ3_S, mixed GGUF</td>
  <td>Full mode</td>
  <td>187.69 (n=1)</td>
  <td>3.951</td>
</tr>
<tr>
  <td>Performance mode</td>
  <td>194.11 (n=1)</td>
  <td>4.369</td>
</tr>
</tbody>
</table>

> Full mode uses ten experts per token and Performance mode uses nine. Decode uses 200 teacher-forced steps after a 50-token prompt. [Spark measurements](docs/rtx-spark-accel6.md)

</details>

<a id="minicpm-v47"></a>

<details>
<summary><h3><img src="assets/model-icons/minicpm.svg" width="28" height="28" alt=""> MiniCPM-V 4.7 (35B total / 3B active)</h3></summary>

**iPhone (Apple A20 Pro GPU) · 12 GB unified memory**

<table>
<thead>
<tr><th>Precision</th><th>Mode</th><th>Prefill (tok/s)</th><th>Decode (tok/s)</th></tr>
</thead>
<tbody>
<tr>
  <td rowspan="3">Q3_K experts / mixed GGUF</td>
  <td>Full mode (K8)</td>
  <td>189.30</td>
  <td>11.657</td>
</tr>
<tr>
  <td>Performance mode (K6)</td>
  <td>202.06</td>
  <td>14.152</td>
</tr>
<tr>
  <td>Performance mode (K4, experimental)</td>
  <td>220.83</td>
  <td>22.170</td>
</tr>
</tbody>
</table>

> K counts routed experts per token. K8 is a two-run mean. K6 and experimental K4 each had one run. [iPhone measurements](apps/iphone/docs/MiniCPM-LES.md#recorded-qualification-2026-11-14)

</details>

<a id="mac-inference-measurements"></a>

### 💻 Mac inference measurements

**Apple M5 Max · 128 GiB unified memory**

| Model (total and active parameters) | Weights | LUMI prefill (tok/s) | LUMI decode (tok/s) |
| --- | --- | ---: | ---: |
| DeepSeek-V4-Pro (1.6T, A49B) | Native MXFP4 / MXFP8 | 43.63 | 1.52 |
| DeepSeek-V4.1-Flash-1017 (552B backbone + 196B Engram, A8B prefill / A16B decode) | Native FP8 / MXFP4 | 86.57 | 8.92 |
| DeepSeek-V4.1-Flash-1017 (552B backbone + 196B Engram, A8B prefill / A16B decode) | GSQ-RCO IQ2_XXS (2.00 bpw) | 645.63 | 18.31 |
| DeepSeek-V4-Flash-0731 (284B, A13B) | Native FP4 / FP8 | 243.98 | 12.60 |
| DeepSeek-V4-Flash-0731 (284B, A13B) | Mixed 2/3/8-bit AWQ | 265.19 | 40.27 |
| GLM-5.3 (744B, A40B) | Native FP8 E4M3 / BF16 | 25.97 | 0.847 |
| GLM-5.3 (744B, A40B) | GGUF (Q2_K experts, Q8_0 dense weights) | 90.97 | 4.358 |
| GLM-5.3-Flash (320B, A18B) | Native FP8 E4M3 / BF16 | 216.47 | 5.004 |
| GLM-5.3-Flash (320B, A18B) | Mixed Q2 GGUF (IQ2_XXS gate/up, Q2_K down) | 775.46 | 36.03 |
| Qwen3.8-Flash-Next (125B, A6B) | Native BF16 | 413.57 | 12.833 |
| Qwen3.8-Flash-Next (125B, A6B) | Original Q2_0 experts / Q8_0 hyperconnections | 2,207.76 | 137.03 |
| Qwen3.8-Flash-Next (125B, A6B) | Mixed GGUF (DownLS Q2_0 experts) | 2,112.97 | 134.71 |
| Qwen3.6-35B-A3B | Native BF16 | 2,806.47 | 72.85 |
| Qwen3.6-35B-A3B | MLX affine 4-bit | 2,451.80 | 174.95 |
| Muse Spark Open (816B, A42B) | Native mixed NVFP4 / BF16 | 41.50 | 0.261 |

> All rows use 8,192 input tokens and 200 output tokens or teacher-forced steps on the same 128 GiB Apple M5 Max. DeepSeek-V4.1-Flash-1017 GSQ-RCO IQ2_XXS uses the second teacher-forced run. DeepSeek-V4-Flash-0731 AWQ, GLM-5.3 Native FP8, and the two Qwen3.8 Q2 rows run with multi-token prediction enabled (the two Qwen3.8 Q2 rows report five-prompt means). GLM-5.3-Flash Mixed Q2 and Qwen3.8-Flash-Next Native BF16 report three-run medians (MTP off). Qwen3.6-35B-A3B runs use `chunk=512` asynchronous LUMI decode. Other rows report individual runs.

<a id="acceleration-techniques"></a>

## ⚡ Acceleration techniques

- **Expert caching.** LUMI streams expert weights from SSD and keeps frequently used experts in RAM and VRAM. This lets a discrete GPU run a model larger than system RAM. RTX Spark uses a single unified-memory cache. [Cache design](docs/tiered-moe.md)
- **GPU execution.** On supported runners, LUMI overlaps reads and transfers with computation. CUDA graphs reduce launch overhead, and fused kernels work directly on packed low-bit weights.
- **Prefill modes.** Full mode reuses expert weights across prompt tokens while preserving baseline routing. Performance mode can route tokens to fewer experts for higher throughput, which can change outputs. [Measured speeds](#performance)

<a id="weight-preparation"></a>

## 📦 Weight preparation

- **Plan disk space.** For NVIDIA conversion on one disk, allow **2.1 × download size + 20 GiB**. On separate disks, reserve the download size on the source disk and **1.05 × download size + 2 GiB** on the FTW disk, plus room for the OS. [Storage by checkpoint](#hardware-and-storage)
- **Prepare NVIDIA weights once.** In PA, select **Convert to FTW** and choose an empty output directory. For an existing FTW, select **Load & use**. After verification and a successful load, you can delete the source download. Keep the complete FTW directory. [Conversion guide](apps/companion/README.md#choose-and-load-a-model)
- **Muse Spark Open.** PA prepares an extra **24.01 GiB** of FP8 expert weights by default. When loading an FTW without them, select **Use original** to keep the BF16 boundary experts. [Muse setup](apps/companion/README.md#muse-spark-open)
- **MiniCPM on iPhone.** Reserve **18 GiB** and load the LES package directly. Keep the main GGUF, projector, and expert folder together. [iPhone setup](apps/iphone/docs/MiniCPM-LES.md)

<a id="installer-downloads"></a>

## GitHub installer downloads

The badge and chart track cumulative GitHub Release downloads for current and earlier ESPA installers, including the standalone RTX Spark package. Repeat and automated downloads count. Direct Hugging Face downloads, source archives, model weights and per-model accelerators are excluded.

The chart uses Beijing time (UTC+8). Each file’s first data point includes its earlier downloads. The [workflow](https://github.com/DAGroup-PKU/ESPA/actions/workflows/installer-downloads.yml) checks for changes hourly.

[![Cumulative ESPA installer downloads on GitHub over time](https://raw.githubusercontent.com/DAGroup-PKU/ESPA/installer-stats/downloads.svg)](https://github.com/DAGroup-PKU/ESPA/blob/installer-stats/history.csv)

[Open chart](https://raw.githubusercontent.com/DAGroup-PKU/ESPA/installer-stats/downloads.svg) · [History (CSV)](https://github.com/DAGroup-PKU/ESPA/blob/installer-stats/history.csv) · [Counts by file (JSON)](https://github.com/DAGroup-PKU/ESPA/blob/installer-stats/downloads.json)

<a id="interfaces-and-documentation"></a>

## 📚 Interfaces and documentation

Use ESPA to load a local model, chat, and run assistant tasks. To connect another app to LUMI, use an OpenAI- or Anthropic-compatible client. Available endpoints depend on the model runner.

- [Install ESPA for Mac](#start-mac) or [build the Mac client](macos/README.md)
- [Use the ESPA web app on Linux or Windows](apps/espa/README.md)
- [Apple workbench and iPhone pairing (0.3.0 preview)](apps/espa-apple/README.en.md)
- [Serve a model and call the LUMI API](USAGE.md#2-serve-the-checkpoint)

The `LUMI` Python distribution provides the `lumi` and `ft` commands. It imports as `freetoken`. The engine reads settings such as `FREETOKEN_HOST` and `FREETOKEN_PIN_BUDGET_GB` directly. The assistant also has its own settings, such as `LUMI_PA_PORT`.

<a id="operator-level-generic-deployment-beta"></a>

## 🔧 Operator-level generic deployment (Beta)

LUMI builds an execution plan from trusted reference code for compatible decoder-only mixture-of-experts models. New architectures may need a frontend or plugin, and reaching a target inference speed may require model-specific tuning. [Deployment guide](docs/operator-generic-deployment.en.md)

<a id="license-and-attribution"></a>

## ⚖️ License and attribution

ESPA's own code and documentation are available under the [MIT License](LICENSE). Third-party components retain their own licenses.

See [NOTICE](NOTICE) for the license boundaries and credits, including the [Apple client and its dependencies](apps/espa-apple/THIRD_PARTY.md), [LUMI Companion for iPhone](apps/iphone/LICENSE), and [Mac engine credits](engines/mac/experiments/qwen36/NOTICE.md). Separate engine downloads and model checkpoints have their own terms.
