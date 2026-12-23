import Foundation
import Testing
import VigilHarness
import VigilWire

@Test func everyRouteAnswersTheErrorShape() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let agent = try await createToken(server, "daily-agent")
    func bearer(_ secret: String) -> [(name: String, value: String)] {
      [(name: "Authorization", value: "Bearer \(secret)")]
    }
    let cases: [(RequestMethod, String, [(name: String, value: String)], Data?, Int, String)] = [
      (.get, "/nowhere", [], nil, 404, "NOT_FOUND"),
      (.post, "/health", [], nil, 405, "METHOD_NOT_ALLOWED"),
      (.get, "/v1/SendRecords", [], nil, 405, "METHOD_NOT_ALLOWED"),
      (.post, "/v1/SendRecords", [], Data("{}".utf8), 401, "NOT_AUTHORIZED"),
      (.post, "/v1/SendRecords", bearer("not-a-key"), Data("{}".utf8), 401, "NOT_AUTHORIZED"),
      (.post, "/v1/SendRecords", bearer(key), Data("{".utf8), 400, "PARAMETER_ERROR.INVALID"),
      (
        .post, "/v1/SendRecords", bearer(key) + [(name: "Content-Encoding", value: "br")],
        Data("{}".utf8),
        415, "UNSUPPORTED_MEDIA_TYPE"
      ),
      (.get, "/api/v1/projects", [], nil, 401, "NOT_AUTHORIZED"),
      (.get, "/api/v1/projects", bearer(ci), nil, 403, "FORBIDDEN_ERROR"),
      (.post, "/api/v1/projects", bearer(agent), nil, 405, "METHOD_NOT_ALLOWED"),
      (
        .get, "/api/v1/logs?project=shop&color=red", bearer(agent), nil, 400,
        "PARAMETER_ERROR.ILLEGAL"
      ),
      (
        .get, "/api/v1/logs?project=shop&from_ms=soon", bearer(agent), nil, 400,
        "PARAMETER_ERROR.INVALID"
      ),
      (
        .get, "/api/v1/logs?project=shop&to_ms=1000", bearer(agent), nil, 400,
        "PARAMETER_ERROR.OUT_OF_RETENTION"
      ),
      (.get, "/api/v1/logs?project=nosuch", bearer(agent), nil, 404, "NOT_FOUND"),
      (.post, "/mcp", [], Data("{}".utf8), 401, "NOT_AUTHORIZED"),
      (.get, "/api/v1/symbols?project=shop", bearer(ci), nil, 405, "METHOD_NOT_ALLOWED"),
      (.post, "/api/v1/symbols?project=shop", [], Data(), 401, "NOT_AUTHORIZED"),
      (.post, "/api/v1/symbols?project=shop", bearer(agent), Data(), 403, "FORBIDDEN_ERROR"),
      (.post, "/api/v1/symbols", bearer(ci), Data(), 400, "PARAMETER_ERROR.REQUIRED"),
      (.post, "/api/v1/symbols?project=nosuch", bearer(ci), Data(), 404, "NOT_FOUND"),
      (
        .post, "/api/v1/symbols?project=shop", bearer(ci), Data("x".utf8), 400,
        "PARAMETER_ERROR.INVALID"
      ),
    ]
    for (method, path, headers, body, status, code) in cases {
      let response = try await server.send(method, path, headers: headers, body: body)
      #expect(response.status == status, "\(method) \(path)")
      #expect(response.header("Content-Type") == "application/json", "\(method) \(path)")
      let items = try errors(response.body)
      #expect(items.map(\.code) == [code], "\(method) \(path)")
      #expect(items.map(\.status) == [String(status)], "\(method) \(path)")
      let unworded = items.filter { $0.title.isEmpty || $0.detail.isEmpty }
      #expect(unworded.isEmpty, "\(method) \(path)")
    }
  }
}

