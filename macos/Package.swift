// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Lookup",
    // Liquid Glass (NSGlassEffectView) starts in macOS 26.
    platforms: [.macOS("26.0")],
    targets: [
        // Everything that is not AppKit: StarDict, the index, search, the
        // online sources. Kept apart so the tests never need a window server.
        .target(name: "LookupCore", linkerSettings: [.linkedLibrary("sqlite3"), .linkedLibrary("z")]),
        .executableTarget(name: "Lookup", dependencies: ["LookupCore"]),
        .testTarget(name: "LookupCoreTests", dependencies: ["LookupCore"]),
    ]
)
