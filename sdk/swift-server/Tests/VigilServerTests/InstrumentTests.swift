import Foundation
import Logging
import Testing
import Tracing
import VigilServerWire

@testable import VigilServer

private struct NoStock: Error, CustomStringConvertible {
  var description: String { "3 of 7 left" }
}

private func makeLogger(_ recorder: Recorder, level: Logger.Level = .trace) -> Logger {
  var logger = Logger(label: "shop") { _ in VigilLogHandler(recorder: recorder) }
  logger.logLevel = level
  return logger
}

/// The attributes of what a logger wrote, by key: the first error's, whose calls the tests of its words make.
private func attributes(_ error: API.ServerError) -> [String: String] {
  Dictionary(uniqueKeysWithValues: error.attributes.map { ($0.key, $0.value) })
}

/// swift-log's seven levels as vigil's four severities; its `notice` is a normal event worth noting. From `warning` on each
/// is an error, and one below is a line before it.
@Test func aLoggerCallIsALineOfItsSeverityAndFromAWarningOnAnError() throws {
  let recorder = makeRecorder()
  let logger = makeLogger(recorder)
  for level in Logger.Level.allCases {
    logger.log(level: level, "\(level)")
  }
  let errors = recorder.sent().errors
  #expect(
    errors.map { "\($0.message) \($0.severity.rawValue)" } == [
      "warning warn", "error error", "critical fatal",
    ])
  #expect(
    try #require(errors.last).before.map { "\($0.message) \($0.severity.rawValue)" } == [
      "trace info", "debug info", "info info", "notice info", "warning warn", "error error",
    ])
  makeLogger(recorder, level: .error).warning("asked")
  #expect(recorder.sent().isEmpty)
}

