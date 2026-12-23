// swift-tools-version: 6.2
import PackageDescription

// The package an app and a server in Swift take by this repository's git URL at a tag, as SwiftPM reads the root's
// Package.swift of one and no other. An app takes VigilSDK, by the URL alone. A server takes VigilServer and enables the
// trait Server, which is off by default: the packages the servers' SDK takes stand under it, so an app's build resolves,
// fetches and pins none of them. SwiftPM decides that for a whole graph: a package that holds an app and a server, with
// the trait on, pins them all.
//
// The sources are those of sdk/swift/Package.swift and sdk/swift-server/Package.swift, whose tests are run there
// (`swift test`): Linux builds no VigilSDK, so the servers' SDK has a package without it. sdk/swift's package also holds
// the server's side of both APIs, VigilWireServer and VigilServerWireServer, which only vigil itself takes.

// the settings sdk/swift/Package.swift builds the apps' SDK with, OneGate's standard, so the same sources compile alike
// here; SwiftPM ignores a remote package's warning settings, so an app's build of the SDK does not fail on a warning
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
  platforms: [.iOS(.v18), .macOS(.v15)],
  products: [
    .library(name: "VigilSDK", targets: ["VigilSDK"]),
    .library(name: "VigilServer", targets: ["VigilServer"]),
  ],
  traits: [
    .trait(
      name: "Server",
      description: "VigilServer, the SDK of a server in Swift, with the packages it takes"),
    .default(enabledTraits: []),
  ],
  dependencies: [
    // the servers' SDK's, each by the floor sdk/swift-server/Package.swift has. A product of one is taken under the
    // trait's condition alone, by which SwiftPM leaves its package out of an app's build
    .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
    .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.8.0"),
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
  ],
  targets: [
    .target(
      name: "VigilWire", path: "sdk/swift/Sources/VigilWire",
      swiftSettings: strict),
    .target(
      name: "VigilSDK", dependencies: ["VigilWire"], path: "sdk/swift/Sources/VigilSDK",
      swiftSettings: strict),
    .target(
      name: "VigilServerWire", path: "sdk/swift/Sources/VigilServerWire", swiftSettings: strict),
    // refuses a build of VigilServer without the trait, in words that name it
    .target(
      name: "VigilServerTrait", path: "sdk/swift-server/Sources/VigilServerTrait",
      swiftSettings: strict),
    .target(
      name: "VigilServer",
      dependencies: [
        "VigilServerTrait", "VigilServerWire",
        .product(
          name: "Logging", package: "swift-log", condition: .when(traits: ["Server"])),
        .product(
          name: "Tracing", package: "swift-distributed-tracing",
          condition: .when(traits: ["Server"])),
        .product(
          name: "AsyncHTTPClient", package: "async-http-client",
          condition: .when(traits: ["Server"])),
        .product(
          name: "NIOCore", package: "swift-nio", condition: .when(traits: ["Server"])),
        .product(
          name: "NIOHTTP1", package: "swift-nio", condition: .when(traits: ["Server"])),
      ],
      path: "sdk/swift-server/Sources/VigilServer", swiftSettings: strict),
  ]
)
