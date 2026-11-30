// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SidePaneHelper",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SidePaneHelper", targets: ["SidePaneHelper"])
    ],
    targets: [
        .target(
            name: "CGVirtualDisplayBridge",
            path: "Sources/CGVirtualDisplayBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "SidePaneHelper",
            dependencies: ["CGVirtualDisplayBridge"],
            path: "Sources/SidePaneHelper",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox")
            ]
        )
    ]
)
