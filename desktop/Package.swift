// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Orbit",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Orbit", targets: ["OrbitApp"]),
        .library(name: "OrbitCore", targets: ["OrbitCore"]),
        .library(name: "OrbitIPC", targets: ["OrbitIPC"]),
    ],
    targets: [
        .target(name: "OrbitCore"),
        .target(name: "OrbitWhisper", dependencies: ["OrbitCore"]),
        .target(name: "OrbitAudio", dependencies: ["OrbitCore", "OrbitWhisper"]),
        .testTarget(name: "OrbitAudioTests", dependencies: ["OrbitAudio", "OrbitCore"]),
        .target(name: "SpeechFixtureSupport", path: "Tests/SpeechFixtureSupport"),
        .testTarget(
            name: "OrbitWhisperTests",
            dependencies: ["OrbitWhisper", "OrbitCore", "SpeechFixtureSupport"]),
        .target(name: "OrbitKeychain", dependencies: ["OrbitCore"]),
        .testTarget(name: "OrbitKeychainTests", dependencies: ["OrbitKeychain", "OrbitCore"]),
        .target(name: "OrbitCapture", dependencies: ["OrbitCore", "OrbitPrivacy"]),
        .target(name: "OrbitPrivacy", dependencies: ["OrbitCore"]),
        .target(name: "OrbitAccessibility", dependencies: ["OrbitCore", "OrbitCapture"]),
        .target(name: "OrbitOverlay", dependencies: ["OrbitCore"]),
        .target(
            name: "OrbitUI",
            dependencies: [
                "OrbitCore", "OrbitIPC", "OrbitKeychain", "OrbitCapture", "OrbitPrivacy", "OrbitWhisper",
                "OrbitAccessibility", "OrbitOverlay", "OrbitAudio",
            ]),
        .testTarget(
            name: "NativeTests",
            dependencies: [
                "OrbitCore", "OrbitAccessibility", "OrbitPrivacy", "OrbitCapture", "OrbitOverlay",
                "OrbitIPC",
            ]),
        .executableTarget(name: "OrbitApp", dependencies: ["OrbitCore", "OrbitUI", "OrbitIPC"]),
        // Developer check only. Never installed inside Orbit.app, run by XCTest or invoked by CI.
        .executableTarget(
            name: "OrbitOpenAICheck", dependencies: ["OrbitCore", "OrbitKeychain", "OrbitIPC"],
            path: "Tests/OrbitOpenAICheck"),
        .testTarget(
            name: "OrbitUITests",
            dependencies: ["OrbitCore", "OrbitUI", "OrbitAudio", "OrbitWhisper", "SpeechFixtureSupport"]),
        .target(name: "OrbitIPC", dependencies: ["OrbitCore"]),
        .testTarget(name: "OrbitCoreTests", dependencies: ["OrbitCore"]),
        .testTarget(name: "OrbitIPCTests", dependencies: ["OrbitIPC", "OrbitCore"]),
    ]
)
