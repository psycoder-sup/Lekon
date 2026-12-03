// swift-tools-version: 6.0
import PackageDescription
import Foundation

// SwiftPM cannot link a dependency per build configuration, so the e2e bridge joins the graph whenever
// LEKON_E2E_BRIDGE is set to anything but empty or 0, release included. scripts/build-app.sh and
// scripts/install-alpha.sh refuse a release build under the same rule; only the harness sets it, and only for debug.
let e2eKitPath = ProcessInfo.processInfo.environment["E2E_KIT_SWIFT"]
    ?? NSHomeDirectory() + "/.claude/plugins/cache/macos-e2e-kit/macos-e2e-kit/0.2.0/swift"
let hasE2EKit = ProcessInfo.processInfo.environment["LEKON_E2E_BRIDGE"].map { !$0.isEmpty && $0 != "0" } ?? false
if hasE2EKit && !FileManager.default.fileExists(atPath: e2eKitPath + "/Package.swift") {
    fatalError("LEKON_E2E_BRIDGE is set but no macos-e2e-kit Swift package at \(e2eKitPath). Set E2E_KIT_SWIFT to its swift directory, or unset LEKON_E2E_BRIDGE.")
}

let package = Package(
    name: "Lekon",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "LekonCore", targets: ["LekonCore"]),
        .library(name: "LekonAgent", targets: ["LekonAgent"]),
        // The iPhone app's view models (iOS/), kept here so `swift test` covers them on the Mac too.
        .library(name: "LekonMobile", targets: ["LekonMobile"]),
        .library(name: "LekonSync", targets: ["LekonSync"]),
        .library(name: "LekonAccount", targets: ["LekonAccount"]),
        .library(name: "LekonSyncEngine", targets: ["LekonSyncEngine"]),
        .executable(name: "LekonMCP", targets: ["LekonMCP"]),
        .executable(name: "LekonApp", targets: ["LekonApp"]),
        .executable(name: "LekonAgentProbe", targets: ["LekonAgentProbe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.11.1"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.16.2"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1"),
    ] + (hasE2EKit ? [.package(name: "macos-e2e-kit", path: e2eKitPath)] : []),
    targets: [
        .target(name: "LekonCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "LekonMobile", dependencies: ["LekonCore"]),
        // Sync without the network (docs/design/sync.md, phase 2). Builds for iOS too, for the iPhone app.
        .target(name: "LekonSync", dependencies: ["LekonCore", .product(name: "GRDB", package: "GRDB.swift")]),
        // The sync account (docs/design/sync.md, phase 4): Supabase Auth over plain HTTP and the session in the Keychain. Builds for iOS too.
        .target(name: "LekonAccount"),
        // The sync loop (docs/design/sync.md, phase 5): sync_push and sync_pull over PostgREST, the push batches, holds, backoff and first sign-in's
        // network side. Builds for iOS too.
        .target(name: "LekonSyncEngine", dependencies: ["LekonSync", "LekonAccount", "LekonCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .target(name: "LekonAgent", dependencies: ["LekonCore"], resources: [.copy("AgentManifest.json")]),
        .executableTarget(name: "LekonMCP", dependencies: ["LekonCore", .product(name: "MCP", package: "swift-sdk"), .product(name: "Logging", package: "swift-log")]),
        .executableTarget(
            name: "LekonApp",
            dependencies: ["LekonCore", "LekonAgent", "LekonAccount", "LekonSync", "LekonSyncEngine", .product(name: "Sparkle", package: "Sparkle")] + (hasE2EKit ? [.product(name: "E2EBridge", package: "macos-e2e-kit")] : []),
            // Sparkle ships as a framework, which the app bundle keeps in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(name: "LekonAgentProbe", dependencies: ["LekonAgent", "LekonCore"]),
        .testTarget(name: "LekonCoreTests", dependencies: ["LekonCore"]),
        .testTarget(name: "LekonMobileTests", dependencies: ["LekonMobile", "LekonCore"]),
        .testTarget(name: "LekonSyncTests", dependencies: ["LekonSync", "LekonCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "LekonAccountTests", dependencies: ["LekonAccount"]),
        .testTarget(name: "LekonSyncEngineTests", dependencies: ["LekonSyncEngine", "LekonSync", "LekonAccount", "LekonCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "LekonAgentTests", dependencies: ["LekonAgent", "LekonCore", "LekonAgentProbe"]),
        .testTarget(name: "LekonAppTests", dependencies: ["LekonApp", "LekonAgent", "LekonCore", "LekonAccount", "LekonSync", "LekonSyncEngine"]),
    ]
)
