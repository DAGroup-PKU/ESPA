# 设备和模型适用范围

最低安装系统为 iOS 17，界面仅针对 iPhone。当前以 iPhone 15 Plus 为首要真机测试目标，不宣称覆盖所有 iPhone 的推理能力。

| 设备条件 | 当前行为 | 验证边界 |
| --- | --- | --- |
| iPhone 15 Plus | 已验证模型与实验候选分别标注 | 新 App 的结果单独记录在 Validation.md 与 LargeModels.md。 |
| 可见物理内存约 6 GB 及以上，iOS 17+ | 开放下载和加载 | 尚未逐型号测试；系统可用内存、热状态和其他 App 会影响结果。 |
| 物理内存较低（例如 4 GB 档） | 可进入界面，暂不开放这两个模型 | 没有经验证的小模型档位，不能承诺通过缩短上下文即可运行。 |
| 系统低于 iOS 17 | 不可安装 | 工程和后端的最低系统要求。 |

运行时按 `ProcessInfo.physicalMemory` 作粗筛选（当前门槛为 5,000,000,000 字节），不依赖型号名称猜测。物理内存不是可供 App 使用的内存预算；通过门槛仍可能遇到 iOS 内存压力或 jetsam。

已验证的轻量选项为固定版本的 Qwen3.5-2B MLX 4-bit 与 LFM2.5-8B-A1B MLX 4-bit。Qwen 使用驻留权重，LFM 使用 FTW 流式专家缓存；上下文均为 2048，并发为 1。catalog 另含 Qwen3.6-35B 和 Qwen3-Next-80B 实验候选，分别配置 1024 与 512 token 上限；完整模型资格测试尚待完成，不能据此声称已支持。详见 [大模型验证](LargeModels.md)。输出预算包含思考 token。2 GB 的驻留权重检查和专家缓存预算不是整个进程 RSS 上限，还需 KV、激活、运行时和界面内存。

LFM 官方将此 checkpoint 列为推理模型；当前原始模板不会按 `enable_thinking=false` 关闭思考。它在较小输出预算下可能只有思考、尚无正文。本 App 对 LFM 使用 temperature 0.2、top-k 80（[官方采样建议](https://huggingface.co/LiquidAI/LFM2.5-8B-A1B)中的两个已支持参数；未实现其 repetition penalty），提供较大预算并保留截断的思考。仍为实验性对话选项，工具调用尚未开放。Qwen 使用 temperature 0，允许调用本机工具；工具执行核心经过测试，但真机端的多轮模型调用成功率尚未做系统评估。

DeepSeek-V4.1-Flash-1017 的 GSQ-RCO IQ2_XXS（2.00 bpw）checkpoint 已在 ESPA iPhone 客户端真机通过离线推理验证（iPhone 18 Pro Max，12 GB 物理内存）：通过本机导入六个 GGUF 分片（约 249 GB）使用，不在 catalog 下载列表中；上下文上限 2048，可切换 2、4 或 6 个专家，实测解码约 1.5 tok/s、首 token 约 10–13 秒、峰值内存约 1.2 GB。仅支持文本推理。

笔记本端 catalog 中的 DeepSeek-V4.1-Flash 其他精度（官方 FP8、NVFP4）、DeepSeek-V4-Flash、DeepSeek-V4-Pro、GLM、Muse、Qwen3.8 和 Qwen3.6 NVFP4，不能直接作为此 iPhone App 的可下载选项。Apple 后端的架构、量化格式、tensor 布局和内存路径需要逐模型接入与验证；把名字加到下拉框不等于能运行。现阶段不提供任意远程推理端点作为替代。

扩展新模型时至少验证：固定来源和许可证、config/architecture、FTW 字节校验、与源模型的输出/数值对照、真机峰值内存、连续对话、停止后重用、后台返回、工具调用及下载恢复。低内存设备需要独立的小模型配方和真机结果。
