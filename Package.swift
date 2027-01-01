// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "appledive",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk", exact: "1.0.0")
    ],
    targets: [
        .executableTarget(
            name: "appledive",
            dependencies: [.product(name: "MCP", package: "swift-sdk")],
            // Embed Info.plist so TCC finds the mic/speech usage descriptions;
            // without them the kernel kills the process on first voice call.
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/appledive/Info.plist",
                ])
            ]
        )
    ]
)
