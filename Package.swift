// swift-tools-version:6.0
import PackageDescription

let package = Package(
  name: "scuba",
  platforms: [.macOS(.v14)],
  targets: [
    .executableTarget(
      name: "scuba",
      path: "Sources/scuba",
      swiftSettings: [.swiftLanguageMode(.v5)]
    ),
    .testTarget(name: "ScubaTests", dependencies: ["scuba"])
  ]
)
