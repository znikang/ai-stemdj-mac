// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "StemDJMac",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "StemDJMac", targets: ["StemDJMac"]),
        .executable(name: "stemsep", targets: ["stemsep"]),
    ],
    dependencies: [
        // Speech recognition on Core ML, for lyrics timing (MIT).
        .package(url: "https://github.com/argmaxinc/WhisperKit", from: "1.1.1"),
    ],
    targets: [
        // LAME 3.100 (LGPL) for MP3 export.
        .target(
            name: "CLame",
            path: "Sources/CLame",
            exclude: ["COPYING", "README.md"],
            sources: ["libmp3lame"],
            publicHeadersPath: "include",
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .headerSearchPath("config"),
                .headerSearchPath("libmp3lame"),
                .unsafeFlags(["-w"]),
            ]
        ),
        // SenseVoice lyrics engine: sherpa-onnx v1.12.15's official macOS static builds
        // (Apache-2.0; ONNX Runtime, MIT) as xcframeworks, published by the
        // sherpa-binaries workflow.
        .binaryTarget(
            name: "SherpaOnnx",
            url: "https://github.com/znikang/ai-stemdj-mac/releases/download/sherpa-onnx-1.12.15/SherpaOnnx.xcframework.zip",
            checksum: "0b58082d67ae1cef67504bf5362c4fd224c99ff8ca3abe93e242f3d490f24db5"
        ),
        .binaryTarget(
            name: "OnnxRuntime",
            url: "https://github.com/znikang/ai-stemdj-mac/releases/download/sherpa-onnx-1.12.15/OnnxRuntime.xcframework.zip",
            checksum: "d0ac8c4d65112faedc28a94f4c37d1994091e0f0597205bde11550509e2631f8"
        ),
        // Beat tracker (C++, shared with the Android app) for the BPM display.
        .target(name: "CBeats", path: "Sources/CBeats", publicHeadersPath: "include"),
        // Separation pipeline, player, export. No UI.
        .target(name: "StemCore", dependencies: ["CLame", "CBeats"], path: "Sources/StemCore"),
        // The app (SwiftUI). scripts/make_app.sh wraps it into StemDJ.app.
        .executableTarget(
            name: "StemDJMac",
            dependencies: ["StemCore", .product(name: "WhisperKit", package: "WhisperKit"), "SherpaOnnx", "OnnxRuntime"],
            path: "Sources/StemDJMac",
            // The static sherpa-onnx / ONNX Runtime need the C++ runtime and Core ML.
            linkerSettings: [.linkedLibrary("c++"), .linkedFramework("CoreML"), .linkedFramework("Foundation")]
        ),
        // Command-line separator, used by CI to check the pipeline against PyTorch.
        .executableTarget(name: "stemsep", dependencies: ["StemCore"], path: "Sources/stemsep"),
        .testTarget(name: "StemCoreTests", dependencies: ["StemCore"], path: "Tests/StemCoreTests",
                    exclude: ["chord_fixture.json"]),
        .testTarget(name: "StemDJMacTests", dependencies: ["StemDJMac"], path: "Tests/StemDJMacTests"),
    ],
    cxxLanguageStandard: .cxx17
)
