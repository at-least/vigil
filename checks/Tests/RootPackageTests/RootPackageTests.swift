import Foundation
import ProcessRunner
import TestFolder
import Testing

// The root Package.swift as those who take it meet it: a git repository of the files here, at a commit, taken by a package
// of its own. Neither resolves nor builds anything from the network, as neither enables the trait Server.

/// The repository's root.
private let here = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent()

private struct Resolved: Decodable {
  struct Pin: Decodable {
    var identity: String
  }
  var pins: [Pin]
}

/// Runs `body` with the path of a package, made in a folder of its own, that takes `product` of this repository without the
/// trait and imports it, with that of an empty cache for SwiftPM, and with the environment SwiftPM is run in, whose
/// temporary folder is in the test's: it leaves its lock files there. The folder is deleted after.
private func withoutTheTrait<Found>(
  _ product: String,
  _ body: (_ package: String, _ cache: String, _ environment: ProgramEnvironment) throws -> Found
) throws -> Found {
  try withFolder { folder in try withoutTheTrait(product, in: folder, body) }
}

private func withoutTheTrait<Found>(
  _ product: String, in folder: URL,
  _ body: (_ package: String, _ cache: String, _ environment: ProgramEnvironment) throws -> Found
) throws -> Found {
  // what the root's targets are built from
  let vigil = folder.appending(path: "vigil")
  for path in ["Package.swift", "sdk/swift/Sources", "sdk/swift-server/Sources"] {
    let copy = vigil.appending(path: path)
    try FileManager.default.createDirectory(
      at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: here.appending(path: path), to: copy)
  }
  try git(["init", "-q"], in: vigil)
  try git(["add", "-A"], in: vigil)
  try git(["commit", "-q", "-m", "the root's package"], in: vigil)
  let commit = try git(["rev-parse", "HEAD"], in: vigil)

  let package = folder.appending(path: "taker")
  let sources = package.appending(path: "Sources/Taker")
  try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
  try Data("import \(product)\n".utf8).write(to: sources.appending(path: "Taker.swift"))
  let manifest = """
    // swift-tools-version: 6.2
    import PackageDescription

    let package = Package(
      name: "taker", platforms: [.iOS(.v18), .macOS(.v15)],
      dependencies: [.package(url: "\(vigil.absoluteString)", revision: "\(commit)")],
      targets: [
        .target(name: "Taker", dependencies: [.product(name: "\(product)", package: "vigil")])
      ])

    """
  try Data(manifest.utf8).write(to: package.appending(path: "Package.swift"))
  let temporary = folder.appending(path: "temporary")
  try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
  return try body(
    package.path, folder.appending(path: "cache").path,
    environmentOfATestsGit(adding: ["TMPDIR": temporary.path]))
}

/// Each package more would be fetched, and pinned, by every app that takes vigil's SDK.
@Test func anAppThatTakesThisRepositoryPinsItAlone() throws {
  let pins = try withoutTheTrait("VigilSDK") { package, cache, environment in
    _ = try answer(
      ["swift", "package", "--package-path", package, "--cache-path", cache, "resolve"],
      environment: environment)
    let resolved = try Data(contentsOf: URL(fileURLWithPath: "\(package)/Package.resolved"))
    return try JSONDecoder().decode(Resolved.self, from: resolved).pins.map(\.identity)
  }
  #expect(
    pins == ["vigil"],
    """
    in the root Package.swift, a product of a package without condition: .when(traits: ["Server"]) is every app's, and \
    so is each product under a trait that is enabled by default
    """
  )
}

/// The first error is the one its reader mends, and `no such module` names no trait. DESIGN.md gives the same line, and
/// one-gate.json the same command, by which the gate builds the root's package on the versions the SDK is tested on.
@Test func aServerThatForgotTheTraitIsToldTheLineToWrite() throws {
  let (end, log) = try withoutTheTrait("VigilServer") { package, cache, environment in
    try attemptInOneLog(
      ["swift", "build", "--package-path", package, "--cache-path", cache], environment: environment
    )
  }
  #expect(end == .exited(1), "swift build ended with \(end)")
  let line =
    #".package(url: "https://github.com/at-least/vigil", exact: "<version>", traits: ["Server"])"#
  let command =
    "cp sdk/swift-server/Package.resolved Package.resolved && swift build --target VigilServer --traits Server"
  // an app that chose this product and a build at the repository's own root end at the same error
  #expect(
    log.contains(
      "In your Package.swift write: \(line) for a server; an app takes the product VigilSDK instead; in vigil's own "
        + "repository, build with: \(command)"), "\(log)")
  #expect(!log.contains("no such module"), "\(log)")
  let design = try String(contentsOf: here.appending(path: "DESIGN.md"), encoding: .utf8)
  #expect(design.contains(line), "DESIGN.md, A server's setup, gives another line")
  let gate = try String(contentsOf: here.appending(path: "one-gate.json"), encoding: .utf8)
  #expect(gate.contains("\"\(command)\""), "one-gate.json's root-build runs another command")
}
