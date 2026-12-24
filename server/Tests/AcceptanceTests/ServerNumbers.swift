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

/// A batch of each number a server's SDK sends, those of a type that stands in several records in one of each.
func serverSamples() -> [NumberSample] {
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
    NumberSample(field: "TracePart.sampledAt") { try batch(part($0, sampledAt: 1)) },
    NumberSample(field: "Span.start") { try batch(part($0)) },
    NumberSample(field: "Span.durationMicroseconds") { try batch(part($0)) },
    NumberSample(field: "LooseLine.sampledAt") { _ in
      try batch(
        .line(API.LooseLine(line: line(), errorSite: nil, sampledAt: 1, before: [])))
    },
    NumberSample(field: "ServerLine.at") { _ in try batch(.own(line())) },
    NumberSample(field: "ServerLine.at") { _ in try batch(.line(error)) },
    NumberSample(field: "ServerLine.at") { try batch(inASpan($0)) },
    NumberSample(field: "ServerSite.line") { _ in try batch(.line(error)) },
    NumberSample(field: "ServerSite.line") { try batch(inASpan($0)) },
    NumberSample(field: "ServerSite.line") { _ in try batch(counted(errors)) },
    NumberSample(field: "CountedProblems.count") { _ in try batch(counted(errors)) },
    NumberSample(field: "CountedProblems.count") { _ in try batch(counted(failures)) },
  ]
}
