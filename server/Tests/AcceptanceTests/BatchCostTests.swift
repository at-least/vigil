import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 4 (`batch_launches`) says what a launch is kept with, and that it is stored once for its batch: a batch
// crafted at its full size, as many reports as it holds beside a launch as long as it holds, is held to the bytes and the
// processor's time it takes.

/// As many of an app's binaries as a launch is kept with (`maxAppBinaries` in Ingest).
private let maxAppBinariesKept = 500

/// As many of an app's binaries as are kept, their names each as long as a file's may be.
private let longestBinaries = (0..<maxAppBinariesKept).map {
  "\(1_000 + $0)" + String(repeating: "b", count: 251)
}

/// A batch of `limit` bytes: the launch of the release `2` with its texts and its list of binaries, then as many of
/// `record`, given their place, as there is room for, each a report.
private func fullBatch(
  deviceText: String, binaries: [String], limit: Int = batchLimitBytes, record: (Int) -> String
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
  while true {
    let next = Data(((reports == 0 ? "" : ",") + record(reports)).utf8)
    guard body.count + next.count + tail.count <= limit else { break }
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

/// Half of the batch is its launch, and the rest exit records of 640 bytes, every other one of another release than the
/// launch's: their bodies are flushed to the disk one by one, some thousands in seconds.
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
      #expect(stored.contains(#""reports":\#(reports),"#), "\(stored)")
      #expect(stored.contains(#""app_binaries_left_out":\#(leftOut.count),"#), "\(stored)")
      #expect(stored.contains(#""device_texts_cut":2,"#), "\(stored)")
      #expect(written < 4 * batchLimitBytes, "\(written)")
      // some 2 s, and many minutes where the launch is written with each report
      #expect(took < .seconds(60), "\(took)")
    }
  }
}

#if os(Linux)
  /// Every other report is a crash in four of the app's own binaries, each of a build of its own no symbol file was uploaded
  /// for, and between them stands one crash of the system's, sent again and again: what the worker writes and reads for a
  /// report does not grow with those before it, nor with its launch. What it writes is counted, what it writes over too, and
  /// what it reads is in the processor's time. Both are held against a batch of a quarter of the bytes beside a launch of four
  /// binaries, which the same server read just before, so how fast the machine is changes neither.
  @Test func aFullBatchOfCrashesIsReadInWhatItsFramesTake() async throws {
    try await withServer { server in
      let key = try await createProject(server, "shop")
      let padding = String(repeating: "x", count: 900)
      let named = Array(longestBinaries.suffix(4))
      let crash = { (place: Int) in
        let binaries =
          place.isMultiple(of: 2)
          ? named.map { ($0, UUID().uuidString) }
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
      func read(_ body: Data) async throws -> (written: Int, took: Duration) {
        let (bytes, time) = (try server.writtenBytes(), try server.processorTime())
        let answer = try await sendRecords(server, key: key, body, gzipped: true)
        #expect(answer.status == 200, "\(String(decoding: answer.body.prefix(400), as: UTF8.self))")
        try await waitForTheWorker(server)
        return (try server.writtenBytes() - bytes, try server.processorTime() - time)
      }
      // numbered apart, as a payload that was stored before is stored no more
      let few = fullBatch(deviceText: "1", binaries: named, limit: batchLimitBytes / 4) {
        crash(1_000_000 + $0)
      }
      let all = fullBatch(deviceText: "1", binaries: longestBinaries, record: crash)
      let before = try databaseBytes(server)
      let ofFew = try await read(few.body)
      let ofAll = try await read(all.body)
      let kept = try databaseBytes(server) - before
      let symbolicated = try server.journal().count {
        $0.contains(#""msg":"worker: symbolicated""#)
      }
      #expect(symbolicated == few.reports + all.reports)
      #expect(kept < 5 * batchLimitBytes, "\(kept)")
      let found = "\(all.reports) reports: \(ofAll), and \(few.reports) before them: \(ofFew)"
      // twice what as many reports of the small batch write, and four times what they take of the processor, as other work
      // on the machine makes the one or the other slower
      #expect(ofAll.written < ofFew.written * 2 * all.reports / few.reports, "\(found)")
      #expect(ofAll.took < ofFew.took * 4 * all.reports / few.reports, "\(found)")
    }
  }
#endif
