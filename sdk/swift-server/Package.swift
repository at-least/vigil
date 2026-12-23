// swift-tools-version: 6.2
// VigilServer, vigil's SDK for a server in Swift: a swift-log LogHandler and a swift-distributed-tracing Tracer that send
// what the server logs and the spans its libraries make. A server takes it by the root Package.swift, which builds the same
// sources. This package runs its tests, on Linux too, where the root's VigilSDK does not build, and gives it to
// server/Package.swift, which takes it by its path. SwiftPM knows such a package by its folder's name, and refuses one of
// the name of the folder that takes it, so the folder is not `server`.
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

let package = Package(
  name: "VigilServer",
  platforms: [.macOS(.v15)],
  products: [.library(name: "VigilServer", targets: ["VigilServer"])],
  // the root Package.swift's, by which VigilServerTrait refuses a build of VigilServer without its packages: on by
  // default here, where they are always taken. It is a trait and no `.define("Server")` in that target's settings, as
  // the gate has every Swift target built with the standard settings alone
  traits: [.trait(name: "Server"), .default(enabledTraits: ["Server"])],
  dependencies: [
    // VigilServerWire, the servers' API
    .package(path: "../swift"),
    // each by a floor, as a library that pins one version refuses every server that has another: the floor is the version
    // server/Package.swift pins, which the acceptance tests run the SDK on. The root Package.swift asks for the same
    .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
    .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.8.0"),
    // the Swift Server Workgroup's client: URLSession on Linux is a separate implementation over libcurl
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
    // AsyncHTTPClient's own base, in every build that has it: named for the types of its requests and answers
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
  ],
  targets: [
    .target(
      name: "VigilServerTrait",
      swiftSettings: strict + [.treatWarning("ExplicitSendable", as: .error)]),
    .target(
      name: "VigilServer",
      dependencies: [
        "VigilServerTrait", .product(name: "VigilServerWire", package: "swift"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "Tracing", package: "swift-distributed-tracing"),
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
      ],
      swiftSettings: strict + [.treatWarning("ExplicitSendable", as: .error)]),
    .testTarget(
      name: "VigilServerTests",
      dependencies: [
        "VigilServer", .product(name: "VigilServerWire", package: "swift"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "Tracing", package: "swift-distributed-tracing"),
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
      ],
      swiftSettings: strict),
  ]
)
