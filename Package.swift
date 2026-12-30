// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Speakeasy",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "Speakeasy", targets: ["Speakeasy"])
    ],
    targets: [
        .target(
            name: "Speakeasy",
            path: "Sources",
            exclude: [
                "AppDelegate.swift",
                "BloodTranscriber.swift",
                "main.swift"
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .testTarget(
            name: "SpeakeasyTests",
            dependencies: ["Speakeasy"],
            path: "Tests"
        )
    ],
    swiftLanguageModes: [.v5]
)
