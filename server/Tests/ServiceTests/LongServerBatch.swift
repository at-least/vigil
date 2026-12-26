import Domain
import Foundation
import VigilServerWire

@testable import Ingest

/// A server's batch whose every text is `long`, but for the version and the host, which are at their bound. In a file of its
/// own, as the apps' wire names its types `API` too.
func longServerBatch() throws -> ServerPlan {
  let at = Date(timeIntervalSince1970: 1_765_400_000)
  let trace = "0af7651916cd43dd8448eb211c80319c"
  let attributes = (0..<maxAttributes + 5).map {
    API.ServerAttribute(key: "\($0)" + long.prefix(20_000), value: String(long.prefix(20_000)))
  }
  let line = API.ServerLine(at: at, severity: .error, message: long, attributes: attributes)
  let site = API.ServerSite(fileID: long, function: long, line: 1)
  let longest = String(repeating: "7", count: maxReleaseTextBytes)
  return try plan(
    API.SendServerRecords.Input(
      batchID: UUID().uuidString,
      process: API.ServerProcess(
        service: "shop-api", version: longest, environment: .production,
        instance: UUID().uuidString, host: longest),
      records: [
        .trace(
          API.TracePart(
            traceID: trace, origin: long, sampledAt: nil,
            spans: [
              API.Span(
                spanID: "b7ad6b7169203331", parent: nil, name: long, start: at,
                durationMicroseconds: 1, outcome: .failed, reason: long, isPastBudget: false,
                attributes: attributes)
            ], lines: [API.SpanLine(spanID: "b7ad6b7169203331", line: line, errorSite: site)])),
        .line(
          API.LooseLine(
            line: line, errorSite: site, sampledAt: nil,
            before: [API.ContextLine(line: line, span: nil)])),
        .counted(
          API.CountedProblems(
            of: .loggedError(API.CountedError(site: site, severity: .error, message: long)),
            count: 3)),
        .counted(
          API.CountedProblems(
            of: .operation(API.CountedOperation(name: long, origin: long)), count: 3)),
        .own(line),
      ]))
}

/// The same as a timed batch, with a flow's rule of more words and flows than one may name.
func longTimedServerBatch(arrival: Timestamp) throws -> TimedBatch {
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
