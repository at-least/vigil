import Foundation
import Logging
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

private struct NoStock: Error, CustomStringConvertible {
  var description: String { "3 of 7 left" }
}

private struct NoWords: Error, CustomStringConvertible {
  var description: String { "" }
}

private func makeLogger(_ recorder: Recorder, level: Logger.Level = .trace) -> Logger {
  var logger = Logger(label: "shop") { _ in VigilLogHandler(recorder: recorder) }
  logger.logLevel = level
  return logger
}

/// swift-log's seven levels as vigil's four severities; its `notice` is a normal event worth noting.
@Test func aLoggerCallIsALineOfItsSeverity() {
  let recorder = makeRecorder(settings(rate: 1), draw: 0)
  let logger = makeLogger(recorder)
  for level in Logger.Level.allCases {
    logger.log(level: level, "\(level)")
  }
  #expect(
    recorder.sent().loose.map { "\($0.line.message) \($0.line.severity.rawValue)" } == [
      "trace info", "debug info", "info info", "notice info", "warning warn", "error error",
      "critical fatal",
    ])
  let quiet = makeLogger(recorder, level: .warning)
  quiet.info("asked")
  #expect(recorder.sent().isEmpty)
}

@Test func aLoggerCallsMetadataAndPlaceAreKept() throws {
  let recorder = makeRecorder(settings(rate: 1), draw: 0)
  var handler = VigilLogHandler(recorder: recorder)
  handler.metadata = ["who": "handler", "kept": "handler"]
  handler.metadataProvider = Logger.MetadataProvider { ["who": "provider", "request": "7"] }
  var logger = Logger(label: "shop") { _ in handler }
  logger[metadataKey: "shop"] = "east"
  let line = #line + 1
  logger.error("no stock", error: NoStock(), metadata: ["who": "call", "ids": ["1", "2"]])
  let sent = try #require(recorder.sent().loose.first)
  #expect(
    sent.errorSite
      == API.ServerSite(fileID: #fileID, function: #function, line: line))
  let attributes = Dictionary(
    uniqueKeysWithValues: sent.line.attributes.map { ($0.key, $0.value) })
  #expect(attributes["who"] == "call")
  #expect(attributes["request"] == "7")
  #expect(attributes["kept"] == "handler")
  #expect(attributes["shop"] == "east")
  #expect(attributes["ids"] == #"["1", "2"]"#)
  #expect(attributes["error.message"] == "3 of 7 left")
  #expect(attributes["error.type"]?.hasSuffix("NoStock") == true)
  #expect(sent.line.attributes.map(\.key) == attributes.keys.sorted())
}

private struct URI: CustomStringConvertible, Sendable {
  var description: String { "/orders?coupon=k3yword" }
}

/// The attributes of three lines that hold `own` and the one `key`: a call that names the key, one of a logger that holds
/// it, and one of a logger whose metadata provider gives it.
private func sent(
  _ key: String, _ value: Logger.MetadataValue, beside own: Logger.Metadata
) throws -> [(line: String, attributes: [String: String])] {
  let recorder = makeRecorder(settings(rate: 1), draw: 0)
  let given = [key: value]
  makeLogger(recorder).info("the call's", metadata: own.merging(given) { $1 })
  var logger = makeLogger(recorder)
  logger[metadataKey: key] = value
  logger.info("the logger's", metadata: own)
  var handler = VigilLogHandler(recorder: recorder)
  handler.metadataProvider = Logger.MetadataProvider { given }
  Logger(label: "shop") { _ in handler }.info("a provider's", metadata: own)
  let lines = recorder.sent().loose.map(\.line)
  try #require(lines.map(\.message) == ["the call's", "the logger's", "a provider's"])
  return lines.map { line in
    (line.message, Dictionary(uniqueKeysWithValues: line.attributes.map { ($0.key, $0.value) }))
  }
}

/// As Hummingbird's `LogRequestsMiddleware` writes a line for each request, and as a logger or a metadata provider that was
/// given the URI would. What the server itself writes is its own, also under a name that a span's attribute would be left
/// out by, or that a header is.
@Test func aRequestsLoggedURIIsCutAfterItsPathAndEveryOtherKeyIsSentAsItIs() throws {
  let own: Logger.Metadata = [
    "hb.request.method": "GET", "url.query": "a=b", "client.address": "east", "url.path": "/a?b",
    "note": "why?#1", "cookie": "oat", "headers": ["cookie": "oat"],
    "http.request.header.cookie": "oat",
  ]
  var wanted = own.mapValues(\.description)
  wanted["hb.request.path"] = "/orders"
  for (line, attributes) in try sent("hb.request.path", .stringConvertible(URI()), beside: own) {
    #expect(attributes == wanted, "\(line)")
  }
}

/// As `LogRequestsMiddleware` writes the headers it is told to, their names in lower case, as another writer may spell them,
/// and as swift-log's own dictionary.
@Test(arguments: [
  "authorization", "cookie", "set-cookie", "Authorization", "Cookie", "Set-Cookie", "COOKIE",
])
func aRequestsLoggedHeadersAreSentWithoutThoseThatSignAUserIn(_ header: String) throws {
  for (kept, value) in [
    ("accept", "a?b"), ("x-forwarded-for", "192.0.2.4"), ("Referer", "https://shop.example/a?b"),
  ] {
    let headers = [header: "k3yword", kept: value]
    for given in [
      Logger.MetadataValue.stringConvertible(headers),
      .dictionary(headers.mapValues { .string($0) }),
    ] {
      for (line, attributes) in try sent("hb.request.headers", given, beside: ["note": "why?"]) {
        #expect(
          attributes == ["note": "why?", "hb.request.headers": [kept: value].description],
          "\(line): \(given)")
      }
    }
  }
}

