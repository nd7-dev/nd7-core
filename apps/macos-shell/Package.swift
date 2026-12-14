// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "nd7-macos-shell",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Nd7App", targets: ["Nd7App"]),
    ],
    targets: [
        .target(name: "Nd7TerminalSurface"),
        .target(name: "Nd7CoreModel"),
        .target(
            name: "Nd7Shell",
            dependencies: ["Nd7TerminalSurface", "Nd7CoreModel"]
        ),
        .executableTarget(name: "Nd7App", dependencies: ["Nd7Shell", "Nd7TerminalSurface"]),
        .testTarget(
            name: "Nd7ShellTests",
            dependencies: ["Nd7TerminalSurface", "Nd7CoreModel", "Nd7Shell"]
        ),
    ]
)
