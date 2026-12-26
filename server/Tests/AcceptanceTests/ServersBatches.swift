import Foundation
import VigilHarness
import VigilServerWire

@testable import AcceptanceFixtures

// What a server's SDK sends, one builder of each kind of record.

/// Where a server's batch is sent, for a test of both APIs, whose types have one name.
let sendServerBatchPath = API.SendServerBatch.path

/// The trace that the records below are of, as those of `appRun` are.
let theTrace = "4bf92f3577b34da6a3ce929d0e0e4736"

func serverRun(
  _ instance: UUID = UUID(), service: String = "shop-api", version: String = c1,
  environment: API.ServerEnvironment = .production, host: String = "web-1",
  startedAt: Int64 = runStartMilliseconds
) -> API.ServerProcessRun {
  API.ServerProcessRun(
    service: service, version: version, environment: environment,
    instance: instance.uuidString.lowercased(), host: host, startedAt: at(startedAt))
}

func serverOperation(
  _ kind: API.OperationKind = .flow, _ name: String = "signIn", part: String? = nil,
  _ outcome: API.Outcome = .ok, word: String? = nil, start: Int64 = runStartMilliseconds,
  microseconds: Int64 = 30_000, database: Int64 = 0, outside: Int64 = 0
) -> API.ServerOperation {
  API.ServerOperation(
    kind: kind, name: name, part: part, traceID: theTrace, spanID: "00f067aa0ba902b7",
    start: at(start), durationMicroseconds: microseconds, outcome: outcome, word: word,
    databaseMicroseconds: database, outsideMicroseconds: outside, calls: [], callsLeftOut: 0)
}

func serverError(
  _ message: String, _ severity: API.ErrorSeverity = .error, line: Int = 41,
  requestID: String? = nil, at time: Int64 = runStartMilliseconds, before: [API.LineBefore] = []
) -> API.ServerSent {
  .loggedError(
    API.ServerError(
      at: at(time), severity: severity, message: message,
      attributes: [API.ServerAttribute(key: "shop", value: "7")],
      site: API.ServerSite(fileID: "Shop/Orders.swift", function: "place(_:)", line: line),
      traceID: theTrace, spanID: "00f067aa0ba902b7", requestID: requestID, before: before))
}

func serverBatch(
  _ records: [API.ServerSent], process: API.ServerProcessRun = serverRun(),
  sentAt: Int64 = runStartMilliseconds, id: UUID = UUID()
) throws -> Data {
  try OneRPCWire.json(
    of: API.SendServerBatch.Input(
      batchID: id.uuidString.lowercased(), sentAt: at(sentAt), process: process, records: records),
    nameOfTheWhole: "the batch")
}

/// A server's batch with one text of `bytes`.
func serverBatch(textOf bytes: Int) throws -> Data {
  try serverBatch([serverError(String(repeating: "a", count: bytes))])
}

func sendServerBatch(_ server: Server, key: String, _ body: Data) async throws -> Response {
  try await server.send(
    .post, "/" + sendServerBatchPath,
    headers: [(name: "Authorization", value: "Bearer \(key)")], body: body)
}
