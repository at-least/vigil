import Foundation
import Testing
import VigilHarness
import VigilServerWire
import VigilWire

@testable import AcceptanceFixtures

// server/SPEC.md 5.1 says why a run of combining marks is cut, and where:
// each entry a caller's text comes in by is given runs that long and held to the processor's time it takes.

/// `count` marks whose classes are out of order, half above their letter and then half beneath, 2 bytes each: the kind of
/// run Swift sorts. One hash of 64,000 took a second in a release build on an Intel Core Ultra 7 270K Plus.
private func marks(_ count: Int) -> String {
  String(repeating: "\u{301}", count: count / 2) + String(repeating: "\u{316}", count: count / 2)
}

/// A text of a batch or a call: 64,000 of `marks` after a letter, or as many letters of 2 bytes, which no form of Unicode's
/// writes otherwise.
private enum Text: CaseIterable {
  case unmarked, marked

  var run: String { "a" + of(64_000) }

  /// What stands for `run` in a version and in a host, which are refused where they are long and are cut before that: the
  /// letters' bytes stand in a message instead, by `restOfNames`, so that either batch has as many and is stored.
  var name: String { self == .marked ? run : "a" }

  /// What `count` names of `name` leave out of as many runs.
  func restOfNames(_ count: Int) -> String {
    String(repeating: String(run.dropFirst(name.count)), count: count)
  }

  /// What an answer shows of `run`: the letter with the marks that stay, or the first letters.
  var shown: String {
    self == .marked ? "a" + String(repeating: "\u{301}", count: 30) : String(run.prefix(20))
  }

  func of(_ count: Int) -> String {
    self == .marked ? marks(count) : String(repeating: "\u{436}", count: count)
  }
}

/// What a server may take for calls whose texts are marks, of what it takes for the same calls with letters just before, so how
/// fast the machine is changes neither. Measured on an Intel Core Ultra 7 270K Plus, with the runs cut and with the cut taken
/// out of the server: a server's batch 0.05 and 5.5 to 12, an app's 0.5 and 29, a mapping 0.6 and 289, a tool's value 0.08 and
/// 29. A head 1, and 161 where the server compares it as a String. The letters take 0.25 s or more, of which the system
/// counts hundredths.
///
/// Two ways take no longer uncut, and are held by what is answered: a body's name, which OneRPC refuses with such a run, and a
/// URL's value, which is 24,000 bytes at the most and which nothing hashes (`aQueryValueOfMarkRunsIsSaidBackCut`).
private let mostTimesTheLetters = 2.5

/// The processor's time that a server took for the same calls, with letters and then with marks.
private struct Times {
  var ofLetters: Duration
  var ofMarks: Duration

  var areOfTheSize: Bool { ofMarks < ofLetters * mostTimesTheLetters }

  init(_ server: Server, _ calls: (Text) async throws -> Void) async throws {
    func time(_ text: Text) async throws -> Duration {
      let before = try server.processorTime()
      try await calls(text)
      return try server.processorTime() - before
    }
    ofLetters = try await time(.unmarked)
    ofMarks = try await time(.marked)
  }
}

/// The marks of a text as a client that writes JSON in ASCII alone does.
private func escaped(_ text: String) -> String {
  text.unicodeScalars.map { $0.isASCII ? String($0) : "\\u0" + String($0.value, radix: 16) }
    .joined()
}

