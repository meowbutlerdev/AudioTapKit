// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AudioTapKit",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "AudioTapKit",
            targets: ["AudioTapKit"]
        ),
        .executable(
            name: "audiotap-cli",
            targets: ["AudioTapCLI"]
        )
    ],
    targets: [
        .target(
            name: "CAudioTapRT",
            path: "Sources/CAudioTapRT",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreAudio")
            ]
        ),
        .target(
            name: "AudioTapKit",
            dependencies: ["CAudioTapRT"],
            path: "Sources/AudioTapKit",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation")
            ]
        ),
        .executableTarget(
            name: "AudioTapCLI",
            dependencies: ["AudioTapKit"],
            path: "Sources/AudioTapCLI",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security")
            ]
        ),
        .testTarget(
            name: "AudioTapKitTests",
            dependencies: ["AudioTapKit", "CAudioTapRT", "AudioTapCLI"],
            path: "Tests/AudioTapKitTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ],
    cLanguageStandard: .c11
)
