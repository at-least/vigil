import Domain
import Foundation
import VigilServerWire

@testable import Ingest

// In a file of their own, as the apps' wire names its types `API` too.

private let at = Date(timeIntervalSince1970: 1_765_400_000)

/// A batch of a server's process that started as `run` and `error` happen, as its plan.
func serverBatch(
  _ records: [API.ServerSent], id: String = UUID().uuidString, version: String = "c1",
  environment: API.ServerEnvironment = .production, of service: String = "shop-api",
  at time: Timestamp
) throws -> PlannedBatch {
  try plan(
    API.SendServerBatch.Input(
      batchID: id, sentAt: date(time),
      process: API.ServerProcessRun(
        service: service, version: version, environment: environment,
        instance: UUID().uuidString, host: "web-1", startedAt: at),
      records: records), arrival: time)
}

/// A run, of the outcome given, that began so many hours before `at`.
func run(
  _ name: String, _ kind: API.OperationKind = .work, _ outcome: API.Outcome = .ok,
  word: String? = nil, hoursAgo: Int = 0
) -> API.ServerSent {
  .operation(
    API.ServerOperation(
      kind: kind, name: name, traceID: "0af7651916cd43dd8448eb211c80319c",
      spanID: "00f067aa0ba902b7", start: at.addingTimeInterval(Double(-3_600 * hoursAgo)),
      durationMicroseconds: 1_000, outcome: outcome, word: word, databaseMicroseconds: 0,
      outsideMicroseconds: 0, calls: [], callsLeftOut: 0))
}

/// A logged error of the function, whose site is its group.
func error(_ function: String, saying message: String? = nil, hoursAgo: Int = 0) -> API.ServerSent {
  .loggedError(
    API.ServerError(
      at: at.addingTimeInterval(Double(-3_600 * hoursAgo)), severity: .error,
      message: message ?? function,
      attributes: [],
      site: API.ServerSite(fileID: "Shop/Orders.swift", function: function, line: 1), before: []))
}

/// A server's batch whose every text is `long`, but for the version and the host, which are at their bound, with a flow's rule
/// of more words and flows than one may name.
func longServerBatch(arrival: Timestamp) throws -> PlannedBatch {
  let at = Date(timeIntervalSince1970: 1_765_400_000)
  let trace = "0af7651916cd43dd8448eb211c80319c"
  let attributes = (0..<maxAttributes + 5).map {
    API.ServerAttribute(key: "\($0)" + long.prefix(20_000), value: String(long.prefix(20_000)))
  }
  let longest = String(repeating: "7", count: maxReleaseTextBytes)
  let call = API.CallsMade(to: .database, name: long, count: 1, microseconds: 1)
  return try plan(
    API.SendServerBatch.Input(
      batchID: UUID().uuidString, sentAt: at,
      process: API.ServerProcessRun(
        service: "shop-api", version: longest, environment: .production,
        instance: UUID().uuidString, host: longest, startedAt: at),
      records: [
        .operation(
          API.ServerOperation(
            kind: .flow, name: long, part: long, traceID: trace, spanID: "b7ad6b7169203331",
            start: at, durationMicroseconds: 1, outcome: .refused, word: long, detail: long,
            caller: API.Caller(kind: .browser, id: long), subject: long, requestID: long,
            databaseMicroseconds: 0, outsideMicroseconds: 0,
            calls: Array(repeating: call, count: maxCallsNamed + 1), callsLeftOut: 0)),
        .loggedError(
          API.ServerError(
            at: at, severity: .error, message: long, attributes: attributes,
            site: API.ServerSite(fileID: long, function: long, line: 1), requestID: long,
            before: [])),
        .flow(
          API.FlowRule(
            name: long, faults: Array(repeating: long, count: maxNamedByARule + 1),
            repeatedAfter: 3,
            followedBy: Array(
              repeating: API.FollowRule(word: long, flow: long, withinSeconds: 1),
              count: maxNamedByARule + 1))),
      ]), arrival: arrival)
}
