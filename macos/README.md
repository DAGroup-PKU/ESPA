# ESPA for Mac

ESPA 的 Mac 客户端、宿主和模型安装接口。ESPA 自有应用代码沿用
[MIT](apps/espa-apple/LICENSE)。各组件保留原许可。根目录 LICENSE 和 NOTICE 保留组合工程
的 Apache 2.0 文本与上游声明，具体归属见 apps/espa-apple/THIRD_PARTY.md 和
licenses/macos/DEPENDENCIES.txt。上游声明中提及的部分目录只存在于原组合工程。

## 本地构建

在 Apple Silicon Mac 上安装 Xcode、XcodeGen、CMake、Node.js 和 Python 3。
进入 apps/espa-apple/client，执行 bash scripts/build-llama-xcframework.sh 获取锁定版本的
llama.cpp 并生成框架。执行 xcodegen generate 后，用 Xcode 打开 DAPA.xcodeproj，
选择 DAPA 和 My Mac，按本机环境配置签名。Swift 依赖见 Package.resolved。
在源码根目录执行 ./espa2 check 可检查本地宿主。

本快照面向 macOS，移除了手机加速后端及本机签名配置。模型安装协议见
contracts/espa-lumi/v1，兼容目录格式见 contracts/espa-lumi/v2/schema.json。LUMI Core、运行器、加速算子、模型权重及私有服务二进制
单独提供。源码本身不包含这些实现、目录签名密钥或用户数据。
