// swift-tools-version: 6.2
// vigil's own programs that its gate (one-gate.json) and its release run: RunGateChecks, the checks no compiler or
// formatter holds: those of server/SPEC.md section 7 over the server's sources and its manifest, and the
// repository's (section 8) over the files git lists; ShellCheckTestdata; GenerateAPI, which writes the SDKs' API from
// sdk/swift/Schema with OneRPC; and ReleaseSmoke, which builds the release binary and runs it. Its own package, so
// neither the server's build nor its test binary links swift-syntax or OneRPC.
import PackageDescription

let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .strictMemorySafety(),
]

let processRunner: Target.Dependency = .product(
  name: "ProcessRunner", package: "process-runner")

let package = Package(
  name: "vigil-checks",
  platforms: [.macOS(.v26)],
  dependencies: [
    // the release that parses the Swift of the toolchain the gate runs (6.4)
    .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "604.0.0"),
    // writes both sides of the SDKs' API from one schema
    .package(url: "https://github.com/at-least/one-rpc.git", exact: "0.29.0"),
    // starts the programs they run, and ends each with all it started
    .package(url: "https://github.com/at-least/process-runner.git", exact: "0.11.0"),
  ],
  targets: [
    // what is read of the release binary and its journal, from what the tools and the server print
    .target(name: "ReleaseCheck", dependencies: [processRunner], swiftSettings: strict),
    .executableTarget(
      name: "ReleaseSmoke", dependencies: [processRunner, "ReleaseCheck"], swiftSettings: strict),
    // the one list of the checkout's files, which RunGateChecks and ShellCheckTestdata read
    .target(name: "ListedFiles", dependencies: [processRunner], swiftSettings: strict),
    // the one way a test here comes to a folder, and to a git that writes in it
    .target(name: "TestFolder", dependencies: [processRunner], swiftSettings: strict),
    .executableTarget(
      name: "ShellCheckTestdata", dependencies: ["ListedFiles", processRunner],
      swiftSettings: strict),
    .testTarget(
      name: "ShellCheckTestdataTests",
      dependencies: [processRunner, "ShellCheckTestdata", "TestFolder"],
      swiftSettings: strict),
    // the scripts of server/testdata and of sdk/testdata that write a recording, with stand-ins for the tools they ask
    .testTarget(
      name: "RecordingScriptsTests", dependencies: [processRunner, "TestFolder"],
      swiftSettings: strict),
    .testTarget(
      name: "ReleaseSmokeTests", dependencies: [processRunner, "ReleaseSmoke", "TestFolder"],
      swiftSettings: strict),
    // the root's package, as an app and a server that take it by its git URL meet it
    .testTarget(
      name: "RootPackageTests", dependencies: [processRunner, "TestFolder"], swiftSettings: strict),
    .testTarget(
      name: "ReleaseCheckTests", dependencies: [processRunner, "ReleaseCheck"],
      swiftSettings: strict),
    .target(
      name: "GateChecks",
      dependencies: [
        .product(name: "SwiftSyntax", package: "swift-syntax"),
        .product(name: "SwiftParser", package: "swift-syntax"),
      ],
      swiftSettings: strict),
    .executableTarget(
      name: "RunGateChecks", dependencies: ["GateChecks", "ListedFiles", processRunner],
      swiftSettings: strict),
    .testTarget(
      name: "RunGateChecksTests",
      dependencies: ["GateChecks", processRunner, "RunGateChecks", "TestFolder"],
      swiftSettings: strict),
    .testTarget(name: "GateChecksTests", dependencies: ["GateChecks"], swiftSettings: strict),
    .executableTarget(
      name: "GenerateAPI", dependencies: [.product(name: "OneRPC", package: "one-rpc")],
      swiftSettings: strict),
    .testTarget(
      name: "GenerateAPITests",
      dependencies: ["GenerateAPI", .product(name: "OneRPC", package: "one-rpc")],
      swiftSettings: strict),
  ]
)
