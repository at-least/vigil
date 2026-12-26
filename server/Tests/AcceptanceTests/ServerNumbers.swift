import Foundation
import VigilHarness
import VigilServerWire

@testable import AcceptanceFixtures

/// A batch of each number a server's SDK sends.
func serverSamples() -> [NumberSample] {
  let time = at(runStartMilliseconds)
  let site = API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)
  func sample(_ field: String, _ records: [API.ServerSent], after: String = "") -> NumberSample {
    NumberSample(field: field, path: API.SendServerBatch.path, after: after) { _ in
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
    sample("Input.sentAt", [operation()]), sample("ServerProcessRun.startedAt", [operation()]),
    sample("ServerOperation.start", [operation()]),
    sample("ServerOperation.durationMicroseconds", [operation()]),
    sample("ServerOperation.databaseMicroseconds", [operation()]),
    sample("ServerOperation.outsideMicroseconds", [operation()]),
    sample("ServerOperation.callsLeftOut", [operation()]),
    sample("CallsMade.count", [operation([call])]),
    sample("CallsMade.microseconds", [operation([call])]),
    sample("ServerError.at", [error]), sample("ServerSite.line", [error]),
    sample("ServerSite.line", [more]), sample("LineBefore.at", [warned], after: #""before":["#),
    sample("MoreErrors.at", [more]), sample("MoreErrors.count", [more]),
    sample("FlowRule.repeatedAfter", [rule]), sample("FlowRule.longestSilenceSeconds", [rule]),
    sample("FollowRule.withinSeconds", [rule]),
    sample("Stopped.at", [.stopped(API.Stopped(at: time))]),
    sample("Dropped.at", [dropped]), sample("Dropped.count", [dropped]),
  ]
}
