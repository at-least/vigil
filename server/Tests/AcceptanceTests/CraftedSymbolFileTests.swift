import CraftedInputs
import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

private struct ReadLine: Decodable {
  var msg: String
  var report: Int64?
  var reason: String?
  var unreadableFiles: [String]?
  var refusedNames: [String]?

  enum CodingKeys: String, CodingKey {
    case msg, report, reason
    case unreadableFiles = "unreadable_files"
    case refusedNames = "refused_names"
  }
}

/// The journal's lines of the reports the worker read, since `serve` started, whatever came of each read: waits for
/// `count` of them, as a report's line comes after its read is stored.
private func reads(_ server: Server, _ count: Int) async throws -> [ReadLine] {
  try await waitForJournal(server, #""report":"#, count: count)
  return try server.journal().map { try JSONDecoder().decode(ReadLine.self, from: Data($0.utf8)) }
    .filter { $0.msg.hasPrefix("worker: ") && $0.report != nil }
}

/// Each read as `<message> <report>`.
private func said(_ reads: [ReadLine]) -> [String] {
  reads.map { "\($0.msg) \($0.report.map(String.init) ?? "")" }
}

/// What came of a report whose symbol file was built to hold the worker, and of the reports after it.
private struct WhatCameOfIt {
  var read: AnsweredReport
  var line: ReadLine
  /// The worker's reads once a second report, of another project, was sent, then those since the server was started
  /// again on the same folder and a third was sent.
  var reads: [String]
  var readsSinceTheRestart: [String]
}

/// Sends `crash`, whose frames name the uploaded `file`, then a report of another project, and starts the server again on
/// what it stored for a third. Each send waits until its report is read, so a file that holds the worker ends the test.
private func send(_ crash: (Int32) -> API.AndroidExit, naming file: Data) async throws
  -> WhatCameOfIt
{
  try await withFolder { folder in
    var (shop, came) = try await withServer(in: folder) { server in
      let shop = try await createProject(server, "shop")
      let other = try await createProject(server, "other")
      let ci = try await createToken(server, "release-step", scope: "ci")
      let token = try await createToken(server, "daily-agent")
      let upload = try await uploadSymbolFile(server, ci: ci, project: "shop", file)
      try #require(upload.status == 200)

      try await send(server, key: shop, [crash(1)])
      let read = try await answeredReport(server, token: token, 1)
      let line = try #require(try await reads(server, 1).first)

      try await send(server, key: other, [javaCrash(pid: 2, message: "x")])
      return (
        shop,
        WhatCameOfIt(
          read: read, line: line, reads: said(try await reads(server, 2)), readsSinceTheRestart: [])
      )
    }
    came.readsSinceTheRestart = try await withServer(in: folder) { server in
      try await waitForTheStartPasses(server)
      try await send(server, key: shop, [javaCrash(pid: 3, message: "x")])
      return said(try await reads(server, 1))
    }
    return came
  }
}

/// A library whose first function has a C++ name of 400 bytes that a walk of its shared parts would visit 2^28 times: it
/// is shown as the library holds it, cut as any long name is, and said in the journal's line with why; the library's
/// other function is shown by its name. The library and the crash in it are held to the code that makes them by
/// `theCraftedFixturesAreWhatTheCodeMakes`.
@Test func aLibraryWhoseOneNameIsPastItsBudgetIsReadAndHoldsNoOtherReport() async throws {
  let library = try fixture("crafted/shared-closures.so")
  let trace = try fixture("crafted/shared-closures-tombstone.pb")
  func crash(pid: Int32) -> API.AndroidExit { exitRecord(reason: 5, pid: pid, trace: trace) }
  let came = try await send(crash, naming: library)
  #expect(came.read.frames.count == 2)
  let first = try #require(came.read.frames.first)
  #expect(first.contains("_Z1fNUlvE_ENUlS_S_E_ENUlS0_S0_E_E"))
  let last = try #require(came.read.frames.last)
  #expect(last.contains("next()"))
  #expect(came.line.unreadableFiles == nil)
  let refused = try #require(came.line.refusedNames)
  #expect(refused.count == 1)
  let said = try #require(refused.first)
  let buildID = String(repeating: "eb", count: 20)
  #expect(said.hasPrefix("elf \(buildID): 1, first _Z1fNUlvE_ENUlS_S_E_E"), "\(said)")
  #expect(said.hasSuffix("…: takes more work than a name's budget"), "\(said)")
  #expect(came.reads == ["worker: symbolicated 1", "worker: symbolicated 2"])
  #expect(came.readsSinceTheRestart == ["worker: symbolicated 3"])
}

private let mapID = String(repeating: "ab", count: 32)

/// An R8 mapping of `mapID`'s build, of `records`.
private func mapping(_ records: String) -> Data {
  Data("# pg_map_id: \(mapID)\n\(records)".utf8)
}

/// A Java crash of one frame, at the first line of `a.a` in `mapID`'s build.
private func obfuscatedCrash(pid: Int32) -> API.AndroidExit {
  exitRecord(
    reason: 4, pid: pid, javaStackTrace: "java.lang.Error: x\n\tat a.a(r8-map-id-\(mapID):1)\n")
}

/// Why the line says the mapping, the one file it names, was past its budget.
private func whyPastItsBudget(_ line: ReadLine) throws -> Substring {
  let files = try #require(line.unreadableFiles)
  let start = "r8Mapping \(mapID): past its budget: "
  try #require(files.count == 1)
  try #require(files[0].hasPrefix(start), "\(files)")
  return files[0].dropFirst(start.count)
}

/// A mapping of 2 MB whose one frame becomes 1,024 calls inlined into one another, of 4 MB each: it is unreadable, with
/// the budget it passed, and the report is stored.
@Test func aMappingWhoseFramesPassTheBudgetIsUnreadableAndHoldsNoOtherReport() async throws {
  let file = mapping(
    String(repeating: "A", count: 2_000_000) + " -> a:\n"
      + String(repeating: "    1:1:void m():1:1 -> a\n", count: 1_024))
  let came = try await send(obfuscatedCrash, naming: file)
  #expect(came.read.isRead)
  #expect(came.read.frames.count == 1)
  let why = try whyPastItsBudget(came.line)
  #expect(
    why.wholeMatch(
      of:
        /looking up the report's frames takes more than \d+ bytes, more than the lookups of any report may hold/
    ) != nil, "\(why)")
  #expect(came.reads == ["worker: symbolicated 1", "worker: symbolicated 2"])
  #expect(came.readsSinceTheRestart == ["worker: symbolicated 3"])
}

