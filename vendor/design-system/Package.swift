// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QenTerraDesignSystem",
    platforms: [
        .macOS("26.0"),
        .iOS(.v16),
    ],
    products: [
        .library(name: "QenTerraFoundation", targets: ["QenTerraFoundation"]),
        .library(name: "QenTerraAudioAnalysis", targets: ["QenTerraAudioAnalysis"]),
        .library(name: "QenTerraDesignTokens", targets: ["QenTerraDesignTokens"]),
        .library(name: "QenTerraComponents", targets: ["QenTerraComponents"]),
        .library(name: "QenTerraMediaComponents", targets: ["QenTerraMediaComponents"]),
    ],
    targets: [
        .target(
            name: "QenTerraFoundation",
            path: "packages/Sources/QenTerra/Foundation"
        ),
        .target(
            name: "QenTerraAudioAnalysis",
            path: "packages/Sources/QenTerra/AudioAnalysis"
        ),
        .target(
            name: "QenTerraDesignTokens",
            path: "packages/Sources/QenTerra/DesignTokens"
        ),
        .target(
            name: "QenTerraComponents",
            dependencies: ["QenTerraDesignTokens"],
            path: "packages/Sources/QenTerra/Components"
        ),
        .target(
            name: "QenTerraMediaComponents",
            dependencies: ["QenTerraComponents", "QenTerraDesignTokens"],
            path: "packages/Sources/QenTerra/MediaComponents",
            resources: [.process("Resources")]
        ),
    ]
)
