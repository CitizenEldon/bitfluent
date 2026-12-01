// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Bitfluent",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(
            name: "Bitfluent",
            path: "Sources/Bitfluent",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        )
    ],
    swiftLanguageModes: [.v6]
)
