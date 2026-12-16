// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "nd7-macos-shell",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Nd7App", targets: ["Nd7App"]),
        .executable(name: "AimMenuBar", targets: ["AimMenuBar"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0"),
    ],
    targets: [
        // Built by scripts/build-macos-xcframework.sh, outside the package.
        .binaryTarget(
            name: "CNd7Render",
            path: "../../build/Nd7Render.xcframework"
        ),
        .target(
            name: "Nd7TerminalSurface",
            dependencies: ["CNd7Render"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("IOKit"),
            ]
        ),
        .target(name: "Nd7CoreModel"),
        .target(
            name: "Nd7Shell",
            dependencies: [
                "Nd7TerminalSurface",
                "Nd7CoreModel",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "Nd7App",
            dependencies: ["Nd7Shell", "Nd7TerminalSurface", "Nd7CoreModel"],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                ]),
            ]
        ),
        .executableTarget(
            name: "AimMenuBar",
            dependencies: ["Nd7CoreModel"],
            linkerSettings: [
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(
            name: "Nd7ShellTests",
            dependencies: ["CNd7Render", "Nd7TerminalSurface", "Nd7CoreModel", "Nd7Shell"]
        ),
    ]
)
