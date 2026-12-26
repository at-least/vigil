import Foundation
import VigilHarness
import VigilServerWire

@testable import AcceptanceFixtures

/// Where a server's batch is sent, for a test of both APIs, whose types have one name.
let sendServerRecordsPath = API.SendServerRecords.path
let getServerSettingsPath = API.GetServerSettings.path

/// A server's process asking for its service's settings.
func serversSettingsCall() throws -> Data {
  try OneRPCWire.json(
    of: API.GetServerSettings.Input(
      process: API.ServerProcess(
        service: "shop-api", version: c1, environment: .production,
        instance: UUID().uuidString.lowercased(), host: "web-1")), nameOfTheWhole: "the call")
}

/// A batch of each number a server's SDK sends by today's method, those of a type that stands in several records in one of each.
func serverSamples() -> [NumberSample] {
  func sample(_ field: String, _ batch: @escaping (Int) throws -> Data) -> NumberSample {
    NumberSample(field: field, path: API.SendServerRecords.path, batch: batch)
  }
  let trace = "4bf92f3577b34da6a3ce929d0e0e4736"
  let instance = UUID().uuidString.lowercased()
  let site = API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: 41)
  func line(_ severity: API.ServerSeverity = .info) -> API.ServerLine {
    API.ServerLine(
      at: at(runStartMilliseconds), severity: severity, message: "no stock", attributes: [])
  }
  func batch(_ record: API.ServerRecord) throws -> Data {
    try OneRPCWire.json(
      of: API.SendServerRecords.Input(
        batchID: UUID().uuidString.lowercased(),
        process: API.ServerProcess(
          service: "shop-api", version: c1, environment: .production, instance: instance,
          host: "web-1"), records: [record]), nameOfTheWhole: "the call")
  }
  func span(_ index: Int) -> API.Span {
    let hex = String(index + 1, radix: 16)
    return API.Span(
      spanID: String(repeating: "0", count: 16 - hex.count) + hex, parent: nil,
      name: "GET /orders", start: at(runStartMilliseconds), durationMicroseconds: 1_500,
      outcome: .failed, reason: "http 500", isPastBudget: false, attributes: [])
  }
  func part(_ index: Int, sampledAt: Double? = nil) -> API.ServerRecord {
    .trace(
      API.TracePart(
        traceID: trace, origin: "shop-api", sampledAt: sampledAt, spans: [span(index)], lines: []))
  }
  /// A record of a line written in a span, whose own time has another key.
  func inASpan(_ index: Int) -> API.ServerRecord {
    let span = span(index)
    return .trace(
      API.TracePart(
        traceID: trace, origin: "shop-api", sampledAt: nil, spans: [span],
        lines: [API.SpanLine(spanID: span.spanID, line: line(.error), errorSite: site)]))
  }
  let error = API.LooseLine(line: line(.error), errorSite: site, sampledAt: nil, before: [])
  func counted(_ subject: API.CountedSubject) -> API.ServerRecord {
    .counted(API.CountedProblems(of: subject, count: 1))
  }
  let errors = API.CountedSubject.loggedError(
    API.CountedError(site: site, severity: .error, message: "no stock"))
  let failures = API.CountedSubject.operation(
    API.CountedOperation(name: "GET /orders", origin: "shop-api"))
  return [
    sample("TracePart.sampledAt") { try batch(part($0, sampledAt: 1)) },
    sample("Span.start") { try batch(part($0)) },
    sample("Span.durationMicroseconds") { try batch(part($0)) },
    sample("LooseLine.sampledAt") { _ in
      try batch(
        .line(API.LooseLine(line: line(), errorSite: nil, sampledAt: 1, before: [])))
    },
    sample("ServerLine.at") { _ in try batch(.own(line())) },
    sample("ServerLine.at") { _ in try batch(.line(error)) },
    sample("ServerLine.at") { try batch(inASpan($0)) },
    sample("ServerSite.line") { _ in try batch(.line(error)) },
    sample("ServerSite.line") { try batch(inASpan($0)) },
    sample("ServerSite.line") { _ in try batch(counted(errors)) },
    sample("CountedProblems.count") { _ in try batch(counted(errors)) },
    sample("CountedProblems.count") { _ in try batch(counted(failures)) },
  ]
}

/// A batch of each number a server's SDK sends in one that says its own time.
func timedServerSamples() -> [NumberSample] {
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
