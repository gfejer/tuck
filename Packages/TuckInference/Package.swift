// swift-tools-version: 6.2
// On-device naming model on MLX-Swift: the app's `NamingModel` and `tuck-name`, which runs it over eval sets in the
// format of eval/tools/run_model.py (so score.py compares it with the Python runs).
// Build with xcodebuild – MLX needs its Metal shaders compiled, `swift build` cannot do that:
//   xcodebuild -scheme tuck-name -destination platform=macOS -derivedDataPath .build/xcode -configuration Release build
// Kept out of the root package so that `swift build` / `swift test` of TuckCore stay fast and MLX-free.
import PackageDescription

let package = Package(
    name: "TuckInference",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TuckInference", targets: ["TuckInference"]),
        .executable(name: "tuck-name", targets: ["tuck-name"]),
    ],
    dependencies: [
        .package(name: "tuck", path: "../.."),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0", traits: []),
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"),
    ],
    targets: [
        .target(
            name: "TuckInference",
            dependencies: [
                .product(name: "TuckCore", package: "tuck"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXGuidedGeneration", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]),
        .executableTarget(
            name: "tuck-name",
            dependencies: ["TuckInference", .product(name: "TuckCore", package: "tuck")]),
    ]
)
