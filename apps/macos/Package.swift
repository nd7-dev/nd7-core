// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Nd7Terminal",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "Nd7Terminal", targets: ["Nd7Terminal"]),
    ],
    targets: [
        .binaryTarget(
            name: "CNd7Render",
            path: "../../build/Nd7Render.xcframework"
        ),
        .executableTarget(
            name: "Nd7Terminal",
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
    ]
)
