// swift-tools-version: 5.9
// Rigatta: iOS RTMP via HaishinKit SPM (no CocoaPods for streaming).
import PackageDescription

let package = Package(
  name: "rtmp_broadcaster",
  platforms: [.iOS(.v15)],
  products: [
    .library(name: "rtmp-broadcaster", targets: ["rtmp_broadcaster"]),
  ],
  dependencies: [
    // Vendored + go2rtc patch (see ios/haishinkit_patches/README.md). Fallback: remote package.
    .package(path: "vendor/HaishinKit.swift"),
  ],
  targets: [
    .target(
      name: "RtmpSwiftSupport",
      dependencies: [
        .product(name: "RTMPHaishinKit", package: "HaishinKit.swift"),
        .product(name: "HaishinKit", package: "HaishinKit.swift"),
      ],
      path: "Sources/rtmp_broadcaster"
    ),
    .target(
      name: "rtmp_broadcaster",
      dependencies: ["RtmpSwiftSupport"],
      path: "Classes",
      publicHeadersPath: ".",
      linkerSettings: [
        .linkedFramework("AVFoundation"),
        .linkedFramework("Accelerate"),
        .linkedFramework("CoreMotion"),
      ]
    ),
  ]
)
