// swift-tools-version: 6.2
import PackageDescription

let swiftSettings: [SwiftSetting] = [
  .enableExperimentalFeature("InternalImportsByDefault"),
  .enableExperimentalFeature("NonisolatedNonsendingByDefault"),
  .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
  name: "DecisionFoundationModels",
  platforms: [
    .iOS("27.0"),
    .macOS("27.0"),
    .visionOS("27.0"),
  ],
  products: [
    .library(name: "DecisionFoundationModels", targets: ["DecisionFoundationModels"])
  ],
  targets: [
    .target(name: "DecisionFoundationModels", swiftSettings: swiftSettings),
    .testTarget(
      name: "DecisionFoundationModelsTests",
      dependencies: ["DecisionFoundationModels"],
      swiftSettings: swiftSettings
    ),
  ],
  swiftLanguageModes: [.v6]
)