/// A dictionary's own order is another in each process, by which two lines of one request's headers would differ.
@Test func aRequestsLoggedHeadersAreSentInTheOrderOfTheirNames() throws {
  let names = (0..<20).map { "x-\(100 + $0)" }
  let headers = Dictionary(uniqueKeysWithValues: names.map { ($0, "a \"b\"") })
  let wanted = "[" + names.map { #""\#($0)": "a \"b\"""# }.joined(separator: ", ") + "]"
  for given in [
    Logger.MetadataValue.stringConvertible(headers),
    .dictionary(headers.mapValues { .string($0) }),
  ] {
    for (line, attributes) in try sent("hb.request.headers", given, beside: [:]) {
      #expect(attributes == ["hb.request.headers": wanted], "\(line)")
    }
  }
  #expect(loggedHeaders(.dictionary([:])) == "[:]")
}

/// A dictionary a server logs under a key of its own, one inside another and in a list among them.
@Test func aLoggedDictionaryIsSentInTheOrderOfItsNames() throws {
  let names = (0..<20).map { "x\(100 + $0)" }
  let pairs = Dictionary(
    uniqueKeysWithValues: names.map { ($0, Logger.MetadataValue.string("a \"b\"")) })
  let wanted = "[" + names.map { #""\#($0)": "a \"b\"""# }.joined(separator: ", ") + "]"
  let sentWords = try sent("cart", .dictionary(pairs), beside: [:]).map(\.attributes)
  #expect(sentWords == Array(repeating: ["cart": wanted], count: 3))
  #expect(words(of: .dictionary(["cart": .dictionary(pairs)])) == "[\"cart\": \(wanted)]")
  #expect(words(of: .array([.dictionary(pairs), "7"])) == "[\(wanted), \"7\"]")
  // the words are swift-log's own where no order is another's
  for value: Logger.MetadataValue in [
    "a\nb", ["1", ["2", []]], [:], ["a": ["b": ["c"]]], .stringConvertible(7),
  ] {
    #expect(words(of: value) == value.description)
  }
}

/// By their bytes an `e` with a mark after it stands before `f`; as Strings it is an `é`, which stands after.
@Test func aLoggedDictionarysNamesAreOrderedByTheirBytes() {
  let wanted = "[\"e\u{301}\": \"1\", \"f\": \"2\"]"
  let pairs: Logger.Metadata = ["f": "2", "e\u{301}": "1"]
  for sent in [words(of: .dictionary(pairs)), loggedHeaders(.dictionary(pairs))] {
    // by scalars, as two Strings of the same letters are equal however their marks are written
    #expect(sent.map { Array($0.unicodeScalars) } == Array(wanted.unicodeScalars), "\(sent ?? "")")
  }
}

/// A caller may name a header at any length. One hash of a String of marks takes the square of their number, as one
/// comparison of it does.
@Test func namesOfMarksInALoggedDictionaryAreNotComparedAsStrings() {
  let (one, other) = (marked("a"), marked("b"))
  let ofAHash = processorTime { _ = one.hashValue }
  let alone = Logger.MetadataValue.dictionary([one: "1"])
  let both = Logger.MetadataValue.dictionary([one: "1", other: "2"])
  for (what, given, words) in [
    ("the look for a sign-in's headers", alone, loggedHeaders),
    ("the order of the names", both, { words(of: $0) }),
  ] as [(String, Logger.MetadataValue, (Logger.MetadataValue) -> String?)] {
    var sent: String?
    let taken = processorTime { sent = words(given) }
    #expect((sent?.utf8.count ?? 0) > one.utf8.count, "\(what): the name is sent")
    #expect(taken * 4 < ofAHash, "\(what): \(taken), and \(ofAHash) for one hash")
  }
}

/// No name in it says which header a part of it is.
@Test func aRequestsLoggedHeadersThatAreNoDictionaryAreNotSent() throws {
  for given in [
    Logger.MetadataValue.string("accept: a?b"), .array(["accept: a?b"]),
    .stringConvertible(["cookie: k3yword"]), .stringConvertible(URI()),
  ] {
    for (line, attributes) in try sent("hb.request.headers", given, beside: ["note": "why?"]) {
      #expect(attributes == ["note": "why?"], "\(line): \(given)")
    }
  }
}

/// The key left out sorts before those kept.
@Test func headersLeftOutTakeNoPlaceOfWhatIsSent() throws {
  let names = (0..<maxAttributes).map { "x\(100 + $0)" }
  let own = Dictionary(
    uniqueKeysWithValues: names.map { ($0, Logger.MetadataValue.string("kept")) })
  for (line, attributes) in try sent("hb.request.headers", "cookie: k3yword", beside: own) {
    #expect(attributes.keys.sorted() == names, "\(line)")
  }
}

/// What this SDK cuts of a text ends as what vigil cuts of one, to the byte: sdk/testdata/cuts.json, which Python wrote
/// apart from every SDK and from vigil, whose own test reads it too.
@Test func aCutTextSaysHowManyOfItsBytesWent() throws {
  struct Vectors: Decodable {
    struct Case: Decodable {
      var text: String
      var limit: Int
      var cut: String
    }
    var cases: [Case]
  }
  let file = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../../testdata/cuts.json")
  let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
  #expect(vectors.cases.count >= 9)
  for vector in vectors.cases {
    #expect(Array(bounded(vector.text, to: vector.limit).utf8) == Array(vector.cut.utf8))
  }
}

/// What a caller sends may be of any length.
@Test func aLineAndASpanAreCutToTheirBounds() throws {
  let recorder = makeRecorder(settings(rate: 1), draw: 0)
  let long = String(repeating: "é", count: maxMessageBytes)
  let pairs = (0..<(maxAttributes + 5)).map { ("k\(100 + $0)", Logger.MetadataValue.string(long)) }
  makeLogger(recorder).info(
    "\(long)", metadata: Dictionary(uniqueKeysWithValues: pairs))
  let line = try #require(recorder.sent().loose.first).line
  #expect(line.message == String(repeating: "é", count: 32_761) + "+65550_bytes")
  let cut = String(repeating: "é", count: 505) + "+130062_bytes"
  #expect(line.attributes.map(\.key) == (0..<maxAttributes).map { "k\(100 + $0)" })
  #expect(line.attributes.allSatisfy { $0.value == cut })
  #expect(cutBytes("aé", to: 2) == "a", "no half of a code point")

  let span = VigilTracer(recorder: recorder).startSpan(long, context: .topLevel)
  span.setStatus(SpanStatus(code: .error, message: long))
  span.end()
  let kept = try #require(recorder.sent().parts.first?.spans.first)
  #expect(kept.name.utf8.count == maxNameBytes)
  #expect(kept.reason == cut)
}

/// By `withSpan`, as a framework and a library make theirs.
@Test func aSpanFailsByItsStatusOrA5xxAnswer() throws {
  let recorder = makeRecorder(settings(rate: 1))
  let tracer = VigilTracer(recorder: recorder)
  func ended(_ body: (VigilSpan) throws -> Void) throws -> API.Span {
    // what the body throws is the span's to keep
    try? tracer.withSpan("GET /cart", context: .topLevel) { try body($0) }
    return try #require(recorder.sent().parts.first?.spans.first)
  }
  func answered(_ status: Int64) throws -> API.Span {
    try ended { $0.attributes["http.response.status_code"] = status }
  }
  let ok = try ended { _ in }
  #expect(ok.outcome == .ok)
  #expect(ok.reason == nil)
  #expect(try ended { _ in throw NoStock() }.reason == "3 of 7 left")
  #expect(
    try ended {
      $0.recordError(NoStock())
      $0.setStatus(SpanStatus(code: .error, message: "no stock"))
    }.reason == "no stock")
  #expect(try ended { $0.setStatus(SpanStatus(code: .error)) }.reason == "no reason given")
  // words that are none hide nothing that stands behind them
  let noWords = SpanStatus(code: .error, message: "")
  #expect(
    try ended {
      $0.recordError(NoStock())
      $0.setStatus(noWords)
    }.reason == "3 of 7 left")
  #expect(
    try ended {
      $0.attributes["http.response.status_code"] = 503
      $0.recordError(NoWords())
      $0.setStatus(noWords)
    }.reason == "http 503")
  #expect(try ended { $0.setStatus(noWords) }.reason == "no reason given")
  #expect(try ended { _ in throw NoWords() }.reason == "no reason given")
  #expect(try ended { $0.recordError(NoStock()) }.outcome == .ok, "an error the server handled")
  #expect(try answered(499).outcome == .ok)
  #expect(try answered(500).outcome == .failed)
  #expect(
    try ended { $0.attributes["http.response.status_code"] = Int32(500) }.outcome == .failed,
    "a library may give either integer")
  let failed = try answered(503)
  #expect(failed.outcome == .failed)
  #expect(failed.reason == "http 503")
  #expect(
    failed.attributes == [API.ServerAttribute(key: "http.response.status_code", value: "503")])
}

