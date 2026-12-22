// swift-tools-version: 6.2
// VigilServer, vigil's SDK for a server in Swift: a swift-log LogHandler and a swift-distributed-tracing Tracer that send
// what the server logs and the spans its libraries make. Its own package: the root Package.swift is the apps' SDK, which
// takes no package. SwiftPM knows it by its folder's name, so the folder is not `server`, which a project's own server is.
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
  dependencies: [
    // VigilServerWire, the servers' API
    .package(path: "../swift"),
    // each by a floor, as a library that pins one version refuses every server that has another: the floor is the version
    // server/Package.swift pins, which the acceptance tests run the SDK on
    .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
    .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.8.0"),
    // the Swift Server Workgroup's client: URLSession on Linux is a separate implementation over libcurl
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
    // AsyncHTTPClient's own base, in every build that has it: named for the types of its requests and answers
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
  ],
  targets: [
    .target(
      name: "VigilServer",
      dependencies: [
        .product(name: "VigilServerWire", package: "swift"),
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
