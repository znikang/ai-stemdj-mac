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
        // Beat tracker (C++, shared with the Android app) for the BPM display.
        .target(name: "CBeats", path: "Sources/CBeats", publicHeadersPath: "include"),
        // Separation pipeline, player, export. No UI.
        .target(name: "StemCore", dependencies: ["CLame", "CBeats"], path: "Sources/StemCore"),
        // The app (SwiftUI). scripts/make_app.sh wraps it into StemDJ.app.
        .executableTarget(
            name: "StemDJMac",
            dependencies: ["StemCore", .product(name: "WhisperKit", package: "WhisperKit")],
            path: "Sources/StemDJMac"
        ),
        // Command-line separator, used by CI to check the pipeline against PyTorch.
        .executableTarget(name: "stemsep", dependencies: ["StemCore"], path: "Sources/stemsep"),
        .testTarget(name: "StemCoreTests", dependencies: ["StemCore"], path: "Tests/StemCoreTests",
                    exclude: ["chord_fixture.json"]),
    ],
    cxxLanguageStandard: .cxx17
)
