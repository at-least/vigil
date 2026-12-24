import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 4 (`batch_launches`) says what a launch is kept with, and that it is stored once for its batch: a batch
// crafted at its full size, as many reports as it is kept with beside a launch as long as it holds, is held to the bytes and
// the processor's time it takes.

/// As many reports as a batch is kept with (`maxReportsPerBatch` in Ingest).
private let maxReportsKept = 100

/// As many of an app's binaries as a launch is kept with (`maxAppBinaries` in Ingest).
private let maxAppBinariesKept = 500

/// As many of an app's binaries as are kept, their names each as long as a file's may be.
private let longestBinaries = (0..<maxAppBinariesKept).map {
  "\(1_000 + $0)" + String(repeating: "b", count: 251)
}

/// A batch of `batchLimitBytes`: the launch of the release `2` with its texts and its list of binaries, then as many of
/// `record`, given their place, as there is room for and `most` allows, each a report.
private func fullBatch(
  deviceText: String, binaries: [String], most: Int = .max, record: (Int) -> String
) -> (body: Data, reports: Int) {
  var body = Data(
    """
    {"batchID":"\(UUID().uuidString.lowercased())","launchStart":false,"launch":{"installID":\
    "\(UUID().uuidString.lowercased())","version":"2","build":"2","environment":"production",\
    "osVersion":"\(deviceText)","deviceModel":"\(deviceText)","platform":{"ios":{"executableUUID":\
    "\(UUID().uuidString.lowercased())","appBinaries":["\(binaries.joined(separator: #"",""#))"]}},\
    "sampled":true,"rate":1,"threshold":"error"},"records":[
    """.utf8)
  let tail = Data("]}".utf8)
  var reports = 0
  while reports < most {
    let next = Data(((reports == 0 ? "" : ",") + record(reports)).utf8)
    guard body.count + next.count + tail.count <= batchLimitBytes else { break }
    body += next
    reports += 1
  }
  return (body + tail, reports)
}

/// The bytes the server's database and its log are on the disk.
private func databaseBytes(_ server: Server) throws -> Int {
  try ["vigil.db", "vigil.db-wal"].map {
    try #require(
      try server.folder.appending(path: $0).resourceValues(forKeys: [.fileSizeKey]).fileSize)
  }.reduce(0, +)
}

/// Half of the batch is its launch, and the rest some thousands of exit records of 640 bytes, every other one of another
/// release than the launch's: those that the batch is kept with are stored, and the others counted.
@Test func aFullBatchOfReportsWritesItsLaunchOnce() async throws {
  try await withFolder { folder in
    try await withServer(in: folder, environment: ["WORKER_OFF=1"]) { server in
      let key = try await createProject(server, "shop")
      let leftOut = (0..<150_000).map { "\(100_000 + $0)" }
      let description = String(repeating: "x", count: 500)
      let (body, reports) = fullBatch(
        deviceText: String(repeating: "d", count: 500_000), binaries: longestBinaries + leftOut
      ) { place in
        let release =
          place.isMultiple(of: 2) ? "" : #""releaseVersion":"1","releaseBuild":"1","#
        return """
          {"androidExit":{\(release)"reason":4,"status":0,"importance":100,"pssKB":0,"rssKB":0,\
          "at":\(runStartMilliseconds),"description":"\(description)","processName":"","pid":\(place)}}
          """
      }
      let (bytes, time) = (try databaseBytes(server), try server.processorTime())
      let answer = try await sendRecords(server, key: key, body, gzipped: true)
      #expect(answer.status == 200, "\(String(decoding: answer.body.prefix(400), as: UTF8.self))")
      let written = try databaseBytes(server) - bytes
      let took = try server.processorTime() - time
      let stored = try server.journal().first { $0.contains(#""msg":"ingest: stored""#) } ?? ""
      #expect(stored.contains(#""reports":\#(maxReportsKept),"#), "\(stored)")
      #expect(stored.contains(#""unreadable":\#(reports - maxReportsKept)"#), "\(stored)")
      #expect(stored.contains(#""app_binaries_left_out":\#(leftOut.count),"#), "\(stored)")
      #expect(stored.contains(#""device_texts_cut":2,"#), "\(stored)")
      // the list of binaries is stored for the batch and for each release, and once a report it would be 12 MB
      #expect(written < batchLimitBytes / 2, "\(written)")
      #expect(took < .seconds(10), "\(took)")
    }
  }
}

/// Batches as many as bring some thousands of reports. Every other report is a crash in four of the app's own binaries, each of a build of its own no symbol file was uploaded
/// for, and between them stands one crash of the system's, sent again and again: what the worker writes and reads for a
/// report does not grow with those before it, nor with its launch. What it writes in place of what it wrote before is not in
/// the bytes, as the log is written over: the processor's time holds that.
@Test func aFullBatchOfCrashesIsReadInWhatItsFramesTake() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let padding = String(repeating: "x", count: 900)
    func crash(_ place: Int) -> String {
      let binaries =
        place.isMultiple(of: 2)
        ? longestBinaries.suffix(4).map { ($0, UUID().uuidString) }
        : [("UIKitCore", "3AA44474-DC71-3F3C-ADED-94C8DB9FBBBB")]
      let frames = binaries.reduce("") { called, binary in
        #"{"binaryUUID":"\#(binary.1)","binaryName":"\#(binary.0)","offsetIntoBinaryTextSegment":1,"#
          + #""subFrames":[\#(called)]}"#
      }
      let payload =
        #"{"timeStampBegin":"\#(place.isMultiple(of: 2) ? "" : padding)","timeStampEnd":"\#(place)","#
        + #""crashDiagnostics":[{"diagnosticMetaData":{"signal":11},"callStackTree":"#
        + #"{"callStacks":[{"threadAttributed":true,"callStackRootFrames":[\#(frames)]}]}}]}"#
      let escaped = payload.unicodeScalars.map { $0 == "\"" ? "\\\"" : String($0) }.joined()
      return #"{"metricKitDiagnostic":{"payloadJSON":"\#(escaped)"}}"#
    }
    let (bytes, time) = (try databaseBytes(server), try server.processorTime())
    let batches = 30
    let reports = batches * maxReportsKept
    for sent in 0..<batches {
      let (body, held) = fullBatch(
        deviceText: "1", binaries: longestBinaries, most: maxReportsKept
      ) { crash(sent * maxReportsKept + $0) }
      #expect(held == maxReportsKept)
      let answer = try await sendRecords(server, key: key, body, gzipped: true)
      #expect(answer.status == 200, "\(String(decoding: answer.body.prefix(400), as: UTF8.self))")
    }
    // some thousands of reports, each read in milliseconds and flushed to the disk twice, which other work on the machine
    // makes many times slower
    for _ in 0..<15 where try await !becomesTrue({ try backlog(server).waiting == 0 }) {}
    #expect(try backlog(server).waiting == 0)
    let written = try databaseBytes(server) - bytes
    let took = try server.processorTime() - time
    let read = try server.journal().count { $0.contains(#""msg":"worker: symbolicated""#) }
    #expect(read == reports)
    // of each crash of the app's own, the files it lacked with the names of their binaries, 1 KB of names, are in a row and
    // again in that row's key: 22.5 MB were written, 4.3 batches at the limit
    #expect(written < 5 * batchLimitBytes, "\(written)")
    #expect(took < .seconds(20), "\(took)")
  }
}
