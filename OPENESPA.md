# OpenESPA

ESPA 本地工作台。浏览器界面、工具和传输监测的源码在 `apps/espa`。本地 LUMI 引擎按操作系统和架构安装在 `engine`。模型权重由用户在本机提供。

## 运行

轻量源码单独运行时需要 Python 3.12+；Windows 如果已解压独立运行时，启动器会直接使用包内 Python。Windows 使用 `.\espa.cmd`，Linux 使用 `./espa`。默认打开 http://127.0.0.1:8770。若该端口正在运行另一份 ESPA，开发预览使用 8781。启动器根据 `engine/manifest.json` 选取版本，分段下载并核对 SHA-256。下载中断后可以重新启动。引擎、Node 和附件读取依赖由平台包提供。

Windows x64 SM120 的独立运行时可解压到 `engine/windows-x64-cuda/`，使该目录直接包含 `bin/lumi-engine.exe`。双击 `espa.cmd` 即可启动网页和独立引擎。清单固定了发布版本时优先使用该版本。若没有随包引擎和固定版本，开发预览可连接已启动的本机 Companion。也可以用 `python launch.py --existing-companion` 验证界面，此模式使用随客户端安装的 Node，或本机 Node 24+。传入 `--require-bundled-engine` 可强制验证独立运行时。已有工作台占用了端口时可加 `--port 8780`。附件读取依赖见 requirements.txt。测试时可通过 LUMI_ESPA_DATA 指定独立的数据目录。

## 分发

公开源码使用独立 Git 历史。SOURCE_REVISION 标明导出版本。引擎安装内容已被 Git 忽略。发布清单随源码固定引擎摘要。Windows 完整版的分发入口为安装程序，macOS 为磁盘映像，Linux 为自解压安装包。每个平台只有在独立引擎通过本机模型验证后才应填入清单。
