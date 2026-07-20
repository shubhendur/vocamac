// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift Package Manager required to build this package.

import PackageDescription

let package = Package(
    name: "VocaMac",
    platforms: [
        // macOS 14 (Sonoma) minimum: FluidAudio's Parakeet CoreML pipeline
        // requires macOS 14+, and SPM links dependency platforms package-wide.
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "VocaMac",
            targets: ["VocaMac"]
        )
    ],
    dependencies: [
        // WhisperKit — local, on-device speech-to-text powered by CoreML
        // https://github.com/argmaxinc/WhisperKit
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.4"),
        // FluidAudio — native CoreML Parakeet TDT v3 ASR + streaming + Silero VAD.
        // https://github.com/FluidInference/FluidAudio
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.13.6"),
    ],
    targets: [
        // Main application target
        .executableTarget(
            name: "VocaMac",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                "TenVad",
            ],
            path: "Sources/VocaMac",
            resources: [
                .copy("Resources")
            ],
            swiftSettings: [
                .unsafeFlags(["-parse-as-library"])
            ]
        ),
        // ten-vad — Agora's lightweight neural VAD, prebuilt macOS framework
        // (arm64 + x86_64). Apache-2.0 with additional Agora conditions; see
        // Frameworks/ten_vad.xcframework/LICENSE. Selectable as an alternative
        // VAD backend to Silero via Settings.
        .binaryTarget(
            name: "TenVad",
            path: "Frameworks/ten_vad.xcframework"
        ),
        // Test target
        .testTarget(
            name: "VocaMacTests",
            dependencies: ["VocaMac"],
            path: "Tests/VocaMacTests"
        )
    ]
)
