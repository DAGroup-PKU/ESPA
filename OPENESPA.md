# OpenESPA

ESPA 提供聊天、工具、模型选择和运行状态界面。每个平台的 LUMI 引擎在 `engine` 目录中。模型权重放在本机。

## 运行

Windows 双击 `espa.cmd`，Linux 运行 `./espa`。启动器会启动本地引擎并打开 http://127.0.0.1:8770 。首次使用轻量源码需要 Python 3.12+。启动器按 `engine/manifest.json` 下载对应平台包并核对 SHA-256。私有仓库成员可先用 GitHub CLI 执行 `gh auth login`，以便启动器读取 Release。使用完整离线包时直接运行包内启动器。

在 ESPA 对话框的模型菜单中选择、转换和加载本地模型。使用 `--port` 可指定其他工作台端口，使用 `--companion-port` 可指定包内模型服务端口。

## 分发

`SOURCE_REVISION` 记录导出版本。每个发行版的下载文件、平台范围和真机验证状态见 [Releases](https://github.com/DAGroup-PKU/ESPA/releases)。Windows 和 Linux 离线包如有多个 `.partNNN`，需按编号连接后再解压。Windows 安装程序与其同名的全部 `.bin` 文件需置于同一目录。macOS 候选包内含安装脚本。
