// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "bitfluent-ocr",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(name: "bitfluent-ocr", path: "Sources/bitfluent-ocr")
    ]
)
