// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "nd7-macos-shell",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Nd7App", targets: ["Nd7App"]),
    ],
    targets: [
        .target(name: "Nd7PluginKit"),
        .target(name: "Nd7CoreModel"),
        .target(
            name: "Nd7BuiltInPlugins",
            dependencies: ["Nd7PluginKit", "Nd7CoreModel"]
        ),
        .target(
            name: "Nd7Shell",
            dependencies: ["Nd7PluginKit", "Nd7CoreModel", "Nd7BuiltInPlugins"]
        ),
        .executableTarget(name: "Nd7App", dependencies: ["Nd7Shell"]),
        .testTarget(
            name: "Nd7ShellTests",
            dependencies: ["Nd7PluginKit", "Nd7CoreModel", "Nd7BuiltInPlugins", "Nd7Shell"]
        ),
    ]
)
