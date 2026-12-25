import CraftedInputs
import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md, hazard 19, says what of a JSON from outside ends a JSONDecoder's process, and what keeps it from one.

/// Whichever route it is sent to, a JSON whose number would end the process, or that nests deep, is refused in words before a
/// decoder has it, and the server answers the next.
@Test func aJSONThatWouldEndTheDecoderIsRefusedByEachRoute() async throws {
  let costly = [
    ("a number with an exponent and more than 100 characters", Crafted.numberThatEndsADecoder),
    ("not JSON", #""\u12""#), ("not JSON", "\"\0\""),
    (
      "nested deeper than 64",
      String(repeating: "[", count: 65) + String(repeating: "]", count: 65)
    ),
  ]
  try await withServer { server in
    let app = try await createProject(server, "shop")
    let ofAServer = try await createServerKey(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    let batch = String(
      decoding: try makeBatch(operations: [operation(span: 1)]), as: UTF8.self)
    let id = "\"jsonrpc\":\"2.0\",\"id\""
    let calls: [(path: String, secret: String, body: (String) -> String)] = [
      ("/v1/SendRecords", app, { batch.replacing(#""count":1"#, with: #""count":\#($0)"#) }),
      ("/v1/GetSettings", app, { #"{"rate":\#($0)}"# }),
      ("/server-v1/SendServerRecords", ofAServer, { #"{"records":[{"count":\#($0)}]}"# }),
      ("/server-v1/GetServerSettings", ofAServer, { #"{"at":\#($0)}"# }),
      ("/api/v1/findings/note", agent, { #"{"id":\#($0),"text":"x"}"# }),
      ("/mcp", agent, { "{\(id):\($0),\"method\":\"ping\"}" }),
      ("/mcp", agent, { "{\(id):1,\"method\":\"initialize\",\"params\":{\"x\":\($0)}}" }),
      (
        "/mcp", agent,
        {
          "{\(id):1,\"method\":\"tools/call\",\"params\":{\"name\":\"event\",\"arguments\":{\"id\":\($0)}}}"
        }
      ),
    ]
    for (why, value) in costly {
      for call in calls {
        // a project may call so many times a second, and the clock stands
        try server.clock.advance(seconds: 1)
        let answer = try await server.send(
          .post, call.path, headers: [(name: "Authorization", value: "Bearer \(call.secret)")],
          body: Data(call.body(value).utf8))
        let text = String(decoding: answer.body, as: UTF8.self)
        // MCP's answer is JSON-RPC's, whose status is 200
        #expect(answer.status == (call.path == "/mcp" ? 200 : 400), "\(call.path): \(text)")
        #expect(text.contains("the body: \(why)"), "\(call.path): \(text)")
        if call.path == "/mcp" {
          #expect(text.contains(#""code":-32700"#), "\(text)")
          #expect(text.contains(#""id":null"#), "\(text)")
          #expect(text.contains(#"send one JSON-RPC request, as {\"jsonrpc\""#), "\(text)")
        }
      }
    }
    #expect(try await !mcpCall(server, token: agent, #"{"name":"status"}"#).isError)
  }
}

/// A diagnostic whose payload would end the decoder's process is a text of its batch, whose release ingest reads and which
/// is stored before the rest of it is read. One that stands in the database as vigil starts is told as one it cannot read,
/// at the first reading, and the next is read.
@Test func aStoredReportWhoseNumberWouldEndTheDecoderIsToldAndHoldsNoOther() async throws {
  try await withFolder { folder in
    let hold = folder.appending(path: "hold")
    try Data().write(to: hold)
    let lever = ["READING_HELD_WHILE=\(hold.path)"]
    try await withServer(in: folder, environment: lever) { server in
      let key = try await createProject(server, "shop")
      let payload = Crafted.metricKitPayload(frames: 1, offset: Crafted.numberThatEndsADecoder)
      // each number that MetricKit writes, whether vigil reads its field today or not
      let everyNumber = String(decoding: try fixture("ios/crash-diagnostic.json"), as: UTF8.self)
        .replacing(/" : [0-9]+/, with: "\" : \(Crafted.numberThatEndsADecoder)")
      let batch = try makeBatch(
        exits: [javaCrash(pid: 1, message: "x")],
        diagnostics: [payload, everyNumber, Crafted.metricKitPayload(frames: 253)])
      #expect(try await sendRecords(server, key: key, batch).status == 200)
      let isHeld = try await becomesTrue { try isBeingRead(server, report: 1) }
      try #require(isHeld)
      // none was read yet: what stands is what ingest stored
      try await server.endAtOnce()
    }
    try FileManager.default.removeItem(at: hold)
    try await withServer(in: folder) { server in
      try await waitForTheWorker(server)
      // the deepest payload's, the last one read
      try await waitForJournal(server, #""msg":"worker: symbolicated""#, count: 2)
      let said = try server.journal().filter { $0.contains(#""msg":"worker: "#) }
      let unread = said.filter { $0.contains(#""reason":"notAMetricKitPayload""#) }
      let read = said.filter { $0.contains(#""msg":"worker: symbolicated""#) }
      // the exit record and the deepest payload that the decoder takes
      #expect(read.count == 2, "\(said)")
      #expect(unread.count == 2, "\(said)")
      // and the start's count of the reading that the first server did not end
      #expect(said.count == 5, "\(said)")
      #expect(try await server.send(.get, "/health").status == 200)
    }
  }
}