/// A mapping whose parse is past its budget, of headers that each take a decoder of JSON: the same.
@Test func aMappingWhoseParsePassesTheBudgetIsUnreadableAndHoldsNoOtherReport() async throws {
  let file = Data(Crafted.mappingOfEmptyHeaders(count: 300_000, mapID: mapID))
  let came = try await send(obfuscatedCrash, naming: file)
  #expect(came.read.isRead)
  #expect(came.read.frames.count == 1)
  let why = try whyPastItsBudget(came.line)
  #expect(
    why.wholeMatch(
      of: /reading it takes more than \d+ steps, more than an input of its size needs/
    ) != nil, "\(why)")
  #expect(came.reads == ["worker: symbolicated 1", "worker: symbolicated 2"])
  #expect(came.readsSinceTheRestart == ["worker: symbolicated 3"])
}

/// A file that is past what a report's may hold leaves it unread by its size: it is not read, which the size of this one, of
/// 1 TiB, would not let end.
@Test func aSymbolFilePastWhatAReportsMayHoldIsNotRead() async throws {
  try await withServer { server in
    let shop = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let upload = try await uploadSymbolFile(
      server, ci: ci, project: "shop", mapping("A -> a:\n    void m() -> a\n"))
    try #require(upload.status == 200)
    // the disk holds none of the bytes the file is made longer by
    let stored = try FileHandle(forWritingTo: try theSymbolFile(in: server.folder))
    try stored.truncate(atOffset: 1 << 40)
    try stored.close()

    try await send(server, key: shop, [obfuscatedCrash(pid: 1)])
    try await send(server, key: shop, [javaCrash(pid: 2, message: "x")])
    let reads = try await reads(server, 2)
    #expect(said(reads) == ["worker: not read 1", "worker: symbolicated 2"])
    #expect(reads.first?.reason == "tooMuchWork")
  }
}

/// The sizes of a report's symbol files count together: two of 300 MiB, each under what they may hold (`maxBytes` in Budget) and
/// past it with the other, leave it unread, and neither is read to find that out, which the server's memory would show.
@Test func symbolFilesPastWhatAReportsMayHoldTogetherAreNotRead() async throws {
  let size = 300 << 20
  try await withServer { server in
    let shop = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let ids = ["ab", "cd"].map { String(repeating: $0, count: 32) }
    for id in ids {
      let upload = try await uploadSymbolFile(
        server, ci: ci, project: "shop", mappingNamed(id, "A -> a:\n    void m() -> a\n"))
      try #require(upload.status == 200)
    }
    let files = try blobFiles(server).filter { $0.hasPrefix("symbols/") }
    try #require(files.count == ids.count, "\(files)")
    for file in files {
      // the disk holds none of the bytes the file is made longer by
      let stored = try FileHandle(
        forWritingTo: server.folder.appending(path: "blobs/\(file)"))
      try stored.truncate(atOffset: UInt64(size))
      try stored.close()
    }
    let frames = ids.map { "\tat a.a(r8-map-id-\($0):1)\n" }.joined()
    try await send(
      server, key: shop,
      [exitRecord(reason: 4, pid: 1, javaStackTrace: "java.lang.Error: x\n\(frames)")])
    let reads = try await reads(server, 1)
    #expect(said(reads) == ["worker: not read 1"])
    #expect(reads.first?.reason == "tooMuchWork")
    #if os(Linux)
      #expect(try server.peakMemory() < size)
    #endif
  }
}