@Test func aMissingParameterIsRequiredOnEveryPath() async throws {
  try await withServer { server in
    let token = try await createToken(server, "daily-agent")
    let http = try await server.send(
      .get, "/api/v1/logs", headers: [(name: "Authorization", value: "Bearer \(token)")])
    #expect(http.status == 400)
    let cli = try await server.run(["logs"], environment: ["VIGIL_TOKEN=\(token)"])
    #expect(cli.end == .exited(2))
    let mcp = try await mcpCall(
      server, token: token, #"{"name":"logs","arguments":{"project":"  "}}"#)
    #expect(mcp.isError)
    for body in [http.body, Data(cli.stdout.utf8), Data(mcp.text.utf8)] {
      let refusal = try errors(body)
      #expect(refusal.map(\.code) == ["PARAMETER_ERROR.REQUIRED"])
      #expect(refusal.map(\.source) == [ErrorItem.Source(parameter: "project")])
      #expect(refusal.first?.detail.hasPrefix("logs: project is required") == true)
    }
  }
}

@Test func mcpKeepsNumbersAsWritten() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let call = try await mcpCall(
      server, token: token,
      #"{"name":"logs","arguments":{"project":"shop","from_ms":1000000,"to_ms":9007199254740993}}"#)
    #expect(!call.isError, "\(call.text)")
    #expect(call.text.contains(#""from_ms":1000000,"#))
    #expect(call.text.contains(#""to_ms":9007199254740993}"#))
    let about = try answer(call.text).about
    #expect(about.fromMs == 1_000_000)
    #expect(about.toMs == 9_007_199_254_740_993)
    #expect(about.noData)
    #expect(about.partialFromMs != nil)
  }
}

@Test func everyToolCallIsCounted() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let cli = try await createToken(server, "cli-agent")
    let mcp = try await createToken(server, "mcp-agent")
    #expect(
      try await server.run(["projects"], environment: ["VIGIL_TOKEN=\(cli)"]).end == .exited(0))
    #expect(
      try await server.run(["logs"], environment: ["VIGIL_TOKEN=\(cli)"]).end == .exited(2))
    let call = try await mcpCall(
      server, token: mcp, #"{"name":"logs","arguments":{"project":"shop"}}"#)
    #expect(!call.isError)
    let counts = try await server.run(["tool-calls"])
    #expect(counts.end == .exited(0))
    let lines = counts.stdout.split(separator: "\n")
    let calls = lines.map { $0.prefix { $0 != "," } }
    #expect(
      calls == [
        "brief  0 calls", "deploys  0 calls", "dismiss  0 calls", "event  0 calls",
        "events  0 calls",
        "findings  0 calls", "fix  0 calls", "groups  0 calls", "logs  2 calls", "note  0 calls",
        "projects  1 call", "reopen  0 calls", "status  0 calls", "timeline  0 calls",
      ])
    let logs = lines.first { $0.hasPrefix("logs") }
    #expect(logs?.contains("(cli-agent 1 call, ") == true, "\(counts.stdout)")
    #expect(logs?.contains("; mcp-agent 1 call, ") == true, "\(counts.stdout)")
    let outcomes = try server.journal().filter { $0.contains(#""msg":"tool""#) }
    #expect(outcomes.count == 3)
    let required = outcomes.filter { $0.contains(#""outcome":"PARAMETER_ERROR.REQUIRED""#) }
    #expect(!required.isEmpty)
  }
}

/// A query's answer, a refusal, an answer through MCP and a verb's, which its own transaction counts: the bytes an agent
/// read of each.
@Test func everyToolCallCountsItsAnswersBytes() async throws {
  try await withFolder { folder in
    let agent = try await newErrors(folder, exits: [javaCrash(pid: 1, message: "x")])
    try await withServer(in: folder, clockOffsetSeconds: 2 * hourSeconds) { server in
      func read(_ arguments: [String]) async throws -> Int {
        // the CLI ends an answer's last line
        try await verb(server, token: agent, arguments).stdout.utf8.count - 1
      }
      let status = try await read(["status"])
      let refused = try await read(["status", "--color", "red"])
      let byMCP = try await mcpCall(server, token: agent, #"{"name":"status"}"#)
      let noted = try await verb(server, token: agent, ["note", "--id", "0001", "--text", "seen"])
      // the finding's id, and not the words it was asked by
      #expect(noted.stdout == "note id=1 state=open\n")
      #expect(!byMCP.isError)
      let journaled = try server.journal().filter { $0.contains(#""msg":"tool""#) }
      let bytes = [status, refused, byMCP.text.utf8.count, "note id=1 state=open".utf8.count]
      #expect(journaled.count == bytes.count, "\(journaled)")
      for (line, bytes) in zip(journaled, bytes) {
        #expect(line.contains(#""bytes":\#(bytes)"#), "\(bytes): \(line)")
      }
      let counts = try await server.run(["tool-calls"]).stdout.split(separator: "\n")
      let ofStatus = "3 calls, \(bytes[0] + bytes[1] + bytes[2]) bytes"
      let counted = counts.filter { !$0.contains("  0 calls") }.map { $0.prefix { $0 != "(" } }
      #expect(
        counted == ["note  1 call, \(bytes[3]) bytes  ", "status  \(ofStatus)  "], "\(counts)")
    }
  }
}

@Test func logsPageWithoutRepeatingLinesOfOneMillisecond() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let at = runStartMilliseconds - 1_000
    let lines = (0..<600).map { log(at, .info, "\($0)") }
    #expect(try await sendRecords(server, key: key, makeBatch(logs: lines)).status == 200)
    struct Page: Decodable {
      struct About: Decodable { var cut: String? }
      struct Row: Decodable {
        var untrustedMessage: String
        enum CodingKeys: String, CodingKey { case untrustedMessage = "untrusted_message" }
      }
      var about: About
      var rows: [Row]
    }
    let first = try await server.run(
      ["logs", "--project", "shop"], environment: ["VIGIL_TOKEN=\(token)"])
    let page = try JSONDecoder().decode(Page.self, from: Data(first.stdout.utf8))
    #expect(page.rows.count == 500)
    #expect(
      page.about.cut?.hasSuffix("ask again with from_ms \(at) and skip 500") == true,
      "\(page.about)")
    let second = try await server.run(
      ["logs", "--project", "shop", "--from_ms", String(at), "--skip", "500"],
      environment: ["VIGIL_TOKEN=\(token)"])
    let next = try JSONDecoder().decode(Page.self, from: Data(second.stdout.utf8))
    #expect(next.about.cut == nil)
    let messages = (page.rows + next.rows).map(\.untrustedMessage)
    #expect(messages == (0..<600).map(String.init))
  }
}

/// A page cut after lines of an earlier millisecond starts the next at the cut's millisecond, past the lines of it
/// already shown, and a third page past those of the first two: of the one install asked for, beside another's lines.
@Test func logsPageAcrossMillisecondsWithoutRepeatingOrSkippingLines() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let early = runStartMilliseconds - 2_000
    let late = runStartMilliseconds - 1_000
    let lines =
      (0..<300).map { log(early, .info, "\($0)") } + (300..<1_200).map { log(late, .info, "\($0)") }
    let install = UUID()
    #expect(
      try await sendRecords(server, key: key, makeBatch(logs: lines, install: install)).status
        == 200)
    let others = (0..<100).map { log(early, .info, "another install's \($0)") }
    #expect(try await sendRecords(server, key: key, makeBatch(logs: others)).status == 200)
    struct Page: Decodable {
      struct About: Decodable { var cut: String? }
      struct Row: Decodable {
        var untrustedMessage: String
        enum CodingKeys: String, CodingKey { case untrustedMessage = "untrusted_message" }
      }
      var about: About
      var rows: [Row]
    }
    func page(_ arguments: [String]) async throws -> Page {
      let ran = try await server.run(
        ["logs", "--project", "shop", "--install", install.uuidString.lowercased()] + arguments,
        environment: ["VIGIL_TOKEN=\(token)"])
      return try JSONDecoder().decode(Page.self, from: Data(ran.stdout.utf8))
    }
    let first = try await page(["--from_ms", String(early)])
    #expect(first.about.cut?.hasSuffix("ask again with from_ms \(late) and skip 200") == true)
    let second = try await page(["--from_ms", String(late), "--skip", "200"])
    #expect(second.about.cut?.hasSuffix("ask again with from_ms \(late) and skip 700") == true)
    let third = try await page(["--from_ms", String(late), "--skip", "700"])
    #expect(third.about.cut == nil)
    let messages = (first.rows + second.rows + third.rows).map(\.untrustedMessage)
    #expect(messages == (0..<1_200).map(String.init))
  }
}

