import Budget
import Dispatch
import Foundation
import Ingest
import Testing
import VigilWire

@testable import HTTP

extension BatchPlanner {
  /// Is at it, as with a payload that takes long to decode, from `began` until `ends`.
  fileprivate func decode(began: DispatchSemaphore, until ends: DispatchSemaphore) {
    began.signal()
    ends.wait()
  }
}

private func batch(_ records: String) throws -> API.SendRecords.Input {
  try JSONDecoder().decode(
    API.SendRecords.Input.self,
    from: Data(
      """
      {"batchID":"0b9ff1e4-3a52-4a9b-9b54-5a3f4a3d6f10","launchStart":false,"launch":{"installID":\
      "1b9ff1e4-3a52-4a9b-9b54-5a3f4a3d6f10","version":"2","build":"2","environment":"production",\
      "osVersion":"26","deviceModel":"iPhone","platform":{"ios":{"executableUUID":\
      "2b9ff1e4-3a52-4a9b-9b54-5a3f4a3d6f10","appBinaries":[]}},"sampled":true,"rate":1,\
      "threshold":"error"},"records":[\(records)]}
      """.utf8))
}

/// A payload is decoded once the one before it is, as the decoder's memory for each is many times its bytes. A batch with
/// none is planned beside them.
@Test func onePayloadIsDecodedAtATimeAndABatchWithNoneWaitsForNone() async throws {
  let planner = BatchPlanner()
  let (began, ends) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
  let decoding = Task { await planner.decode(began: began, until: ends) }
  await withCheckedContinuation { atIt in
    DispatchQueue.global().async {
      began.wait()
      atIt.resume()
    }
  }
  let bringing = try batch(#"{"metricKitDiagnostic":{"payloadJSON":"{}"}}"#)
  let ended = try await withThrowingTaskGroup(of: String.self) { group in
    group.addTask { "\(try await planner.plan(bringing).reports.count) payload" }
    group.addTask { "\(try await planner.plan(batch("")).reports.count) payloads" }
    // time for a plan that would come at once were it made beside the other
    group.addTask {
      try await Task.sleep(for: .milliseconds(200))
      return "time"
    }
    var ended: [String] = []
    while ended.last != "time", let next = try await group.next() { ended.append(next) }
    ends.signal()
    while let next = try await group.next() { ended.append(next) }
    return ended
  }
  #expect(ended == ["0 payloads", "time", "1 payload"])
  await decoding.value
}

/// Every part at its most at once, each by the bound that holds it, but for uploads, which a release step sends one after
/// another.
@Test func whatServeMayHoldFitsTheMemoryThatTheRunbookAsks() throws {
  let runbook = try String(
    contentsOf: URL(filePath: #filePath).appending(path: "../../../../RUNBOOK.md").standardized,
    encoding: .utf8)
  #expect(runbook.contains("\nMemory: 4 GiB free for vigil"))
  // by the comment on `appBytesHeld`, of the smallest records and of one long text
  let (ofRecords, ofOneText) = (11, 3)
  let worker = maxBytes + baseBytes + ofOneText * batchLimitBytes
  let upload = maxBytes
  let payload = batchLimitBytes * bytesPerJSONByteDecoded
  let bodies = ofRecords * (appBytesHeld + keyedBytesHeld) + oldFormatBytesHeld
  #expect(worker + upload + payload + bodies < 4 << 30)
}
