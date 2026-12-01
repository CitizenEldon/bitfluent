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
        ),
        // Kept unchanged between versions; see Sources/KeysHelper/main.swift.
        .executableTarget(name: "bitfluent-keys", path: "Sources/KeysHelper"),
    ],
    swiftLanguageModes: [.v6]
)
