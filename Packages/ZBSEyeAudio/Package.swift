// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ZBSEyeAudio",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CEyeAudio", targets: ["CEyeAudio"])],
    targets: [
        .target(name: "CEyeAudio", linkerSettings: [
            .linkedFramework("CoreAudio"), .linkedFramework("AudioToolbox"),
        ]),
    ]
)
