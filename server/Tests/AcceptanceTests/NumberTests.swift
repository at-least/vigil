import Foundation
import Testing
import VigilHarness
import VigilWire

@testable import AcceptanceFixtures

/// A number of a batch, as the schema names it.
struct SentNumber: Hashable, Comparable {
  /// Its type and name, as `LogLine.at`.
  var field: String
  /// The schema's type of it: `Int`, `Int64`, `Double` or `Date`.
  var type: String

  static func < (a: SentNumber, b: SentNumber) -> Bool { a.field < b.field }

  /// What is sent of it: 0, the ends of what its field holds, and what lies just inside or past what it means. An Int64's
  /// end is a time's too: a body holds a time as a number.
  var values: [String] {
    let whole = ["0", "1", "-1", "2147483648", String(Int64.min), String(Int64.max)]
    return switch type {
    // the first and the last millisecond of the years the API takes
    case "Date": whole + ["-377705116800000", "253402300799999"]
    case "Double": ["0", "1e-300", "0.0000009", "0.000001", "1", "-1", "1.7976931348623157e308"]
    default: whole
    }
  }
}

/// Batches that hold a number each, by the number, of a schema's.
struct NumberSample {
  /// The number of the schema.
  var field: String
  /// The method that takes it.
  var path: String
  /// What the batch holds before the number, where its key stands more than once: the key's one place after it is meant.
  var after = ""
  /// A new batch that holds the number once by its key: each call's records are others.
  var batch: (_ index: Int) throws -> Data

  var key: String { field.split(separator: ".").last.map(String.init) ?? field }

  /// A batch with `value` where it holds the number.
  func batch(_ index: Int, holding value: String) throws -> Data {
    let text = String(decoding: try batch(index), as: UTF8.self)
    let place = try Regex("\"\(key)\":-?[0-9][-+0-9.eE]*")
    let head = after.isEmpty ? text.startIndex : text.firstRange(of: after)?.upperBound
    guard let head, text[head...].matches(of: place).count == 1 else {
      throw HarnessError(
        description: "\(field): one place of \(key) after '\(after)' is wanted in \(text)")
    }
    let tail = text[head...].replacing(place, with: "\"\(key)\":\(value)")
    return Data((text[..<head] + tail).utf8)
  }
}

/// Every number a caller may send by a schema's methods, read off the schema: each field, of a type an `Input` leads to,
/// whose own type is neither a text, a Bool nor one the schema declares.
func sentNumbers(ofSchema folder: String) throws -> [SentNumber] {
  try sentNumbers(
    in: String(
      contentsOf: checkout.appending(path: "sdk/swift/Schema/\(folder)/Batches.swift"),
      encoding: .utf8))
}

/// The same of a schema's text. A line in no form read here ends it, as it may declare a number: a field in another
/// spelling, or a case of a list or of a named value.
func sentNumbers(in text: String) throws -> [SentNumber] {
  var members: [String: [(name: String, type: String)]] = [:]
  var owner = ""
  for line in text.split(separator: "\n") {
    if let declared = line.firstMatch(of: /^\s*(?:struct|enum) (\w+)[^{}]*\{$/) {
      owner = String(declared.1)
      // each method's own is another, and all are one's to start from
      members[owner, default: []] += []
    } else if let field = line.firstMatch(of: /^\s+var (\w+): \[?(\w+)\??\]?\??$/) {
      members[owner]?.append((String(field.1), String(field.2)))
    } else if let one = line.firstMatch(of: /^\s+case (\w+)\((\w+)\)$/) {
      members[owner]?.append((String(one.1), String(one.2)))
    } else if line.firstMatch(of: /^\s*(\/\/|import \w+$|\}$|case \w+(, \w+)*$|case \w+ = "\w+"$)/)
      == nil
    {
      // a comment, an end and a case that holds nothing are all that declares no number
      throw HarnessError(description: "a line of the schema this test cannot read: \(line)")
    }
  }
  var numbers: Set<SentNumber> = []
  var reached: Set<String> = ["Input"]
  var next = ["Input"]
  while let type = next.popLast() {
    for member in members[type] ?? [] {
      if members[member.type] != nil {
        if reached.insert(member.type).inserted { next.append(member.type) }
      } else if !["String", "Bool"].contains(member.type) {
        numbers.insert(SentNumber(field: "\(type).\(member.name)", type: member.type))
      }
    }
  }
  return numbers.sorted()
}