/// A line in it names it, and a request made in it carries it.
@Test func aSpanIsTheContextOfWhatRunsInIt() throws {
  let recorder = makeRecorder(settings(rate: 1))
  let tracer = VigilTracer(recorder: recorder)
  let logger = makeLogger(recorder)
  let headers = tracer.withSpan("GET /cart") { request in
    logger.info("asked")
    return tracer.withSpan("SELECT cart") { _ in
      logger.info("read")
      return injected(ServiceContext.current ?? .topLevel, by: tracer)
    }
  }
  let part = try #require(recorder.sent().parts.first)
  #expect(part.spans.map(\.name) == ["GET /cart", "SELECT cart"])
  #expect(part.lines.map(\.spanID) == part.spans.map(\.spanID))
  #expect(headers["traceparent"] == "00-\(part.traceID)-\(part.spans[1].spanID)-01")
}

@Test func aSpansDurationIsOfAClockThatNeverStepsBack() throws {
  let clock = Clock()
  let recorder = makeRecorder(settings(rate: 1), clock: clock)
  recorder.request { _ in clock.advance(by: .milliseconds(1_500)) }
  let span = try #require(recorder.sent().parts.first?.spans.first)
  // the machine's own time between the calls is in it
  #expect((1_499_000...1_600_000).contains(span.durationMicroseconds))

  // a library may give the instants of work that ran before, and an end before its start is no reason for a refused batch
  let start: UInt64 = 1_765_400_000_000_000_000
  let hour: UInt64 = 3_600_000_000_000
  let forward = try spanSent(start: start, end: start + hour)
  #expect(forward.start == Date(timeIntervalSince1970: 1_765_400_000))
  // an hour, but for what the machine takes between the calls: a minute at the most
  #expect((3_540_000_000...3_660_000_000).contains(forward.durationMicroseconds))
  #expect(try spanSent(start: start, end: start - hour).durationMicroseconds == 0)
}

