# ESPA × LUMI · Mac 分包接口 v1

**并行开发基线已定版。** 适用 Apple silicon Mac。本文规定两侧要实现的行为。新增字段、分包启动流程和探测接口尚未接入产品，兼容性发布记录须由实际产物联调产生。

## 1. 所有权与版本

ESPA 负责展示、用户确认、下载、验签、选择生效版本和回滚。LUMI 将管理服务编译进核心包，负责权重登记、组合探测和实际推理。双方只交换经过审查的协议、样例、签名清单、二进制和测试结果。ESPA 无需导入私有 Python 模块。双方不得直接写对方的数据库。

| 协商位置 | 字段 | v1 约定 |
|---|---|---|
| 签名目录 | `schemaVersion=1`、`revision` | 前者表示格式，后者为正整数内容版本。平台固定为 `macos-arm64` |
| SwiftUI → ESPA 本机宿主 | `modelPackageAPI=1` | 宿主能离线预览并安装。无 LUMI 也可声明，配对端不声明 |
| ESPA 宿主 → LUMI 管理服务 | `packageAPI=1` | 管理服务能核对组件和组合。与应用版本独立 |
| 旧管理与推理能力 | `sourceAPI=1`、`runtimeAPI=1` | 保持原格式登记及运行进度语义。运行器内部版本由 LUMI 自行管理 |

只把 JSON 数字 1 视为 v1。旧宿主不显示分包操作。缺少 `packageAPI` 的已验证旧服务保留原有能力，不向其发送新请求。未知主版本禁用相关新能力并提示升级。缺失组件、已安装但服务离线、鉴权失败分别报告。任何一种都不能自动改用云端、授权联网或启动不受信任的旧服务。

**变更规则**　00 维护唯一的 [Schema](../contracts/espa-lumi/v1/schema.json) 与样例。请求、签名目录和磁盘文件按字段白名单解析，拒绝重复键、未知字段和类型转换。响应允许新增不改变旧语义的可选字段，未知字段不能授予能力。改变必填项、枚举语义、封闭结构或执行权限要发布对应的新主版本并提供兼容用例。组件版本和目录内容更新不自动升级协议。

### 1.1 签名目录 v2 与 v1 加速包

[目录格式 v2](../contracts/espa-lumi/v2/schema.json) 仅扩展签名目录。组件清单、进程请求、响应和代际记录沿用 v1。原目录文件名和签名文件名不变，解析器先验签，再按内部 `schemaVersion` 严格分派。v1 目录仍要求原有的精确产品版本依赖。

| 字段 | 作用 |
|---|---|
| Core 和加速包各自的 `version` | 定位唯一发布产物、安装路径与回滚记录。同版本不可替换字节或授权。 |
| `packageAPI=1` | ESPA 与 LUMI 的分包管理接口。 |
| Core 的 `workerInterface.api=1` | Core 与独立运行器的启动协议。新包的 `lumi-mac/core.json` 可声明 `{"id":"lumi-core","workerAPI":1}`。 |
| `workerInterface.legacy` | 由 Core 发布方签署的旧包兼容清单。每项绑定加速包 ID、版本、原 Core 版本、归档、组件清单及两份接口文件的 SHA-256。 |
| `memory_api` | 运行器可选的动态内存能力。未声明的旧包继续使用原有预算检查。 |

v2 目录仅允许一个 Core。组合只含这个 Core 和指定运行器。旧包保留原 `requires` 和包内的版本绑定。只有完整匹配签名授权的旧包才能解析到新 Core，旧接口文件仍须与授权摘要逐一相符。新编译的包须按当前 Core 的两份接口构建。目录为每组新组合分配独立 ID，禁止覆盖旧绑定。单独更新加速包时不得改变 Core、兼容清单或权重。已迁移的运行器换成新包后，历史授权仍只匹配原有版本及摘要。

