# OpenESPA

Windows 和 Linux 安装包见 [0.4.10-r2 Release](https://github.com/DAGroup-PKU/ESPA/releases/tag/0.4.10-r2)。Apple 芯片 Mac 可直接下载下方含 LUMI 引擎的 DMG。

| 平台 | 安装与启动 |
| --- | --- |
| Windows x64 | 双击 `OpenESPA-0.4.10-r2-windows-x64.exe`，安装结束时勾选 **Open ESPA**。以后从开始菜单打开。 |
| RTX Spark · Windows ARM64 | 下载[独立包](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/LUMI-0.4.10-r2-rtx-spark-windows-arm64.tar.gz)，完整解压，在 OpenESPA 文件夹内双击 `espa.cmd`。首次启动会安装依赖并打开网页。 |
| Linux x86-64 | 在下载目录运行 `bash OpenESPA-0.4.10-r2-linux-x64.run`。以后运行同一条命令。 |
| macOS Apple Silicon | [下载完整 DMG](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-0.4.10.3/OpenESPA-preview-0.4.10.3-macos-arm64-offline.dmg)，适用于 macOS 26.2 或更高版本。核对文件后打开镜像，双击 `启动 ESPA.command`。 |

Windows 和 Linux 版本适用 NVIDIA SM120 GPU 和支持 CUDA 13 的驱动。首次启动会下载并校验与编译版引擎匹配的依赖。工作台打开后，在对话框的模型菜单中选择本机权重。引擎、工具和聊天都从 ESPA 启动。

## 从源码启动

轻量检出需要 Python 3.12+。私有仓库成员可通过 GitHub CLI 执行 `gh auth login` 授权运行时下载。Windows 运行 `.\espa.cmd`，Linux 和 macOS 运行 `./espa`。启动器从清单指定的 Release 安装引擎。需要完整离线包时，使用 [0.4.10](https://github.com/DAGroup-PKU/ESPA/releases/tag/0.4.10) 的 Windows 或 Linux 发行文件。

## Mac 首次启动

**推荐使用[完整 DMG](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-0.4.10.3/OpenESPA-preview-0.4.10.3-macos-arm64-offline.dmg)。** 镜像内含 ESPA、Python 运行环境和已编译的 LUMI。私有仓库需要在浏览器里登录有读取权限的账号才能下载。取得完整镜像后，安装不需要 GitHub CLI 或再次下载引擎。

把 DMG 和 [SHA256SUMS](https://github.com/DAGroup-PKU/ESPA/releases/download/macos-0.4.10.3/SHA256SUMS) 保存到同一目录，在该目录运行以下命令。核对结果为 `OK` 后，打开镜像，双击 `启动 ESPA.command`。

```bash
shasum -a 256 -c SHA256SUMS
```

此版 DMG 的 SHA-256 为 `73030421f57f12f0a15929081d0ff951ca86f2200e4757d0bdd1ac97a87a559a`。安装器会校验内置归档、组件清单和引擎文件。校验失败时请停止安装，重新获取对应版本。

**在线安装**可用[精简版 DMG](https://github.com/DAGroup-PKU/ESPA/releases/download/preview-0.4.10.3/OpenESPA-preview-0.4.10.3-macos-arm64.dmg)，首次启动时会自动下载引擎。通过源码目录的 `./espa` 启动时，`launch.py` 调用 [Mac 安装接口](engines/mac/mac_runtime.py)，按[发行清单](engine/manifest.json) 下载客户端和引擎。

`preview-` 版本使用本地签名，未经 Apple 公证。请仅在未安装过 ESPA 的测试机使用，并确认有权写入 `/Applications`。安装会为当前用户配置模型管理器和 ESPA 两项登录服务。邮件凭据功能不可用。请核对来源及发行方提供的 SHA-256，再按 [Apple 官方说明](https://support.apple.com/zh-cn/102445) 处理打开提示。若系统报告文件损坏、恶意软件或管理员禁止运行，请停止。在线安装从 `DAGroup-PKU/ESPA` 同一版本的 GitHub Release 下载附件。私有仓库需要访问权限，请先通过 `gh auth login` 登录有权限的账号。

启动器校验 SHA-256、应用签名和引擎文件清单，再由安装器部署本地服务，打开 `/Applications/ESPA.app`。在应用中选择已有的本地模型。安装包不含模型权重。以后可直接打开 ESPA，或再次运行 `./espa` 复核引擎文件。若有文件损坏，启动器会优先使用校验通过的本地缓存修复。

已有精简版 DMG 和独立引擎包时，把同一版本的这两个原始文件放在一个目录，运行 `ESPA_MAC_ASSET_DIR="/绝对路径/到/安装包目录" ./espa`。离线文件同样需要通过清单校验。
