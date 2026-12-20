import Foundation
import OneRPC

/// The SDKs' API: sdk/swift/Schema/v1's schema, written as VigilWire's types (which the Swift SDK and the server
/// compile), VigilWireServer's handlers (which the server's HTTP target takes) and the Android SDK's Kotlin.
func config() -> Config {
  Config(
    version: "v1", module: "VigilWire",
    kotlin: Kotlin(
      sourceRoot: "../android/src/main/java/", package: "vigil.sdk.api", visibility: .internal),
    typeScript: nil, server: Server(sourceRoot: "Sources/"))
}

/// The servers' API: sdk/swift/Schema/server-v1's schema, written as VigilServerWire's types, which the servers' SDK and
/// the server compile, and VigilServerWireServer's handlers. Apart from the apps', so neither SDK of an app holds it.
func serversConfig() -> Config {
  Config(
    version: "server-v1", module: "VigilServerWire", kotlin: nil, typeScript: nil,
    server: Server(sourceRoot: "Sources/"))
}

/// The Swift SDK's package, sdk/swift, the root every path of the config follows from. A function: a global of
/// main.swift is not initialized when the test imports it.
func root() -> URL {
  URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("sdk/swift")
}

generateMain([config(), serversConfig()], root: root())
