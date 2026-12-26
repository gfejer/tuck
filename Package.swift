// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Tuck",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TuckCore", targets: ["TuckCore"]),
        .executable(name: "tuck", targets: ["tuck"]),
    ],
    targets: [
        // Shared core of the app and tools: text extraction, file metadata, text cleaning, the naming-model contract.
        .target(name: "TuckCore", resources: [.copy("Resources/naming-contract.json")]),
        // Developer CLI: extraction to JSONL (eval set), metadata dump.
        .executableTarget(name: "tuck", dependencies: ["TuckCore"]),
        // Developer tool for training data: HTML → PDF / screenshot, simulated scans.
        .executableTarget(name: "tuck-datagen"),
        .testTarget(name: "TuckCoreTests", dependencies: ["TuckCore"]),
    ]
)
