# OpenESPA

从 [0.4.10-r2 Release](https://github.com/DAGroup-PKU/ESPA/releases/tag/0.4.10-r2) 下载对应平台的一个文件。

| 平台 | 安装与启动 |
| --- | --- |
| Windows x64 | 双击 `OpenESPA-0.4.10-r2-windows-x64.exe`，安装结束时勾选 **Open ESPA**。以后从开始菜单打开。 |
| RTX Spark · Windows ARM64 | 下载[独立包](https://github.com/DAGroup-PKU/ESPA/releases/download/0.4.10-r2/LUMI-0.4.10-r2-rtx-spark-windows-arm64.tar.gz)，完整解压，在 OpenESPA 文件夹内双击 `espa.cmd`。首次启动会安装依赖并打开网页。 |
| Linux x86-64 | 在下载目录运行 `bash OpenESPA-0.4.10-r2-linux-x64.run`。以后运行同一条命令。 |
| macOS Apple Silicon | 解压候选包，双击 `安装 ESPA.command`。此版本待真机验证。 |

Windows 和 Linux 版本适用 NVIDIA SM120 GPU 和支持 CUDA 13 的驱动。首次启动会下载并校验与编译版引擎匹配的依赖。工作台打开后，在对话框的模型菜单中选择本机权重。引擎、工具和聊天都从 ESPA 启动。

## 从源码启动

轻量检出需要 Python 3.12+。私有仓库成员可通过 GitHub CLI 执行 `gh auth login` 授权运行时下载。Windows 运行 `.\espa.cmd`，Linux 运行 `./espa`。启动器从同一 Release 安装引擎。需要完整离线包时，使用 [0.4.10](https://github.com/DAGroup-PKU/ESPA/releases/tag/0.4.10) 的 Windows 或 Linux 发行文件。
