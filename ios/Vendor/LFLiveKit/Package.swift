// swift-tools-version: 5.9
// Rigatta: SPM wrapper for vendored, pre-patched LFLiveKit (Alternative A).
import PackageDescription

let package = Package(
  name: "LFLiveKit",
  platforms: [.iOS(.v15)],
  products: [
    .library(name: "LFLiveKit", targets: ["LFLiveKit"]),
  ],
  targets: [
    .target(
      name: "LFLiveKit",
      path: "LFLiveKit",
      publicHeadersPath: ".",
      cSettings: [
        .headerSearchPath("."),
        .headerSearchPath("objects"),
        .headerSearchPath("configuration"),
        .headerSearchPath("coder"),
        .headerSearchPath("publish"),
        .headerSearchPath("capture"),
        .headerSearchPath("filter"),
      ],
      linkerSettings: [
        .linkedLibrary("c++"),
        .linkedLibrary("z"),
        .linkedFramework("VideoToolbox"),
        .linkedFramework("AudioToolbox"),
        .linkedFramework("AVFoundation"),
        .linkedFramework("Foundation"),
        .linkedFramework("UIKit"),
      ]
    ),
  ]
)
