// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ForemanKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "ForemanStore", targets: ["ForemanStore"]),
        .library(name: "ForemanLaunch", targets: ["ForemanLaunch"]),
        .library(name: "ForemanMCPCore", targets: ["ForemanMCPCore"]),
        .executable(name: "foreman-mcp", targets: ["foreman-mcp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
    ],
    targets: [
        // The SQLite database shared by the app and every foreman-mcp process.
        .target(name: "ForemanStore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        // Starting Claude Code sessions in Ghostty, batch planning, PR state checks.
        .target(name: "ForemanLaunch", dependencies: ["ForemanStore"]),
        // MCP tool layer: no MCP SDK dependency, so it is unit-testable.
        .target(name: "ForemanMCPCore", dependencies: ["ForemanStore"]),
        .executableTarget(name: "foreman-mcp", dependencies: ["ForemanMCPCore", .product(name: "MCP", package: "swift-sdk")]),

        .testTarget(name: "ForemanStoreTests", dependencies: ["ForemanStore"]),
        .testTarget(
            name: "ForemanLaunchTests", dependencies: ["ForemanLaunch", "ForemanStore"],
            // `gh` JSON output the parsers are tested against.
            resources: [.copy("Fixtures")]),
        .testTarget(name: "ForemanMCPCoreTests", dependencies: ["ForemanMCPCore", "ForemanStore"]),
    ]
)