@Test func aLoggerCallsMetadataAndPlaceAreKept() throws {
  let recorder = makeRecorder()
  var handler = VigilLogHandler(recorder: recorder)
  handler.metadata = ["who": "handler", "kept": "handler"]
  handler.metadataProvider = Logger.MetadataProvider { ["who": "provider", "request": "7"] }
  var logger = Logger(label: "shop") { _ in handler }
  logger[metadataKey: "shop"] = "east"
  let line = #line + 1
  logger.error("no stock", error: NoStock(), metadata: ["who": "call", "ids": ["1", "2"]])
  let sent = try #require(recorder.sent().errors.first)
  #expect(
    sent.site
      == API.ServerSite(fileID: #fileID, function: #function, line: line))
  let attributes = attributes(sent)
  #expect(attributes["who"] == "call")
  #expect(attributes["request"] == "7")
  #expect(attributes["kept"] == "handler")
  #expect(attributes["shop"] == "east")
  #expect(attributes["ids"] == #"["1", "2"]"#)
  #expect(attributes["error.message"] == "3 of 7 left")
  #expect(attributes["error.type"]?.hasSuffix("NoStock") == true)
  #expect(sent.attributes.map(\.key) == attributes.keys.sorted())
}

private struct URI: CustomStringConvertible, Sendable {
  var description: String { "/orders?coupon=k3yword" }
}

/// The attributes of three lines that hold `own` and the one `key`: a call that names the key, one of a logger that holds
/// it, and one of a logger whose metadata provider gives it.
private func sent(
  _ key: String, _ value: Logger.MetadataValue, beside own: Logger.Metadata
) throws -> [(line: String, attributes: [String: String])] {
  let recorder = makeRecorder()
  let given = [key: value]
  makeLogger(recorder).warning("the call's", metadata: own.merging(given) { $1 })
  var logger = makeLogger(recorder)
  logger[metadataKey: key] = value
  logger.warning("the logger's", metadata: own)
  var handler = VigilLogHandler(recorder: recorder)
  handler.metadataProvider = Logger.MetadataProvider { given }
  Logger(label: "shop") { _ in handler }.warning("a provider's", metadata: own)
  let errors = recorder.sent().errors
  try #require(errors.map(\.message) == ["the call's", "the logger's", "a provider's"])
  return errors.map { ($0.message, attributes($0)) }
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
  #expect(loggedHeaders(.dictionary([:]))?.text == "[:]")
}

/// A dictionary a server logs under a key of its own, one inside another and in a list among them.
@Test func aLoggedDictionaryIsSentInTheOrderOfItsNames() throws {
  let names = (0..<20).map { "x\(100 + $0)" }
  let pairs = Dictionary(
    uniqueKeysWithValues: names.map { ($0, Logger.MetadataValue.string("a \"b\"")) })
  let wanted = "[" + names.map { #""\#($0)": "a \"b\"""# }.joined(separator: ", ") + "]"
  let sentWords = try sent("cart", .dictionary(pairs), beside: [:]).map(\.attributes)
  #expect(sentWords == Array(repeating: ["cart": wanted], count: 3))
  #expect(words(of: .dictionary(["cart": .dictionary(pairs)])).text == "[\"cart\": \(wanted)]")
  #expect(words(of: .array([.dictionary(pairs), "7"])).text == "[\(wanted), \"7\"]")
  // the words are swift-log's own where no order is another's
  for value: Logger.MetadataValue in [
    "a\nb", ["1", ["2", []]], [:], ["a": ["b": ["c"]]], .stringConvertible(7),
  ] {
    #expect(words(of: value) == CutText(text: value.description))
  }
}

/// By their bytes an `e` with a mark after it stands before `f`; as Strings it is an `é`, which stands after.
@Test func aLoggedDictionarysNamesAreOrderedByTheirBytes() {
  let wanted = "[\"e\u{301}\": \"1\", \"f\": \"2\"]"
  let pairs: Logger.Metadata = ["f": "2", "e\u{301}": "1"]
  for sent in [words(of: .dictionary(pairs)).text, loggedHeaders(.dictionary(pairs))?.text] {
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
  ] as [(String, Logger.MetadataValue, (Logger.MetadataValue) -> CutText?)] {
    var sent: CutText?
    let taken = processorTime { sent = words(given) }
    #expect((sent?.leftOut ?? 0) > one.utf8.count / 2, "\(what): the name is sent, cut")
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
  let recorder = makeRecorder()
  let long = String(repeating: "é", count: maxMessageBytes)
  let pairs = (0..<(maxAttributes + 5)).map { ("k\(100 + $0)", Logger.MetadataValue.string(long)) }
  makeLogger(recorder).error("\(long)", metadata: Dictionary(uniqueKeysWithValues: pairs))
  let error = try #require(recorder.sent().errors.first)
  #expect(error.message == String(repeating: "é", count: 32_761) + "+65550_bytes")
  let cut = String(repeating: "é", count: 505) + "+130062_bytes"
  #expect(error.attributes.map(\.key) == (0..<maxAttributes).map { "k\(100 + $0)" })
  #expect(error.attributes.allSatisfy { $0.value == cut })
  #expect(cutBytes("aé", to: 2) == "a", "no half of a code point")

  VigilTracer(recorder: recorder).startSpan(long, context: .topLevel).end()
  #expect(try #require(recorder.sent().operations.first).name.utf8.count == maxNameBytes)
}

/// A mail address or a phone number in a line is a mistake of the server's code, and does not leave the process: in its
/// message, in an attribute, in an error's words, and in a line that goes with an error. A key is the code's own word.
@Test func aPersonsAddressInALineIsMasked() throws {
  let recorder = makeRecorder()
  let logger = makeLogger(recorder)
  struct NoMail: Error, CustomStringConvertible {
    var description: String { "ann@example.com bounced" }
  }
  logger.info("sending to ann@example.com", metadata: ["phone": "0912345678"])
  logger.error(
    "no code for +886912345678", error: NoMail(),
    metadata: ["to": ["ann@example.com", "x"], "order": "20261226000123"])
  let error = try #require(recorder.sent().errors.first)
  #expect(error.message == "no code for [phone]")
  let sent = attributes(error)
  #expect(sent["to"] == #"["[mail]", "x"]"#)
  #expect(sent["order"] == "20261226000123")
  #expect(sent["error.message"] == "[mail] bounced")
  let before = try #require(error.before.first)
  #expect(before.message == "sending to [mail]")
  #expect(before.attributes == [API.ServerAttribute(key: "phone", value: "[phone]")])
}

/// In quotes a line's end is the letter `n` behind a stroke, and a tab the letter `t`, behind which a number would be the rest of a word.
@Test func aPersonsNumberBehindALinesEndIsMaskedInAListToo() throws {
  let list: Logger.MetadataValue = .array(["Ann\n0912345678", .array(["\t0912345678"])])
  let pairs: [String: String] = ["note": "tel\t+886912345678", "a\n0912345678": "b"]
  let maskedPairs = #"["a\n[phone]": "b", "note": "tel\t[phone]"]"#
  for (key, given, wanted) in [
    ("asked", list, #"["Ann\n[phone]", ["\t[phone]"]]"#),
    ("asked", .dictionary(pairs.mapValues { .string($0) }), maskedPairs),
    ("hb.request.headers", .stringConvertible(pairs), maskedPairs),
    ("hb.request.headers", .dictionary(pairs.mapValues { .string($0) }), maskedPairs),
  ] {
    for (line, attributes) in try sent(key, given, beside: [:]) {
      #expect(attributes == [key: wanted], "\(line)")
    }
  }
}

/// Of a long text in a list no more is read than an attribute may have, and what went is counted all the same.
@Test func aLongTextInAListSaysHowManyOfItsBytesWent() throws {
  let (long, end) = (String(repeating: "x", count: 5_000), String(repeating: "y", count: 10))
  for (_, attributes) in try sent("asked", .array([.string(long), .string(end)]), beside: [:]) {
    let sent = try #require(attributes["asked"])
    #expect(sent.utf8.count == maxValueBytes)
    // the quotes, the comma and the brackets are of it
    let left = 5_010 + 8 - (maxValueBytes - "+4007_bytes".utf8.count)
    #expect(sent.hasSuffix("x+\(left)_bytes"), "\(sent.suffix(30))")
  }
}

/// By `withSpan`, as a framework and a library make theirs: a line in one names it, and a request made in it carries it.
@Test func aSpanIsTheContextOfWhatRunsInIt() throws {
  let recorder = makeRecorder()
  let tracer = VigilTracer(recorder: recorder)
  let logger = makeLogger(recorder)
  let headers = tracer.withSpan("GET /cart", ofKind: .server) { _ in
    logger.warning("asked")
    return tracer.withSpan("cart.price") { _ in
      logger.warning("read")
      return injected(ServiceContext.current ?? .topLevel, by: tracer)
    }
  }
  let sent = recorder.sent()
  let (work, request) = (try #require(sent.operations.first), try #require(sent.operations.last))
  #expect([request.name, work.name] == ["GET /cart", "cart.price"])
  #expect(work.parentSpanID == request.spanID)
  #expect(sent.errors.map(\.spanID) == [request.spanID, work.spanID])
  #expect(Set(sent.errors.map(\.traceID)) == [request.traceID])
  #expect(headers["traceparent"] == "00-\(request.traceID)-\(work.spanID)-01")
}

@Test func aSpansDurationIsOfAClockThatNeverStepsBack() throws {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  recorder.request { _ in clock.advance(by: .milliseconds(1_500)) }
  let span = try #require(recorder.sent().operations.first)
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

/// The processor may be another's between the calls that read the clocks, which is no time of the operation's.
@Test func aSpansDurationIsOfOneClock() throws {
  let clock = Clock()
  let recorder = makeRecorder(clock: clock)
  func nowAndAWait() -> DefaultTracerClock.Timestamp {
    defer { Thread.sleep(forTimeInterval: 0.02) }
    return DefaultTracerClock.now
  }
  let span = VigilTracer(recorder: recorder).startSpan(
    "past", context: .topLevel, at: nowAndAWait())
  clock.advance(by: .milliseconds(5))
  span.end()
  #expect(try #require(recorder.sent().operations.first).durationMicroseconds == 5_000)
}

/// What is sent of a span whose start and end are given.
private func spanSent(start: UInt64, end: UInt64) throws -> API.ServerOperation {
  struct Given: TracerInstant {
    var nanosecondsSinceEpoch: UInt64
    static func < (a: Given, b: Given) -> Bool { a.nanosecondsSinceEpoch < b.nanosecondsSinceEpoch }
  }
  let recorder = makeRecorder()
  let span = VigilTracer(recorder: recorder).startSpan(
    "past", context: .topLevel, at: Given(nanosecondsSinceEpoch: start))
  span.end(at: Given(nanosecondsSinceEpoch: end))
  return try #require(recorder.sent().operations.first)
}

@Test func aSpanIsRecordedOnceAsItWasAtItsEnd() throws {
  let recorder = makeRecorder()
  let span = VigilTracer(recorder: recorder).startSpan("", context: .topLevel)
  #expect(span.isRecording)
  span.end()
  #expect(!span.isRecording)
  span.setStatus(SpanStatus(code: .error))
  span.end()
  let sent = recorder.sent().operations
  #expect(sent.map(\.name) == ["unnamed"], "vigil refuses an operation of no name")
  #expect(sent.map(\.outcome) == [.ok])
}
