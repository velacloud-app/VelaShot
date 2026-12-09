// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VelaShot",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "VelaShotCore", targets: ["VelaShotCore"]),
        .executable(name: "VelaShot", targets: ["VelaShot"])
    ],
    targets: [
        .target(
            name: "VelaShotCore",
            dependencies: []
        ),
        .executableTarget(
            name: "VelaShot",
            dependencies: ["VelaShotCore"],
            exclude: [
                "Resources/VelaShot.icns"
            ],
            resources: [
                .process("Resources/en.lproj"),
                .process("Resources/zh-Hans.lproj"),
                .copy("Resources/VelaShotMark.png"),
                .copy("Resources/VelaShotTray.png")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreML"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Vision"),
                .linkedLibrary("z")
            ]
        ),
        .testTarget(
            name: "VelaShotCoreTests",
            dependencies: ["VelaShotCore"]
        )
    ],
    swiftLanguageModes: [.v5]
)