/// A library gives any instant, and none ends the server it runs in.
@Test func theFurthestInstantsGiveADuration() throws {
  let nanoseconds: [UInt64] = [0, UInt64(Int64.max), .max]
  for start in nanoseconds {
    for end in nanoseconds {
      let sent = try spanSent(start: start, end: end)
      #expect(sent.start == Date(timeIntervalSince1970: Double(start) / 1_000_000_000))
      let duration = sent.durationMicroseconds
      if end <= start {
        #expect(duration == 0, "\(start) to \(end)")
      } else {
        // a minute for what the machine takes between the calls
        let given = Int64((end - start) / 1_000)
        #expect((given - 60_000_000...given + 60_000_000).contains(duration), "\(start) to \(end)")
      }
    }
  }
}

/// What is sent of a span whose start and end are given.
private func spanSent(start: UInt64, end: UInt64) throws -> API.Span {
  struct Given: TracerInstant {
    var nanosecondsSinceEpoch: UInt64
    static func < (a: Given, b: Given) -> Bool { a.nanosecondsSinceEpoch < b.nanosecondsSinceEpoch }
  }
  let recorder = makeRecorder(settings(rate: 1))
  let span = VigilTracer(recorder: recorder).startSpan(
    "past", context: .topLevel, at: Given(nanosecondsSinceEpoch: start))
  span.end(at: Given(nanosecondsSinceEpoch: end))
  return try #require(recorder.sent().parts.first?.spans.first)
}

@Test func aSpanIsRecordedOnceAsItWasAtItsEnd() throws {
  let recorder = makeRecorder(settings(rate: 1))
  let span = VigilTracer(recorder: recorder).startSpan("", context: .topLevel)
  #expect(span.isRecording)
  span.attributes["ids"] = [1, 2]
  span.attributes["is.cold"] = true
  span.end()
  #expect(!span.isRecording)
  span.setStatus(SpanStatus(code: .error))
  span.end()
  let sent = recorder.sent().parts.flatMap(\.spans)
  #expect(sent.map(\.name) == ["unnamed"], "vigil refuses a span of no name")
  #expect(sent.map(\.outcome) == [.ok])
  #expect(
    sent.first?.attributes == [
      API.ServerAttribute(key: "ids", value: "[1, 2]"),
      API.ServerAttribute(key: "is.cold", value: "true"),
    ])
}
