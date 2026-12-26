import Foundation
import VigilHarness
import VigilServerWire

@testable import AcceptanceFixtures

/// A batch of each number a server's SDK sends.
func serverNumbers() -> [BatchOfANumber] {
  let time = at(runStartMilliseconds)
  let site = API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)
  func batch(_ field: String, _ records: [API.ServerSent], after: String = "") -> BatchOfANumber {
    BatchOfANumber(field: field, path: API.SendServerBatch.path, after: after) { _ in
      try OneRPCWire.json(
        of: API.SendServerBatch.Input(
          batchID: UUID().uuidString.lowercased(), sentAt: time, process: serverRun(),
          records: records), nameOfTheWhole: "the batch")
    }
  }
  func operation(_ calls: [API.CallsMade] = []) -> API.ServerSent {
    .operation(
      API.ServerOperation(
        kind: .flow, name: "signIn", part: "passkey", traceID: "4bf92f3577b34da6a3ce929d0e0e4736",
        spanID: "00f067aa0ba902b7", start: time, durationMicroseconds: 30_000, outcome: .failed,
        word: "noMail", databaseMicroseconds: 1_000, outsideMicroseconds: 2_000, calls: calls,
        callsLeftOut: 1))
  }
  let call = API.CallsMade(to: .database, name: "loadOrder", count: 1, microseconds: 700)
  let error = API.ServerSent.loggedError(
    API.ServerError(
      at: time, severity: .error, message: "no stock", attributes: [], site: site, before: []))
  let warned = API.ServerSent.loggedError(
    API.ServerError(
      at: at(runStartMilliseconds - 1), severity: .warn, message: "low stock", attributes: [],
      site: site,
      before: [API.LineBefore(at: time, severity: .info, message: "before", attributes: [])]))
  let more = API.ServerSent.moreErrors(
    API.MoreErrors(at: time, site: site, severity: .error, message: "no stock", count: 2))
  let rule = API.ServerSent.flow(
    API.FlowRule(
      name: "signIn", faults: ["noMail"], repeatedAfter: 5, longestSilenceSeconds: 3_600,
      followedBy: [API.FollowRule(word: "asNew", flow: "welcome", withinSeconds: 600)]))
  let dropped = API.ServerSent.dropped(API.Dropped(at: time, what: .records, count: 1))
  return [
    batch("Input.sentAt", [operation()]), batch("ServerProcessRun.startedAt", [operation()]),
    batch("ServerOperation.start", [operation()]),
    batch("ServerOperation.durationMicroseconds", [operation()]),
    batch("ServerOperation.databaseMicroseconds", [operation()]),
    batch("ServerOperation.outsideMicroseconds", [operation()]),
    batch("ServerOperation.callsLeftOut", [operation()]),
    batch("CallsMade.count", [operation([call])]),
    batch("CallsMade.microseconds", [operation([call])]),
    batch("ServerError.at", [error]), batch("ServerSite.line", [error]),
    batch("ServerSite.line", [more]), batch("LineBefore.at", [warned], after: #""before":["#),
    batch("MoreErrors.at", [more]), batch("MoreErrors.count", [more]),
    batch("FlowRule.repeatedAfter", [rule]), batch("FlowRule.longestSilenceSeconds", [rule]),
    batch("FollowRule.withinSeconds", [rule]),
    batch("Stopped.at", [.stopped(API.Stopped(at: time))]),
    batch("Dropped.at", [dropped]), batch("Dropped.count", [dropped]),
  ]
}
