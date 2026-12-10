# 在 Windows 上使用 LUMI

DeepSeek-V4.1 Flash 的实机转换、112 / 140 GiB 缓存测试和前端验收见
[Windows DeepSeek-V4.1 测试报告](windows-deepseek-v41-benchmark.md)。

V4 Flash 测试后重新转换 V4.1 的最新成绩与可复现性证据见
[V4.1 重新转换复测](windows-deepseek-v41-retest.md)。

Muse Spark Open 的转换、112 / 140 GiB 原生 200 步成绩和前端 API 验收见
[Windows Muse Spark 测试报告](windows-muse-spark-benchmark.md)。

DeepSeek V4 Flash 的 40 / 140 GiB 测试及全专家驻 RAM 证据见
[Windows V4 Flash 测试报告](windows-deepseek-v4-flash-benchmark.md)。

从源码目录双击 [`lumi-windows.cmd`](../lumi-windows.cmd)，启动本地工作区。
首次启动或环境检查失败时，启动器会运行 `scripts/setup-windows.ps1`，准备
uv、Python 3.12、CUDA 13 版 PyTorch 和项目依赖。缺少 Microsoft C++ Build Tools
或 Windows SDK 时，安装脚本会下载微软安装器，验证 Microsoft Authenticode 签名后
再执行。Windows 可能弹出管理员授权（UAC）；若安装器要求重启，请重启后再次双击启动器。

服务就绪后会自动打开浏览器。使用期间保持控制台窗口打开，关闭它会结束本次启动的服务
和模型子进程。启动器默认选择空闲的本机回环端口，准确地址显示在控制台中；多个实例可以
使用不同端口。需要固定端口时，在项目目录运行：

```powershell
.\lumi-windows.cmd --port 7860
```

## 找到模型并转换

工作区会查找 `%USERPROFILE%\Documents\models`、`%USERPROFILE%\models`，以及
本地磁盘根目录下已有的 `models` 文件夹。可以在「模型」页添加其他目录，也可以通过
启动参数指定目录。包含空格的 Windows 路径也可以使用：

```powershell
.\lumi-windows.cmd --models-dir "D:\models"
```