新版将 v2 快照放在 `catalogs/worker-v1/`，旧 Core 仅扫描上层的 v1 快照。回滚按原签名目录、Core 和组件恢复，不将旧签名用于新内容。旧应用不能直接消费 v2 目录，首次启用需要支持此格式的 ESPA 与 Core。

## 2. 未安装引擎时的目录

[目录样例](../contracts/espa-lumi/v1/catalog.example.json) 展示两组绑定。所有示例均为模拟数据，不能用于下载、资源估计或发布。正式客户端拒绝 `testOnly=true`。正式目录缺少文件大小、固定提交或摘要时拒绝整份更新，保留最后一次可信版本。

| 标识 | 用途 |
|---|---|
| `variantId` | 模型库展示和筛选。一个版本可以有多个经验证组合 |
| `weightsId` | 对应不可变的发布者、提交、格式、量化和文件集合。权重发生变化时分配新 ID |
| `runnerId` | 标识实际运行器。首批为 `qwen36-affine` 和 `qwen38-gsqrco` |
| `combinationId` | 唯一绑定上述三项与完整的组件版本集合。升级任一组件产生新组合 |
| `modelId` | LUMI 登记后返回的原始 `dapa/…` ID。复用已登记权重保留原 ID。只有宿主对客户端展示时加 `lumi-managed:` 前缀 |
| `generationId` | 一次本机切换的 UUID v4，描述该次生效的共享核心和所有模型绑定。回滚也生成新 ID |

### 目录、文件与归档

本机已有权重采用保留的 `repo=local/<runnerId>`，不解析为远程地址。按 ASCII 文件路径升序排列 `files`，对每项按键名升序输出紧凑 JSON 数组并计算 UTF-8 字节的 SHA-256。每项包含 `bytes`、`path`、`sha256`。取小写十六进制摘要前 40 位作为 `revision`，前 12 位加在 `<runnerId>-` 后作为 `weightsId`。签名组合还须包含 `lumi-<runnerId>`。权重在根目录，允许辅助文件保留 `inference/` 相对路径。缺文件、文件变化、散列不符都中止操作，禁止转为网络下载。

Mac 本机的 `local-catalog` 可附带 `localManifest`（本组仅限本机）与 `localWeightsOnly`（本次运行仅限本机）两个可选标志。后者也关闭旧版下载接口。受信任启动器的 `packageCatalog.localWeights` 返回受管目录中的候选名、文件数、总字节、格式、状态及匹配的 `weightsId`。文件名和大小仅用于预选。安装时仍须校验每个文件全部内容，通过登记、运行器探测和服务检查后才能启用。多份候选无法唯一选择时返回 `ambiguous_local_weights`，要求显式选择文件夹。

- 应用内置离线快照。点击检查更新才获取 `model-catalog-v1.json` 和 `model-catalog-v1.sig`。签名使用 Ed25519 对原始 UTF-8 文件字节签名，签名文件为 64 字节，验证公钥由应用预置。通过签名后再解析。新版本必须递增，同版本仅接受原摘要。保留旧绑定引用的已验签快照，回滚不降低更新检查的最高版本。
- 组件源固定为 `https://github.com/DAGroup-PKU/ESPA/releases/download/{tag}/{asset}`，权重源固定为 `https://huggingface.co/{repo}/resolve/{revision}/{path}`。重定向逐跳验证受支持的 HTTPS 分发域，不发送宿主、管理或推理令牌。只下载清单列出的文件。v1 新目录使用完整文件的 SHA-256。旧推荐条目的 Git blob 摘要需重新核对，不能当作 SHA-256 使用。
- `components` 按 `(id,version)` 唯一，版本为三段非负整数。同一对标识不可重新发布不同字节。组合精确列出全部依赖，必须有一个 `lumi-core`，同一 ID 只选一个版本。缺依赖、循环、不同版本冲突或未定义引用均拒绝。所有生效组合共享同一个核心版本。升级核心时若有旧模型缺少匹配组合，阻止切换并展示受影响模型。
- `bytes` 为下载字节，`expandedBytes` 为包内有效载荷字节之和，不含清单。预检同时计入未缓存下载、临时展开和保留旧版的空间。`minMacOS` 分段比较，`minMemoryBytes` 只作设备下限，实际预算由 LUMI 再检查。
- 每个组件是独立的 `tar.gz`，首项为 [component.json](../contracts/espa-lumi/v1/lumi-core.example.json)，其原始字节摘要对应 `manifestSha256`。清单列出除自身外的全部普通文件。仅在全新临时目录按清单解包，禁止链接、绝对路径、越界、大小写冲突、特殊文件、未列项或超量内容。逐项核对路径、大小、摘要和执行位。核对归档摘要、清单与预置信任的代码签名身份后方可执行。旧整包必须在私有构建侧重新封装。
- 权重 `files[].path` 为仓库内相对路径，下载保留层次。用户自行选择文件时只访问现有授权根目录内的同组文件，按完整摘要、格式和实际布局识别。禁止执行权重仓库中的代码。原件不移动、不删除。签名、平台或设备预检失败不会启动候选服务。

