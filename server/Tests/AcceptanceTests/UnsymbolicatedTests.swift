import CraftedInputs
import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// A second R8 map id, of a build whose mapping a test leaves out.
let otherMapID = "7d1e0f4b9a3c5e6f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f7"

/// A crash in R8-processed code of the build whose mapping is `mapID`: `a.b.c`, which that mapping names.
func obfuscatedCrash(pid: Int32, mapID: String) -> API.AndroidExit {
  exitRecord(
    reason: 4, pid: pid,
    javaStackTrace: "java.lang.IllegalStateException: x\n\tat a.b.c(r8-map-id-\(mapID):1)\n")
}

func cartMapping(_ mapID: String) -> Data {
  mappingNamed(mapID, "com.example.Cart -> a.b:\n    1:1:void load():42:42 -> c\n")
}

/// Each group of the shop as `<id>:<events>`, over every kept day.
func groupEvents(_ server: Server, token: String) async throws -> [String] {
  try await groups(server, token: token, from: runStartMilliseconds - 86_400_000).map {
    "\($0.id):\($0.events)"
  }
}

@Test func aJavaCrashBeforeItsMappingArrivesIsNoGroupOfItsOwn() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let agent = try await createToken(server, "daily-agent")
    try await send(server, key: key, [obfuscatedCrash(pid: 1, mapID: anrMapID)])
    #expect(try await groupEvents(server, token: agent) == [])
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "shop", cartMapping(anrMapID)).status
        == 200)
    try await send(
      server, key: key,
      [obfuscatedCrash(pid: 2, mapID: anrMapID), obfuscatedCrash(pid: 3, mapID: anrMapID)])
    #expect(try await groupEvents(server, token: agent) == ["1:2"])
  }
}

/// The recorded MetricKit crash as the release `version` (its build the same unless given) wrote it, the `number`-th
/// of its kind; sent by a launch that lists no binary of the app's, every frame of it is the platform's.
func platformCrash(_ number: Int, version: String, build: String? = nil) throws -> String {
  let build = build ?? version
  let payload = String(decoding: try fixture("ios/crash-diagnostic.json"), as: UTF8.self)
    .replacing(#""appVersion" : "1.0""#, with: #""appVersion" : "\#(version)""#)
    .replacing(#""appBuildVersion" : "7""#, with: #""appBuildVersion" : "\#(build)""#)
  guard payload.contains(#""appBuildVersion" : "\#(build)""#) else {
    throw HarnessError(description: "the recorded payload names no build 7 to replace")
  }
  return payload + String(repeating: " ", count: number)
}

@Test func aSymbolFileUnderTheIdOfABinaryTheAppDoesNotShipRenamesNoFrame() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let agent = try await createToken(server, "daily-agent")
    // the launch lists no binary, so every frame of the recorded crash is the platform's
    try await send(server, key: key, diagnostics: [try platformCrash(1, version: "1.4.0")])
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "shop", fixture("ios/MXProbe.dwarf"))
        .status == 200)
    try await send(server, key: key, diagnostics: [try platformCrash(2, version: "1.4.0")])
    #expect(try await groupEvents(server, token: agent) == ["1:2"])
    let lacked = try await answeredReport(server, token: agent, 2).lacked
    #expect(!lacked.isEmpty)
    let present = lacked.filter { $0?.hasSuffix(" missing") != true }
    #expect(present == [])
  }
}

@Test func aDiagnosticALaterBuildSendsIsGroupedByItsOwnBuildsBinaries() async throws {
  try await withServer { server in
    let key = try await createProject(server, "probe")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let agent = try await createToken(server, "daily-agent")
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "probe", fixture("ios/MXProbe.dwarf"))
        .status == 200)
    let uuid = try #require(UUID(uuidString: mxProbe))
    let first = API.Platform.ios(executableUUID: uuid, appBinaries: ["MXProbe"])
    // the next build renamed its executable, and its first launch sends the crash that ended the build before it
    let second = API.Platform.ios(executableUUID: UUID(), appBinaries: ["Probe"])
    for (number, launch) in [(1, (first, "1.0", "7")), (2, (second, "2.0", "8"))] {
      let batch = try appBatch(
        [appDiagnostic(try platformCrash(number, version: "1.0", build: "7"))],
        launch: appLaunch(version: launch.1, build: launch.2, platform: launch.0))
      #expect(try await sendAppBatch(server, key: key, batch).status == 200)
    }
    try await waitForTheWorker(server)
    let groups = try await groups(server, token: agent, "probe", service: "ios")
    #expect(groups.map(\.events) == [2])
  }
}

