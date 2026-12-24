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
