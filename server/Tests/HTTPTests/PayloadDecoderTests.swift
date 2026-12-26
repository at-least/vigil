import Blobs
import Budget
import Dispatch
import Domain
import Foundation
import HTTPTypes
import HummingbirdCore
import NIOCore
import NIOEmbedded
import Store
import Synchronization
import Testing
import VigilHarness
import VigilWire

@testable import HTTP
@testable import Ingest
@testable import Service

extension PayloadDecoder {
  /// Is at it, as with a payload that takes long to decode, from `began` until `ends`; whether that came within `hangLimit`, so
  /// that what waits for this fails its test and does not hold it.
  fileprivate func decode(began: DispatchSemaphore, until ends: DispatchSemaphore) -> Bool {
    began.signal()
    return ends.wait(timeout: .now() + .seconds(Int(hangLimit.components.seconds))) == .success
  }
}

/// A batch of `records`, as an app sends it.
func aBatch(of records: String) -> String {
  let id = UUID().uuidString
  return
    #"{"batchID":"\#(id)","launchStart":false,"launch":{"installID":"\#(id)","version":"2","build":"2","#
    + #""environment":"production","osVersion":"26","deviceModel":"iPhone","platform":{"ios":{"#
    + #""executableUUID":"\#(id)","appBinaries":[]}},"sampled":true,"rate":1,"threshold":"error"},"records":[\#(records)]}"#
}

/// An app's call with a batch of `records`.
private func call(_ records: String, key: String) -> Request {
  var head = HTTPRequest(method: .post, scheme: "http", authority: "vigil", path: sendRecordsPath)
  head.headerFields[.authorization] = "Bearer \(key)"
  return Request(head: head, body: RequestBody(buffer: ByteBuffer(string: aBatch(of: records))))
}

/// A batch of one payload, whose release was read.
private func planned(_ id: String) -> IngestPlan {
  let release = ReleaseName(version: "2", build: "2")
  return IngestPlan(
    batchID: id, instance: "install-1", service: .ios, release: release, counts: true,
    startsSession: false, sampled: false, rate: .whole, debugIDs: [], mapIDLeftOut: false,
    lines: [],
    operations: [],
    reports: [
      PlannedReport(
        kind: .metricKitDiagnostic, release: release, dedupeKey: id, body: Data("{}".utf8),
        loggedAt: nil)
    ], unreadable: 0,
    launch: ReportLaunch(osVersion: "26", deviceModel: "iPhone", appBinaries: [], sampledAt: nil),
    appBinariesLeftOut: 0, deviceTextsCut: 0, attributesLeftOut: 0)
}

/// A call's payload is decoded once the one before it is, as the decoder's memory for each is many times its bytes. A batch
/// with none is planned beside them. On a day that stores counts alone a payload is decoded again, to be counted, and waits
/// its turn for that too.
@Test func onePayloadIsDecodedAtATimeAndABatchWithNoneWaitsForNone() async throws {
  try await withFolder { folder in
    let path = folder.appending(path: "vigil.db").path
    try await Store.make(at: path)
    let service = Service(store: try await Store(path: path), blobs: Blobs(root: folder))
    let now = Timestamp(rawValue: 1_765_400_000_000_000)
    let routes = Routes(
      service: service, version: "test", callerAddressHeader: nil, reportsStored: {}, clock: { now }
    )
    let (project, key) = try await service.createProject(slug: "shop", now: now)
    let (full, _) = try await service.createProject(slug: "full", now: now)
    try await service.store.write { tx in
      let ios = try tx.ensureService(project: full.id, name: "ios").id
      var use = DayUse.none
      use.add(rows: rowsPerProjectDay, bytes: 0, isSampled: false)
      _ = try tx.addToDay(
        [(ios, use)], of: ios, project: full.id, tx.read.projectDay(now.day, of: full.id), at: now)
    }
    let (began, ends) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    let decoding = Task { await service.payloads.decode(began: began, until: ends) }
    await withCheckedContinuation { atIt in
      DispatchQueue.global().async {
        began.wait()
        atIt.resume()
      }
    }
    let isAnswered = Mutex(false)
    async let bringing = {
      let answer = await routes.respond(
        to: call(#"{"metricKitDiagnostic":{"payloadJSON":"{}"}}"#, key: key),
        on: CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress))
      isAnswered.withLock { $0 = true }
      return answer.status
    }()
    let plan = planned("read before the others")
    #expect(try await service.ingest(plan, project: project.id, now: now).0 != .alreadyStored)
    let isCounted = Mutex(false)
    async let counting = {
      let outcome = try await service.ingest(plan, project: full.id, now: now).0
      isCounted.withLock { $0 = true }
      return outcome
    }()
    #expect(
      await routes.respond(
        to: call("", key: key),
        on: CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress)
      ).status == .ok)
    // time for an answer that would come at once were its payload decoded beside the other
    try await Task.sleep(for: .milliseconds(200))
    let isAnsweredMeanwhile = isAnswered.withLock { $0 }
    #expect(!isAnsweredMeanwhile)
    let isCountedMeanwhile = isCounted.withLock { $0 }
    #expect(!isCountedMeanwhile)
    ends.signal()
    #expect(await bringing == .ok)
    guard case .stored(let stored) = try await counting else {
      Issue.record("the batch was stored before")
      return
    }
    #expect(stored.pastDay == 1)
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
  // the process itself, of which an idle one takes some 60 MiB, SQLite's caches, some 2 MiB for each of the store's five
  // connections, the calls' connections' buffers, the rows of the calls and of the daily pass, and what the allocator does
  // not give back: a guess, measured on no box under load
  let rest = 512 << 20
  let most = worker + upload + payload + bodies + rest
  #expect(most < 5 << 30, "\(most >> 20) MiB")
}
