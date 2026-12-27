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
func aBatch(of records: [API.AppRecord]) -> API.SendBatch.Input {
  let id = UUID().uuidString.lowercased()
  let at = Date(timeIntervalSince1970: 1_765_400_000)
  return API.SendBatch.Input(
    batchID: id, sentAt: at,
    launch: API.AppLaunch(
      installID: id, version: "2", build: "2", environment: .production, osVersion: "26",
      deviceModel: "iPhone",
      platform: .ios(API.IOSBuild(executableUUID: id, appBinaries: [])), startedAt: at),
    launchStart: false, records: records)
}

func jsonOf(_ batch: API.SendBatch.Input) throws -> String {
  String(decoding: try OneRPCWire.json(of: batch, nameOfTheWhole: "the batch"), as: UTF8.self)
}

/// A payload that is JSON and no diagnostic: it is decoded all the same.
private let payload = API.AppRecord.metricKitDiagnostic(
  API.AppDiagnostic(
    at: Date(timeIntervalSince1970: 1_765_400_000),
    diagnostic: API.MetricKitDiagnostic(payloadJSON: "{}"), before: []))

/// An app's call with a batch of `records`.
private func call(_ records: [API.AppRecord], key: String) throws -> Request {
  var head = HTTPRequest(method: .post, scheme: "http", authority: "vigil", path: sendBatchPath)
  head.headerFields[.authorization] = "Bearer \(key)"
  return Request(
    head: head, body: RequestBody(buffer: ByteBuffer(string: try jsonOf(aBatch(of: records)))))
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
      _ = try tx.addToDay(
        rows: rowsPerSenderDay, bytes: 0, of: full.id, sender: .app, SenderDay(day: now.day),
        at: now)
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
      let answer = try await routes.respond(
        to: call([payload], key: key),
        on: CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress))
      isAnswered.withLock { $0 = true }
      return answer.status
    }()
    let read = try plan(aBatch(of: [payload]), arrival: now)
    #expect(try await service.ingest(read, project: project.id, now: now) != .alreadyStored)
    let isCounted = Mutex(false)
    async let counting = {
      let outcome = try await service.ingest(read, project: full.id, now: now)
      isCounted.withLock { $0 = true }
      return outcome
    }()
    #expect(
      try await routes.respond(
        to: call([], key: key),
        on: CallersConnection(channel: NIOAsyncTestingChannel(), from: anyAddress)
      ).status == .ok)
    // time for an answer that would come at once were its payload decoded beside the other
    try await Task.sleep(for: .milliseconds(200))
    let isAnsweredMeanwhile = isAnswered.withLock { $0 }
    #expect(!isAnsweredMeanwhile)
    let isCountedMeanwhile = isCounted.withLock { $0 }
    #expect(!isCountedMeanwhile)
    ends.signal()
    #expect(try await bringing == .ok)
    guard case .stored(let stored) = try await counting else {
      Issue.record("the batch was stored before")
      return
    }
    #expect(stored.pastDay == 1)
    #expect(await decoding.value, "the batch with no payload waited for the one that is decoded")
    try await service.close()
  }
}
