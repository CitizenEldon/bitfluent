// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "prompt-revision-ocr",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(name: "prompt-revision-ocr", path: "Sources/prompt-revision-ocr")
    ]
)
