// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DashRec",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "DashRec", targets: ["DashRec"])
    ],
    targets: [
        .executableTarget(
            name: "DashRec",
            path: "Sources/DashRec",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon"),
                .linkedFramework("AppKit")
            ]
        )
    ]
)
