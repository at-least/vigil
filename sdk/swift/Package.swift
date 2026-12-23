// swift-tools-version: 6.2
import PackageDescription

// the settings the root Package.swift builds the same sources with, so they compile alike in both
let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
  .treatWarning("ExplicitSendable", as: .error),
]

let package = Package(
  name: "VigilSDK",
  // macOS is for `swift test`; apps are iOS
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [
    .library(name: "VigilSDK", targets: ["VigilSDK"]),
    // the batch's types, which the server takes by path (server/Package.swift)
    .library(name: "VigilWire", targets: ["VigilWire"]),
    // the server's side of the API, OneRPC's handler protocols and oneRPCAnswer: the server's HTTP target alone takes it,
    // and the root Package.swift, which an app and a server take, leaves it out
    .library(name: "VigilWireServer", targets: ["VigilWireServer"]),
    // the servers' batch's types, and the server's side of their API, the same way
    .library(name: "VigilServerWire", targets: ["VigilServerWire"]),
    .library(name: "VigilServerWireServer", targets: ["VigilServerWireServer"]),
  ],
  // no dependencies, as an app gets none: the root Package.swift builds VigilWire, VigilSDK and VigilServerWire from the
  // same sources, and names packages for the servers' SDK alone
  targets: [
    .target(name: "VigilWire", swiftSettings: strict),
    .target(name: "VigilSDK", dependencies: ["VigilWire"], swiftSettings: strict),
    .target(name: "VigilWireServer", dependencies: ["VigilWire"], swiftSettings: strict),
    .target(name: "VigilServerWire", swiftSettings: strict),
    .target(
      name: "VigilServerWireServer", dependencies: ["VigilServerWire"], swiftSettings: strict),
    .testTarget(
      name: "VigilSDKTests", dependencies: ["VigilSDK", "VigilWire"],
      swiftSettings: strict),
  ]
)