以 [nvidia/GLM-5.3-NVFP4](https://huggingface.co/nvidia/GLM-5.3-NVFP4) 为例，
下载到 `D:\models\GLM-5.3-NVFP4` 后，在「模型」页选择「转换为 FTW」，再选择一个
空输出目录，例如 `C:\Models\GLM-5.3-NVFP4-FTW`。源文件和输出目录可以在不同磁盘；
空间检查使用输出目录所在的磁盘。转换保留源文件，取消后也会保留已经写入的部分输出。

请等待转换进程成功退出并完成完整性检查。仅看到 FTW 索引文件，还不能确认转换成功。
完成后选择 FTW 模型，查看上下文和资源预算，再点击「加载模型」。界面显示就绪需要
实际模型工作进程或后端健康检查通过；加载期间的编译、依赖或资源错误会写入任务日志。

## GLM-5.3 的初始设置

Windows 的 GLM-5.3 初始配置采用 2048 token 上下文、256 token 预填充分块，
使用 DSA attention 和 naive KV cache。「加快生成」默认开启层级 CUDA graphs，
整模型图捕获保持关闭；切换后卸载并重新加载模型即可生效。

专家 RAM 自动预算同时检查物理可用内存和 Windows commit 可用额度。
能取得 commit 数据时，GLM 按两项安全余量中较小的一项分配缓存。无法取得时
额外限制为 64 GiB。生产配置的 commit 预算会为 GPU 总显存、8 GiB 运行时 CPU 内存
以及 `max(24 GiB, 系统 RAM / 8)` 留出空间。可以改为手动预算，仍需满足物理内存
与 commit 的安全上限。

转换和运行使用 `moe.nvfp4=triton_f32`，对应 FTW 的 `nvfp4_f32` 格式；旧的其他
scale 格式 FTW 需要重新转换。当前专家执行采用 W4A16，即低位权重配合 16 位激活，
保留的源激活 scales 并不表示已实现 NVIDIA 发布路径的 W4A4 激活计算，也不能据此
宣称两者数值等价。非专家 dense 权重使用运行时 FP8 缓存，这也需要与源权重精度区分。

GLM-5.3 的原始聊天模板固定以 `<think>` 开始，不支持关闭推理；可用的
`reasoning_effort` 是 `low`、`high` 和 `max`。界面的思考展示开关只控制展示，
不改变推理策略。默认输出预算为 256 token，由思考和回答共同使用；过小的输出上限
可能在最终答案出现前截断。

## 连接本地 API

模型加载就绪后，在「设置」页的「本地 API」卡片复制连接配置和模型 ID。
OpenAI / Responses 配置使用带 `/v1` 的 base URL，Anthropic 配置使用根地址。
模型 API 使用独立的本机端口，与工作区网页端口不同；每次重新加载后，使用当前卡片
中的地址和模型 ID。卸载、断连或切换到其他模型时，卡片会清空并隐藏。

## 本次 Windows 实机记录

2026-11-01，使用 `nvidia/GLM-5.3-NVFP4` 完成了跨盘转换和完整模型加载。
本次机器与软件环境如下：

| 项目 | 留存记录 |
|---|---|
| 系统 | Windows 11 专业版，64 位，版本 10.0.26200 |
| CPU | Intel Core Ultra 9 290HX Plus，24 核 / 24 逻辑处理器 |
| 系统 RAM | 191.43 GiB，按 Windows 报告的物理内存计算 |
| GPU | NVIDIA GeForce RTX 5090 Laptop GPU，24,463 MiB 显存 |
| NVIDIA driver | 591.94 |
| Python / PyTorch | 3.12.14 / 2.11.0+cu130 |
| CUDA build | 13.0 |

转换源位于 `D:`，FTW 输出位于 `C:`；以下体积和用时是这次运行的观测，不能用于
推算其他机器的生成速度。

最终 FTW 的 shard 文件总大小为 **414.655 GiB（含对齐填充）**，共 **80 个分片**，
包括 1212 个 weight、450 个 experts_bank 和 **57,600 个 source_quant_scale** 条目。
原始转换作业记录耗时 **1714.05 秒，约 28.6 分钟**，随后追加源 scales 耗时约
**4.8 秒**。两步共同形成这里记录的最终 FTW。

SHA-256 读回证据链覆盖 **59,262 个 tensor 条目**：原转换已完整验证 1662 个
weight/bank 条目，保留该校验凭证；追加操作单独读回验证全部 57,600 个源 scales，
然后原子更新索引。它没有再次扫描全部 80 个分片。payload 的累计已验证字节数为
444,996,480,036，与包含文件对齐填充的 shard 总大小口径不同。
这些记录保存在 `ftw-summary.json`、`conversion-ui-final.json` 和
`source-scales-append.json` 中。

前期完整模型加载约 **115 秒**，为单次观测，不是多次平均值。

旧后端随后完成了三档算术请求。下表采用 API 实际报告的 token 数，而非预设的
128 / 512 / 1792 档位；三次请求的 `finish_reason` 均为 `stop`：

| 实际 prompt_tokens | API completion_tokens | 返回 content | 请求总用时 |
|---|---|---|---|
| 127 | 3 | `13` | 35.891 秒 |
| 511 | 3 | `13` | 78.859 秒 |
| 1792 | 4 | `13` | 238.203 秒 |

这些单次请求包含首次对应 shape 的 JIT 准备，仅作为输入长度与请求完成的功能检查，
不作为 TTFT、吞吐或预热后的性能对比。记录位于 `context-results.json`。

在这批检查后，通过界面卸载旧后端，工作区实际恢复为 `idle`，观察到 GPU 占用由
**22,276 MiB** 降至 **15 MiB**，本次模型持有的 GPU 资源已释放。

随后通过正式 `lumi-windows.cmd` 重新启动工作区，加载模型并完成了新 parser 的
界面验收：关闭「展示思考」时，首轮 `9 + 4` 流式输出独立的公开答案 `13`，没有混入
思考内容；保留对话历史追问「上一个答案乘 2」，第二轮流式输出 `26`。两轮均完整结束，
验证了思考展示、公开回答分离和多轮历史传递；截图记录为
`windows-ui-conversation.png`。

取消与恢复也完成了实机检查：取消生成后，后端日志在 20:52:43 记录
`Aborting request user2`，界面显示「已停止」并恢复输入。随后新建对话，询问
「中国首都是哪里，只回答城市名」，返回 `北京`，API 报告 3 个 completion token。
截图为 `windows-ui-cancel-recovery.png`，对应工作进程日志为
`serve-90482a71ba5942d2897767dbbf9c2f4f.log`。最后再次通过界面卸载，工作区恢复
`idle`，GPU 占用回到 **15 MiB**。

最终使用新版正式入口再次启动工作区，确认自动预算为 **112 GiB RAM**、
**2048 token** 上下文、**21.389648 GiB VRAM**，「加快生成」默认开启。
实际加载后 L1 为 **71** 槽、L2 为 **5652** 槽，并完成层级图捕获。
此次界面从开始加载至 `ready` 耗时 **96.297 秒**，为单次观测，状态记录为
`final-ui-ready.json`。
就绪后本地 API 卡片正常显示，两个复制按钮的真实剪贴板内容已核对：
OpenAI / Responses 包含 `/v1`，Anthropic 使用根地址，模型 ID 与本次后端一致。
截图记录为 `windows-ui-api.png` 和 `windows-ui-resources.png`。

同一真实后端还完成了三种协议的请求检查，公开回答与预期一致：

| 协议入口 | 返回公开内容 |
|---|---|
| OpenAI `/v1/chat/completions` | `13` |
| Anthropic `/v1/messages` | `北京` |
| Responses `/v1/responses` | `LUMI` |

协议响应记录位于本机 `dist/probe/windows-glm/protocol-final-results.json`。

当时的 112 GiB RAM 与层级图配置随后完成了实际 **1792 个 prompt token** 的
请求，API 报告 **4 个 completion token**，公开 `content` 为 `13`，
独立的 `reasoning_content` 字段也为 `13`，`finish_reason=stop`。
该请求耗时 **283.532 秒**，包含首次对应 shape 的 JIT 准备，仅记录长输入功能验收，
不作为预填充性能基准。记录位于本机 `dist/probe/windows-glm/context-final-results.json`。

其他模型家族共享 Windows 安装、文件读取和工作区基础，但仍需逐家族完成 Windows
实机验收。README 中现有的性能表来自 Linux。

## 固定 64 GiB 缓存的生成对比

在上述机器上，另以同一份 FTW、冻结的代码和相同预算完成了三组 eager / 层级
CUDA graphs 对比，每轮启动独立后端。两种模式均使用 64 GiB 专家 RAM、2048 token
上下文、2.5 GiB 显存余量、`memory_ratio=0.90`、256 token 预填充分块和 naive KV。
下表是两个固定 prompt 的逐词生成吞吐，单位为 token/s：

| 组次 | eager（off / 0） | 层级 graphs（on / 1） | 吞吐变化 |
|---|---:|---:|---:|
| 1 | 1.151088 | 1.207024 | +4.859% |
| 2 | 1.145008 | 1.211005 | +5.764% |
| 3 | 1.145085 | 1.196077 | +4.453% |
| 合并测量窗口 | **1.147053** | **1.204669** | **+5.023%** |

每个 prompt 请求 `max_tokens=40`，API 实际报告 39 个 completion token；吞吐按首个
至末个非空流式 delta（reasoning 或 content）的 38 个间隔计算。每轮两个 prompt，
合并结果用三轮共 228 个间隔除以累计测量窗口。TTFT 也计至首个此类 delta，
不代表最终公开答案出现的时间。平均 TTFT 从 **25.033 秒**变为 **25.217 秒**
（+0.736%），三组没有稳定的首 token 改善；平均加载用时从 **69.380 秒**变为 **73.381 秒**。
这些是本机这组输入和缓存配置的测量。

六轮实际分配均为 L1 **71** 槽、L2 **3230** 槽、KV **2048** 页。开启模式捕获了
75 个 region 1 和 78 个 region 2 层级图，关闭模式没有层级图；两者的整模型图数量
均为 0。每轮 24 步、共 144 步 trace 的对照通过，全词表 logits 最大绝对差为 0，
top-1 一致；独立审计还逐字节核对了 trace 的 metadata 和 tensor storage。
该参照是本地 eager 引擎的 teacher forcing，用于检查此处图执行与 eager 的一致性，
不构成独立模型实现或 NVIDIA W4A4 发布路径的数值验收。

作业持有进程的 private memory 合计峰值为 **93.752 GiB**，低于本次 96 GiB 上限；
物理可用内存最低 **100.036 GiB**，commit 可用额度最低 **84.519 GiB**，均高于
本次约 **23.93 GiB** 的余量下限。六轮证据和独立审计保存在本机
`dist/probe/windows-glm/serve-{eager,graphs}-0{1,2,3}` 与
`dist/probe/windows-glm/fixed64-audit.json`。上述模式可以使用下面的基准入口复现。

先通过启动器完成环境准备并卸载界面中的模型，再在项目目录的 **cmd** 窗口运行。
`FTW` 可改为本机输出目录；每次复现选择新的输出目录，按顺序完成一轮再启动下一轮：

```bat
call dist\windows-env.cmd
set "PYTHONPATH=%CD%\python"
set "PYTHONUTF8=1"
set "FTW=%USERPROFILE%\Documents\models\GLM-5.3-NVFP4-FTW"
set "BENCH=.venv\Scripts\python.exe benchmarks\bench_windows_serve.py"
set "COMMON=--model "%FTW%" --ram-gib 64 --context 2048 --margin-gib 2.5 --tokens 40 --trace-steps 8"
set "OUT=dist\probe\reproduce-fixed64"
%BENCH% %COMMON% --graphs off --output %OUT%\eager-01
%BENCH% %COMMON% --graphs on --output %OUT%\graphs-01 --teacher %OUT%\eager-01
%BENCH% %COMMON% --graphs on --output %OUT%\graphs-02 --teacher %OUT%\eager-01
%BENCH% %COMMON% --graphs off --output %OUT%\eager-02 --teacher %OUT%\eager-01
%BENCH% %COMMON% --graphs off --output %OUT%\eager-03 --teacher %OUT%\eager-01
%BENCH% %COMMON% --graphs on --output %OUT%\graphs-03 --teacher %OUT%\eager-03
```

## 112 GiB 缓存的单组探索

另以相同 FTW、代码、输入和其他参数完成了一组 112 GiB 专家 RAM 缓存对比。
计时口径与前表相同；这里只测了一组，不能作为稳定的多轮统计：

| 模式 | 生成吞吐（token/s） | 平均 TTFT | 加载用时 |
|---|---:|---:|---:|
| eager（off / 0） | 1.457234 | 22.874 秒 | 76.625 秒 |
| 层级 graphs（on / 1） | 1.596252 | 22.038 秒 | 80.531 秒 |

同为 112 GiB 时，本组开启层级图的吞吐高 **9.540%**。
112 GiB 开启模式比 64 GiB eager 的三轮合并吞吐高约 **39.16%**，
这同时改变了缓存大小和图设置，不能全部归因于层级图。

两轮实际分配均为 L1 **71** 槽、L2 **5652** 槽、KV **2048** 页；
图覆盖仍为 75 个 region 1、78 个 region 2，整模型图为 0。
每轮 24 步 trace 的 metadata 和 tensor storage 均与 64 GiB eager 参照逐字节一致。
作业 private memory 合计峰值 **141.873 GiB**，低于本次 144 GiB 上限；
物理可用内存最低 **51.388 GiB**，commit 可用额度最低 **36.060 GiB**，
均高于约 **23.929 GiB** 的余量下限。独立审计位于本机
`dist/probe/windows-glm/ram112-audit.json`。

在前述 cmd 环境中，将公共参数改为 112 GiB，并使用新的输出目录即可复现这一组：

```bat
set "COMMON=--model "%FTW%" --ram-gib 112 --context 2048 --margin-gib 2.5 --tokens 40 --trace-steps 8"
set "OUT=dist\probe\reproduce-ram112"
%BENCH% %COMMON% --graphs off --output %OUT%\eager
%BENCH% %COMMON% --graphs on --output %OUT%\graphs --teacher %OUT%\eager
```

2026-11-02 的 160 GiB L2 与高显存占用测试见
[Windows 内存与显存测试记录](windows-memory-benchmark.md)。其中包含相同最高电源模式下
的 112 GiB 对照、pinned / pageable 区别、各档显存预算、1792 token 输入检查和复现命令。

## 诊断和日志

无需加载权重即可生成环境诊断，在项目目录运行：

```powershell
$env:PYTHONPATH = "$PWD\python"
.\.venv\Scripts\python.exe -m freetoken.webshell --diagnose
```

报告列出 Python、PyTorch/CUDA build、依赖导入情况、GPU 和可用 RAM，不执行推理。
如果误装了 CPU 版 PyTorch，即使系统能识别 NVIDIA 显卡，GPU 检查也会失败；重新运行
安装脚本会使用 CUDA 13 索引修复 PyTorch 和 torchvision。缺少依赖时也可以重跑：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\setup-windows.ps1
```

安装和预检日志位于 `dist\windows-logs`；转换或加载失败时，保留完整控制台输出和
界面中显示的任务日志，附上 checkpoint ID、硬件、驱动版本和实际命令，便于复现。
若日志显示内存余量不足，先降低缓存或上下文预算，再尝试加载。

Windows CI 使用 Python 3.12 和 CPU 版 PyTorch，在包含空格的源码路径中检查主机资源、
回环 IPC、FTW 完整性和工作区行为，不编译 CUDA 扩展。真实 GPU 扩展构建、DMA、
完整 checkpoint 数值验证和性能测试仍需要本地 NVIDIA 硬件验收。

本次统一本地回归记录为 **1079 passed / 6 skipped / 2 deselected**，日志为
`core-tests-final-7.log`。另在隔离 CPU 环境通过 Webshell **109** 项回归，
Node 前端回归 **20** 项全部通过；上述整模型加载和界面对话另有实机验收记录。
