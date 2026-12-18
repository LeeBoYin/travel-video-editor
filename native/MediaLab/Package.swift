// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "MediaLab", platforms: [.macOS(.v13)],
  targets: [
    .target(name: "MediaLabCore"),
    .executableTarget(name: "MediaLabCLI", dependencies: ["MediaLabCore"]),
    .testTarget(name: "MediaLabCoreTests", dependencies: ["MediaLabCore"]),
  ])