/// A batch of each number an app sends by today's method.
private func appSamples() -> [NumberSample] {
  func sample(_ field: String, _ batch: @escaping (Int) throws -> Data) -> NumberSample {
    NumberSample(field: field, path: API.SendRecords.path, batch: batch)
  }
  func exit(_ field: String) -> NumberSample {
    sample(field) { try makeBatch(exits: [javaCrash(pid: Int32($0 + 1), message: "x")]) }
  }
  func logged(_ field: String, _ site: API.LogSite) -> NumberSample {
    sample(field) { index in
      try makeBatch(logged: [
        API.LoggedError(
          at: at(runStartMilliseconds + Int64(index)), severity: .error, message: "no stock",
          count: 1, site: site)
      ])
    }
  }
  let swift = API.LogSite.swift(
    API.SwiftSite(fileID: "Shop/Cart.swift", function: "load()", line: 7))
  let jvm = API.LogSite.jvm(
    API.JVMSite(frames: [
      API.JVMFrame(className: "app.shop.Cart", method: "load", file: "Cart.kt", line: 8)
    ]))
  let run = { (index: Int) in try makeBatch(operations: [operation(span: index + 1)]) }
  return [
    sample("Launch.rate") { _ in try makeBatch(start: true) },
    sample("LogLine.at") { _ in try makeBatch(logs: [log(0, .info, "a")]) },
    sample("LogLine.contextOf") {
      try makeBatch(
        logs: [log(0, .info, "a", contextOf: 1)],
        operations: [operation(span: 100 + $0, outcome: .failed, reason: "http 500")],
        sampled: false)
    },
    sample("Operation.start", run), sample("Operation.durationMs", run),
    sample("Operation.count", run),
    logged("LoggedError.at", swift), logged("LoggedError.count", swift),
    logged("SwiftSite.line", swift), logged("JVMFrame.line", jvm),
    exit("AndroidExit.reason"), exit("AndroidExit.status"), exit("AndroidExit.importance"),
    exit("AndroidExit.pssKB"), exit("AndroidExit.rssKB"), exit("AndroidExit.at"),
    exit("AndroidExit.pid"),
  ]
}

/// A batch of each number an app sends in one that says its own time.
private func timedAppSamples() -> [NumberSample] {
  func sample(_ field: String, _ batch: @escaping (Int) throws -> Data) -> NumberSample {
    NumberSample(field: field, path: API.SendBatch.path, batch: batch)
  }
  func holding(_ field: String, _ record: API.AppRecord) -> NumberSample {
    sample(field) { _ in try appBatch([record]) }
  }
  func exit(_ field: String) -> NumberSample {
    sample(field) {
      let exit = javaCrash(pid: Int32($0 + 1), message: "x")
      return try appBatch([.androidExit(API.AppExit(exit: exit, before: []))])
    }
  }
  func logged(_ field: String, _ site: API.LogSite) -> NumberSample {
    holding(
      field,
      .loggedError(
        API.AppError(
          at: at(runStartMilliseconds), severity: .error, message: "no stock", attributes: [],
          count: 1, site: site, traceID: nil, spanID: nil, before: [])))
  }
  let swift = API.LogSite.swift(
    API.SwiftSite(fileID: "Shop/Cart.swift", function: "load()", line: 7))
  let jvm = API.LogSite.jvm(
    API.JVMSite(frames: [
      API.JVMFrame(className: "app.shop.Cart", method: "load", file: "Cart.kt", line: 8)
    ]))
  let line = API.LineBefore(
    at: at(runStartMilliseconds), severity: .info, message: "before it", attributes: [])
  let dropped = API.AppRecord.dropped(
    API.Dropped(at: at(runStartMilliseconds), what: .lines, count: 1))
  return [
    sample("Input.sentAt") { _ in try appBatch([appRun()]) },
    sample("AppLaunch.startedAt") { _ in try appBatch([appRun()], launchStart: true) },
    holding("AppOperation.start", appRun()),
    holding("AppOperation.durationMicroseconds", appRun()),
    holding("LineBefore.at", appRun("checkout", .failed, before: [line])),
    logged("AppError.at", swift), logged("AppError.count", swift),
    logged("SwiftSite.line", swift), logged("JVMFrame.line", jvm),
    holding(
      "AppDiagnostic.at",
      .metricKitDiagnostic(
        API.AppDiagnostic(
          at: at(runStartMilliseconds), diagnostic: API.MetricKitDiagnostic(payloadJSON: "{}"),
          before: []))),
    holding(
      "KeptLines.at",
      .lines(API.KeptLines(at: at(runStartMilliseconds), lines: [], leftOut: 0))),
    holding(
      "KeptLines.leftOut",
      .lines(API.KeptLines(at: at(runStartMilliseconds), lines: [line], leftOut: 1))),
    holding("Dropped.at", dropped), holding("Dropped.count", dropped),
    exit("AndroidExit.reason"), exit("AndroidExit.status"), exit("AndroidExit.importance"),
    exit("AndroidExit.pssKB"), exit("AndroidExit.rssKB"), exit("AndroidExit.at"),
    exit("AndroidExit.pid"),
  ]
}