### Mac 加速包整包传输

ESPA 随应用携带 `delivery-v1.json` 和内置 LUMI Core 归档。索引中的 `catalogSha256` 绑定签名目录原始字节，`hfBucket` 固定为 `DAGroup-PKU/LUMI-engines`。`modelFolders` 把每个非核心组件 ID 映射到一个模型目录名。同一模型的不同精度放在同一目录。禁止嵌套路径、自定义 URL 以及缺少或多出的组件。归档文件名、版本、大小和 SHA-256 取自签名目录。

| 来源 | 地址格式 |
|---|---|
| Hugging Face | `https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/resolve/macOS/{modelFolder}/{asset}` |
| GitHub | `https://github.com/DAGroup-PKU/ESPA/releases/download/{tag}/{asset}` |

例如 Qwen3.8 Flash-Next 的 GSQ-RCO Q2_0 和 BF16 归档都在 [Qwen3.8-Flash-Next](https://huggingface.co/buckets/DAGroup-PKU/LUMI-engines/tree/macOS/Qwen3.8-Flash-Next) 下。选择 GSQ-RCO 时只请求 `lumi-qwen38-gsqrco-{version}-macos-arm64.tar.gz`。Core 从应用内的 `builtin/` 读取。安装前按签名目录校验整个归档、清单、各项文件及代码签名。缓存命中也需要校验。失败时保留原有生效版本。

`bundledCore=true` 表示应用已内置所需 Core。`packageBytes` 是缓存为空时的加速包下载量。确认前根据本地缓存和已安装组件重新计算。以上标志不改变设备要求、激活状态或权重授权。

### 下载源和兼容性

从 Build 35 起，`packageCheckUpdates` 接受可选字段 `mirror`，取值为 `github` 或 `huggingface`，省略时沿用 GitHub。客户端在用户选择来源后才发起检查。目录和签名必须来自同一来源的 `lumi-macos-updates-<Core 版本>/`，分别位于 GitHub Release 和 Hugging Face 的 LUMI-engines 存储桶 macOS 目录下。验签、修订号和兼容性检查通过后才采用新目录。检查失败时保留当前目录，由用户选择是否换源重试。安装仍需单独确认。

ESPA 安装预览可在 `combinationId`、`scope`、`source` 同级指定 `mirror`，只接受 `github` 或 `huggingface`。仅权重操作和未配置的组合不接受该字段。来源随预览锁定，确认时复核，变更须重新预览。重定向须通过主机白名单，失败后不自动跨站重试。`dualSource` 表示有两种来源映射，实际选项还受发布状态约束。Build 31 可在安装加速包或选择本机权重时选用 GitHub 或 Hugging Face。Build 30 仅支持 Hugging Face。两版沿用同一目录和预览数据位置。内部回环镜像另报 `offlineMirror=true`。

无索引的版本沿用原有整包路径。旧分层索引按压缩层摘要还原归档，仍须通过相同验收。新目录无需上传按摘要命名的压缩层或单独的校验文件。旧安装器无法从新目录下载压缩层。LUMI 服务 API、模型权重来源和访问权限保持不变。

## 3. 启动和切换

**只有 ESPA 能提交生效版本。** 安装包放在现有独立运行根下的 `ModelPackages/`。它与已有模型数据库分开。下表中的路径均相对该目录，路径片段来自通过白名单验证的标识。不得从下载清单读取启动命令。

| 相对位置 | 写入者和用途 |
|---|---|
| `catalogs/<sha256>.json` 和同名 `.sig` | ESPA 写入已验证的不可变目录。两侧按原始字节核对版本和摘要 |
| `components/<id>/<version>/` | ESPA 安装后只读。核心管理进程固定入口为 `bin/lumi-manager` |
| `generations/<generationId>.json` | ESPA 在探测成功后创建一次，结构见 `generation`。保存核心和全部分包模型绑定，每个 `modelId` 唯一 |
| `active.json` | ESPA 启动器独占写入，按 `active` 原子替换。字段 `current` 和 `previous` 是两次不同的生效记录 UUID，首次启用的 `previous` 为 null。只有下载缓存时仍处于未启用状态。曾启用后指针丢失须修复 |
| 登记表、服务令牌、模型权重 | 保持现有独立位置。ESPA 不读取登记库，LUMI 不改写组件或生效指针 |

**运行根和目录交接**　两侧取启动器传入的隔离 `HOME` 的父目录为运行根。ESPA 安装组件时保留对应的目录快照和签名。LUMI 按不可变的组件 ID 和版本在这些已验签快照中查找归档摘要，核对包内清单摘要、文件和运行中的核心身份。归档摘要来自签名目录，不能用解包后目录的摘要替代。出现同一 ID 和版本对应不同内容时拒绝使用。保留仍被安装记录或回滚引用的快照。

1. **预览与确认。** ESPA 依据目录和缓存计算差额。只装组件或只下权重可在校验后结束并标示缺项。新下载的原始权重在现有授权的 `home/models/` 下分版本保存，临时文件不得进入索引。旧登记和用户文件按原位置复用。
2. **等待空闲。** 允许边生成边下载。切换前宿主串行化安装，暂停新的本机推理准入，等全部使用者和登记作业结束。繁忙时可取消等待。只停止本次启动且身份匹配的进程，不抢占端口。
3. **准备。** ESPA 分配 UUID，用核验过的核心入口启动 `--mode prepare --generation <uuid>`。管理器从原有隔离 HOME 的父目录定位 `ModelPackages` 与管理令牌，继承原有回环配置。准备模式仅支持目录、登记、作业查询和只读探测，禁止生成，不读取尚未创建的生成记录。旧版模型登记保留，新增登记在切换前不向聊天暴露。必要时先登记取得实际 `modelId`。
4. **探测。** 宿主对候选中的每个分包绑定调用 `packages/probe`，包括需要保留的历史组合。服务按请求摘要定位快照，检查文件、组件、内存和适配器。失败后停止准备进程并恢复原服务。探测不能更改绑定、加载模型做推理或发起网络请求。
5. **试启动并提交。** 全部通过后，ESPA 将所有绑定写入同一份不可变生成记录，停止准备进程，用同一 UUID 启动 `--mode serve --generation <uuid>`。核对管理目录、推理目录、原登记可用性与每个新绑定。全部通过后再原子替换 `active.json` 并恢复准入。LUMI 只按指定生成记录运行，未绑定的新分包登记不能自行获得聊天资格。已验证的旧模型路径保留原准入规则。
6. **失败与回退。** 提交前崩溃按旧指针恢复。提交后按已提交记录重验，损坏时拒绝使用并提供恢复入口。首次加载失败时保留原选择和上一版本，用户确认后以旧组合重新执行探测和切换。不得自动重放消息。清理前检查当前、上一版本、作业及进程引用。卸载组件不得删除权重、历史会话或登记表。

## 4. ESPA 与 LUMI 的本机 HTTP 协议

沿用工作区现有回环地址和 Bearer 认证机制，禁止重定向。00 的本机管理器为 `127.0.0.1:39767`，宿主为 `127.0.0.1:39771`，测试使用工作区隔离配置。SwiftUI 只访问宿主。管理服务从独立运行根的 `local-model-manager/token` 读取既有管理身份。`/v1/lumi/` 使用管理凭据，`/lumi/v1/` 使用既有用途受限的推理凭据，两者不可互换。只允许本机宿主发送管理请求。令牌不出现在参数、响应、日志、样例或 Agent 上下文中。JSON 请求体为 UTF-8，新探测请求最多 8192 字节。

| 方法与路径 | 请求和成功响应 |
|---|---|
| `GET /v1/lumi/catalog` | 保留原字段。分包管理器额外返回 `capabilities` 定义的字段。`components` 为实际验过的已安装版本及归档摘要，允许不同版本并存，必须包含运行中的核心 |
| `POST /v1/lumi/sources/import` | 沿用 `{path,requestId}`，只接受授权根内的权重。202 返回 `job`。复用同一 UUID 和相同请求体只受理一次 |
| `GET /v1/lumi/jobs/{id}` | 沿用 24 位小写十六进制作业 ID，200 返回 `job`。`ready` 只说明登记完成，取 `job.model` 作为模型 ID。老版 `sources/download` 和旧登记操作保持原行为 |
| `POST /v1/lumi/packages/probe` | 新增。请求为 `probeRequest`。成功 200 返回 `probeSuccess`，失败 409 返回 `probeConflict`。成功需逐项回显请求、当前 UUID、实际权重和运行器。组件集合必须与组合完全一致并逐项匹配已安装摘要 |
| `GET /lumi/v1/models` | 沿用 `data[]`。每个已就绪的分包模型还要满足 `boundModel` 并对应当前 UUID、组合、运行器和权重格式。仅 `prepared`、`loaded` 可用于聊天 |
| `POST /lumi/v1/chat/completions` | 保持原本机流式协议。每轮冻结模型及当前绑定，首轮真正加载时再核对文件身份和预算。模型被替换、来源改变或流中断时停止并返回原有错误，不回退其他模型 |

[请求、成功、冲突及推理目录样例](../contracts/espa-lumi/v1/exchanges.example.json) 使用两条已登记模型记录。`capabilities` 和 `boundModel` 仅展示与分包有关的字段，接入时仍需返回原协议要求的完整目录。

| 探测响应 | 处置 |
|---|---|
| 400 `invalid_request`、413 `payload_too_large` | 拒绝非法字段、路径、URL、命令、无效类型或超大请求 |
| 401 或 403 | 立即停止操作，清空失效授权结果，不尝试其他身份 |
| 409 `catalog_changed` | 本地快照缺失、版本或摘要不符。重新预览并确认 |
| 409 `component_missing`、`package_incompatible` | 缺组件时可修复。有组件但依赖、入口、平台或接口版本不兼容时拒绝切换 |
| 409 `source_changed`、`weights_mismatch` | 已登记文件失效或发生变化时重新选取。文件有效但与指定版本不符时更换组合 |
| 409 `memory_limit`、`memory_headroom`、`model_busy` | 说明预算、当前可用内存不足或等待空闲。不得强停正在推理的模型 |
| 503 `runtime_unavailable`、断线或超时 | 显示不可用，保留上次绑定。只读操作可重试，写操作依据原请求 ID 查重后恢复 |

新增探测错误以 `{code}` 表达，409 另含 `compatible:false`。其他旧操作保留原错误体。探测返回的 ID 或摘要不符时，宿主按协议错误处理，不提交、不透传底层错误文本。大文件完整性检查在下载、登记或复核作业中完成，探测读取已核验记录并复查文件身份。发现文件变化时要求重新校验，不能在短超时请求中同步重读整套权重。

### 推理窗口

推理目录中 `context_length`、`max_model_len` 表示当前可用的总窗口，包含模板、输入和生成。新版管理器根据模型声明、组件能力、权重常驻估算、缓存布局、Mac 内存余量及引擎预算动态计算。宿主取有效声明中的较小值。可选的 `runner_context_limit` 表示模型与组件支持的静态上限，供宿主保持历史配置稳定，不能据此放宽当前请求。可选的 `context_control` 描述该模型实际使用的控制方式。没有此字段的旧版服务继续由宿主控制提示和输出预算。旧文本桥接器还需遵守 `turn_limits`。

| 目录值 | LUMI 处理方式 |
|---|---|
| `request` | 工作进程对每个请求单独限制总量。套用模板和分词后，若输入已占满窗口则在生成前返回 413 `context_limit`。输出还要受剩余空间和原输出上限约束。下次请求可在同一进程选择其他窗口。 |
| `launch` | 仅能在启动时设置窗口。管理器将有效窗口纳入进程复用条件，变化时重新启动对应运行器。推理目录始终展示最大可选窗口。 |

ESPA 统一选择本轮窗口，取全局或会话目标、当前可用容量和宿主支持范围的最小值。自动设置的 0 在宿主解析。当前 ESPA 输入范围最高为 1048576，LUMI 可以报告更大的模型容量。所有模型 ID 使用同一套规则。宿主在支持控制的本机 `POST /lumi/v1/chat/completions` 请求中发送正整数 `context_length`。管理器兼容旧字段 `max_context_tokens`，两者都省略时为旧调用方使用实时容量。两字段冲突、非整数、布尔值、零、负数或超出整数表示范围返回 400 `invalid_request`。窗口设置不改变权重、签名目录或单独的输出限制，也不保证工作进程会按相同比例释放缓存。

LUMI 不对 ESPA 下发的窗口取整、降档或替换。超过模型或已校验的组件容量返回 413 `context_limit`。请求出队时重读内存，不能容纳指定窗口时返回 503 `memory_headroom`。宿主下次请求时可根据更新的目录重新计算。权重未声明长度且组件也没有已知静态限制时，省略 `runner_context_limit`，仍需通过内存准入。声明损坏不能按缺失处理。

管理器在启动或复用前复核预算。余量不足或此时无法容纳已核准窗口，返回 503 `memory_headroom`。已有工作进程的物理占用仅在可复用或可释放时计回一次。请求型工作进程按已核验的模型声明和启动预算再次计算容量，收紧单轮窗口无需重载，恢复较大窗口时仅在原进程容量不足时重载。目录数值是估算，不能代替压力测试或承诺长文本质量。

> **macOS 内存调度约束（LUMI Core 后续版本对齐要求）**：macOS 不存在 iOS 式的单进程 Jetsam 硬墙，未施压前的 `vm_stat`（`free + inactive + speculative`）不含系统可在分配时按需回收的压缩页与文件缓存。因此 macOS 侧硬上限应锚定 `min(用户预算 target, MTLDevice.recommendedMaxWorkingSetSize)`；瞬时 `headroom` 偏低时应采用软降档（收紧专家缓存或默认窗口）并交由 macOS VM 回收后台页，仅在真实超出预算/显存工作集或实际分配失败时返回 `memory_headroom`，而不应仅凭未施压前的静态 `vm_stat` 余量在 `packages/probe` 阶段直接拒绝启用。

## 5. 一致性检查与放行

开发机在独立测试环境装好 [测试依赖](../contracts/espa-lumi/v1/requirements-test.txt) 后，从仓库根目录执行 `python3 -IB contracts/espa-lumi/v1/check.py -v`。脚本离线检查 Schema、目录、样例清单、成功回显、绑定一致性及拒绝用例。模拟归档、文件大小和摘要仅供测试，不代表真实模型或可信发布包。

两侧均须保留协议基线版本和样例结果。发布需要另行通过空机安装、两款真实权重离线问答、只升级一侧、旧登记恢复、拒绝不兼容组合、断电恢复、回滚和公开产物检查。协议定版不代表任何具体二进制已获准发布。
