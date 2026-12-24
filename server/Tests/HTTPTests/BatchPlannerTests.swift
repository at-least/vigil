import Blobs
import Budget
import Dispatch
import Domain
import Foundation
import HTTPTypes
import HummingbirdCore
import Ingest
import NIOCore
import Service
import Store
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import HTTP

extension BatchPlanner {
  /// Is at it, as with a payload that takes long to decode, from `began` until `ends`; whether that came within 10 seconds,
  /// so that what waits for this fails its test and does not hold it.
  fileprivate func decode(began: DispatchSemaphore, until ends: DispatchSemaphore) -> Bool {
    began.signal()
    return ends.wait(timeout: .now() + 10) == .success
  }
}

/// An app's call with a batch of `records`.
private func call(_ records: String, key: String) -> Request {
  let id = UUID().uuidString
  let body =
    #"{"batchID":"\#(id)","launchStart":false,"launch":{"installID":"\#(id)","version":"2","build":"2","#
    + #""environment":"production","osVersion":"26","deviceModel":"iPhone","platform":{"ios":{"#
    + #""executableUUID":"\#(id)","appBinaries":[]}},"sampled":true,"rate":1,"threshold":"error"},"records":[\#(records)]}"#
  var head = HTTPRequest(method: .post, scheme: "http", authority: "vigil", path: sendRecordsPath)
  head.headerFields[.authorization] = "Bearer \(key)"
  return Request(head: head, body: RequestBody(buffer: ByteBuffer(string: body)))
}

/// A call's payload is decoded once the one before it is, as the decoder's memory for each is many times its bytes. A batch
/// with none is planned beside them.
@Test func onePayloadIsDecodedAtATimeAndABatchWithNoneWaitsForNone() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    let now = Timestamp(rawValue: 1_765_400_000_000_000)
    let routes = Routes(service: service, version: "test", reportsStored: {}, clock: { now })
    let (_, key) = try await service.createProject(slug: "shop", now: now)
    let (began, ends) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    let decoding = Task { await routes.batchPlanner.decode(began: began, until: ends) }
    await withCheckedContinuation { atIt in
      DispatchQueue.global().async {
        began.wait()
        atIt.resume()
      }
    }
    let isAnswered = Mutex(false)
    async let bringing = {
      let answer = await routes.respond(
        to: call(#"{"metricKitDiagnostic":{"payloadJSON":"{}"}}"#, key: key))
      isAnswered.withLock { $0 = true }
      return answer.status
    }()
    #expect(await routes.respond(to: call("", key: key)).status == .ok)
    // time for an answer that would come at once were its payload decoded beside the other
    try await Task.sleep(for: .milliseconds(200))
    let isAnsweredMeanwhile = isAnswered.withLock { $0 }
    #expect(!isAnsweredMeanwhile)
    ends.signal()
    #expect(await bringing == .ok)
    #expect(await decoding.value, "the batch with no payload waited for the one that is decoded")
    await service.close()
  }
}

/// Every part that a bound holds, each at its most at once, and `rest` for what none does.
@Test func whatServeMayHoldFitsTheMemoryThatTheRunbookAsks() async throws {
  let runbook = try String(
    contentsOf: URL(filePath: #filePath).appending(path: "../../../../RUNBOOK.md").standardized,
    encoding: .utf8)
  #expect(runbook.contains("\nMemory: 5 GiB free for vigil"))
  // by the comment on `appBytesHeld`, of the smallest records and of one long text
  let (ofRecords, ofOneText) = (11, 3)
  let worker = maxBytes + baseBytes + ofOneText * batchLimitBytes
  let upload = maxBytes
  let payload = batchLimitBytes * bytesPerJSONByteDecoded
  let bodies = ofRecords * (appBytesHeld + keyedBytesHeld) + oldFormatBytesHeld
  let caches = try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let store = try await Store(path: path)
    let bytes = try await store.cacheBytes()
    await store.close()
    return bytes
  }
  // the process itself, of which an idle one takes some 60 MiB, the connections' buffers, the rows of the calls and of the
  // daily pass, and what the allocator does not give back: a guess, measured on no box under load
  let rest = 512 << 20
  let most = worker + upload + payload + bodies + caches + rest
  #expect(most < 5 << 30, "\(most >> 20) MiB")
}