/// A crash whose frames lack their symbol file is in no group, and ends its launch all the same; its report names the file and
/// keeps its body.
@Test func anUnsymbolicatedCrashIsCountedAndItsReportNamesItsFile() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await send(server, key: key, [obfuscatedCrash(pid: 1, mapID: otherMapID)])
    #expect(try await groupEvents(server, token: agent) == [])
    #expect(try launchCounts(server) == (0, 1))
    let report = try await answeredReport(server, token: agent, 1)
    #expect(report.outcome == "crash")
    #expect(report.frames == ["a.b.c (r8:1)"])
    #expect(report.lacked == ["\(otherMapID) missing"])
    #expect(report.body != nil)
  }
}

@Test func anErrorNoSymbolFileNamesIsAStatusLineForAWeek() async throws {
  try await withFolder { folder in
    let agent = try await withServer(in: folder) { server in
      let key = try await createProject(server, "shop")
      let agent = try await createToken(server, "daily-agent")
      try await send(server, key: key, [javaCrash(pid: 1, message: "x")])
      #expect(try await status(server, token: agent).standing.isEmpty)
      // a library whose file was never uploaded crashes once: its app's launch named no file, so its error tells
      try await send(server, key: key, [try nativeCrash(pid: 2)])
      let standing = try await status(server, token: agent).standing
      #expect(standing.map(\.line) == ["unsymbolicated", "noSymbolFile"])
      let told = try #require(standing.first)
      #expect(told.project == "shop")
      #expect(told.service == "android")
      #expect(told.words.hasPrefix("in no group: 1 error of the last 7 days, "), "\(told.words)")
      #expect(
        told.words.contains("vigil report --id 2, the newest, names the files"), "\(told.words)")
      return agent
    }
    try await withServer(in: folder, clockOffsetSeconds: 8 * daySeconds) { server in
      let later = try await status(server, token: agent).standing.map(\.line)
      #expect(later == ["staleSignal", "noSymbolFile"])
    }
  }
}

/// A file that was there and could not be read is no missing one: `status` names the newest error in no group, and the `report`
/// tool says of each file whether it was missing or could not be read.
@Test func statusLeadsToWhyAnUploadedFileNamedNothing() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    // headers that each take a decoder of JSON: more steps than a mapping of its size may take
    let costly = Data(Crafted.mappingOfEmptyHeaders(count: 300_000, mapID: otherMapID))
    let uploaded = try await uploadSymbolFile(server, ci: ci, project: "shop", costly)
    try #require(uploaded.status == 200)
    try await send(server, key: key, (1...2).map { obfuscatedCrash(pid: $0, mapID: otherMapID) })
    let standing = try await status(server, token: agent).standing
    #expect(standing.map(\.line) == ["unsymbolicated"])
    #expect(standing.first?.words.contains("vigil report --id 2, the newest") == true)
    #expect(
      try await answeredReport(server, token: agent, 2).lacked == ["\(otherMapID) past_its_budget"])
  }
}

/// The debug ids that a release's launches named and no file was uploaded of are a line of the status, with the two ways out.
@Test func aReleasesMissingSymbolFileIsAStatusLineUntilItIsUploaded() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let launch = appLaunch(platform: .android(r8MapID: otherMapID))
    #expect(
      try await sendAppBatch(server, key: key, appBatch([], launch: launch)).status == 200)
    let standing = try await status(server, token: agent).standing
    #expect(standing.map(\.line) == ["noSymbolFile"])
    let told = try #require(standing.first)
    #expect(told.names == "r8Mapping \(otherMapID)")
    for words in [
      "/api/v1/symbols?project=shop", "vigil-admin binary declare shop <the binary's file name>",
    ] {
      #expect(told.words.contains(words), "\(told.words)")
    }
    #expect(
      try await uploadSymbolFile(server, ci: ci, project: "shop", cartMapping(otherMapID)).status
        == 200)
    #expect(try await status(server, token: agent).standing.isEmpty)
  }
}
