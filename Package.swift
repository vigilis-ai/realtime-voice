// swift-tools-version:5.9
import PackageDescription

// NOTE: This manifest lives at the REPO ROOT on purpose. Swift Package Manager
// resolves `Package.swift` from the root of a remote git dependency — there is no
// first-class "depend on repo, subfolder /swift". So the manifest is at root while
// the Swift sources live under `swift/` (sibling to `react/` and `android/`).
// Targets point into `swift/` via explicit `path:`.

let package = Package(
    name: "RealtimeVoiceKit",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "RealtimeVoiceKit",
            targets: ["RealtimeVoiceKit"]
        )
    ],
    dependencies: [
        // stasel/WebRTC — the SPM-native binary distribution. Chosen over
        // alexpiezo/WebRTC, whose simulator slice is x86_64-only and fails to link on
        // Apple Silicon simulators.
        .package(url: "https://github.com/stasel/WebRTC.git", from: "148.0.0"),
    ],
    targets: [
        .target(
            name: "RealtimeVoiceKit",
            dependencies: [
                .product(name: "WebRTC", package: "WebRTC"),
            ],
            path: "swift/Sources/RealtimeVoiceKit"
        ),
        .testTarget(
            name: "RealtimeVoiceKitTests",
            dependencies: ["RealtimeVoiceKit"],
            path: "swift/Tests/RealtimeVoiceKitTests"
        )
    ]
)