/// An agent in a session the developer opens is vigil's one reader: no tool hands work to a person, asks for one
/// or speaks of one.
@Test func noToolAsksForAPerson() async throws {
  try await withServer { server in
    let agent = try await createToken(server, "an-agent")
    let listing = try await server.send(
      .post, "/mcp", headers: [(name: "Authorization", value: "Bearer \(agent)")],
      body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
    #expect(listing.status == 200)
    let tools = String(decoding: listing.body, as: UTF8.self).lowercased()
    #expect(tools.contains(#""name":"status""#), "\(tools)")
    for word in ["person", "people", "escalat", "attention", "daily agent", "human"] {
      #expect(!tools.contains(word), "\(word): \(tools)")
    }
    let help = try await server.run(["help"])
    #expect(help.end == .exited(0), "\(help.stderr)")
    let listed = (help.stdout + help.stderr).lowercased()
    #expect(listed.contains("status"), "\(listed)")
    for word in ["person", "escalat", "attention"] {
      #expect(!listed.contains(word), "\(word): \(listed)")
    }
    for removed in ["/api/v1/attention", "/api/v1/findings/escalate"] {
      let asked = try await server.send(
        .get, removed, headers: [(name: "Authorization", value: "Bearer \(agent)")])
      #expect(asked.status == 404, "\(removed)")
    }
  }
}

@Test func anOversizedMCPRequestIsJournaledWithItsToken() async throws {
  try await withServer { server in
    let agent = try await createToken(server, "daily-agent")
    let big = try await server.send(
      .post, "/mcp", headers: [(name: "Authorization", value: "Bearer \(agent)")],
      body: Data(repeating: UInt8(ascii: " "), count: (1 << 20) + 1))
    #expect(big.status == 400)
    let refused = try server.journal().filter {
      $0.contains(#""msg":"api: refused""#) && $0.contains(#""path":"/mcp""#)
    }
    #expect(refused.count == 1, "\(refused)")
    #expect(refused.first?.contains(#""token":"daily-agent""#) == true, "\(refused)")
  }
}

/// A JSON-RPC error answer's id, code and message.
private func rpcError(_ body: Data) throws -> (id: Int64?, code: Int, message: String) {
  struct Reply: Decodable {
    struct Failure: Decodable {
      var code: Int
      var message: String
    }
    var id: Int64?
    var error: Failure
  }
  let reply = try JSONDecoder().decode(Reply.self, from: body)
  return (reply.id, reply.error.code, reply.error.message)
}

/// A request that does not read is answered with JSON-RPC's code for its fault, its id when it had one, and where it
/// went wrong in the request's own keys, never the server's types.
@Test func anMCPRequestThatDoesNotReadIsAnsweredWhereItWentWrong() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    func sent(_ body: String) async throws -> (id: Int64?, code: Int, message: String) {
      let answer = try await server.send(
        .post, "/mcp", headers: [(name: "Authorization", value: "Bearer \(agent)")],
        body: Data(body.utf8))
      #expect(answer.status == 200)
      return try rpcError(answer.body)
    }
    let notJSON = try await sent("{")
    #expect(notJSON.id == nil)
    #expect(notJSON.code == -32_700)
    #expect(
      notJSON.message
        == #"parse error: the body is not JSON: send one JSON-RPC request, {"jsonrpc":"2.0","id":1,"method":"tools/list"}"#
    )
    let noMethod = try await sent(#"{"jsonrpc":"2.0","id":1}"#)
    #expect(noMethod.id == 1)
    #expect(noMethod.code == -32_600)
    #expect(
      noMethod.message
        == "invalid request: method is missing: a request is one JSON object of \"jsonrpc\": \"2.0\", an "
        + "\"id\" that is a number or a string, and a \"method\", one of initialize, ping, tools/list, tools/call"
    )
    // a notification with no method is no notification: it is answered, with no id
    let neither = try await sent(#"{"jsonrpc":"2.0"}"#)
    #expect(neither.id == nil)
    #expect(neither.code == -32_600)
    let numberMethod = try await sent(#"{"jsonrpc":"2.0","id":7,"method":5}"#)
    #expect(numberMethod.id == 7)
    #expect(numberMethod.code == -32_600)
    #expect(
      numberMethod.message.hasPrefix("invalid request: method does not read: "),
      "\(numberMethod.message)")
    // JSON, but no request object: a batch is not taken
    let list = try await sent("[]")
    #expect(list.id == nil)
    #expect(list.code == -32_600)
    #expect(
      list.message.hasPrefix("invalid request: the request does not read: "), "\(list.message)")
    let objectID = try await sent(#"{"jsonrpc":"2.0","id":{},"method":"ping"}"#)
    #expect(objectID.id == nil)
    #expect(objectID.code == -32_600)
    #expect(
      objectID.message.hasPrefix("invalid request: id does not read: "), "\(objectID.message)")
    let badArgument = try await sent(
      #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"groups","arguments":{"project":[]}}}"#
    )
    #expect(badArgument.id == 2)
    #expect(badArgument.code == -32_602)
    #expect(
      badArgument.message
        == "tools/call: params.arguments.project does not read: params is {\"name\": a tool tools/list names, "
        + "\"arguments\": an object whose each value is a string, a number, true or false}")
    let noParams = try await sent(#"{"jsonrpc":"2.0","id":3,"method":"tools/call"}"#)
    #expect(noParams.id == 3)
    #expect(noParams.code == -32_602)
    #expect(noParams.message.hasPrefix("tools/call: params is missing: "), "\(noParams.message)")
  }
}