/// An app's batch whose every kind of record holds runs, a text inside a text's among them, is stored, and its reports
/// are read, grouped and shown.
@Test func anAppsBatchOfMarkRunsTakesWhatItsSizeDoes() async throws {
  try await withServer { server in
    let token = try await createToken(server, "daily-agent")
    let times = try await Times(server) { text in
      let project = "shop-\(text)"
      let key = try await createProject(server, project)
      let run = text.run
      // the last abort message of a tombstone stands, so one is put after the recorded tombstone's fields
      let message = Array(run.utf8)
      let length = message.count
      let tombstone =
        try fixture("android/tombstone.pb")
        + Data([
          14 << 3 | 2, UInt8(length & 0x7F | 0x80), UInt8(length >> 7 & 0x7F | 0x80),
          UInt8(length >> 14),
        ]) + Data(message)
      let threads = "Subject: \(run)\n\"main\" prio=5\n  at app.shop.\(run).load(Cart.kt:8)\n\n"
      let payload = String(decoding: try fixture("ios/crash-diagnostic.json"), as: UTF8.self)
        .replacingOccurrences(
          of: #""binaryName" : "MXProbe""#, with: #""binaryName" : "\#(escaped(run))""#)
      #expect(payload.contains(text == .marked ? #"\u0316"# : #"\u0436"#))
      var stack = exitRecord(
        reason: 4, pid: 1,
        javaStackTrace: "app.shop.E\(run): \(run)\n\tat app.shop.\(run).load(Cart.kt:8)\n")
      stack.releaseVersion = text.name
      stack.releaseBuild = "9"
      let batch = try makeBatch(
        logs: [
          log(
            runStartMilliseconds, .info, run + text.restOfNames(2),
            attributes: [.init(key: run, value: run)])
        ],
        operations: [operation(run, span: 1, outcome: .failed, reason: run)],
        exits: [
          stack, exitRecord(reason: 6, pid: 2, trace: Data(threads.utf8)),
          exitRecord(reason: 5, pid: 3, trace: tombstone),
        ], diagnostics: [payload],
        logged: [
          API.LoggedError(
            at: at(runStartMilliseconds), severity: .error, message: run, count: 1,
            site: .swift(API.SwiftSite(fileID: run, function: run, line: 3)))
        ], version: text.name)
      #expect(batch.count > 2 << 20)
      #expect(try await sendRecords(server, key: key, batch, gzipped: true).status == 200)
      try await waitForTheWorker(server)
      let groups = try await groups(server, token: token, project)
      // the native crash names a library no symbol file was uploaded for, and is in none
      #expect(groups.count == 4)
      let isCut = groups.contains { $0.title.contains(text.shown) }
      #expect(isCut)
      let first: Int64 = text == .unmarked ? 1 : 6
      for report in first..<first + 5 {
        #expect(try await answeredReport(server, token: token, report).isRead)
      }
      let messages = try await messages(server, token: token, project)
      let isShown = messages.count == 1 && messages[0].contains(text.shown)
      #expect(isShown)
      if text == .marked { #expect(messages == [text.shown]) }
    }
    #expect(times.areOfTheSize, "\(times)")
  }
}

/// A server's batch whose every kind of record holds runs.
private func serversBatch(of text: Text, service: String) throws -> Data {
  let run = text.run
  typealias Wire = VigilServerWire.API
  let site = Wire.ServerSite(fileID: run, function: run, line: 3)
  func line(_ severity: Wire.ServerSeverity, _ rest: String = "") -> Wire.ServerLine {
    Wire.ServerLine(
      at: at(runStartMilliseconds), severity: severity, message: run + rest,
      attributes: [Wire.ServerAttribute(key: run, value: run)])
  }
  let span = Wire.Span(
    spanID: "00f067aa0ba902b7", name: run, start: at(runStartMilliseconds),
    durationMicroseconds: 1_500, outcome: .failed, reason: run, isPastBudget: false,
    attributes: [])
  return try VigilServerWire.OneRPCWire.json(
    of: Wire.SendServerRecords.Input(
      batchID: UUID().uuidString.lowercased(),
      process: Wire.ServerProcess(
        service: service, version: text.name, environment: .production,
        instance: UUID().uuidString.lowercased(), host: text.name),
      records: [
        .trace(
          Wire.TracePart(
            traceID: "4bf92f3577b34da6a3ce929d0e0e4736", origin: run, spans: [span], lines: []
          )),
        .line(Wire.LooseLine(line: line(.error), errorSite: site, before: [])),
        .counted(
          Wire.CountedProblems(
            of: .loggedError(Wire.CountedError(site: site, severity: .error, message: run)),
            count: 2)),
        .counted(
          Wire.CountedProblems(
            of: .operation(Wire.CountedOperation(name: run, origin: run)), count: 2)),
        .own(line(.warn, text.restOfNames(2))),
      ]), nameOfTheWhole: "the batch")
}

/// Such a batch, stored, and one that is refused as its service's name is a run.
@Test func aServersBatchOfMarkRunsTakesWhatItsSizeDoes() async throws {
  try await withServer { server in
    let token = try await createToken(server, "daily-agent")
    _ = try await createProject(server, "shop")
    let key = try await createServerKey(server, "shop")
    func send(_ batch: Data) async throws -> Response {
      try await server.send(
        .post, "/" + VigilServerWire.API.SendServerRecords.path,
        headers: [(name: "Authorization", value: "Bearer \(key)")], body: batch)
    }
    let ofStored = try await Times(server) { text in
      let service = "shop-\(text)"
      let answer = try await send(try serversBatch(of: text, service: service))
      #expect(answer.status == 200, "\(String(decoding: answer.body.prefix(400), as: UTF8.self))")
      try await waitForTheWorker(server)
      let groups = try await groups(server, token: token, service: service)
      let isShown = groups.contains { $0.title.contains(text.shown) }
      #expect(isShown)
    }
    #expect(ofStored.areOfTheSize, "\(ofStored)")
    let ofRefused = try await Times(server) { text in
      let answer = try await send(try serversBatch(of: text, service: text.run))
      #expect(answer.status == 400, "\(String(decoding: answer.body.prefix(400), as: UTF8.self))")
    }
    #expect(ofRefused.areOfTheSize, "\(ofRefused)")
  }
}

/// A tool's call by each way its arguments come in, a name and a value of a body's each. A value of the URL's writes a mark
/// in six bytes, so it holds a sixth of a request's head at the most.
@Test func aToolsCallOfMarkRunsTakesWhatItsSizeDoes() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let authorization =
      "Host: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nContent-Length: 0\r\n\r\n"
    // each way against its own time for letters: a long way would hide what a short one takes
    for (body, words) in [
      ({ #"{"id":"\#($0.run)","text":"x"}"# }, "no finding"),
      ({ #"{"\#(escaped($0.run))":"x"}"# }, "it takes id, text"),
    ] as [((Text) -> String, String)] {
      let times = try await Times(server) { text in
        let body = body(text)
        for _ in 0..<8 {
          let answer = try await server.send(
            .post, "/api/v1/findings/note",
            headers: [(name: "Authorization", value: "Bearer \(token)")],
            body: Data(body.utf8))
          let said = String(decoding: answer.body, as: UTF8.self)
          #expect(said.contains(words), "\(said.prefix(400))")
        }
        let called = try await mcpCall(
          server, token: token, #"{"name":"note","arguments":\#(body)}"#)
        #expect(called.isError)
        #expect(called.text.contains(words), "\(called.text.prefix(400))")
      }
      #expect(times.areOfTheSize, "\(times)")
    }
    let times = try await Times(server) { text in
      let written = text.of(12_000).utf8.map { "%" + String($0, radix: 16) }.joined()
      for _ in 0..<100 {
        let status = try server.status(
          ofHead:
            "GET /api/v1/groups?project=\(written)&service=\(written.prefix(3_000)) HTTP/1.1\r\n"
            + authorization)
        #expect(status == 404)
      }
    }
    #expect(times.areOfTheSize, "\(times)")
  }
}

/// A request's head, as long as one may be: the path and `Authorization`, read before any key is known, and a batch's
/// `Content-Encoding`, read after it. A body sent with no key's leave is not read at all. `Connection` is no head here: Hummingbird, and not vigil, compares it, as a String
/// (server/SPEC.md 5.1).
@Test func aStrangersHeadOfMarkRunsTakesWhatItsSizeDoes() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let times = try await Times(server) { text in
      let long = text.of(38_000)
      for _ in 0..<20 {
        for (head, status) in [
          // a URL that is not ASCII is none, and is answered so before any route is asked
          ("GET /a\(long) HTTP/1.1\r\n", 400),
          ("GET /api/v1/groups?a\(long)=1 HTTP/1.1\r\n", 400),
          ("POST /mcp HTTP/1.1\r\nAuthorization: B\(long)\r\n", 401),
          ("POST /mcp HTTP/1.1\r\nAuthorization: Bearer B\(long)\r\n", 401),
          (
            "POST /\(API.SendRecords.path) HTTP/1.1\r\nAuthorization: Bearer \(key)\r\n"
              + "Content-Encoding: g\(long)\r\n", 415
          ),
        ] {
          let answered = try server.status(
            ofHead: head + "Host: 127.0.0.1\r\nContent-Length: 0\r\n\r\n")
          #expect(answered == status)
        }
      }
    }
    #expect(times.areOfTheSize, "\(times)")
  }
}

/// A run in a mapping: in a class's name, and in a rewrite's header as an escape.
@Test func aMappingOfMarkRunsTakesWhatItsSizeDoes() async throws {
  try await withServer { server in
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    let times = try await Times(server) { text in
      let project = "shop-\(text)"
      let key = try await createProject(server, project)
      let run = text.run
      let mapping = mappingNamed(
        anrMapID,
        "app.C\(run) -> a.b:\n    1:1:void load():42:42 -> c\n"
          + #"# {"id":"com.android.tools.r8.outlineCallsite","positions":{"\#(escaped(run))":1,"\#(escaped(run))b":2}}"#
          + "\n")
      #expect(try await uploadSymbolFile(server, ci: ci, project: project, mapping).status == 200)
      try await send(
        server, key: key,
        (Int32(1)...10).map {
          exitRecord(
            reason: 4, pid: $0,
            javaStackTrace: "java.lang.Error: x\n\tat a.b.c(r8-map-id-\(anrMapID):1)\n")
        })
      let named = try await answeredReport(
        server, token: token, text == .unmarked ? 1 : 11
      ).frames.first
      #expect(named?.contains(text.shown) == true, "\(named ?? "-")")
    }
    #expect(times.areOfTheSize, "\(times)")
  }
}

/// The line a registration is refused for is said back at its first 80 characters, and a letter with all its marks is one.
@Test func aRegistrationsLineOfMarkRunsIsSaidBackCut() async throws {
  try await withServer { server in
    _ = try await createProject(server, "shop")
    let ci = try await createToken(server, "deploy-step", scope: "ci")
    let answer = try await server.send(
      .post, "/api/v1/releases?project=shop&service=shop-api&version=1",
      headers: [(name: "Authorization", value: "Bearer \(ci)")], body: Data(Text.marked.run.utf8))
    #expect(answer.status == 400)
    let words = String(decoding: answer.body, as: UTF8.self)
    #expect(
      words.contains("line 1 of the body, \\\"\(Text.marked.shown)\\\", is no commit's SHA"),
      "\(words.prefix(400))")
  }
}

/// OneRPC refuses a method's body whose key or known value holds such a run. The body is cut before OneRPC reads it, so no
/// crash of a batch is refused for one: here in a key no field has and in the known value that names the build.
@Test func aMethodsBodyWithRunsInAKeyAndAValueIsStored() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let long = "x" + String(repeating: "\u{301}", count: 31)
    for written in [long, escaped(long)] {
      let batch = String(
        decoding: try makeBatch(exits: [javaCrash(pid: 1, message: long)]), as: UTF8.self)
      let withRuns =
        batch
        .replacing(#""launchStart":"#, with: #""\#(written)":1,"launchStart":"#)
        .replacing(#""environment":"production""#, with: #""environment":"\#(written)""#)
      #expect(withRuns.components(separatedBy: written).count >= 3)
      let answer = try await sendRecords(server, key: key, Data(withRuns.utf8))
      #expect(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
    }
    let stored = try server.journal().filter { $0.contains(#""msg":"ingest: stored""#) }
    #expect(stored.count == 2)
    let eachHoldsItsReport = stored.allSatisfy { $0.contains(#""reports":1"#) }
    #expect(eachHoldsItsReport, "\(stored)")
  }
}

/// A mark in a URL's value is written in six bytes, so it is one only once they are decoded.
@Test func aQueryValueOfMarkRunsIsSaidBackCut() async throws {
  try await withServer { server in
    let token = try await createToken(server, "daily-agent")
    let answer = try await server.send(
      .get, "/api/v1/groups?project=x" + String(repeating: "%CC%81", count: 31) + "&service=ios",
      headers: [(name: "Authorization", value: "Bearer \(token)")])
    #expect(answer.status == 404)
    let words = String(decoding: answer.body, as: UTF8.self)
    let marks = words.unicodeScalars.count { $0 == "\u{301}" }
    #expect(marks == 30, "\(words)")
  }
}

/// An uploaded mapping's text is cut before it is stored, and a frame shows a class's name of it.
@Test func aMappingsClassOfMarkRunsIsNamedCut() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let ci = try await createToken(server, "release-step", scope: "ci")
    let token = try await createToken(server, "daily-agent")
    let mapping = mappingNamed(
      anrMapID,
      "app.C\(String(repeating: "\u{301}", count: 31)) -> a.b:\n    1:1:void load():42:42 -> c\n")
    #expect(try await uploadSymbolFile(server, ci: ci, project: "shop", mapping).status == 200)
    try await send(
      server, key: key,
      [
        exitRecord(
          reason: 4, pid: 1,
          javaStackTrace: "java.lang.Error: x\n\tat a.b.c(r8-map-id-\(anrMapID):1)\n")
      ])
    // the file of a frame that gives none is named by its class, so the run stands in both
    let kept = "C" + String(repeating: "\u{301}", count: 30)
    let named = try await answeredReport(server, token: token, 1).frames.first
    #expect(named == "app.\(kept).load (\(kept).java:42)")
  }
}

/// The error of a JSON-RPC answer, whose id is null where the request's was not read.
private func mcpError(_ server: Server, token: String, _ body: Data) async throws -> (
  code: Int, message: String
) {
  struct Reply: Decodable {
    struct Failure: Decodable {
      var code: Int
      var message: String
    }
    var error: Failure
  }
  let answer = try await server.send(
    .post, "/mcp", headers: [(name: "Authorization", value: "Bearer \(token)")], body: body)
  try #require(answer.status == 200)
  let error = try JSONDecoder().decode(Reply.self, from: answer.body).error
  return (error.code, error.message)
}

/// JSON in UTF-16 is refused in words: its decoder takes it, and the cut reads UTF-8 alone. MCP is answered in JSON-RPC.
@Test func aBodyOfUTF16IsRefused() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let batch = String(decoding: try makeBatch(), as: UTF8.self)
    let answer = try await sendRecords(
      server, key: key, try #require(batch.data(using: .utf16LittleEndian)))
    #expect(answer.status == 400)
    #expect(String(decoding: answer.body, as: UTF8.self).contains("send the same JSON in UTF-8"))
    let token = try await createToken(server, "daily-agent")
    let ping = try #require(
      #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.data(using: .utf16LittleEndian))
    let (code, message) = try await mcpError(server, token: token, ping)
    #expect(code == -32_700)
    #expect(message.contains("send the same JSON in UTF-8"), "\(message)")
  }
}

/// A gzip stream has a NUL among its first four bytes, as JSON in UTF-16 has, and is told as what it is: a batch may be sent
/// so with its header, and no other body.
@Test func aGzippedBodyThatNoHeaderNamesIsToldWhatItIs() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let token = try await createToken(server, "daily-agent")
    let batch = try gzip(makeBatch())
    #expect(Array(batch.prefix(4)) == [0x1F, 0x8B, 8, 0])
    let unnamed = try await sendRecords(server, key: key, batch)
    #expect(unnamed.status == 400)
    let ofBatch = String(decoding: unnamed.body, as: UTF8.self)
    #expect(
      ofBatch.contains(
        "the body is gzip and no Content-Encoding says so: send it with Content-Encoding: gzip, or send the JSON plain"
      ), "\(ofBatch)")
    let twice = try await sendRecords(server, key: key, batch, gzipped: true)
    #expect(twice.status == 400)
    let ofTwice = String(decoding: twice.body, as: UTF8.self)
    #expect(ofTwice.contains("the body is gzip within its gzip"), "\(ofTwice)")
    let called = try await server.send(
      .post, "/api/v1/findings/note", headers: [(name: "Authorization", value: "Bearer \(token)")],
      body: try gzip(Data(#"{"id":"F1","text":"x"}"#.utf8)))
    #expect(called.status == 400)
    let ofCall = String(decoding: called.body, as: UTF8.self)
    let words = "the body is gzip, which this route does not take: send the JSON plain"
    #expect(ofCall.contains(words), "\(ofCall)")
    let (code, message) = try await mcpError(
      server, token: token, try gzip(Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)))
    #expect(code == -32_700)
    #expect(message.contains(words), "\(message)")
  }
}
