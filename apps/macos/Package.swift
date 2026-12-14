// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Nd7Terminal",
    // macOS 14 for `NSView.displayLink(target:selector:)`, which paces renders
    // during a burst of terminal output; `CVDisplayLink` is deprecated since macOS 15.
    platforms: [.macOS(.v14)],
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
