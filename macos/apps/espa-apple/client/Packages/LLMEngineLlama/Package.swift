// swift-tools-version: 6.0
import PackageDescription
import Foundation

let flashBundle = "Vendor/DAPAFlash.xcframework"
let flashDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(flashBundle)
let flashBuilt = FileManager.default.fileExists(atPath: flashDirectory.path)
let flashFTW = FileManager.default.fileExists(atPath: flashDirectory
    .appendingPathComponent("ios-arm64/DAPAFlash.framework/DAPAFlashFTW.enabled").path)
let flashTargets: [Target] = flashBuilt ? [.binaryTarget(name: "DAPAFlash", path: flashBundle)] : []
let flashDependencies: [Target.Dependency] = flashBuilt
    ? [.target(name: "DAPAFlash", condition: .when(platforms: [.iOS]))] : []

// The llama.cpp engine package — sibling to LLMEngineMLX. It vendors a prebuilt `llama.xcframework`
// (mainline llama.cpp, Metal embedded — no .metallib to ship) as a binary target and exposes a
// `LlamaEngine` actor conforming to `LLMCore.LLMEngine`. Unlike the MLX package there is NO fork and NO
// build macros, so it needs neither `-skipMacroValidation` nor a special toolchain.
//
// The xcframework is produced by `llama.cpp/build-xcframework.sh` then trimmed to the iOS + macOS
// slices and copied to `Vendor/llama.xcframework` (see docs/WIRING.md). It is gitignored — a fresh
// checkout regenerates it with `scripts/build-llama-xcframework.sh`.
let package = Package(
    name: "LLMEngineLlama",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "LLMEngineLlama", targets: ["LLMEngineLlama"]),
        .executable(name: "llama-smoke", targets: ["LlamaSmoke"]),
    ],
    dependencies: [
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.3"),
        .package(path: "../LLMCore"),
        .package(path: "../AppRuntime"),
    ],
    targets: flashTargets + [
        .binaryTarget(name: "llama", path: "Vendor/llama.xcframework"),
        .target(name: "LLMEngineLlama", dependencies: [
            .product(name: "LLMCore", package: "LLMCore"),
            .product(name: "AppRuntime", package: "AppRuntime"),
            .product(name: "Tokenizers", package: "swift-transformers", condition: .when(platforms: [.iOS])),
            "llama",
        ] + flashDependencies, path: "Sources/LLMEngineLlama",
            swiftSettings: flashFTW ? [.define("DAPA_FLASH_FTW", .when(platforms: [.iOS]))] : []),
        .executableTarget(name: "LlamaSmoke", dependencies: ["LLMEngineLlama"],
            path: "Sources/LlamaSmoke",
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "/usr/lib"])]),
        .testTarget(name: "LLMEngineLlamaTests", dependencies: [
            "LLMEngineLlama",
            .product(name: "AppRuntime", package: "AppRuntime"),
        ],
            path: "Tests/LLMEngineLlamaTests",
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "/usr/lib"])]),
    ]
)
