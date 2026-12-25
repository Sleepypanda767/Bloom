// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Bloom",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Bloom", targets: ["Bloom"])
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1")
    ],
    targets: [
        .executableTarget(
            name: "Bloom",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk")
            ],
            path: "Sources/Bloom",
            exclude: ["Info.plist"],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/Bloom/Info.plist"
                ])
            ]
        )
    ]
)