/// A line of a schema that may declare a number, in a form the reader above does not know, ends the test that reads it:
/// what it passed over would be a number never sent.
@Test func aLineOfASchemaThatIsNotReadIsSaid() throws {
  func schema(_ line: String) -> String {
    "struct Input {\n  /// How many.\n  var records: [Record]\n}\nenum Record {\n  \(line)\n}\n"
  }
  #expect(try sentNumbers(in: schema("case count(Int)")).map(\.field) == ["Record.count"])
  #expect(try sentNumbers(in: schema("case ok, failed")).isEmpty)
  for line in [
    "case many([Int])", "case at(time: Date)", "case both(Int, Int)", "case ok, count(Int)",
    "let count: Int", "var count = 0", "indirect case count(Int)",
    "struct Day { var count: Int }",
  ] {
    let error = #expect(throws: HarnessError.self) { try sentNumbers(in: schema(line)) }
    #expect(error?.description.contains(line) == true, "\(line)")
  }
}

/// Whatever number a client or a server's SDK sends, at the ends of what its field holds, is stored or refused by the
/// name of its field, and nothing that reads it later ends the server: a look, a daily pass and every answer. The fields
/// are read off the two schemas, so one added to them fails here until a batch holds it.
@Test func everyNumberSentIsStoredOrRefusedByItsFieldAndEndsNothing() async throws {
  let serverSamples = serverSamples() + timedServerSamples()
  let schemas = [("v1", appSamples() + timedAppSamples()), ("server-v1", serverSamples)]
  for (schema, samples) in schemas {
    let sampled = Set(samples.map(\.field)).sorted()
    #expect(sampled == (try sentNumbers(ofSchema: schema).map(\.field)), "\(schema)")
  }
  let credentials = Credentials()
  try await withFolder { folder in
    try await withServer(in: folder) { server in
      let appKey = try await createProject(server, "shop")
      let serverKey = try await createServerKey(server, "shop")
      await credentials.set(
        key: appKey, ci: "", agent: try await createToken(server, "daily-agent"))
      // what the samples are sent of is each service's second release, so it is compared with a first
      for version in ["1.3.0", "1.4.0"] {
        try await launches(server, key: appKey, version: version, count: 4)
      }
      // the build the samples' installs run
      try await releaseStep(server, key: appKey, version: "1.4.0", build: "212")
      func send(_ body: Data, of sample: NumberSample, _ schema: String) async throws -> Response {
        let key = schema == "v1" ? appKey : serverKey
        return try await server.send(
          .post, "/" + sample.path, headers: [(name: "Authorization", value: "Bearer \(key)")],
          body: body)
      }
      for sample in serverSamples {
        let first = String(decoding: try sample.batch(0), as: UTF8.self).replacing(c1, with: c2)
        let answer = try await send(Data(first.utf8), of: sample, "server-v1")
        #expect(answer.status == 200, "\(sample.field)")
      }
      // so what is sent as sampled at the least rate is held, and weighs a million
      for service in ["android", "shop-api"] {
        let set = try await server.run([
          "service", "set", "shop", service, "--rate", "0.000001",
        ])
        #expect(set.end == .exited(0), "\(set.stderr)")
      }
      var index = 0
      for (schema, samples) in schemas {
        let numbers = try sentNumbers(ofSchema: schema)
        for sample in samples {
          // the clock stands, and a project may call so many times a second
          try server.clock.advance(seconds: 1)
          for value in numbers.first(where: { $0.field == sample.field })?.values ?? [] {
            index += 1
            let answer = try await send(
              try sample.batch(index, holding: value), of: sample, schema)
            guard answer.status != 200 else { continue }
            let words =
              "\(sample.field) of \(value): \(String(decoding: answer.body, as: UTF8.self))"
            #expect(answer.status == 400, "\(words)")
            let named = try errors(answer.body).first?.source?.parameter.split(separator: ".").last
            #expect(named.map(String.init) == sample.key, "\(words)")
          }
        }
      }
      try await waitForTheWorker(server)
      try await askEverything(server, token: await credentials.agent)
    }
    // the first releases' deploys are decided, then the server's second, and at last the app's, its first day swept
    for hours in [2, 30, 24 * 40] as [Int64] {
      try await withServer(in: folder, clockOffsetSeconds: hours * hourSeconds) { server in
        try await waitForTheStartPasses(server)
        try await askEverything(server, token: await credentials.agent)
        if hours == 2 {
          let status = try Lines(
            await answered(server, token: await credentials.agent, ["status"]))
          // `-` is a service with none
          let exposures = try status.records("services").values("sessions_or_roots/sampled")
            .compactMap(\.self)
          for exposure in exposures {
            let after = exposure.split(separator: ">").last ?? ""
            let estimate = after.split(separator: "/").first.flatMap { Int($0) } ?? 0
            #expect(estimate >= 1_000_000, "\(exposure)")
          }
          #expect(exposures.count == 2, "\(exposures)")
        }
        let stopped = try server.journal().filter {
          $0.contains(#": stopped""#) || $0.contains(#": failed""#)
        }
        #expect(stopped.isEmpty, "\(hours) h: \(stopped)")
        let isDecided = try server.journal().contains { $0.contains(#""msg":"verdict""#) }
        #expect(isDecided, "\(hours) h")
      }
    }
  }
}

/// What the server answers one query, a tool's name and its arguments as the CLI takes them. Asked of it by HTTP, as the
/// hundreds asked here would each start a process of the CLI's.
private func query(_ server: Server, token: String, _ call: [String]) async throws -> Response {
  var url = URLComponents()
  url.path = "/api/v1/\(call[0])"
  url.queryItems = stride(from: 1, to: call.count, by: 2).map {
    URLQueryItem(name: String(call[$0].dropFirst(2)), value: call[$0 + 1])
  }
  let path = try #require(url.string)
  return try await server.send(
    .get, path, headers: [(name: "Authorization", value: "Bearer \(token)")])
}

/// The text of a query that is to be answered.
@discardableResult
private func answered(_ server: Server, token: String, _ call: [String]) async throws -> String {
  let answer = try await query(server, token: token, call)
  let text = String(decoding: answer.body, as: UTF8.self)
  guard answer.status == 200 else {
    throw HarnessError(description: "\(call): \(answer.status) \(text)")
  }
  return text
}

/// Asks each query of an agent, of each service, and each finding's brief.
private func askEverything(_ server: Server, token: String) async throws {
  try await answered(server, token: token, ["status"])
  for finding in try await work(server, token: token, all: true) {
    try await answered(server, token: token, ["brief", "--id", finding.id])
  }
  try await answered(
    server, token: token,
    ["trace", "--project", "shop", "--id", "4bf92f3577b34da6a3ce929d0e0e4736"])
  for service in ["android", "shop-api"] {
    let asked = ["--project", "shop", "--service", service]
    try await answered(server, token: token, ["operations"] + asked + wholeRun)
    let groups = try Lines(
      await answered(server, token: token, ["groups"] + asked + wholeRun))
    for group in try groups.records("groups").values("id").compactMap(\.self) {
      let listed = try Lines(
        await answered(server, token: token, ["groups", "--group", group] + asked + wholeRun))
      for report in try listed.records("reports").values("report").compactMap(\.self) {
        try await answered(server, token: token, ["report", "--id", report])
      }
    }
    // the days the numbers sent as times are in: the first the API takes is before any a call can name
    for day in ["1970-01-01", "9999-12-31"] {
      let window = ["--from", "\(day)T00:00:00Z", "--to", "\(day)T23:59:59Z"]
      try await answered(server, token: token, ["logs"] + asked + window)
    }
  }
}

/// Whatever number or time a call gives a query, it is answered or refused, and the server answers the next.
@Test func everyNumberOfACallIsAnsweredOrRefused() async throws {
  try await withServer { server in
    let key = try await createProject(server, "shop")
    let agent = try await createToken(server, "daily-agent")
    try await launches(server, key: key, version: "1.0", count: 1, exits: [crashG(1)])
    let whole = ["-9223372036854775808", "-1", "0", "9223372036854775807", "9223372036854775808"]
    // the years a time is read in, whose ends lie further apart than an Int64 of microseconds, and two past them
    let times = [
      "0000-01-01T00:00:00Z", "0001-01-03T00:00:00Z", "294247-01-10T04:00:54Z",
      "999999999-01-01T00:00:00Z", "9999999999-01-01T00:00:00Z",
    ]
    let service = ["--project", "shop", "--service", "android"]
    var calls: [[String]] = []
    for value in whole {
      calls += [["report", "--id", value], ["report", "--id", "1", "--skip", value]]
      calls += [["findings", "--cursor", value], ["groups", "--group", value] + service]
      calls += ["groups", "operations", "logs"].map { [$0, "--skip", value] + service }
      calls += [["logs", "--limit", value] + service, ["brief", "--id", value]]
    }
    for name in ["groups", "operations", "logs"] {
      for from in times {
        calls += [[name, "--from", from] + service, [name, "--to", from] + service]
        calls += times.map { [name, "--from", from, "--to", $0] + service }
      }
    }
    for call in calls {
      let answer = try await query(server, token: agent, call)
      let text = String(decoding: answer.body, as: UTF8.self)
      #expect([200, 400, 404].contains(answer.status), "\(call): \(answer.status) \(text)")
    }
    try await must(server, token: agent, ["status"])
  }
}
